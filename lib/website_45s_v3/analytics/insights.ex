defmodule Website45sV3.Analytics.Insights do
  @moduledoc """
  The numbers behind /admin/insights: where visitors drop off, when players
  give up on a game, how long decisions take, how the bots fare, and how all
  of that differs on phones.

  `report/1` loads a window of site events, game logs and replays; `build/2`
  is the pure part that turns them into the report, so it can be tested
  with hand-made data.

  A player's seat is followed through a game's event log: every bid, discard
  and card is marked as played by the human or by a bot standing in. A
  player has *left* once they abandon, disconnect without returning, or a
  bot plays for them and they never act again. Transient disconnects and
  temporary bot control do not count as departures.
  """

  import Ecto.Query

  alias Website45sV3.Analytics.Health
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.ReplayClick
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.Variant
  alias Website45sV3.Repo

  @actions ~w(bid discard play)
  # Delay between a trick's last card and the next lead (GameController's
  # :trick_transition), taken off think times that start at a trick.
  @trick_pause_ms 2_000
  # Events that land between turns without starting one. "pause" and
  # "unpause" (GameController.pause/2) also stop the clock of the move they
  # interrupt (see `think_times/2`).
  @presence_events ~w(join leave idle resume abandon pause unpause)
  # No recordings: `clicks` as `report/1` loads it.
  @no_clicks %{taps: 0, players: 0, dead: []}

  @doc """
  The report for the last `days` days (default 14). `until:` (a
  `DateTime` or UTC `NaiveDateTime`) ends the period there, the `days`
  counting back from it unless `now:` is given; without it the period has
  no end.
  """
  def report(opts \\ []) do
    days = Keyword.get(opts, :days, 14)
    until = Health.naive_utc(Keyword.get(opts, :until))
    now = Health.naive_utc(Keyword.get(opts, :now)) || until || NaiveDateTime.utc_now()
    since = NaiveDateTime.add(now, -days, :day)

    site_events =
      from(e in SiteEvent, where: e.inserted_at >= ^since, order_by: [asc: e.inserted_at])
      |> before_until(until)
      |> Repo.all()

    visitor_ids =
      site_events
      |> Enum.map(& &1.visitor_id)
      |> Enum.uniq()
      |> Enum.reject(&SiteEvent.untracked?/1)

    first_seen =
      from(e in SiteEvent,
        where: e.visitor_id in ^visitor_ids,
        group_by: e.visitor_id,
        select: {e.visitor_id, min(e.inserted_at)}
      )
      |> Repo.all()
      |> Map.new()

    games =
      from(g in GameLog, where: g.inserted_at >= ^since, order_by: [asc: g.inserted_at])
      |> before_until(until)
      |> Repo.all()
      |> Enum.flat_map(fn log ->
        case GameEvents.decode(log.events) do
          {:ok, document} -> [%{log: %{log | events: nil}, document: document}]
          _ -> []
        end
      end)

    replays =
      from(r in Replay,
        where: r.inserted_at >= ^since,
        select: map(r, [:id, :game_name, :player_id, :device, :inserted_at])
      )
      |> before_until(until)
      |> Repo.all()

    # The taps at the table in the period. Only the ones that did nothing
    # are read, with the device each was made on; the rest are counted.
    taps = from(c in ReplayClick, join: r in assoc(c, :replay), where: r.inserted_at >= ^since)
    taps = if until, do: where(taps, [_c, r], r.inserted_at < ^until), else: taps

    clicks =
      taps
      |> select([c, r], %{taps: count(c.id), players: count(r.id, :distinct)})
      |> Repo.one()
      |> Map.put(
        :dead,
        taps
        |> where([c], fragment("json_extract(?, '$.dead') = 1", c.data))
        |> select([c, r], %{replay_id: r.id, device: r.device, data: c.data})
        |> Repo.all()
      )

    build(
      %{
        site_events: site_events,
        first_seen: first_seen,
        games: games,
        replays: replays,
        clicks: clicks
      },
      days: days,
      now: now
    )
  end

  defp before_until(query, nil), do: query
  defp before_until(query, until), do: where(query, [r], r.inserted_at < ^until)

  @doc """
  Builds the report from loaded data. See `report/1`.
  """
  def build(data, opts) do
    data = Map.merge(data, %{views: views(data.site_events), screens: screens(data.replays)})
    seats = Enum.flat_map(data.games, &human_seats(&1, data))
    # A page closing, or going to the background, is not something the
    # visitor did: a tab left open overnight must not read as a visit the
    # next day.
    leaves = Enum.filter(data.site_events, &(&1.name == "page_leave"))
    site_events = Enum.reject(data.site_events, &(&1.name in SiteEvent.unattended()))
    data = %{data | site_events: site_events}

    # An untracked visitor has a new id on every page, so counting their ids
    # would count each page they open as a person: anything about people
    # leaves them out, and their page views are counted on their own.
    {untracked, people} = Enum.split_with(site_events, &SiteEvent.untracked?(&1.visitor_id))

    %{
      days: Keyword.fetch!(opts, :days),
      tracking_since: tracking_since(data.site_events),
      funnel: funnel(people, seats),
      visitors_by_day: visitors_by_day(people, data.first_seen, untracked),
      untracked_page_views: Enum.count(untracked, &(&1.name == "page_view")),
      came_back: came_back(people, data.first_seen),
      pages: pages(leaves),
      last_pages: last_pages(Enum.reject(leaves, &SiteEvent.untracked?(&1.visitor_id))),
      dead_taps: dead_taps(Map.get(data, :clicks, @no_clicks)),
      referrers: referrers(people),
      devices: devices(seats),
      viewports: viewports(people),
      early_exits: early_exits(seats),
      exit_points: exit_points(seats),
      decision_times: decision_times(seats),
      bots: bots(seats),
      learn: learn(data.site_events, seats),
      rules: rules(data.site_events),
      queue: queue(data.site_events, data.games),
      pauses: pauses_by_table(data.games)
    }
  end

  ## Seats

  # One entry per human seat per game, with how that player's game went.
  defp human_seats(%{log: log, document: doc}, data) do
    # Closing the results page is not dropping out of the game. Ignore
    # presence and abandon events after the winning score, in event order.
    events =
      (doc["events"] || [])
      |> Enum.take_while(&(not (&1["e"] == "score" and is_binary(&1["win"]))))

    variant = GameEvents.variant(doc)
    players = doc["players"] || []
    humans = Enum.reject(players, & &1["bot"])

    for player <- humans do
      seat = player["seat"]
      player_id = seat_player_id(player, humans)
      own = Enum.filter(events, &(&1["p"] == seat and &1["e"] in @actions))
      {mine, bots} = Enum.split_with(own, &(&1["b"] != true))
      left = departure(events, seat, mine, bots)

      %{
        game_id: log.id,
        game_name: log.game_name,
        at: log.inserted_at,
        ended: log.ended,
        human_count: length(humans),
        seat: seat,
        player_id: player_id,
        device: device_for(log.game_name, player_id, data),
        visitor_id: visitor_for(log.game_name, player_id, data),
        moves: length(mine),
        left_at_ms: left && left["t"],
        left_hand: left && hand_at(events, left["t"]),
        left_before: left && left["e"],
        stayed: is_nil(left),
        variant: variant.id,
        won: doc["winner"] == Atom.to_string(Variant.team(variant.sides, seat)),
        think_times: think_times(events, seat)
      }
    end
  end

  # Logs written before seat ids were recorded: a lone human is still
  # unambiguous.
  defp seat_player_id(%{"id" => id}, _humans) when is_binary(id), do: id
  defp seat_player_id(_player, [_only]), do: :only_human
  defp seat_player_id(_player, _humans), do: nil

  defp departure(events, seat, own_moves, bot_moves) do
    seat_events = Enum.filter(events, &(&1["p"] == seat))
    abandon = Enum.find(seat_events, &(&1["e"] == "abandon"))

    # A join or a human move proves the player returned after a leave.
    disconnect =
      Enum.reduce(seat_events, nil, fn event, last_leave ->
        cond do
          event["e"] == "leave" -> event
          event["e"] == "join" -> nil
          event["e"] in @actions and event["b"] != true -> nil
          true -> last_leave
        end
      end)

    [abandon, disconnect, takeover(own_moves, bot_moves)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(& &1["t"], fn -> nil end)
  end

  # The first move a bot made for the seat after the human's last own move:
  # the moment they left for good. nil if they played to the end.
  defp takeover([], bot_moves), do: List.first(bot_moves)

  defp takeover(own_moves, bot_moves) do
    %{"t" => last} = List.last(own_moves)
    Enum.find(bot_moves, &(&1["t"] > last))
  end

  defp hand_at(events, t), do: Enum.count(events, &(&1["e"] == "deal" and &1["t"] <= t))

  # The first "game_view" of each game by each player, and of each game by
  # anyone (`:only_human`): what opened a game in a player's browser.
  defp views(site_events) do
    for %{name: "game_view"} = e <- site_events,
        key <- [{e.game_name, e.player_id}, {e.game_name, :only_human}],
        reduce: %{},
        do: (acc -> Map.put_new(acc, key, e))
  end

  # The device each player's taps at a game were made on.
  defp screens(replays) do
    for %{device: device} = r when is_binary(device) <- replays,
        key <- [{r.game_name, r.player_id}, {r.game_name, :only_human}],
        reduce: %{},
        do: (acc -> Map.put_new(acc, key, device))
  end

  defp visitor_for(game_name, player_id, data) do
    case data.views[{game_name, player_id}] do
      %{visitor_id: visitor_id} -> visitor_id
      nil -> nil
    end
  end

  defp device_for(game_name, player_id, data) do
    case data.views[{game_name, player_id}] do
      %{device: device} when is_binary(device) -> device
      _ -> Map.get(data.screens, {game_name, player_id}, "unknown")
    end
  end

  # How long each of this seat's own moves took: from the moment it became
  # their turn (the previous event; for discards, the kitty) to the move,
  # less any time the game was paused in between. Approximate: animations
  # the log doesn't record are included.
  defp think_times(events, seat) do
    pauses = pauses(events)

    events
    |> Enum.with_index()
    |> Enum.flat_map(fn {event, i} ->
      if event["p"] == seat and event["e"] in @actions and event["b"] != true and i > 0 do
        start = turn_start(events, i, event["e"], pauses)
        ms = event["t"] - start - paused_ms(pauses, start, event["t"])
        [%{action: event["e"], hand: hand_at(events, event["t"]), ms: max(ms, 0)}]
      else
        []
      end
    end)
  end

  # The game's pauses as `{from, to}`, `to` nil for one it ended in.
  defp pauses(events) do
    {closed, open} =
      Enum.reduce(events, {[], nil}, fn
        %{"e" => "pause", "t" => t}, {closed, nil} ->
          {closed, t}

        %{"e" => "unpause", "t" => t}, {closed, from} when is_integer(from) ->
          {[{from, t} | closed], nil}

        _event, acc ->
          acc
      end)

    Enum.reverse(closed, if(open, do: [{open, nil}], else: []))
  end

  # How much of `from..to` the game spent paused.
  defp paused_ms(pauses, from, to) do
    pauses
    |> Enum.map(fn {paused, unpaused} -> min(unpaused || to, to) - max(paused, from) end)
    |> Enum.filter(&(&1 > 0))
    |> Enum.sum()
  end

  defp turn_start(events, i, "discard", _pauses) do
    events
    |> Enum.take(i)
    |> Enum.reverse()
    |> Enum.find_value(0, &(&1["e"] == "kitty" && &1["t"]))
  end

  # Presence events (join, leave, idle, ...) land between turns without
  # starting one.
  defp turn_start(events, i, _action, pauses) do
    events
    |> Enum.take(i)
    |> Enum.reverse()
    |> Enum.find(&(&1["e"] not in @presence_events))
    |> case do
      %{"e" => "trick", "t" => t} -> next_lead(t, pauses)
      %{"t" => t} -> t
      nil -> 0
    end
  end

  # The next trick is led `@trick_pause_ms` after one ends or, when the game
  # was paused before then, `@trick_pause_ms` after it was unpaused (a
  # paused game shows the trick for the whole delay again).
  defp next_lead(t, pauses) do
    lead = t + @trick_pause_ms

    case Enum.find(pauses, fn {from, to} -> from >= t and from < lead and to != nil and to > t end) do
      {_from, to} -> next_lead(to, pauses)
      nil -> lead
    end
  end

  ## Funnel

  defp funnel(site_events, seats) do
    by_visitor = Enum.group_by(site_events, & &1.visitor_id)
    seats_by_visitor = seats |> Enum.filter(& &1.visitor_id) |> Enum.group_by(& &1.visitor_id)

    steps = [
      {"Opened any page", fn _v, events -> Enum.any?(events, &(&1.name == "page_view")) end},
      {"Opened /play", fn _v, events -> Enum.any?(events, &play_page?/1) end},
      {"Joined the queue or added a bot",
       fn _v, events -> Enum.any?(events, &(&1.name in ["queue_join", "bot_added"])) end},
      {"Opened a game", fn _v, events -> Enum.any?(events, &(&1.name == "game_view")) end},
      {"Made a move themselves",
       fn v, _events -> Enum.any?(Map.get(seats_by_visitor, v, []), &(&1.moves > 0)) end},
      {"Played a whole game",
       fn v, _events ->
         Enum.any?(Map.get(seats_by_visitor, v, []), &(&1.stayed and &1.ended == "finished"))
       end},
      {"Played 2+ games",
       fn _v, events ->
         events
         |> Enum.filter(&(&1.name == "game_view"))
         |> Enum.uniq_by(& &1.game_name)
         |> length() >= 2
       end},
      {"Came back on another day",
       fn _v, events ->
         events |> Enum.map(&NaiveDateTime.to_date(&1.inserted_at)) |> Enum.uniq() |> length() >=
           2
       end}
    ]

    total = map_size(by_visitor)

    Enum.map(steps, fn {label, reached?} ->
      count = Enum.count(by_visitor, fn {v, events} -> reached?.(v, events) end)
      %{label: label, count: count, pct: pct(count, total)}
    end)
  end

  defp play_page?(%{name: "page_view", path: "/play" <> _}), do: true
  defp play_page?(_event), do: false

  ## Visitors

  # Visitors are the tracked people (`site_events`); the events of visitors
  # who are not tracked (`untracked`) add their page views, and the games
  # they opened.
  defp visitors_by_day(site_events, first_seen, untracked) do
    by_day = Enum.group_by(site_events, &NaiveDateTime.to_date(&1.inserted_at))
    untracked_by_day = Enum.group_by(untracked, &NaiveDateTime.to_date(&1.inserted_at))

    (Map.keys(by_day) ++ Map.keys(untracked_by_day))
    |> Enum.uniq()
    |> Enum.sort({:desc, Date})
    |> Enum.map(fn date ->
      events = Map.get(by_day, date, [])
      untracked_events = Map.get(untracked_by_day, date, [])
      visitors = events |> Enum.map(& &1.visitor_id) |> Enum.uniq()

      new = Enum.count(visitors, &new_on?(first_seen[&1], date))

      games =
        (events ++ untracked_events)
        |> Enum.filter(&(&1.name == "game_view"))
        |> Enum.uniq_by(& &1.game_name)

      %{
        date: date,
        visitors: length(visitors),
        new: new,
        returning: length(visitors) - new,
        games_opened: length(games),
        untracked_page_views: Enum.count(untracked_events, &(&1.name == "page_view"))
      }
    end)
  end

  # A visitor first seen on or after `date` (no earlier record) is new.
  defp new_on?(nil, _date), do: true
  defp new_on?(first, date), do: Date.compare(NaiveDateTime.to_date(first), date) != :lt

  ## Did they come back
  ##
  ## Per day, the visitors first seen that day, and how many were seen again
  ## 12 hours or more after their first page. A day boundary would not do:
  ## an evening's play in the US runs across midnight UTC.

  @return_after_s 12 * 60 * 60

  defp came_back(site_events, first_seen) do
    by_visitor = Enum.group_by(site_events, & &1.visitor_id)

    by_visitor
    |> Enum.map(fn {visitor, events} -> newcomer(first_seen[visitor], events) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.group_by(& &1.date)
    |> Enum.sort_by(fn {date, _} -> date end, {:desc, Date})
    |> Enum.map(fn {date, newcomers} ->
      new = length(newcomers)
      back = Enum.count(newcomers, & &1.back)

      %{
        date: date,
        new: new,
        played: Enum.count(newcomers, & &1.played),
        came_back: back,
        came_back_pct: pct(back, new),
        played_again: Enum.count(newcomers, & &1.played_again)
      }
    end)
  end

  # A visitor whose first page ever is among `events` (oldest first); nil
  # for one first seen before the period.
  defp newcomer(first_seen, [first | _] = events) do
    if first_seen == nil or NaiveDateTime.compare(first_seen, first.inserted_at) != :lt do
      later =
        Enum.filter(
          events,
          &(NaiveDateTime.diff(&1.inserted_at, first.inserted_at) >= @return_after_s)
        )

      %{
        date: NaiveDateTime.to_date(first.inserted_at),
        played: Enum.any?(events, &(&1.name == "game_view")),
        back: later != [],
        played_again: Enum.any?(later, &(&1.name == "game_view"))
      }
    end
  end

  ## Time on each page, and where visits end
  ##
  ## From "page_leave" events (`Website45sV3Web.PageLeaves`): one for every
  ## page view, when its page closed, with the seconds it was open.

  defp pages(leaves) do
    leaves
    |> Enum.filter(&is_integer(&1.data["seconds"]))
    |> Enum.group_by(& &1.path)
    |> Enum.map(fn {path, events} ->
      seconds = Enum.map(events, & &1.data["seconds"])

      %{
        path: path,
        views: length(events),
        median_seconds: median(seconds),
        p90_seconds: percentile(seconds, 0.9),
        under_10s: pct(Enum.count(seconds, &(&1 < 10)), length(seconds))
      }
    end)
    |> Enum.sort_by(&(-&1.views))
  end

  # The page each visitor closed last.
  defp last_pages(leaves) do
    last =
      leaves
      |> Enum.group_by(& &1.visitor_id)
      |> Enum.map(fn {_visitor, events} -> List.last(events).path end)

    total = length(last)

    last
    |> Enum.frequencies()
    |> Enum.map(fn {path, visitors} ->
      %{path: path, visitors: visitors, pct: pct(visitors, total)}
    end)
    |> Enum.sort_by(&(-&1.visitors))
  end

  ## Taps at the table that did nothing
  ##
  ## The tap log marks a tap dead when it landed on nothing that responds,
  ## or on a card while cards were locked (`assets/js/tap_log.mjs`).

  @card_in_id ~r/-?\d+_(hearts|diamonds|clubs|spades)/

  # `clicks`: how many taps (`taps`) from how many recordings (`players`),
  # and the dead ones themselves (`dead`).
  defp dead_taps(%{taps: taps, players: players, dead: dead}) do
    rows =
      dead
      |> Enum.group_by(&{tapped(&1.data), &1.data["phase"], tapped_when(&1.data)})
      |> Enum.map(fn {{what, phase, at}, taps} ->
        %{
          what: what,
          phase: phase,
          when: at,
          taps: length(taps),
          players: taps |> Enum.uniq_by(& &1.replay_id) |> length(),
          mobile: Enum.count(taps, &(&1.device == "mobile")),
          desktop: Enum.count(taps, &(&1.device == "desktop"))
        }
      end)
      |> Enum.sort_by(&{-&1.players, -&1.taps})

    %{
      taps: taps,
      dead: length(dead),
      pct: pct(length(dead), taps),
      players: players,
      rows: Enum.take(rows, 20)
    }
  end

  # What was tapped, with the card taken out of an element's id so that
  # every card is one row.
  defp tapped(%{"card" => card}) when is_binary(card), do: "a card"
  defp tapped(%{"el" => el}) when is_binary(el), do: Regex.replace(@card_in_id, el, "")
  defp tapped(_click), do: "?"

  defp tapped_when(%{"auto" => true}), do: "a bot had their seat"
  defp tapped_when(%{"paused" => true}), do: "paused"
  defp tapped_when(%{"turn" => true}), do: "their turn"
  defp tapped_when(_click), do: "not their turn"

  defp referrers(site_events) do
    site_events
    |> Enum.group_by(& &1.visitor_id)
    |> Enum.map(fn {_v, events} ->
      first = Enum.find(events, &(&1.name == "page_view"))
      source = (first && first.referrer) || "(direct / unknown)"
      {source, Enum.any?(events, &(&1.name == "game_view"))}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {source, played} ->
      %{
        source: source,
        visitors: length(played),
        played: Enum.count(played, & &1),
        pct: pct(Enum.count(played, & &1), length(played))
      }
    end)
    |> Enum.sort_by(& &1.visitors, :desc)
  end

  ## Devices

  defp devices(seats) do
    seats
    |> Enum.group_by(& &1.device)
    |> Enum.map(fn {device, group} ->
      plays =
        for s <- group, t <- s.think_times, t.action == "play", do: t.ms

      %{
        device: device,
        games: length(group),
        left_first_hand: pct(Enum.count(group, &left_first_hand?/1), length(group)),
        stayed: pct(Enum.count(group, & &1.stayed), length(group)),
        median_play_ms: median(plays)
      }
    end)
    |> Enum.sort_by(& &1.games, :desc)
  end

  defp viewports(site_events) do
    site_events
    |> Enum.filter(&(&1.name == "page_view" and &1.viewport_w))
    |> Enum.uniq_by(& &1.visitor_id)
    |> Enum.group_by(&viewport_bucket/1)
    |> Enum.map(fn {bucket, events} -> %{bucket: bucket, visitors: length(events)} end)
    |> Enum.sort_by(& &1.visitors, :desc)
  end

  defp viewport_bucket(%{viewport_w: w}) when w < 400, do: "under 400px wide (small phone)"
  defp viewport_bucket(%{viewport_w: w}) when w < 600, do: "400-599px (phone)"
  defp viewport_bucket(%{viewport_w: w}) when w < 1024, do: "600-1023px (tablet / narrow window)"
  defp viewport_bucket(_event), do: "1024px+ (laptop / desktop)"

  ## Leaving games

  defp left_first_hand?(seat), do: not seat.stayed and seat.left_hand <= 1

  defp early_exits(seats) do
    seats
    |> Enum.filter(&left_first_hand?/1)
    |> Enum.sort_by(& &1.at, {:desc, NaiveDateTime})
    |> Enum.take(50)
  end

  # What the game was waiting on when players gave up, by hand.
  defp exit_points(seats) do
    left = Enum.reject(seats, & &1.stayed)

    left
    |> Enum.group_by(&{min(&1.left_hand, 4), &1.moves == 0, &1.left_before})
    |> Enum.map(fn {{hand, no_moves, before}, group} ->
      %{
        hand: if(hand >= 4, do: "4+", else: Integer.to_string(hand)),
        never_moved: no_moves,
        waiting_on: before,
        count: length(group)
      }
    end)
    |> Enum.sort_by(&{&1.hand, -&1.count})
    |> then(&%{total_games: length(seats), left: length(left), rows: &1})
  end

  ## Decision times

  defp decision_times(seats) do
    for s <- seats, t <- s.think_times do
      {t.action, if(t.hand == 1, do: "first hand", else: "later hands"), s.device, t.ms}
    end
    |> Enum.group_by(fn {action, hand, device, _} -> {action, hand, device} end, &elem(&1, 3))
    |> Enum.map(fn {{action, hand, device}, times} ->
      %{
        action: action,
        hand: hand,
        device: device,
        n: length(times),
        median_ms: median(times),
        p90_ms: percentile(times, 0.9)
      }
    end)
    |> Enum.sort_by(&{Enum.find_index(@actions, fn a -> a == &1.action end), &1.hand, &1.device})
  end

  ## Bots

  # In the usual game only: with more than two sides an even match is won
  # less than half the time.

  defp bots(seats) do
    finished =
      Enum.filter(
        seats,
        &(&1.stayed and &1.ended == "finished" and &1.human_count == 1 and &1.variant == "team4")
      )

    by_week =
      finished
      |> Enum.group_by(&Date.beginning_of_week(NaiveDateTime.to_date(&1.at)))
      |> Enum.sort_by(&elem(&1, 0), {:desc, Date})
      |> Enum.map(fn {week, group} ->
        %{week: week, games: length(group), won: pct(Enum.count(group, & &1.won), length(group))}
      end)

    %{
      games: length(finished),
      won: pct(Enum.count(finished, & &1.won), length(finished)),
      by_week: by_week
    }
  end

  ## Rules page (`/rules`; it was `/learn` in older events)

  defp learn(site_events, seats) do
    learners =
      site_events
      |> Enum.filter(&(&1.name == "page_view" and &1.path in ["/rules", "/learn"]))
      |> MapSet.new(& &1.visitor_id)

    tracked = Enum.filter(seats, & &1.visitor_id)
    {saw, didnt} = Enum.split_with(tracked, &MapSet.member?(learners, &1.visitor_id))

    for {label, group} <- [{"Visited /rules", saw}, {"Never visited /rules", didnt}] do
      %{
        label: label,
        games: length(group),
        left_first_hand: pct(Enum.count(group, &left_first_hand?/1), length(group)),
        stayed: pct(Enum.count(group, & &1.stayed), length(group))
      }
    end
  end

  ## How far readers get through `/rules`
  ##
  ## From what the page reports (`Website45sV3Web.ClientEvents`). Readers are
  ## counted from the first such event in the period, so visits from before
  ## the page reported anything do not read as people who left at the top.

  @rules_events ~w(rules_read rules_jump rules_print rules_replay play_along)
  # More sections than /rules could have (`Website45sV3Web.ClientEvents`).
  @max_rules_sections 200

  defp rules(site_events) do
    site_events |> Enum.filter(&(&1.name in @rules_events)) |> rules(site_events)
  end

  defp rules([], _site_events) do
    %{
      since: nil,
      readers: 0,
      sections: [],
      median_seconds: nil,
      jumped: 0,
      printed: 0,
      replay: %{started: 0, done: 0},
      play_along: []
    }
  end

  defp rules([first | _] = reported, site_events) do
    reads = Enum.filter(reported, &(&1.name == "rules_read" and is_integer(&1.data["index"])))
    layout = reads |> Enum.map(&(&1.data["layout"] || 1)) |> Enum.max(fn -> 1 end)
    reads = Enum.filter(reads, &((&1.data["layout"] || 1) == layout))

    # The same section index can refer to different content after a reorder.
    since = if layout > 1, do: hd(reads).inserted_at, else: first.inserted_at
    active = Enum.reject(reported, &before?(&1, since))

    readers = rules_readers(site_events, active, layout, since)

    %{
      since: since,
      readers: MapSet.size(readers),
      sections: rules_sections(reads, readers, site_events, since),
      median_seconds: reads |> furthest("seconds") |> median(),
      jumped: visitors(active, "rules_jump"),
      printed: visitors(active, "rules_print"),
      replay: %{
        started: replay_visitors(reported, "started"),
        done: replay_visitors(reported, "done")
      },
      play_along: play_along(active)
    }
  end

  defp before?(event, time), do: NaiveDateTime.compare(event.inserted_at, time) == :lt

  # The visitors who opened this layout of the page. While a release is
  # replaced or rolled back, both layouts are served: a page view tagged
  # with another layout, or with none once page views carry one (a release
  # from before that), was of the other page, and so was a section read of
  # another layout. Those visitors are left out unless they also opened this
  # one: counted, they would read as people who stopped at the top.
  defp rules_readers(site_events, active, layout, since) do
    views =
      Enum.filter(
        site_events,
        &(&1.name == "page_view" and &1.path == "/rules" and not before?(&1, since))
      )

    tagged = Enum.find(views, &rules_layout(&1))
    {views, other_views} = Enum.split_with(views, &this_layout_view?(&1, layout, tagged))

    {reads, others} = Enum.split_with(active, &(&1.name == "rules_read"))
    {reads, other_reads} = Enum.split_with(reads, &((rules_layout(&1) || 1) == layout))

    readers = MapSet.new(views ++ reads, & &1.visitor_id)
    other_page = MapSet.new(other_views ++ other_reads, & &1.visitor_id)

    others
    |> Enum.reject(&MapSet.member?(other_page, &1.visitor_id))
    |> MapSet.new(& &1.visitor_id)
    |> MapSet.union(readers)
  end

  defp rules_layout(%{data: %{} = data}), do: data["layout"] || data[:layout]
  defp rules_layout(_event), do: nil

  defp this_layout_view?(view, layout, tagged) do
    case rules_layout(view) do
      nil -> tagged == nil or before?(view, tagged.inserted_at)
      view_layout -> view_layout == layout
    end
  end

  # One row per section of the page: the readers who stopped on it or on a
  # later one (`reached`; everyone who opened the page is at the first), those
  # who got no further (`stopped`), and how many of those joined a game.
  defp rules_sections(reads, readers, site_events, since) do
    furthest =
      reads
      |> Enum.group_by(& &1.visitor_id, & &1.data["index"])
      |> Map.new(fn {v, at} -> {v, Enum.max(at)} end)

    names = Map.new(reads, &{&1.data["index"], &1.data["section"]})

    # The browser says how many sections there are; a figure no page has
    # must not make a row for every number up to it.
    last =
      reads
      |> Enum.map(& &1.data["of"])
      |> Enum.filter(&(is_integer(&1) and &1 <= @max_rules_sections))
      |> Enum.max(fn -> 1 end)

    joined =
      site_events
      |> Enum.filter(&(&1.name == "queue_join" and not before?(&1, since)))
      |> MapSet.new(& &1.visitor_id)

    # A reader who reported no section stopped at the top.
    stopped = Enum.group_by(readers, &Map.get(furthest, &1, 1))
    total = MapSet.size(readers)

    for index <- 1..max(last, 1) do
      here = Map.get(stopped, index, [])
      reached = Enum.count(readers, &(Map.get(furthest, &1, 1) >= index))

      %{
        index: index,
        section: names[index],
        reached: reached,
        pct: pct(reached, total),
        stopped: length(here),
        joined: Enum.count(here, &MapSet.member?(joined, &1))
      }
    end
  end

  # Each visitor's highest value of `key` over their "rules_read" events.
  defp furthest(reads, key) do
    reads
    |> Enum.filter(&is_integer(&1.data[key]))
    |> Enum.group_by(& &1.visitor_id, & &1.data[key])
    |> Enum.map(fn {_visitor, values} -> Enum.max(values) end)
  end

  defp visitors(events, name) do
    events |> Enum.filter(&(&1.name == name)) |> MapSet.new(& &1.visitor_id) |> MapSet.size()
  end

  defp replay_visitors(events, stage) do
    events
    |> Enum.filter(&(&1.name == "rules_replay" and &1.data["stage"] == stage))
    |> MapSet.new(& &1.visitor_id)
    |> MapSet.size()
  end

  # Per play-along scene, in the order first used: visitors who tapped in
  # it and visitors who finished it.
  defp play_along(events) do
    taps = Enum.filter(events, &(&1.name == "play_along" and is_binary(&1.data["scene"])))

    for scene <- taps |> Enum.map(& &1.data["scene"]) |> Enum.uniq() do
      of_scene = Enum.filter(taps, &(&1.data["scene"] == scene))

      stage = fn stage ->
        of_scene
        |> Enum.filter(&(&1.data["stage"] == stage))
        |> MapSet.new(& &1.visitor_id)
        |> MapSet.size()
      end

      %{scene: scene, started: stage.("started"), done: stage.("done")}
    end
  end

  ## Queue

  defp queue(site_events, games) do
    public_joins =
      Enum.filter(site_events, &(&1.name == "queue_join" and &1.data["queue"] == "public"))

    bots_games =
      Enum.filter(
        site_events,
        &(&1.name == "queue_join" and &1.data["queue"] == "bots" and
            &1.data["from"] != "play_again")
      )

    leaves = Enum.filter(site_events, &(&1.name == "queue_leave"))
    waits = leaves |> Enum.map(& &1.data["waited_ms"]) |> Enum.filter(&is_integer/1)

    %{
      public_joins: length(public_joins),
      joined_empty_queue: Enum.count(public_joins, &(&1.data["waiting"] == 0)),
      bots_added: Enum.count(site_events, &(&1.name == "bot_added")),
      bots_games: length(bots_games),
      private_created: Enum.count(site_events, &(&1.name == "private_created")),
      left_queue: length(leaves),
      median_wait_before_leaving_ms: median(waits),
      games: length(games),
      games_with_2_plus_humans: Enum.count(games, &((&1.log.human_count || 1) >= 2))
    }
  end

  ## Pauses

  # How the game's pause is used where it is offered: by the one human at a
  # table of bots, and by everyone at a private table. A pause the clock
  # made (the solo player ran out of time) is counted apart from a tap.
  defp pauses_by_table(games) do
    solo = Enum.filter(games, &((&1.log.human_count || 1) == 1))

    private =
      Enum.filter(games, &(&1.log.queue == "private" and (&1.log.human_count || 1) >= 2))

    [pause_row("Alone with bots", solo), pause_row("Private table", private)]
  end

  defp pause_row(label, games) do
    spans = Enum.map(games, &pause_spans(&1.document["events"] || []))
    all = List.flatten(spans)
    {by_clock, by_tap} = Enum.split_with(all, & &1.idle)

    %{
      label: label,
      games: length(games),
      paused_games: Enum.count(spans, &(&1 != [])),
      taps: length(by_tap),
      by_clock: length(by_clock),
      median_ms: median(for %{ms: ms} <- all, is_integer(ms), do: ms),
      ended_paused: Enum.count(all, &is_nil(&1.ms)),
      resumed_by_other: Enum.count(all, &(&1.resumed_by && &1.resumed_by != &1.by))
    }
  end

  # Each pause in a game's log: who paused (`by`), whether their clock did
  # (`idle`), how long it lasted (`ms`, nil when the game ended paused) and
  # who resumed it. Not a table waiting with nobody at it (`empty`) or
  # for a friend who left (`away`).
  defp pause_spans(events) do
    {spans, open} =
      Enum.reduce(events, {[], nil}, fn
        %{"e" => "pause", "empty" => true}, acc ->
          acc

        %{"e" => "pause", "away" => true}, acc ->
          acc

        %{"e" => "pause"} = e, {spans, nil} ->
          {spans, %{by: e["p"], idle: e["idle"] == true, at: e["t"], ms: nil, resumed_by: nil}}

        %{"e" => "unpause"} = e, {spans, %{} = open} ->
          {[%{open | ms: e["t"] - open.at, resumed_by: e["p"]} | spans], nil}

        _e, acc ->
          acc
      end)

    Enum.reverse(if open, do: [open | spans], else: spans)
  end

  ## Helpers

  defp tracking_since([]), do: nil
  defp tracking_since([first | _]), do: first.inserted_at

  defp pct(_n, 0), do: nil
  defp pct(n, total), do: round(n * 100 / total)

  defp median(list), do: percentile(list, 0.5)

  defp percentile([], _p), do: nil

  defp percentile(list, p) do
    sorted = Enum.sort(list)
    Enum.at(sorted, min(round(p * (length(sorted) - 1)), length(sorted) - 1))
  end
end
