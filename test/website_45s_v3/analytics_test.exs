defmodule Website45sV3.AnalyticsTest do
  use Website45sV3.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Website45sV3.Analytics
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.Timeline
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.Variant
  alias Website45sV3.Load

  # One tap, as `Analytics.clicks_from_client/3` hands it on.
  @taps [%{at_ms: 1_000, data: %{"el" => "button.card-button", "x" => 120, "y" => 640}}]

  defp open_tap_log!(attrs \\ %{}) do
    {:ok, log} =
      Analytics.open_tap_log(
        Map.merge(
          %{game_name: "G1", player_id: "p1", display_name: "Ann", device: "desktop"},
          attrs
        )
      )

    log
  end

  defp backdate(schema, id, days) do
    at = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.to_naive()
    Repo.update_all(from(r in schema, where: r.id == ^id), set: [inserted_at: at])
  end

  describe "the tap log" do
    test "taps are stored under the seat's log and counted" do
      log = open_tap_log!()
      assert log.bytes == 0

      {:ok, log} = Analytics.append_taps(log, @taps)
      {:ok, log} = Analytics.append_taps(log, [])
      {:ok, log} = Analytics.append_taps(log, @taps ++ @taps)

      assert log.bytes == 3 * (64 + byte_size(Jason.encode!(hd(@taps).data)))
      assert Analytics.get_replay!(log.id).bytes == log.bytes
      assert length(Analytics.list_clicks("G1")) == 3
      # No film of the page is kept with them.
      assert log.chunk_count == 0
      assert Repo.aggregate(Website45sV3.Analytics.ReplayChunk, :count) == 0
    end

    test "a seat has one log at a table, however often its page comes back" do
      log = open_tap_log!()
      {:ok, log} = Analytics.append_taps(log, @taps)

      again = open_tap_log!(%{device: "mobile"})
      assert again.id == log.id
      assert again.bytes == log.bytes

      assert open_tap_log!(%{player_id: "p2"}).id != log.id
      assert open_tap_log!(%{game_name: "G2"}).id != log.id
    end

    test "one log is capped in size" do
      log = open_tap_log!()
      batch = for i <- 1..500, do: %{at_ms: i, data: %{"el" => String.duplicate("x", 120)}}

      log =
        Enum.reduce_while(1..10, log, fn _, log ->
          case Analytics.append_taps(log, batch) do
            {:ok, log} -> {:cont, log}
            {:error, :replay_too_large} -> {:halt, log}
          end
        end)

      assert log.bytes <= 400_000
      assert log.bytes > 300_000
      assert Analytics.append_taps(log, batch) == {:error, :replay_too_large}
      assert Analytics.get_replay!(log.id).bytes == log.bytes
    end

    test "no more taps are logged once the day's budget is spent" do
      import ExUnit.CaptureLog

      log = open_tap_log!()
      spent = Analytics.replay_intake_today()
      {:ok, log} = Analytics.append_taps(log, @taps)
      stored = Analytics.replay_intake_today() - spent
      assert stored == log.bytes
      assert Analytics.log_taps?()

      # Room for exactly one more batch of this size.
      Application.put_env(:website_45s_v3, Website45sV3.Analytics,
        replay_daily_bytes: spent + 2 * stored
      )

      on_exit(fn -> Application.delete_env(:website_45s_v3, Website45sV3.Analytics) end)

      {:ok, log} = Analytics.append_taps(log, @taps)

      said =
        capture_log(fn ->
          assert {:error, :replay_budget_spent} = Analytics.append_taps(log, @taps)

          assert {:error, :replay_budget_spent} =
                   Analytics.open_tap_log(%{game_name: "G2", player_id: "p9", device: "desktop"})
        end)

      refute Analytics.log_taps?()
      assert length(Analytics.list_clicks("G1")) == 2
      # Said once, not for every seat that is refused. Another test may
      # already have said it today.
      assert length(String.split(said, "Tap log budget for")) <= 2
    end

    test "a filling server drops batches, and takes them again when there is room" do
      dir = Path.join(System.tmp_dir!(), "shed_test_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      stat = Path.join(dir, "stat")
      meminfo = Path.join(dir, "meminfo")
      File.write!(meminfo, "MemTotal: 1000 kB\nMemAvailable: 900 kB\n")
      Application.put_env(:website_45s_v3, Load, quiet_seats: 0)

      on_exit(fn ->
        Load.configure(source: :seats, stat_path: "/proc/stat", meminfo_path: "/proc/meminfo")
        Application.delete_env(:website_45s_v3, Load)
        File.rm_rf!(dir)
      end)

      # The machine's one core `percent` busy since the last reading.
      busy = fn percent ->
        File.write!(stat, "cpu  0 0 0 1000 0 0 0 0 0 0\ncpu0 0\n")
        Load.configure(source: :machine, cores: 1, stat_path: stat, meminfo_path: meminfo)
        File.write!(stat, "cpu  #{percent * 10} 0 0 #{2000 - percent * 10} 0 0 0 0 0 0\ncpu0 0\n")
        ExUnit.CaptureLog.capture_log(fn -> Load.sample() end)
      end

      log = open_tap_log!()

      # Half full (35% of the machine is half of the 70% it fills to):
      # taps cost little enough to go on, and a page that opens now logs.
      busy.(45)
      assert Analytics.log_taps?()
      {:ok, log} = Analytics.append_taps(log, @taps)

      # Three quarters full: the batch is dropped.
      busy.(65)
      assert Analytics.append_taps(log, @taps) == {:error, :shed}
      assert Analytics.log_taps?()
      assert length(Analytics.list_clicks("G1")) == 1

      busy.(30)
      assert {:ok, _} = Analytics.append_taps(log, @taps)
    end

    test "one network's taps stop at its budget for the day, and another's go on" do
      alias Website45sV3.Security.RateLimiter

      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, limits)
        RateLimiter.reset()
      end)

      RateLimiter.reset()
      net = [network: "203.0.113.9"]

      {:ok, log} = Analytics.append_taps(open_tap_log!(), @taps, net)

      # Room for exactly one more batch of this size from that network.
      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :recordings, max_network_bytes: 2 * log.bytes)
      )

      {:ok, log} = Analytics.append_taps(log, @taps, net)
      assert {:error, :network_budget_spent} = Analytics.append_taps(log, @taps, net)
      assert length(Analytics.list_clicks("G1")) == 2

      assert {:error, :network_budget_spent} =
               Analytics.open_tap_log(%{game_name: "G2", player_id: "p9"}, net)

      # Another network is not held to it.
      other = [network: "198.51.100.7"]
      {:ok, theirs} = Analytics.open_tap_log(%{game_name: "G2", player_id: "p2"}, other)
      assert {:ok, _} = Analytics.append_taps(theirs, @taps, other)
    end

    test "opening a log while storage is over the cap deletes the oldest first" do
      oldest = open_tap_log!(%{player_id: "old"})
      {:ok, oldest} = Analytics.append_taps(oldest, @taps)
      backdate(Replay, oldest.id, 1)

      Application.put_env(:website_45s_v3, Website45sV3.Analytics, replay_max_bytes: 1)
      on_exit(fn -> Application.delete_env(:website_45s_v3, Website45sV3.Analytics) end)

      assert {:ok, _} = Analytics.open_tap_log(%{game_name: "G1", player_id: "new"})
      assert Repo.get(Replay, oldest.id) == nil
    end

    test "a log's metadata is validated" do
      assert {:error, changeset} =
               Analytics.open_tap_log(%{game_name: "G", player_id: "p", device: "toaster"})

      assert %{device: _} = errors_on(changeset)
    end

    test "a batch for a log the pruner removed is refused, not raised" do
      log = open_tap_log!()
      Repo.delete!(log)

      assert {:error, :replay_gone} = Analytics.append_taps(log, @taps)
      assert Repo.aggregate(Website45sV3.Analytics.ReplayClick, :count) == 0
    end

    test "anything but a list of taps is refused" do
      log = open_tap_log!()
      assert Analytics.append_taps(log, "taps") == {:error, :invalid}
      assert Analytics.append_taps(nil, @taps) == {:error, :invalid}
    end

    test "clicks are listed per game, oldest first" do
      ann = open_tap_log!(%{display_name: "Ann"})
      bob = open_tap_log!(%{player_id: "p2", display_name: "Bob"})
      other = open_tap_log!(%{game_name: "G2", player_id: "p3", display_name: "Zed"})

      {:ok, _} = Analytics.append_taps(ann, [%{at_ms: 2_000, data: %{"el" => "a"}}])
      {:ok, _} = Analytics.append_taps(bob, [%{at_ms: 1_000, data: %{"el" => "b"}}])
      {:ok, _} = Analytics.append_taps(other, [%{at_ms: 500, data: %{"el" => "z"}}])

      assert Analytics.list_clicks("G1") == [
               {"Bob", %{"el" => "b"}, 1_000},
               {"Ann", %{"el" => "a"}, 2_000}
             ]

      assert Analytics.list_clicks(nil) == []

      Repo.delete!(ann)
      assert [{"Bob", _, _}] = Analytics.list_clicks("G1")
    end

    test "a recording stored before the tap log replaced it still plays back" do
      log = open_tap_log!()

      for {json, seq} <-
            Enum.with_index([
              ~s([{"type":4,"timestamp":1},{"type":2,"timestamp":2}]),
              "[]",
              ~s([{"type":3,"timestamp":3}])
            ]) do
        Repo.insert!(%Website45sV3.Analytics.ReplayChunk{
          replay_id: log.id,
          seq: seq,
          data: :zlib.gzip(json)
        })
      end

      assert Jason.decode!(Analytics.replay_events_json(log)) ==
               [
                 %{"type" => 4, "timestamp" => 1},
                 %{"type" => 2, "timestamp" => 2},
                 %{"type" => 3, "timestamp" => 3}
               ]
    end
  end

  describe "played_before?/2" do
    test "is true only for a browser that opened another game" do
      view = fn visitor, game ->
        %SiteEvent{}
        |> SiteEvent.changeset(%{visitor_id: visitor, name: "game_view", game_name: game})
        |> Repo.insert!()
      end

      view.("v-old", "GAME1")
      view.("v-new", "GAME2")

      assert Analytics.played_before?("v-old", "GAME2")
      refute Analytics.played_before?("v-new", "GAME2")
      refute Analytics.played_before?("v-none", "GAME2")
      refute Analytics.played_before?(nil, "GAME2")
    end

    test "is false, not a crash, when the database does not answer" do
      import ExUnit.CaptureLog

      # A process the sandbox gives no connection, as with the pool exhausted.
      Sandbox.mode(Repo, :manual)

      log =
        capture_log(fn ->
          refute Task.await(Task.async(fn -> Analytics.played_before?("v-old", "GAME2") end))
        end)

      assert log =~ "played_before? not answered"
    end
  end

  describe "clicks_from_client/3" do
    test "shifts click times by the browser's clock skew" do
      # The browser thinks it is 40s earlier than the server.
      client_now = 1_000_000
      server_now = 1_040_000

      assert [%{at_ms: 1_030_000}, %{at_ms: 1_039_000}] =
               Analytics.clicks_from_client(
                 [%{"ts" => 990_000, "el" => "a"}, %{"ts" => 999_000, "el" => "b"}],
                 client_now,
                 server_now
               )
    end

    test "keeps only the known keys, truncates strings and caps the batch" do
      [%{data: data}] =
        Analytics.clicks_from_client(
          [
            %{
              "ts" => 1,
              "el" => String.duplicate("x", 500),
              "phx" => "confirm_bid",
              "dead" => true,
              "paused" => true,
              "turn" => "yes",
              "phase" => 7,
              "x" => 120,
              "y" => -4,
              "evil" => "<script>"
            }
          ],
          0,
          0
        )

      assert Map.keys(data) == ["dead", "el", "paused", "phx", "x"]
      assert data["x"] == 120
      assert String.length(data["el"]) == 120

      many = for i <- 1..1_000, do: %{"ts" => i}
      assert length(Analytics.clicks_from_client(many, 0, 0)) == 500
    end

    test "times no browser's clock can say are dropped" do
      taps = for ts <- [10 ** 30, -1, 9_000_000_000_000_000_000], do: %{"ts" => ts}
      assert Analytics.clicks_from_client(taps, 0, 0) == []
      assert Analytics.clicks_from_client([%{"ts" => 1}], 10 ** 30, 0) == []
    end

    test "garbage from the client is an empty list" do
      assert Analytics.clicks_from_client(nil, nil) == []
      assert Analytics.clicks_from_client("[]", 5) == []
      assert Analytics.clicks_from_client([%{"el" => "no timestamp"}, "x", 3], 5, 5) == []
      assert Analytics.clicks_from_client([%{"ts" => 1}], "now", 5) == []
    end
  end

  describe "prune/1" do
    test "deletes tap logs past their retention, with their taps and any old recording" do
      old = open_tap_log!()
      {:ok, _} = Analytics.append_taps(old, @taps)

      Repo.insert!(%Website45sV3.Analytics.ReplayChunk{
        replay_id: old.id,
        seq: 0,
        data: :zlib.gzip("[]")
      })

      backdate(Replay, old.id, Analytics.config(:replay_days) + 1)
      fresh = open_tap_log!(%{player_id: "p2"})

      assert %{replays_expired: 1} = Analytics.prune()
      assert Repo.get(Replay, old.id) == nil
      assert Repo.get(Replay, fresh.id)
      assert Repo.aggregate(Website45sV3.Analytics.ReplayChunk, :count) == 0
      assert Repo.aggregate(Website45sV3.Analytics.ReplayClick, :count) == 0
    end

    test "deletes the oldest replays until storage is under the cap" do
      oldest = open_tap_log!()
      {:ok, _} = Analytics.append_taps(oldest, @taps)
      backdate(Replay, oldest.id, 2)
      newer = open_tap_log!(%{player_id: "p2"})
      {:ok, newer} = Analytics.append_taps(newer, @taps)
      backdate(Replay, newer.id, 1)

      # A cap of exactly one replay: the oldest goes, the newer one fits.
      Application.put_env(:website_45s_v3, Website45sV3.Analytics, replay_max_bytes: newer.bytes)
      on_exit(fn -> Application.delete_env(:website_45s_v3, Website45sV3.Analytics) end)

      assert %{replays_over_cap: 1} = Analytics.prune()
      assert Repo.get(Replay, oldest.id) == nil
      assert Repo.get(Replay, newer.id)
    end

    test "drops old game event blobs but keeps the summary row" do
      {:ok, log} =
        %GameLog{}
        |> GameLog.changeset(%{player_usernames: ["a"], ended: "finished", events: "x"})
        |> Repo.insert()

      backdate(GameLog, log.id, Analytics.config(:game_events_days) + 1)

      assert %{game_events_expired: 1} = Analytics.prune()
      assert %GameLog{events: nil, ended: "finished"} = Repo.get(GameLog, log.id)
    end

    test "deletes site events past their retention" do
      insert = fn ->
        %SiteEvent{}
        |> SiteEvent.changeset(%{visitor_id: "v", name: "page_view"})
        |> Repo.insert!()
      end

      old = insert.()
      backdate(SiteEvent, old.id, Analytics.config(:site_event_days) + 1)
      fresh = insert.()

      assert %{site_events_expired: 1} = Analytics.prune()
      assert Repo.get(SiteEvent, old.id) == nil
      assert Repo.get(SiteEvent, fresh.id)
    end
  end

  describe "Timeline" do
    test "renders game events and replay clicks in time order with gaps" do
      started_at = ~U[2026-09-21 12:00:00Z]

      document = %{
        "game" => "G1",
        "started_at" => DateTime.to_iso8601(started_at),
        "ended" => "finished",
        "winner" => "team1",
        "players" => [
          %{"seat" => 0, "name" => "Ann", "bot" => false},
          %{"seat" => 1, "name" => "Bot1", "bot" => true},
          %{"seat" => 2, "name" => "Bot2", "bot" => true},
          %{"seat" => 3, "name" => "Bot3", "bot" => true}
        ],
        "events" => [
          %{"t" => 0, "e" => "deal", "hand" => 1, "dealer" => 3, "hands" => [["1_hearts"]]},
          %{"t" => 1200, "e" => "bid", "p" => 1, "v" => 0, "b" => true},
          %{"t" => 31_000, "e" => "idle", "p" => 0, "phase" => "Bidding"},
          %{"t" => 32_000, "e" => "bid", "p" => 0, "v" => 15, "s" => "hearts", "b" => true},
          %{"t" => 40_000, "e" => "end", "r" => "normal"}
        ]
      }

      click = %{
        "el" => "img#hand-card-5_hearts",
        "card" => "5_hearts",
        "dead" => true,
        "phase" => "Bidding",
        "turn" => true
      }

      stored = [{"Ann", click, DateTime.to_unix(started_at, :millisecond) + 20_000}]
      clicks = Timeline.on_game_clock(stored, started_at)
      assert [{"Ann", ^click, 20_000}] = clicks
      assert Timeline.on_game_clock(stored, nil) == []

      lines = Timeline.lines(document, clicks)

      assert lines == [
               "00:00.0  Hand 1 dealt by Bot3 (bot). Ann: 1_hearts",
               "00:01.2  Bot1 (bot) passes",
               "00:20.0  [+18.8s] Ann clicked img#hand-card-5_hearts (card 5_hearts) DEAD CLICK during Bidding on their turn",
               "00:31.0  [+11.0s] Ann timed out in Bidding; a bot takes over",
               "00:32.0  Ann bids 15 hearts (a bot played for them)",
               "00:40.0  [+8.0s] Game ended (normal)"
             ]

      assert Timeline.text(document, clicks) =~ "winner: team1"
    end

    test "names a pause and the end of it" do
      document = %{
        "players" => [%{"seat" => 0, "name" => "Ann", "bot" => false}],
        "events" => [
          %{"t" => 1_000, "e" => "pause", "p" => 0, "phase" => "Playing"},
          %{"t" => 61_000, "e" => "unpause", "p" => 0}
        ]
      }

      assert Timeline.lines(document) == [
               "00:01.0  Ann paused the game during Playing",
               "01:01.0  [+60.0s] Ann unpaused the game"
             ]

      click = %{"el" => "button#card-button-5_hearts", "card" => "5_hearts", "dead" => true}
      click = Map.merge(click, %{"phase" => "Playing", "turn" => true, "paused" => true})

      assert Timeline.lines(document, [{"Ann", click, 30_000}]) |> Enum.at(1) ==
               "00:30.0  [+29.0s] Ann clicked button#card-button-5_hearts (card 5_hearts) " <>
                 "DEAD CLICK during Playing on their turn while the game was paused"
    end
  end

  describe "GameEvents" do
    test "finalize/2 round-trips through decode/1" do
      state =
        Map.merge(GameEvents.init(), %{
          game_name: "G9",
          player_ids: ["a", "b", "c", "d"],
          player_map: %{"a" => "Ann", "b" => "Bot1", "c" => "Cy", "d" => "Bot3"},
          seat_bots: MapSet.new(["b", "d"]),
          phase: :final_scoring,
          team_scores: %{team1: 125, team2: 40},
          winning_team: :team1,
          variant: Variant.default(),
          history: %{team1: ["a", "b", "c"]}
        })

      state = GameEvents.log(state, "bid", %{p: 0, v: 20, s: :hearts, b: false})
      attrs = GameEvents.finalize(state, :normal)

      assert attrs.ended == "finished"
      assert attrs.winner == "team1"
      assert attrs.hands == 3
      assert attrs.human_count == 2
      assert attrs.event_count == 1

      assert {:ok, document} = GameEvents.decode(attrs.events)
      assert [%{"e" => "bid", "s" => "hearts", "v" => 20, "t" => t}] = document["events"]
      assert is_integer(t)
      assert Enum.map(document["players"], & &1["bot"]) == [false, true, false, true]
    end

    test "crashes and unfinished games are labelled" do
      base =
        Map.merge(GameEvents.init(), %{
          game_name: "G",
          player_ids: ["a", "b", "c", "d"],
          player_map: %{},
          seat_bots: MapSet.new(),
          phase: :playing,
          team_scores: %{team1: 0, team2: 0},
          variant: Variant.default(),
          history: %{team1: []}
        })

      assert %{ended: "abandoned", winner: nil} = GameEvents.finalize(base, :normal)
      assert %{ended: "crash"} = GameEvents.finalize(base, {:error, :boom})
    end

    test "the winner is the team the game awarded, not the higher score" do
      # Both teams crossed 120 in the same hand: the bidders (team 2) win
      # under the rules even though team 1 has more points.
      state =
        Map.merge(GameEvents.init(), %{
          game_name: "G",
          player_ids: ["a", "b", "c", "d"],
          player_map: %{},
          seat_bots: MapSet.new(),
          phase: :final_scoring,
          team_scores: %{team1: 125, team2: 120},
          winning_team: :team2,
          variant: Variant.default(),
          history: %{team1: ["x"]}
        })

      attrs = GameEvents.finalize(state, :normal)
      assert attrs.winner == "team2"
      assert {:ok, %{"winner" => "team2"}} = GameEvents.decode(attrs.events)

      # A game that reached the final screen without a recorded decision
      # (older state) has no winner rather than a guessed one.
      assert %{winner: nil} = GameEvents.finalize(Map.delete(state, :winning_team), :normal)
    end
  end
end
