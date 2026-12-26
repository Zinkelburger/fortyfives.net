defmodule Website45sV3.Analytics.Timeline do
  @moduledoc """
  Renders a game's event log (see `Website45sV3.Game.GameEvents`) as
  chronological plain-text lines, optionally merged with the players' taps
  (`Website45sV3.Analytics`, the tap log).

  This is the form meant for reading and for handing to a model: one line
  per thing that happened, stamped `mm:ss.s`, with the gap since the
  previous line called out when it is long enough to suggest hesitation.

      00:04.2  Alice bids 20 hearts
      00:41.0  [+36.8s] Bob timed out in Bidding; a bot takes over
      00:43.5  Bob clicked img#hand-card-5_hearts (card 5_hearts) DEAD CLICK at 120,640

  A tap's `at x,y` is where on the screen it landed, in CSS pixels from the
  top left; `text/4` heads the timeline with each player's screen size.
  """

  alias Website45sV3.Analytics
  alias Website45sV3.Analytics.Trail
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog

  @hesitation_ms 5_000

  @doc """
  Everything a logged game's timeline is made of, read from the database:
  its decoded log, the taps at its table on the game's clock, the players'
  page notes (`Trail.game_notes/3`), and the whole timeline as `text/4`
  gives it, the way /admin/games/:id shows it.

  Options: `replays:`, the game's tap logs when the caller has them
  already (`Analytics.list_replays/1`, newest first), and `clock: true`
  to stamp each line with its UTC time of day as well (see `lines/4`).

  Returns `{:ok, %{document:, started_at:, clicks:, notes:, text:}}`, or
  `{:error, reason}` when the log was pruned or cannot be read.
  """
  def for_game(%GameLog{} = log, opts \\ []) do
    with {:ok, document} <- GameEvents.decode(log.events) do
      replays =
        Keyword.get_lazy(opts, :replays, fn ->
          Analytics.list_replays(game_name: log.game_name)
        end)

      started_at = started_at(document)
      clicks = log.game_name |> Analytics.list_clicks() |> on_game_clock(started_at)
      notes = Trail.game_notes(log.game_name, document["players"], started_at)

      {:ok,
       %{
         document: document,
         started_at: started_at,
         clicks: clicks,
         notes: notes,
         text:
           text(document, clicks, notes, Enum.reverse(replays),
             clock: if(opts[:clock], do: started_at)
           )
       }}
    end
  end

  @doc "When a decoded game log says the game started, or `nil`."
  def started_at(%{"started_at" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  def started_at(_document), do: nil

  @doc """
  `document` is a decoded game log; `clicks` are `{name, click_map, at_ms}`
  tuples as returned by `on_game_clock/2`; `notes` are `{at_ms, text}`, lines
  from elsewhere to put in their place (`Trail.game_notes/3`: a player's
  page going to the background). Returns a list of strings.

  With `clock: started_at` (a `DateTime`) each line starts with its UTC
  time of day too, `15:20:36.4  00:04.2  ...`, to set beside server logs
  and site events.
  """
  def lines(document, clicks \\ [], notes \\ [], opts \\ []) do
    players = document["players"] || []
    names = Map.new(players, &{&1["seat"], player_label(&1)})
    bot_seats = for %{"bot" => true, "seat" => seat} <- players, into: MapSet.new(), do: seat

    game_lines =
      document["events"]
      |> List.wrap()
      |> Enum.map(fn event -> {event["t"], describe(event, names, bot_seats)} end)

    click_lines =
      Enum.map(clicks, fn {name, click, at_ms} -> {at_ms, describe_click(name, click)} end)

    (game_lines ++ click_lines ++ notes)
    |> Enum.reject(fn {_t, text} -> is_nil(text) end)
    |> Enum.sort_by(&elem(&1, 0))
    |> with_gaps()
    |> Enum.map(fn {t, gap, text} ->
      clock_time(opts[:clock], t) <> format_time(t) <> "  " <> gap <> text
    end)
  end

  @doc """
  The timeline with its header: the game, its seats and, with `screens`,
  what each player played on. `opts` as for `lines/4`.
  """
  def text(document, clicks \\ [], notes \\ [], screens \\ [], opts \\ []) do
    sides = GameEvents.variant(document).sides

    header = [
      "Game #{document["game"]} started #{document["started_at"]}, ended: #{document["ended"]}" <>
        if(document["winner"], do: ", winner: #{document["winner"]}", else: ""),
      "Seats: " <>
        Enum.map_join(document["players"] || [], "; ", fn p ->
          "#{p["seat"]} = #{player_label(p)} (team #{rem(p["seat"], sides) + 1})"
        end)
    ]

    Enum.join(
      header ++ screen_lines(screens) ++ ["" | lines(document, clicks, notes, opts)],
      "\n"
    )
  end

  # `screens` are the tap logs of the game (`Analytics.list_replays/1`):
  # who played on what, so that a tap's position can be read.
  defp screen_lines([]), do: []

  defp screen_lines(screens) do
    [
      "Screens: " <>
        (screens
         |> Enum.map(fn s ->
           size =
             if s.viewport_w && s.viewport_h, do: " #{s.viewport_w}x#{s.viewport_h}", else: ""

           "#{s.display_name || "Anonymous"} = #{s.device || "unknown"}#{size}"
         end)
         |> Enum.uniq()
         |> Enum.join("; "))
    ]
  end

  @doc """
  Puts stored clicks (`{name, click, epoch_ms}`, as
  `Website45sV3.Analytics.list_clicks/1` returns them) on the game's clock:
  `{name, click, ms_since_game_start}`. Without a start time they cannot
  be placed, so none.
  """
  def on_game_clock(clicks, %DateTime{} = started_at) do
    start_ms = DateTime.to_unix(started_at, :millisecond)
    Enum.map(clicks, fn {name, click, at_ms} -> {name, click, at_ms - start_ms} end)
  end

  def on_game_clock(_clicks, nil), do: []

  defp with_gaps(entries) do
    entries
    |> Enum.map_reduce(nil, fn {t, text}, previous ->
      gap =
        if previous && t - previous >= @hesitation_ms,
          do: "[+#{Float.round((t - previous) / 1000, 1)}s] ",
          else: ""

      {{t, gap, text}, t}
    end)
    |> elem(0)
  end

  defp player_label(%{"name" => name, "bot" => true}), do: name <> " (bot)"
  defp player_label(%{"name" => name}), do: name

  defp name(names, seat), do: Map.get(names, seat, "seat #{seat}")

  # Actions carry `"b" => true` when bot logic chose them. For a seat that is
  # a bot anyway the label already says so; for a human it means they had
  # idled out or left, which is the interesting case.
  defp describe(%{"b" => true, "p" => seat} = e, names, bot_seats) do
    case describe(e, names) do
      nil ->
        nil

      text ->
        if MapSet.member?(bot_seats, seat), do: text, else: text <> " (a bot played for them)"
    end
  end

  defp describe(e, names, _bot_seats), do: describe(e, names)

  defp describe(%{"e" => "deal"} = e, names) do
    "Hand #{e["hand"]} dealt by #{name(names, e["dealer"])}. " <> hands(e["hands"], names)
  end

  defp describe(%{"e" => "redeal"} = e, names) do
    "#{name(names, e["p"])} redeals hand #{e["hand"]}. " <> hands(e["hands"], names)
  end

  defp describe(%{"e" => "bid", "v" => 0} = e, names), do: "#{name(names, e["p"])} passes"

  defp describe(%{"e" => "bid"} = e, names),
    do: "#{name(names, e["p"])} bids #{e["v"]} #{e["s"]}"

  defp describe(%{"e" => "kitty"} = e, names) do
    "#{name(names, e["p"])} wins the bidding at #{e["v"]} #{e["s"]}; kitty: #{cards(e["c"])}"
  end

  defp describe(%{"e" => "discard"} = e, names),
    do: "#{name(names, e["p"])} keeps #{cards(e["keep"])}"

  defp describe(%{"e" => "play_start"} = e, names),
    do: "Play starts. " <> hands(e["hands"], names)

  defp describe(%{"e" => "play"} = e, names),
    do: "#{name(names, e["p"])} plays #{e["c"]}"

  defp describe(%{"e" => "trick"} = e, names),
    do: "Trick #{e["n"]} won by #{name(names, e["w"])} with #{e["c"]}"

  defp describe(%{"e" => "score"} = e, _names) do
    teams =
      for n <- 1..6, total = e["t#{n}"], do: "team #{n} #{signed(e["d#{n}"])} -> #{total}"

    "Hand #{e["hand"]} scored: #{Enum.join(teams, ", ")}" <>
      if(e["win"], do: ". #{e["win"]} wins the game", else: "")
  end

  defp describe(%{"e" => "idle", "why" => "held"} = e, names),
    do: "#{name(names, e["p"])} is not at the table yet; a bot plays the seat"

  defp describe(%{"e" => "idle", "why" => "away"} = e, names),
    do: "#{name(names, e["p"])} is away; a bot takes over"

  defp describe(%{"e" => "idle"} = e, names),
    do: "#{name(names, e["p"])} timed out in #{e["phase"]}; a bot takes over"

  defp describe(%{"e" => "watch"} = e, names),
    do: "#{name(names, e["p"])} hands their seat to a bot to watch, in #{e["phase"]}"

  defp describe(%{"e" => "resume"} = e, names),
    do: "#{name(names, e["p"])} takes back control"

  defp describe(%{"e" => "pause", "idle" => true} = e, names),
    do: "#{name(names, e["p"])} timed out in #{e["phase"]}; the game pauses"

  defp describe(%{"e" => "pause", "empty" => true} = e, _names),
    do: "Nobody is at the table in #{e["phase"]}; the game waits"

  defp describe(%{"e" => "pause", "away" => true} = e, names),
    do: "#{name(names, e["p"])} is away in #{e["phase"]}; the game waits for them"

  defp describe(%{"e" => "pause"} = e, names),
    do: "#{name(names, e["p"])} paused the game during #{e["phase"]}"

  defp describe(%{"e" => "unpause", "empty" => true}, _names),
    do: "Someone is back; the game goes on"

  defp describe(%{"e" => "unpause", "away" => true}, _names),
    do: "Nobody it waited for is away any more; the game goes on"

  defp describe(%{"e" => "unpause"} = e, names), do: "#{name(names, e["p"])} unpaused the game"

  defp describe(%{"e" => "abandon"} = e, names),
    do: "#{name(names, e["p"])} left the game for good during #{e["phase"]}"

  defp describe(%{"e" => "sit", "name" => name}, _names) when is_binary(name),
    do: "#{name} sits down"

  defp describe(%{"e" => "sit"} = e, names), do: "#{name(names, e["p"])} sits down"
  defp describe(%{"e" => "leave"} = e, names), do: "#{name(names, e["p"])} disconnected"
  defp describe(%{"e" => "join"} = e, names), do: "#{name(names, e["p"])} (re)connected"
  defp describe(%{"e" => "end"} = e, _names), do: "Game ended (#{e["r"]})"
  defp describe(%{"e" => other}, _names), do: other
  defp describe(_event, _names), do: nil

  # What a click's flags say about when it was made, in this order.
  @click_circumstances [
    {"turn", "on their turn"},
    {"auto", "while a bot was playing for them"},
    {"paused", "while the game was paused"}
  ]

  defp describe_click(name, click) do
    parts =
      [
        "#{name} clicked #{click["el"]}",
        click["phx"] && "-> #{click["phx"]}",
        click["card"] && "(card #{click["card"]})",
        click["text"] && click["text"] != "" && ~s("#{click["text"]}"),
        click["dead"] && "DEAD CLICK",
        click["phase"] && "during #{click["phase"]}"
      ]
      |> Enum.concat(for {flag, words} <- @click_circumstances, click[flag], do: words)
      |> Enum.concat([click_position(click)])
      |> Enum.filter(&is_binary/1)

    Enum.join(parts, " ")
  end

  defp click_position(%{"x" => x, "y" => y}), do: "at #{x},#{y}"
  defp click_position(_click), do: nil

  defp hands(hands, names) do
    hands
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.map_join("; ", fn {hand, seat} -> "#{name(names, seat)}: #{cards(hand)}" end)
  end

  defp cards(cards), do: cards |> List.wrap() |> Enum.join(" ")

  defp signed(n) when is_integer(n) and n > 0, do: "+#{n}"
  defp signed(n), do: to_string(n)

  defp format_time(ms) when is_integer(ms) do
    total_tenths = div(max(ms, 0), 100)
    minutes = div(total_tenths, 600)
    seconds = rem(total_tenths, 600) / 10

    :io_lib.format("~2..0B:~4.1.0f", [minutes, seconds]) |> IO.iodata_to_binary()
  end

  defp format_time(_), do: "??:??.?"

  defp clock_time(%DateTime{} = started_at, ms) when is_integer(ms) do
    at = DateTime.add(started_at, ms, :millisecond)
    tenths = div(elem(at.microsecond, 0), 100_000)
    Calendar.strftime(at, "%H:%M:%S") <> ".#{tenths}  "
  end

  defp clock_time(%DateTime{}, _ms), do: "??:??:??.?  "
  defp clock_time(_no_clock, _ms), do: ""
end
