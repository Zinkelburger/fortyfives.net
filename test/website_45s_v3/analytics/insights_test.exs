defmodule Website45sV3.Analytics.InsightsTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Analytics.Insights
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Game.GameLog

  @now ~N[2026-09-23 12:00:00]

  defp event(visitor, name, attrs \\ %{}) do
    struct!(
      SiteEvent,
      Map.merge(
        %{
          visitor_id: visitor,
          player_id: "seat_" <> visitor,
          name: name,
          device: "desktop",
          data: %{},
          inserted_at: ~N[2026-09-23 10:00:00]
        },
        attrs
      )
    )
  end

  # A one-human game: seat 0 is `player_id`, seats 1-3 are bots. `own` are
  # seat 0's moves as {t, type, by_bot?}.
  defp game(id, name, player_id, own, opts \\ []) do
    bot_moves = [
      %{"t" => 1_000, "e" => "bid", "p" => 1, "b" => true},
      %{"t" => 2_000, "e" => "bid", "p" => 2, "b" => true}
    ]

    mine =
      for {t, type, bot?} <- own, do: %{"t" => t, "e" => type, "p" => 0, "b" => bot?}

    events =
      [%{"t" => 0, "e" => "deal", "hand" => 1}] ++
        Enum.sort_by(bot_moves ++ mine ++ Keyword.get(opts, :extra, []), & &1["t"])

    %{
      log: %GameLog{
        id: id,
        game_name: name,
        ended: Keyword.get(opts, :ended, "finished"),
        human_count: 1,
        inserted_at: ~N[2026-09-23 10:05:00]
      },
      document: %{
        "players" => [
          %{"seat" => 0, "id" => player_id, "bot" => false},
          %{"seat" => 1, "id" => "b1", "bot" => true},
          %{"seat" => 2, "id" => "b2", "bot" => true},
          %{"seat" => 3, "id" => "b3", "bot" => true}
        ],
        "winner" => Keyword.get(opts, :winner, "team1"),
        "events" => events
      }
    }
  end

  defp build(site_events, games) do
    Insights.build(
      %{site_events: site_events, first_seen: %{}, games: games, replays: []},
      days: 14,
      now: @now
    )
  end

  test "follows each visitor down the funnel" do
    site_events = [
      event("bouncer", "page_view", %{path: "/"}),
      event("quitter", "page_view", %{path: "/"}),
      event("quitter", "page_view", %{path: "/play"}),
      event("quitter", "bot_added"),
      event("quitter", "game_view", %{game_name: "Q"}),
      event("player", "page_view", %{path: "/play"}),
      event("player", "queue_join", %{data: %{"queue" => "public", "waiting" => 0}}),
      event("player", "game_view", %{game_name: "P1"}),
      event("player", "game_view", %{game_name: "P2"})
    ]

    games = [
      # Never moves; a bot bids for them.
      game(1, "Q", "seat_quitter", [{3_000, "bid", true}]),
      game(2, "P1", "seat_player", [{3_000, "bid", false}, {9_000, "play", false}]),
      game(3, "P2", "seat_player", [{3_000, "bid", false}])
    ]

    counts = build(site_events, games).funnel |> Enum.map(&{&1.label, &1.count}) |> Map.new()

    assert counts["Opened any page"] == 3
    assert counts["Opened /play"] == 2
    assert counts["Joined the queue or added a bot"] == 2
    assert counts["Opened a game"] == 2
    assert counts["Made a move themselves"] == 1
    assert counts["Played a whole game"] == 1
    assert counts["Played 2+ games"] == 1
  end

  test "a player has left once a bot moves for them and they never move again" do
    games = [
      # Idles once (bot bids), comes back and plays on: stayed.
      game(1, "A", "p1", [{3_000, "bid", true}, {9_000, "play", false}]),
      # Moves, then a bot takes over for good during the first hand.
      game(
        2,
        "B",
        "p2",
        [{3_000, "bid", false}, {9_000, "discard", true}, {12_000, "play", true}],
        ended: "abandoned"
      )
    ]

    report = build([], games)

    assert report.exit_points.total_games == 2
    assert report.exit_points.left == 1

    assert [%{game_id: 2, moves: 1, left_before: "discard", left_at_ms: 9_000}] =
             report.early_exits
  end

  test "explicit abandonment counts even before a replacement bot can move" do
    extra = [%{"t" => 500, "e" => "abandon", "p" => 0}]
    report = build([], [game(1, "A", "p1", [], extra: extra, ended: "abandoned")])

    assert report.exit_points.left == 1
    assert [%{left_at_ms: 500, left_before: "abandon", moves: 0}] = report.early_exits
    assert [%{stayed: 0}] = report.devices
  end

  test "a final disconnect counts, but a reconnect or subsequent human move cancels it" do
    leave = %{"t" => 500, "e" => "leave", "p" => 0}
    join = %{"t" => 600, "e" => "join", "p" => 0}

    games = [
      game(1, "A", "p1", [], extra: [leave], ended: "abandoned"),
      game(2, "B", "p2", [], extra: [leave, join]),
      game(3, "C", "p3", [{700, "bid", false}], extra: [leave])
    ]

    report = build([], games)
    assert report.exit_points.left == 1
    assert [%{game_id: 1, left_before: "leave"}] = report.early_exits
  end

  test "leaving the results page is not an early exit" do
    extra = [
      %{"t" => 10_000, "e" => "score", "win" => "team1"},
      %{"t" => 10_000, "e" => "leave", "p" => 0},
      %{"t" => 11_000, "e" => "abandon", "p" => 0}
    ]

    report = build([], [game(1, "A", "p1", [{3_000, "play", false}], extra: extra)])
    assert report.exit_points.left == 0
    assert [%{stayed: 100}] = report.devices
  end

  test "times a move from the moment the turn started, skipping presence events" do
    extra = [%{"t" => 2_500, "e" => "leave", "p" => 3}]
    games = [game(1, "A", "p1", [{5_000, "bid", false}], extra: extra)]

    assert [%{action: "bid", hand: "first hand", n: 1, median_ms: 3_000}] =
             build([], games).decision_times
  end

  test "time the game spent paused is not counted as thinking" do
    # Paused for 60 s during their own turn: a 3 s bid.
    in_turn = [
      %{"t" => 2_500, "e" => "pause", "p" => 0, "phase" => "Bidding"},
      %{"t" => 62_500, "e" => "unpause", "p" => 0}
    ]

    # Paused in the 2 s a finished trick stays on the table: the next lead
    # came 2 s after unpausing (at 74 s), and the play 1 s after that.
    after_trick = [
      %{"t" => 9_000, "e" => "trick", "n" => 1, "w" => 0},
      %{"t" => 10_000, "e" => "pause", "p" => 0, "phase" => "Playing"},
      %{"t" => 72_000, "e" => "unpause", "p" => 0}
    ]

    games = [
      game(1, "A", "p1", [{65_000, "bid", false}], extra: in_turn),
      game(2, "B", "p2", [{5_000, "bid", false}, {75_000, "play", false}], extra: after_trick)
    ]

    times = build([], games).decision_times |> Map.new(&{&1.action, {&1.n, &1.median_ms}})
    assert times == %{"bid" => {2, 3_000}, "play" => {1, 1_000}}
  end

  test "bot difficulty counts only lone humans who finished" do
    games = [
      game(1, "A", "p1", [{3_000, "bid", false}], winner: "team1"),
      game(2, "B", "p2", [{3_000, "bid", false}], winner: "team2"),
      game(3, "C", "p3", [{3_000, "bid", true}], winner: "team1")
    ]

    assert %{games: 2, won: 50} = build([], games).bots
  end

  test "games get the device of the browser that opened them" do
    site_events = [event("v", "game_view", %{game_name: "A", player_id: "p1", device: "mobile"})]
    games = [game(1, "A", "p1", [{3_000, "bid", false}]), game(2, "B", "p2", [])]

    devices = build(site_events, games).devices |> Map.new(&{&1.device, &1.games})
    assert devices == %{"mobile" => 1, "unknown" => 1}
  end

  describe "the rules page" do
    defp read(visitor, index, seconds, section \\ nil) do
      event(visitor, "rules_read", %{
        path: "/rules",
        data: %{
          "section" => section || "s#{index}",
          "index" => index,
          "of" => 4,
          "seconds" => seconds
        }
      })
    end

    test "counts how many readers got as far as each section" do
      site_events = [
        event("top", "page_view", %{path: "/rules"}),
        event("half", "page_view", %{path: "/rules"}),
        read("half", 2, 20, "cards"),
        event("end", "page_view", %{path: "/rules"}),
        read("end", 2, 10, "cards"),
        read("end", 3, 50),
        read("end", 4, 90),
        event("end", "rules_jump", %{data: %{"section" => "s4", "from" => "bar"}}),
        event("end", "rules_print"),
        event("elsewhere", "page_view", %{path: "/play"})
      ]

      rules = build(site_events, []).rules

      assert rules.readers == 3

      assert [
               %{index: 1, section: nil, reached: 3, pct: 100},
               %{index: 2, section: "cards", reached: 2, pct: 67},
               %{index: 3, reached: 1, pct: 33},
               %{index: 4, reached: 1, pct: 33}
             ] = rules.sections

      # The furthest each reader got: 20 s and 90 s.
      assert rules.median_seconds in [20, 90]
      assert rules.jumped == 1
      assert rules.printed == 1
    end

    test "readers from before the page reported anything are left out" do
      site_events = [
        event("early", "page_view", %{path: "/rules", inserted_at: ~N[2026-09-20 10:00:00]}),
        event("late", "page_view", %{path: "/rules", inserted_at: ~N[2026-09-23 09:00:00]}),
        Map.put(read("late", 2, 15), :inserted_at, ~N[2026-09-23 09:00:15])
      ]

      rules = build(site_events, []).rules

      assert rules.since == ~N[2026-09-23 09:00:15]
      # "late" opened the page 15 s before its first report; it reported, so
      # it is a reader. "early" could not have reported.
      assert rules.readers == 1
    end

    test "counts who tapped in each play-along scene and who finished it" do
      play = fn visitor, scene, stage ->
        event(visitor, "play_along", %{data: %{"scene" => scene, "stage" => stage}})
      end

      site_events = [
        play.("a", "bidding", "started"),
        play.("a", "bidding", "done"),
        play.("b", "bidding", "started"),
        play.("a", "playing", "started")
      ]

      assert build(site_events, []).rules.play_along == [
               %{scene: "bidding", started: 2, done: 1},
               %{scene: "playing", started: 1, done: 0}
             ]
    end

    test "the rules layout keeps earlier section positions out of the current report" do
      old = %{read("earlier", 2, 20, "cards") | inserted_at: ~N[2026-12-03 10:00:00]}
      current = %{read("current", 2, 15, "deal") | inserted_at: ~N[2026-12-04 10:00:00]}
      current = put_in(current.data["layout"], 2)

      assert %{readers: 1, sections: [_, %{section: "deal", reached: 1}, _, _]} =
               build([old, current], []).rules
    end

    test "while a release is replaced, visitors of the other layout are not its readers" do
      at = fn event, time -> %{event | inserted_at: time} end
      first = at.(read("current", 2, 15, "deal"), ~N[2026-12-04 10:00:00])
      first = put_in(first.data["layout"], 2)

      view = fn visitor, data, time ->
        at.(event(visitor, "page_view", %{path: "/rules", data: data}), time)
      end

      site_events = [
        first,
        view.("current", %{"layout" => 2}, ~N[2026-12-04 09:59:50]),
        # This layout, from before page views said which layout they were.
        view.("untagged-new", %{}, ~N[2026-12-04 10:05:00]),
        view.("tagged-new", %{"layout" => 2}, ~N[2026-12-04 10:10:00]),
        # The release rolled back: the old page, with no layout on its view,
        # and its reads and jumps.
        view.("old-view", %{}, ~N[2026-12-04 10:20:00]),
        view.("old-reader", %{}, ~N[2026-12-04 10:21:00]),
        at.(read("old-reader", 2, 10, "cards"), ~N[2026-12-04 10:21:10]),
        at.(
          event("old-reader", "rules_jump", %{data: %{"section" => "s4", "from" => "bar"}}),
          ~N[2026-12-04 10:21:20]
        ),
        # A page view from a newer layout is not this one's either.
        view.("newer", %{"layout" => 3}, ~N[2026-12-04 10:30:00])
      ]

      rules = build(site_events, []).rules

      assert rules.readers == 3

      assert [%{index: 1, reached: 3}, %{index: 2, section: "deal", reached: 1} | _] =
               rules.sections
    end

    test "counts unique starts and completions of the hand replay" do
      start = event("viewer", "rules_replay", %{data: %{"stage" => "started"}})
      done = event("viewer", "rules_replay", %{data: %{"stage" => "done"}})
      second_start = %{start | visitor_id: "second-viewer"}

      assert build([start, start, done, second_start], []).rules.replay == %{started: 2, done: 1}
    end

    test "is empty before anything was reported" do
      rules = build([event("v", "page_view", %{path: "/rules"})], []).rules
      assert %{since: nil, readers: 0, sections: [], play_along: []} = rules
    end
  end

  describe "the rules page and the game" do
    test "of the readers who stopped at each section, how many joined a game" do
      read = fn visitor, index ->
        event(visitor, "rules_read", %{
          path: "/rules",
          data: %{"section" => "s#{index}", "index" => index, "of" => 3, "seconds" => 10}
        })
      end

      site_events = [
        event("top-joined", "page_view", %{path: "/rules"}),
        read.("mid", 2),
        event("mid", "page_view", %{path: "/rules"}),
        read.("end-joined", 2),
        read.("end-joined", 3),
        event("end-joined", "queue_join"),
        event("top-joined", "queue_join"),
        event("top", "page_view", %{path: "/rules"})
      ]

      assert [
               %{index: 1, reached: 4, stopped: 2, joined: 1},
               %{index: 2, reached: 2, stopped: 1, joined: 0},
               %{index: 3, reached: 1, stopped: 1, joined: 1}
             ] = build(site_events, []).rules.sections
    end
  end

  describe "did they come back" do
    test "a newcomer seen again 12 hours later came back; the same evening is one visit" do
      at = fn visitor, name, time -> event(visitor, name, %{inserted_at: time}) end

      site_events = [
        # An evening across midnight UTC: one visit.
        at.("evening", "page_view", ~N[2026-09-22 23:30:00]),
        at.("evening", "game_view", ~N[2026-09-23 00:40:00]),
        # Back the next day, and played then.
        at.("regular", "page_view", ~N[2026-09-22 10:00:00]),
        at.("regular", "page_view", ~N[2026-09-23 10:30:00]),
        at.("regular", "game_view", ~N[2026-09-23 10:31:00]),
        # A tab left open and closed the next day is not a return.
        at.("left-open", "page_view", ~N[2026-09-22 11:00:00]),
        at.("left-open", "page_hidden", ~N[2026-09-22 23:00:00]),
        at.("left-open", "client_error", ~N[2026-09-23 10:00:00]),
        at.("left-open", "page_exit", ~N[2026-09-23 11:00:00]),
        at.("left-open", "page_leave", ~N[2026-09-23 11:00:00]),
        # Coming back to a tab that was left open is.
        at.("tab-kept", "page_view", ~N[2026-09-22 11:00:00]),
        at.("tab-kept", "page_hidden", ~N[2026-09-22 11:05:00]),
        at.("tab-kept", "page_shown", ~N[2026-09-23 11:00:00]),
        # First seen before the period: not a newcomer.
        at.("old-timer", "page_view", ~N[2026-09-22 12:00:00])
      ]

      report =
        Insights.build(
          %{
            site_events: Enum.sort_by(site_events, & &1.inserted_at, NaiveDateTime),
            first_seen: %{
              "old-timer" => ~N[2026-08-01 00:00:00],
              "regular" => ~N[2026-09-22 10:00:00]
            },
            games: [],
            replays: []
          },
          days: 14,
          now: @now
        )

      assert report.came_back == [
               %{
                 date: ~D[2026-09-22],
                 new: 4,
                 played: 2,
                 came_back: 2,
                 came_back_pct: 50,
                 played_again: 1
               }
             ]

      # The day after has the three who were there, not the tab that closed.
      assert [%{date: ~D[2026-09-23], visitors: 3}, %{date: ~D[2026-09-22], visitors: 5}] =
               report.visitors_by_day
    end
  end

  test "an untracked visitor's ids are page views, not people" do
    site_events = [
      event("tracked", "page_view", %{referrer: "google.com"}),
      event("tracked", "game_view", %{game_name: "G1"}),
      event("a-1", "page_view", %{path: "/rules"}),
      event("a-2", "page_view", %{path: "/play"}),
      event("a-3", "page_view", %{path: "/game/:id"}),
      event("a-3", "game_view", %{game_name: "G2"}),
      event("a-3", "page_leave", %{path: "/game/:id", data: %{"seconds" => 40}})
    ]

    report = build(site_events, [])

    assert [
             %{
               date: ~D[2026-09-23],
               visitors: 1,
               new: 1,
               games_opened: 2,
               untracked_page_views: 3
             }
           ] = report.visitors_by_day

    assert report.untracked_page_views == 3
    assert %{count: 1} = Enum.find(report.funnel, &(&1.label == "Opened any page"))
    assert [%{source: "google.com", visitors: 1}] = report.referrers
    assert [%{date: ~D[2026-09-23], new: 1}] = report.came_back
    assert report.last_pages == []
    # Time on a page is per page view, so theirs still counts.
    assert [%{path: "/game/:id", views: 1}] = report.pages
  end

  test "a day with only untracked visitors still has a row" do
    report = build([event("a-1", "page_view")], [])

    assert [%{visitors: 0, new: 0, returning: 0, untracked_page_views: 1}] =
             report.visitors_by_day
  end

  describe "time on each page" do
    defp leave(visitor, path, seconds, time \\ ~N[2026-09-23 10:00:00]) do
      event(visitor, "page_leave", %{path: path, data: %{"seconds" => seconds}, inserted_at: time})
    end

    test "how long each page was open, and the last page of each visit" do
      site_events = [
        leave("a", "/rules", 4),
        leave("a", "/play", 30, ~N[2026-09-23 10:01:00]),
        leave("b", "/rules", 200),
        leave("c", "/rules", 90)
      ]

      report = build(site_events, [])

      assert [
               %{path: "/rules", views: 3, median_seconds: 90, p90_seconds: 200, under_10s: 33},
               %{path: "/play", views: 1, median_seconds: 30}
             ] = report.pages

      assert report.last_pages == [
               %{path: "/rules", visitors: 2, pct: 67},
               %{path: "/play", visitors: 1, pct: 33}
             ]
    end

    test "a page closing is not counted as a visitor's own action" do
      report =
        build(
          [
            leave("ghost", "/rules", 5),
            event("ghost", "page_exit"),
            event("ghost", "page_hidden"),
            event("ghost", "client_error")
          ],
          []
        )

      assert report.visitors_by_day == []
      assert Enum.all?(report.funnel, &(&1.count == 0))
    end
  end

  describe "taps that did nothing" do
    defp tap(replay, device, data), do: %{replay_id: replay, device: device, data: data}

    # As `Insights.report/1` loads them: the counts, and the dead taps.
    defp loaded(clicks) do
      %{
        taps: length(clicks),
        players: clicks |> Enum.uniq_by(& &1.replay_id) |> length(),
        dead: Enum.filter(clicks, &(&1.data["dead"] == true))
      }
    end

    test "are grouped by what was tapped, the phase and whose turn it was" do
      card = fn replay, device, id ->
        tap(replay, device, %{
          "el" => "button#card-button-#{id}.card-button",
          "card" => id,
          "dead" => true,
          "phase" => "Bidding",
          "turn" => true
        })
      end

      clicks = [
        card.(1, "mobile", "5_hearts"),
        card.(1, "mobile", "11_spades"),
        card.(2, "desktop", "1_hearts"),
        tap(2, "desktop", %{
          "el" => "div.table",
          "dead" => true,
          "phase" => "Playing",
          "turn" => false
        }),
        tap(3, "mobile", %{
          "el" => "button#play-card-button",
          "dead" => false,
          "phase" => "Playing"
        })
      ]

      report =
        Insights.build(
          %{site_events: [], first_seen: %{}, games: [], replays: [], clicks: loaded(clicks)},
          days: 14,
          now: @now
        )

      assert %{taps: 5, dead: 4, pct: 80, players: 3} = report.dead_taps

      assert [
               %{
                 what: "a card",
                 phase: "Bidding",
                 when: "their turn",
                 players: 2,
                 taps: 3,
                 mobile: 2,
                 desktop: 1
               },
               %{what: "div.table", phase: "Playing", when: "not their turn", players: 1, taps: 1}
             ] = report.dead_taps.rows
    end

    test "a card is taken out of an element's id" do
      click =
        tap(1, "mobile", %{
          "el" => "img#hand-card-10_diamonds.card",
          "dead" => true,
          "phase" => "Scoring"
        })

      report =
        Insights.build(
          %{site_events: [], first_seen: %{}, games: [], replays: [], clicks: loaded([click])},
          days: 14,
          now: @now
        )

      assert [%{what: "img#hand-card.card"}] = report.dead_taps.rows
    end

    test "is empty without recordings" do
      assert %{taps: 0, dead: 0, pct: nil, rows: []} = build([], []).dead_taps
    end
  end

  test "attributes each visitor to the referrer of their first page" do
    site_events = [
      event("a", "page_view", %{path: "/", referrer: "google.com"}),
      event("a", "game_view", %{game_name: "A"}),
      event("b", "page_view", %{path: "/"})
    ]

    assert [
             %{source: _, visitors: 1},
             %{source: _, visitors: 1}
           ] = referrers = build(site_events, []).referrers

    assert %{played: 1} = Enum.find(referrers, &(&1.source == "google.com"))
    assert %{played: 0} = Enum.find(referrers, &(&1.source == "(direct / unknown)"))
  end

  test "counts pauses alone with bots and at private tables" do
    solo =
      game(1, "S", "me", [],
        extra: [
          %{"t" => 10_000, "e" => "pause", "p" => 0, "phase" => "Bidding"},
          %{"t" => 40_000, "e" => "unpause", "p" => 0},
          %{"t" => 50_000, "e" => "pause", "p" => 0, "phase" => "Playing", "idle" => true}
        ]
      )

    private =
      game(2, "P", "ann", [],
        extra: [
          %{"t" => 10_000, "e" => "pause", "p" => 0, "phase" => "Playing"},
          %{"t" => 70_000, "e" => "unpause", "p" => 2}
        ]
      )

    private = put_in(private.log.queue, "private") |> put_in([:log, Access.key(:human_count)], 4)
    public = put_in(game(3, "Q", "bob", []).log.human_count, 4)

    assert [alone, table] = build([], [solo, private, public]).pauses

    assert alone == %{
             label: "Alone with bots",
             games: 1,
             paused_games: 1,
             taps: 1,
             by_clock: 1,
             median_ms: 30_000,
             ended_paused: 1,
             resumed_by_other: 0
           }

    assert %{label: "Private table", games: 1, taps: 1, by_clock: 0} = table
    assert %{median_ms: 60_000, ended_paused: 0, resumed_by_other: 1} = table
  end
end
