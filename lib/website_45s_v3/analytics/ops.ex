defmodule Website45sV3.Analytics.Ops do
  @moduledoc """
  Read-only questions about live play, for a terminal on the host. Shipped
  in the release, so nothing has to be copied to the box to ask them:

      bin/website_45s_v3 rpc 'Website45sV3.Analytics.Ops.games(filter: :abandoned) |> Website45sV3.Analytics.Ops.json()'
      bin/website_45s_v3 rpc 'IO.puts(Website45sV3.Analytics.Ops.game("ABCD1234").text)'
      bin/website_45s_v3 rpc 'Website45sV3.Analytics.Ops.anomalies(hours: 6) |> Website45sV3.Analytics.Ops.json()'

  * `games/1` — the games logged in a period, one summary each.
  * `game/1` — one game: its summary, taps and the timeline with UTC times.
  * `visitor/2` — a visitor's site events in order, with every change of
    player id marked (a browser that lost its seat cookie, see `ff_seat`).
  * `lobby/2` — a friend table by its code or a lobby by its tag.
  * `anomalies/1` — what went wrong in a period.
  * `json/1` — any of those as one line of JSON.

  Periods: `since:` and `until:` (a `DateTime`, a UTC `NaiveDateTime`, or
  an ISO 8601 string), or `hours:` / `days:` back from `until:` (or now).
  Every time returned is UTC. Player and visitor ids are shortened to the
  8 characters log lines carry; no email, IP or full id leaves here.

  Nothing here writes to the database.
  """

  import Ecto.Query

  alias Website45sV3.Analytics.Health
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.Timeline
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.QueueHolders
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Repo

  # An empty-table pause this early is the pages still on their way to a
  # game that just started, not anyone leaving.
  @arrival_ms 5_000
  @default_hours 24
  @default_limit 50
  @filters [:all, :abandoned, :private, :paused, :bot_heavy]

  ## Games

  @doc """
  The games logged in the period (default the last #{@default_hours} hours),
  newest first. Options: `since:`, `until:`, `hours:`, `days:`, `limit:`
  (default #{@default_limit}) and `filter:`, one of #{inspect(@filters)}:
  `:paused` games that paused for more than the pages arriving, and
  `:bot_heavy` ones where a bot made half or more of a human seat's moves.
  """
  def games(opts \\ []) do
    filter = Keyword.get(opts, :filter, :all)

    unless filter in @filters,
      do: raise(ArgumentError, "filter must be one of #{inspect(@filters)}")

    from(g in GameLog, order_by: [desc: g.inserted_at, desc: g.id])
    |> in_window(window(opts))
    |> filter_query(filter)
    |> Repo.all()
    |> Stream.map(&summary/1)
    |> Stream.filter(&keep?(&1, filter))
    |> Enum.take(Keyword.get(opts, :limit, @default_limit))
  end

  defp filter_query(query, :abandoned), do: where(query, [g], g.ended == "abandoned")
  defp filter_query(query, :private), do: where(query, [g], g.queue == "private")
  defp filter_query(query, _filter), do: query

  defp keep?(game, :paused), do: game.pauses != []
  defp keep?(game, :bot_heavy), do: game.bot_heavy
  defp keep?(_game, _filter), do: true

  @doc """
  One game by its name or its `game_logs` id: the summary `games/1` gives,
  the taps at its table (`dead_taps` the ones that did nothing), the
  visitors whose pages were at it, and `text`, its whole timeline with the
  UTC time of every line. `nil` for a game that is not logged (one still
  running is logged when it ends; its log lines carry `game=<name>`).
  """
  def game(name_or_id) do
    case find_game(name_or_id) do
      nil -> nil
      log -> game_detail(log)
    end
  end

  defp find_game(id) when is_integer(id), do: Repo.get(GameLog, id)

  defp find_game(name) when is_binary(name) do
    by_name =
      Repo.one(from(g in GameLog, where: g.game_name == ^name, order_by: [desc: g.id], limit: 1))

    case {by_name, Integer.parse(name)} do
      {nil, {id, ""}} -> Repo.get(GameLog, id)
      {log, _} -> log
    end
  end

  defp game_detail(log) do
    base = summary(log)

    {timeline, taps} =
      case Timeline.for_game(log, clock: true) do
        {:ok, %{text: text, clicks: clicks, started_at: started_at}} ->
          {text, Enum.map(clicks, &tap_map(&1, started_at))}

        {:error, reason} ->
          {"No event log for game #{log.game_name} (#{inspect(reason)})", []}
      end

    Map.merge(base, %{
      taps: length(taps),
      dead_taps: Enum.filter(taps, & &1.dead),
      visitors: game_visitors(log.game_name),
      text: timeline
    })
  end

  defp tap_map({name, click, at_ms}, started_at) do
    %{
      at: started_at && DateTime.add(started_at, at_ms, :millisecond),
      t_ms: at_ms,
      name: name,
      el: click["el"],
      card: click["card"],
      phase: click["phase"],
      dead: click["dead"] == true,
      x: click["x"],
      y: click["y"]
    }
  end

  defp game_visitors(nil), do: []

  defp game_visitors(game_name) do
    from(e in SiteEvent,
      where: e.game_name == ^game_name,
      group_by: [e.visitor_id, e.player_id],
      order_by: [asc: min(e.id)],
      select: {e.visitor_id, e.player_id, max(e.device), count(e.id)}
    )
    |> Repo.all()
    |> Enum.map(fn {visitor, player, device, events} ->
      %{visitor: short(visitor), player: short(player), device: device, events: events}
    end)
  end

  # A logged game as `games/1` lists it. Logs whose events were pruned or
  # cannot be read have only the summary columns.
  defp summary(%GameLog{} = log) do
    base = %{
      id: log.id,
      name: log.game_name,
      queue: log.queue,
      variant: log.variant || "team4",
      lobby: log.lobby,
      ended: log.ended,
      human_count: log.human_count,
      hands: log.hands,
      duration_s: log.duration_ms && div(log.duration_ms, 1000),
      score: [log.team1_score, log.team2_score],
      winner: log.winner,
      inserted_at: utc(log.inserted_at),
      started_at: nil,
      players: [],
      own_moves: 0,
      bot_moves: 0,
      pauses: [],
      open_pause: nil,
      bot_heavy: false,
      events: false
    }

    case GameEvents.decode(log.events) do
      {:ok, document} -> Map.merge(base, from_document(log, document))
      _ -> base
    end
  end

  defp from_document(log, document) do
    events = document["events"] || []
    started_at = Timeline.started_at(document)
    seats = Map.new(Health.seats(log, document), &{&1.seat, &1})

    players =
      for player <- document["players"] || [] do
        seat = Map.get(seats, player["seat"])

        %{
          seat: player["seat"],
          name: player["name"],
          id: short(player["id"]),
          bot: player["bot"] == true,
          connected: seat && seat.connected,
          own_moves: seat && seat.own_moves,
          bot_moves: seat && seat.bot_moves,
          first_turn_timeout: seat && seat.first_turn_timeout
        }
      end

    humans = Enum.reject(players, & &1.bot)
    {pauses, open} = pauses(events, started_at)

    %{
      started_at: started_at,
      players: players,
      own_moves: humans |> Enum.map(& &1.own_moves) |> Enum.sum(),
      bot_moves: humans |> Enum.map(& &1.bot_moves) |> Enum.sum(),
      pauses: pauses,
      open_pause: open,
      bot_heavy: Enum.any?(humans, &bot_heavy?/1),
      events: true
    }
  end

  # A bot made half or more of the seat's moves (`Health`'s "bot played").
  defp bot_heavy?(%{bot_moves: bots, own_moves: own}), do: bots > 0 and bots >= own

  # Each pause with how long it lasted, and the one the game ended in
  # (`open`: it never went on, so the game ended when the pause ran out or
  # the server stopped it). Not the arrival pause at the start.
  defp pauses(events, started_at) do
    {closed, open} =
      events
      |> Enum.filter(&(&1["e"] in ["pause", "unpause", "abandon", "watch"]))
      |> Enum.reduce({[], nil}, fn
        %{"e" => "pause"} = e, {done, nil} -> {done, pause(e, started_at)}
        %{"e" => "pause"}, {done, open} -> {done, open}
        _event, {done, nil} -> {done, nil}
        # Abandon ends the wait too, and so did watching the bots, which
        # logged no "unpause" up to v2.0.1.74.
        e, {done, open} -> {[%{open | ms: e["t"] - open.t_ms} | done], nil}
      end)

    keep = fn pause -> not (pause.reason == "empty" and pause.t_ms < @arrival_ms) end
    {closed |> Enum.reverse() |> Enum.filter(keep), if(open && keep.(open), do: open)}
  end

  defp pause(e, started_at) do
    %{
      t_ms: e["t"],
      at: started_at && is_integer(e["t"]) && DateTime.add(started_at, e["t"], :millisecond),
      reason: pause_reason(e),
      seat: e["p"],
      phase: e["phase"],
      ms: nil
    }
  end

  defp pause_reason(%{"empty" => true}), do: "empty"
  defp pause_reason(%{"away" => true}), do: "away"
  defp pause_reason(%{"idle" => true}), do: "idle"
  defp pause_reason(_e), do: "player"

  ## Visitors

  @doc """
  The site events of every visitor whose id starts with `prefix` (at least
  4 characters), oldest first, in the period (default the last 7 days).
  Each visitor's `player_changes` are the events at which the player id
  differed from the one before it: the same browser seated as someone new.
  `text` has one line per event, the changes marked `<< player`.
  Options as for `games/1`, and `limit:` events (default 2,000).
  """
  def visitor(prefix, opts \\ []) when is_binary(prefix) do
    if String.length(prefix) < 4, do: raise(ArgumentError, "give at least 4 characters")
    opts = Keyword.put_new(opts, :days, 7)

    from(e in SiteEvent,
      where: fragment("substr(?, 1, ?) = ?", e.visitor_id, ^String.length(prefix), ^prefix),
      order_by: [asc: e.id],
      limit: ^Keyword.get(opts, :limit, 2_000)
    )
    |> in_window(window(opts))
    |> Repo.all()
    |> Enum.group_by(& &1.visitor_id)
    |> Enum.sort_by(fn {_visitor, [first | _]} -> first.id end)
    |> Enum.map(fn {visitor_id, events} -> visitor_trail(visitor_id, events) end)
  end

  defp visitor_trail(visitor_id, events) do
    changes = player_changes(events)
    changed_at = MapSet.new(changes, & &1.event_id)

    %{
      visitor: short(visitor_id),
      untracked: SiteEvent.untracked?(visitor_id),
      device: List.last(events).device,
      browser: List.last(events).browser,
      os: List.last(events).os,
      first_at: utc(hd(events).inserted_at),
      last_at: utc(List.last(events).inserted_at),
      players: events |> Enum.map(& &1.player_id) |> Enum.reject(&is_nil/1) |> uniq_short(),
      games: events |> Enum.map(& &1.game_name) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
      player_changes: Enum.map(changes, &Map.delete(&1, :event_id)),
      events: Enum.map(events, &event_map/1),
      text: visitor_text(visitor_id, events, changed_at)
    }
  end

  # Every event whose player id is not the last one seen. Events without
  # one (a beacon from a page with no session) neither change nor reset it.
  defp player_changes(events) do
    events
    |> Enum.reject(&is_nil(&1.player_id))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [a, b] -> a.player_id != b.player_id end)
    |> Enum.map(fn [a, b] ->
      %{
        event_id: b.id,
        at: utc(b.inserted_at),
        from: short(a.player_id),
        to: short(b.player_id),
        event: b.name,
        path: b.path,
        game: b.game_name,
        after_s: NaiveDateTime.diff(b.inserted_at, a.inserted_at)
      }
    end)
  end

  defp visitor_text(visitor_id, events, changed_at) do
    last = List.last(events)

    header =
      [
        "Visitor #{short(visitor_id)}",
        last.device,
        last.browser && "#{last.browser} on #{last.os}",
        last.viewport_w && "#{last.viewport_w}x#{last.viewport_h}"
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" · ")

    lines =
      Enum.map(events, fn e ->
        [
          Calendar.strftime(e.inserted_at, "%Y-%m-%d %H:%M:%S"),
          String.pad_trailing(short(e.player_id) || "-", 8),
          String.pad_trailing(e.name, 16),
          e.path || "",
          e.game_name && "game=#{e.game_name}",
          data_text(e.data),
          MapSet.member?(changed_at, e.id) && "<< player"
        ]
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.join("  ")
      end)

    Enum.join([header <> " (UTC)" | lines], "\n")
  end

  defp data_text(data) when map_size(data) == 0, do: nil

  defp data_text(data) do
    data
    |> Enum.sort()
    |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{data_value(value)}" end)
  end

  defp data_value(value) when is_binary(value),
    do: if(value =~ ~r/\s/, do: inspect(value), else: value)

  defp data_value(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp data_value(value), do: inspect(value)

  ## Lobbies

  @doc """
  A friend table by its 4-letter code, or a lobby by its 8-character tag
  (or full id): its games in the period (default the last 30 days), oldest
  first, the site events of its lobby and its games, and a summary.
  Options as for `games/1`, and `limit:` events (default 1,000).
  """
  def lobby(code_or_tag, opts \\ []) when is_binary(code_or_tag) do
    tag = lobby_key(code_or_tag)
    window = opts |> Keyword.put_new(:days, 30) |> window()

    games =
      from(g in GameLog, where: g.lobby == ^tag, order_by: [asc: g.inserted_at, asc: g.id])
      |> in_window(window)
      |> Repo.all()
      |> Enum.map(&summary/1)

    names = games |> Enum.map(& &1.name) |> Enum.reject(&is_nil/1)

    events =
      from(e in SiteEvent,
        where:
          fragment("json_extract(?, '$.lobby') = ?", e.data, ^tag) or
            e.game_name in ^names,
        order_by: [asc: e.id],
        limit: ^Keyword.get(opts, :limit, 1_000)
      )
      |> in_window(window)
      |> Repo.all()

    %{
      lobby: tag,
      code: if(TableCode.valid?(tag), do: code_row(tag)),
      summary: lobby_summary(games, events),
      games: games,
      events: Enum.map(events, &event_map/1)
    }
  end

  # A code as typed or pasted ("kwpx", a whole link). Not a tag: dropping
  # its digits could leave four letters that look like a code.
  defp lobby_key(input) do
    input = String.trim(input)
    code = TableCode.normalize(input)

    cond do
      (byte_size(input) == 4 or input =~ "/") and TableCode.valid?(code) -> code
      byte_size(input) == 36 -> String.slice(input, 0, 8)
      true -> input
    end
  end

  defp code_row(code) do
    case Repo.get(TableCodes, code) do
      nil -> %{code: code, remembered: false}
      row -> %{code: code, remembered: true, last_used_at: row.last_used_at}
    end
  end

  defp lobby_summary(games, events) do
    %{
      games: length(games),
      ended: games |> Enum.map(& &1.ended) |> Enum.frequencies(),
      hands: games |> Enum.map(&(&1.hands || 0)) |> Enum.sum(),
      players:
        games
        |> Enum.flat_map(& &1.players)
        |> Enum.reject(& &1.bot)
        |> Enum.map(&{&1.id, &1.name})
        |> Enum.uniq()
        |> Enum.map(fn {id, name} -> %{id: id, name: name} end),
      visitors: events |> Enum.map(& &1.visitor_id) |> uniq_short(),
      events: events |> Enum.map(& &1.name) |> Enum.frequencies(),
      refused: for(%{name: "refused", data: data} <- events, do: data),
      first_at: games |> List.first() |> then(&(&1 && &1.inserted_at)),
      last_at: games |> List.last() |> then(&(&1 && &1.inserted_at))
    }
  end

  ## Anomalies

  @doc """
  What went wrong in the period (default the last #{@default_hours} hours):

  * `abandoned` and `crashed` games;
  * `no_show_seats` (a human seated whose page never connected) and
    `no_connect` site events (a page that ran without a live connection);
  * `first_turn_timeouts`: seats whose first turn ran out with their page
    open, before they had moved;
  * `bot_heavy_seats`: human seats a bot made half or more of the moves
    of, or where the human made none;
  * `pause_timeouts`: games that ended while paused (`reason` `"empty"` is
    a table everyone left that waited in vain);
  * `player_id_changes`: a visitor whose browser was seated as someone new;
  * `client_error`, `refused` and `signup_error` site events.

  `counts` has how many of each. Options: `since:`, `until:`, `hours:`,
  `days:`, `limit:` (most entries in each list, default 100).
  """
  def anomalies(opts \\ []) do
    window = window(opts)
    limit = Keyword.get(opts, :limit, 100)
    games = GameLog |> in_window(window) |> order_by([g], asc: g.id) |> Repo.all()
    summaries = Enum.map(games, &summary/1)

    seats =
      for game <- summaries,
          player <- game.players,
          not player.bot,
          player.connected != nil,
          do: Map.merge(player, %{game: game.name, ended: game.ended, queue: game.queue})

    events =
      from(e in SiteEvent,
        where: e.name in ["client_error", "refused", "signup_error", "no_connect"],
        order_by: [asc: e.id]
      )
      |> in_window(window)
      |> Repo.all()
      |> Enum.group_by(& &1.name, &event_map/1)

    lists = %{
      abandoned: summaries |> Enum.filter(&(&1.ended == "abandoned")) |> Enum.map(&brief/1),
      crashed: summaries |> Enum.filter(&(&1.ended == "crash")) |> Enum.map(&brief/1),
      no_show_seats: Enum.reject(seats, & &1.connected),
      no_connect: Map.get(events, "no_connect", []),
      first_turn_timeouts: Enum.filter(seats, & &1.first_turn_timeout),
      bot_heavy_seats: Enum.filter(seats, &(bot_heavy?(&1) or &1.own_moves == 0)),
      pause_timeouts:
        for(
          game <- summaries,
          game.open_pause,
          do: Map.merge(brief(game), Map.take(game.open_pause, [:reason, :at, :phase, :seat]))
        ),
      player_id_changes: player_id_changes(window),
      client_error: Map.get(events, "client_error", []),
      refused: Map.get(events, "refused", []),
      signup_error: Map.get(events, "signup_error", [])
    }

    {since, until} = window

    lists
    |> Map.new(fn {key, list} -> {key, Enum.take(list, limit)} end)
    |> Map.merge(%{
      since: utc(since),
      until: utc(until),
      games: length(games),
      counts: Map.new(lists, fn {key, list} -> {key, length(list)} end)
    })
  end

  defp brief(game) do
    Map.take(game, [:id, :name, :queue, :lobby, :ended, :human_count, :hands, :inserted_at])
  end

  # Tracked visitors only: an untracked one has a new visitor id on every
  # page, so their ids never repeat.
  defp player_id_changes(window) do
    untracked = SiteEvent.untracked_prefix() <> "%"

    from(e in SiteEvent,
      where: not is_nil(e.player_id) and not like(e.visitor_id, ^untracked),
      order_by: [asc: e.id],
      select: map(e, [:id, :visitor_id, :player_id, :name, :path, :game_name, :inserted_at])
    )
    |> in_window(window)
    |> Repo.all()
    |> Enum.group_by(& &1.visitor_id)
    |> Enum.flat_map(fn {visitor_id, events} ->
      events
      |> player_changes()
      |> Enum.map(&(&1 |> Map.delete(:event_id) |> Map.put(:visitor, short(visitor_id))))
    end)
    |> Enum.sort_by(& &1.at, DateTime)
  end

  ## Output

  @doc """
  Prints `data` as JSON on one line (`pretty: true` for several), for a
  terminal or a script to read. Returns `:ok`.
  """
  def json(data, opts \\ []) do
    IO.puts(Jason.encode!(data, pretty: Keyword.get(opts, :pretty, false)))
  end

  ## Helpers

  defp event_map(e) do
    %{
      at: utc(e.inserted_at),
      name: e.name,
      visitor: short(e.visitor_id),
      player: short(e.player_id),
      path: e.path,
      game: e.game_name,
      device: e.device,
      data: e.data
    }
  end

  # The period as `{since, until}`, naive UTC as the columns store it.
  defp window(opts) do
    until = opts |> Keyword.get(:until) |> to_naive()

    since =
      case to_naive(Keyword.get(opts, :since)) do
        nil ->
          end_at = until || NaiveDateTime.utc_now()

          hours =
            cond do
              opts[:hours] -> opts[:hours]
              opts[:days] -> opts[:days] * 24
              true -> @default_hours
            end

          NaiveDateTime.add(end_at, -round(hours * 3600), :second)

        since ->
          since
      end

    {NaiveDateTime.truncate(since, :second), until && NaiveDateTime.truncate(until, :second)}
  end

  defp to_naive(nil), do: nil
  defp to_naive(%Date{} = date), do: NaiveDateTime.new!(date, ~T[00:00:00])

  defp to_naive(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} ->
        Health.naive_utc(at)

      _ ->
        case NaiveDateTime.from_iso8601(iso) do
          {:ok, at} -> at
          _ -> to_naive(Date.from_iso8601!(iso))
        end
    end
  end

  defp to_naive(at), do: Health.naive_utc(at)

  defp in_window(query, {since, until}) do
    query = where(query, [r], r.inserted_at >= ^since)
    if until, do: where(query, [r], r.inserted_at < ^until), else: query
  end

  defp utc(nil), do: nil
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(%DateTime{} = at), do: at

  defp short(nil), do: nil
  defp short(id), do: QueueHolders.short_id(id)

  defp uniq_short(ids), do: ids |> Enum.map(&short/1) |> Enum.uniq()
end
