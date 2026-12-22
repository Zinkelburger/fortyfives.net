defmodule Website45sV3.Analytics.Health do
  @moduledoc """
  Did anyone run into trouble? A summary of the last `days` from what the
  database already records, for a quick check after a deploy or any time:

      bin/website_45s_v3 rpc "IO.puts(Website45sV3.Analytics.Health.text(days: 7))"

  The pruner also logs the last day's summary once a day ("Daily health").

  * games — how they ended (`crash` should be 0), and *no-show seats*: a
    human seated at a table whose page never connected to it. Bots play
    those seats, so the other players had a partner who never moved. Each
    one is worth a look at the logs around that game's start.
  * who played — a game counts as finished when it reached the final
    scores, also when a bot played a human's seat to get there (a turn
    that ran out, a closed page). *Bot played*: finished games where a
    bot made half or more of a human seat's moves. *First-turn timeouts*:
    seats whose page was open when their first turn of the game ran out
    before they had made a move, and how many of those never made one.
  * capacity — the most games running at once in the period, and the most
    people seated in them, from when each logged game started and ended,
    beside the limits a new game is refused over (`GameSupervisor`). A
    game still running is not in the log yet: `now` counts those.
  * queue — joins, and departures by reason ("disconnect" includes tabs
    the queue dropped because they closed without leaving).
  * private — lobbies created, the games they started and how those ended,
    and every time a lobby turned someone down (`refused` site events), by
    action and reason. Games from before `game_logs.queue` existed are not
    counted.
  * accounts — sign-ups, email confirmations, and the accounts that signed
    in or had their sign-in renewed by a visit (`UserAuth`: once a week).
    Signing out deletes the token, so this undercounts a little.

  Errors that never reach the database (a LiveView crash, a failed email)
  are only in the logs: `journalctl -t fortyfives-web-blue-1 -t fortyfives-web-green-1 --since -7d | grep -E
  "\\[error\\]|not connected"` on the host (see deploy/contabo/README.md).
  """

  import Ecto.Query

  alias Website45sV3.Accounts.User
  alias Website45sV3.Accounts.UserToken
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Repo

  # A seat's own events that are moves; `"b"` says a bot made it.
  @moves ~w(bid discard play)

  @doc """
  The summary as a map. Options: `days:` (default 1), `now:`, and
  `until:` (a `DateTime` or UTC `NaiveDateTime`), the end of the period:
  nothing recorded at or after it counts. Without `now:` the `days` count
  back from `until`, so `days: 1, until: ~U[2026-12-11 00:00:00Z]` is
  December 10. Without `until:` the period has no end.
  """
  def report(opts \\ []) do
    days = Keyword.get(opts, :days, 1)
    until = naive_utc(Keyword.get(opts, :until))
    now = naive_utc(Keyword.get(opts, :now)) || until || NaiveDateTime.utc_now()
    since = NaiveDateTime.add(now, -days, :day)
    window = {since, until}

    %{
      days: days,
      since: NaiveDateTime.truncate(since, :second),
      until: until && NaiveDateTime.truncate(until, :second),
      visitors: visitors(window),
      untracked_page_views: untracked_page_views(window),
      games: games(window),
      capacity: capacity(window),
      queue: queue(window),
      private: private(window),
      accounts: accounts(window)
    }
  end

  @doc false
  # A bound as the columns store it: UTC without a zone (`inserted_at` is
  # ISO 8601 text in SQLite, so a zoned value would compare as a string).
  def naive_utc(nil), do: nil
  def naive_utc(%NaiveDateTime{} = at), do: at

  def naive_utc(%DateTime{} = at),
    do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()

  # Rows in the period by `inserted_at`: from `since`, and before `until`
  # when there is one.
  defp in_window(query, {since, until}) do
    query = where(query, [r], r.inserted_at >= ^since)
    if until, do: where(query, [r], r.inserted_at < ^until), else: query
  end

  @doc """
  `report/1` as a few lines of text.
  """
  def text(opts \\ []), do: format(report(opts))

  @doc false
  def format(report) do
    %{games: games, queue: queue, private: private, accounts: accounts} = report
    capacity = report.capacity

    no_shows =
      case games.no_show_games do
        [] -> ""
        names -> " (" <> Enum.join(names, ", ") <> ")"
      end

    """
    #{period(report)}
      visitors: #{report.visitors} (untracked page views: #{report.untracked_page_views})
      games: #{games.total} (finished #{games.finished}, abandoned #{games.abandoned}, crashed #{games.crash})
      no-show seats: #{games.no_show_seats} of #{games.human_seats} human seats#{no_shows}
      who played: a bot made half or more of a human's moves in #{games.bot_played} of #{games.finished} finished; first-turn timeouts #{games.first_turn_timeouts} (#{games.first_turn_never_played} never played)
      capacity: at most #{capacity.peak_games} game(s) and #{capacity.peak_seated} seated at once (limits #{capacity.max_games} and #{capacity.max_seated}); now #{capacity.now} game(s)
      queue: #{queue.joins} joins (public, private and one-tap bots), departures: #{departures(queue.departures)}
      private: #{private.lobbies} lobbies, #{private.games} games (finished #{private.finished}, abandoned #{private.abandoned}, #{private.multi_human} with 2+ humans), refused: #{departures(private.refused)}
      accounts: #{accounts.signups} sign-ups (#{accounts.google_signups} Google), #{accounts.confirmed} confirmed by email, #{accounts.sign_ins} signed in or renewed
    """
  end

  defp period(%{until: %NaiveDateTime{} = until} = report),
    do: "Health for #{report.days} day(s), from #{report.since} to #{until} UTC"

  defp period(report), do: "Health for the last #{report.days} day(s), since #{report.since} UTC"

  defp departures(by_reason) when by_reason == %{}, do: "none"

  defp departures(by_reason) do
    by_reason
    |> Enum.sort_by(fn {_reason, n} -> -n end)
    |> Enum.map_join(", ", fn {reason, n} -> "#{reason} #{n}" end)
  end

  # People who did something: not a page that closed or went to the
  # background by itself (`SiteEvent.unattended/0`). An untracked visitor
  # has a new id on every page, so their ids are not people.
  defp visitors(window) do
    untracked = SiteEvent.untracked_prefix() <> "%"

    from(e in SiteEvent,
      where: e.name not in ^SiteEvent.unattended() and not like(e.visitor_id, ^untracked),
      select: count(e.visitor_id, :distinct)
    )
    |> in_window(window)
    |> Repo.one()
  end

  defp untracked_page_views(window) do
    untracked = SiteEvent.untracked_prefix() <> "%"

    from(e in SiteEvent,
      where: e.name == "page_view" and like(e.visitor_id, ^untracked),
      select: count(e.id)
    )
    |> in_window(window)
    |> Repo.one()
  end

  defp games(window) do
    logs =
      from(g in GameLog, select: map(g, [:game_name, :ended, :events]))
      |> in_window(window)
      |> Repo.all()

    seats = Enum.flat_map(logs, &human_seats/1)
    no_shows = Enum.reject(seats, & &1.connected)
    timed_out = Enum.filter(seats, & &1.first_turn_timeout)

    bot_played =
      seats
      |> Enum.filter(
        &(&1.ended == "finished" and &1.bot_moves > 0 and &1.bot_moves >= &1.own_moves)
      )
      |> Enum.uniq_by(& &1.game_name)

    %{
      total: length(logs),
      finished: Enum.count(logs, &(&1.ended == "finished")),
      abandoned: Enum.count(logs, &(&1.ended == "abandoned")),
      crash: Enum.count(logs, &(&1.ended == "crash")),
      human_seats: length(seats),
      no_show_seats: length(no_shows),
      no_show_games: no_shows |> Enum.map(& &1.game_name) |> Enum.uniq() |> Enum.take(10),
      bot_played: length(bot_played),
      first_turn_timeouts: length(timed_out),
      first_turn_never_played: Enum.count(timed_out, &(&1.own_moves == 0))
    }
  end

  # Each logged game ran from `duration_ms` before its row was written (when
  # its process ended) to then. A game that started before the period and
  # ended in it counts for the time it overlaps.
  defp capacity(window) do
    games =
      from(g in GameLog,
        where: not is_nil(g.duration_ms),
        select: {g.inserted_at, g.duration_ms, g.human_count}
      )
      |> in_window(window)
      |> Repo.all()

    {peak_games, peak_seated} = peaks(games)

    %{
      peak_games: peak_games,
      peak_seated: peak_seated,
      now: GameSupervisor.game_count(),
      max_games: GameSupervisor.max_games(),
      max_seated: GameSupervisor.max_players()
    }
  end

  @doc false
  # The most games open at once and the most people seated at once, from
  # `{ended_at, duration_ms, human_count}` rows. A game that ends as another
  # starts is not counted with it.
  def peaks(games) do
    games
    |> Enum.flat_map(fn {ended_at, duration_ms, humans} ->
      humans = humans || 0
      started_at = NaiveDateTime.add(ended_at, -duration_ms, :millisecond)
      [{started_at, 1, 1, humans}, {ended_at, 0, -1, -humans}]
    end)
    |> Enum.sort_by(fn {at, order, _games, _seated} ->
      {NaiveDateTime.to_gregorian_seconds(at), order}
    end)
    |> Enum.reduce({0, 0, 0, 0}, fn {_at, _order, games, seated}, {g, s, peak_g, peak_s} ->
      {g + games, s + seated, max(peak_g, g + games), max(peak_s, s + seated)}
    end)
    |> then(fn {_g, _s, peak_games, peak_seated} -> {peak_games, peak_seated} end)
  end

  # A seat connected if the game logged a join for it. Logs whose events were
  # pruned or cannot be read say nothing either way.
  defp human_seats(%{events: events} = log) do
    case GameEvents.decode(events) do
      {:ok, document} -> seats(log, document)
      _ -> []
    end
  end

  @doc false
  # The human seats of a game from its decoded log, as the report counts
  # them (also read by `Website45sV3.Analytics.Ops`). `log` needs
  # `game_name` and `ended`.
  def seats(log, document) do
    events = document["events"] || []

    for %{"bot" => false, "seat" => seat} = player <- document["players"] || [],
        do: seat(log, events, seat) |> Map.merge(%{seat: seat, player_id: player["id"]})
  end

  defp seat(log, events, seat) do
    own = Enum.filter(events, &(&1["p"] == seat))
    moves = Enum.filter(own, &(&1["e"] in @moves))

    %{
      game_name: log.game_name,
      ended: log.ended,
      connected: Enum.any?(own, &(&1["e"] == "join")),
      own_moves: Enum.count(moves, &(&1["b"] == false)),
      bot_moves: Enum.count(moves, &(&1["b"] == true)),
      first_turn_timeout: first_turn_timeout?(events, seat)
    }
  end

  # The seat's turn ran out before the player had made a move in this game,
  # with their page open at that moment: "idle" (a bot takes over) or, for
  # a player alone with bots, a "pause" with `idle` (the game waits). A page
  # that had already closed is someone who left, not someone the clock beat.
  defp first_turn_timeout?(events, seat) do
    before_first_move =
      events
      |> Enum.filter(&(&1["p"] == seat))
      |> Enum.take_while(&(not (&1["e"] in @moves and &1["b"] == false)))

    case Enum.split_while(before_first_move, &(not ran_out?(&1))) do
      {_before, []} ->
        false

      {before, _ran_out} ->
        before |> Enum.filter(&(&1["e"] in ~w(join leave))) |> List.last() |> joined?()
    end
  end

  # A seat dealt in without its player, or a friend's who left: no clock ran.
  defp ran_out?(%{"e" => "idle", "why" => why}) when why != "idle", do: false
  defp ran_out?(%{"e" => "idle"}), do: true
  defp ran_out?(%{"e" => "pause", "idle" => true}), do: true
  defp ran_out?(_event), do: false

  defp joined?(%{"e" => "join"}), do: true
  defp joined?(_last), do: false

  defp queue(window) do
    events =
      from(e in SiteEvent,
        where: e.name in ["queue_join", "queue_leave"],
        select: {e.name, e.data}
      )
      |> in_window(window)
      |> Repo.all()

    departures =
      for {"queue_leave", data} <- events, reduce: %{} do
        acc -> Map.update(acc, (data || %{})["reason"] || "unknown", 1, &(&1 + 1))
      end

    %{joins: Enum.count(events, &(elem(&1, 0) == "queue_join")), departures: departures}
  end

  defp private(window) do
    games =
      from(g in GameLog, where: g.queue == "private", select: {g.ended, g.human_count})
      |> in_window(window)
      |> Repo.all()

    events =
      from(e in SiteEvent,
        where: e.name in ["private_created", "refused"],
        select: {e.name, e.data}
      )
      |> in_window(window)
      |> Repo.all()

    refused =
      for {"refused", data} <- events, reduce: %{} do
        acc ->
          data = data || %{}
          key = "#{data["action"] || "?"} #{data["reason"] || "unknown"}"
          Map.update(acc, key, 1, &(&1 + 1))
      end

    %{
      lobbies: Enum.count(events, &(elem(&1, 0) == "private_created")),
      games: length(games),
      finished: Enum.count(games, &(elem(&1, 0) == "finished")),
      abandoned: Enum.count(games, &(elem(&1, 0) == "abandoned")),
      multi_human: Enum.count(games, &((elem(&1, 1) || 0) >= 2)),
      refused: refused
    }
  end

  defp accounts({since, until} = window) do
    signups = in_window(User, window)

    confirmed = from(u in User, where: is_nil(u.google_uid) and u.confirmed_at >= ^since)
    confirmed = if until, do: where(confirmed, [u], u.confirmed_at < ^until), else: confirmed

    %{
      signups: Repo.aggregate(signups, :count),
      google_signups: Repo.aggregate(where(signups, [u], not is_nil(u.google_uid)), :count),
      confirmed: Repo.aggregate(confirmed, :count),
      sign_ins:
        from(t in UserToken, where: t.context == "session")
        |> in_window(window)
        |> select([t], count(t.user_id, :distinct))
        |> Repo.one()
    }
  end
end
