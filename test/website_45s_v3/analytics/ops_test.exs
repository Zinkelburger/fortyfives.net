defmodule Website45sV3.Analytics.OpsTest do
  use Website45sV3.DataCase, async: false

  import ExUnit.CaptureIO

  alias Website45sV3.Analytics.Ops
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.ReplayClick
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.TableCodes

  defp ago(minutes) do
    NaiveDateTime.utc_now() |> NaiveDateTime.add(-minutes * 60) |> NaiveDateTime.truncate(:second)
  end

  # A logged game: Ann (a human, `p-ann-0001`) at seat 0 unless `humans`
  # says more, bots in the rest, with `events` as its log.
  defp game!(name, events, attrs \\ %{}) do
    humans = Map.get(attrs, :humans, 1)
    started_at = Map.get(attrs, :started_at, ~U[2026-12-18 10:00:00Z])

    players =
      for seat <- 0..3 do
        human = seat < humans

        %{
          "seat" => seat,
          "id" => if(human, do: "p-human-#{seat}-0001", else: "bot_#{seat}"),
          "name" => if(human, do: "Human#{seat}", else: "Bot#{seat}"),
          "bot" => not human
        }
      end

    document = %{
      "v" => 1,
      "game" => name,
      "started_at" => DateTime.to_iso8601(started_at),
      "ended" => Map.get(attrs, :ended, "finished"),
      "players" => players,
      "events" => events
    }

    Repo.insert!(%GameLog{
      player_usernames: Enum.map(players, & &1["name"]),
      game_name: name,
      ended: Map.get(attrs, :ended, "finished"),
      queue: Map.get(attrs, :queue, "public"),
      lobby: Map.get(attrs, :lobby),
      human_count: humans,
      hands: Map.get(attrs, :hands, 1),
      duration_ms: 60_000,
      events: :zlib.gzip(Jason.encode!(document)),
      inserted_at: Map.get(attrs, :at, ago(10))
    })
  end

  defp event!(name, attrs) do
    Repo.insert!(
      struct!(
        SiteEvent,
        Map.merge(%{visitor_id: "visitor-0001", name: name, inserted_at: ago(5)}, attrs)
      )
    )
  end

  # Ann plays her own moves.
  @played [
    %{"t" => 0, "e" => "deal"},
    %{"t" => 100, "e" => "join", "p" => 0},
    %{"t" => 2_000, "e" => "bid", "p" => 0, "v" => 15, "s" => "hearts", "b" => false},
    %{"t" => 3_000, "e" => "play", "p" => 0, "c" => "5_hearts", "b" => false}
  ]

  describe "games/1" do
    test "a summary for each game in the period, newest first" do
      game!("OLDER", @played, %{at: ago(30)})
      game!("NEWER", @played, %{at: ago(20)})
      game!("BEFORE", @played, %{at: ago(60 * 30)})

      assert [newer, older] = Ops.games()
      assert newer.name == "NEWER"
      assert older.name == "OLDER"

      assert %{
               queue: "public",
               human_count: 1,
               own_moves: 2,
               bot_moves: 0,
               pauses: [],
               bot_heavy: false,
               events: true,
               inserted_at: %DateTime{time_zone: "Etc/UTC"}
             } = newer

      assert [%{seat: 0, id: "p-human-", bot: false, connected: true} | bots] = newer.players
      assert Enum.all?(bots, &(&1.bot and &1.id == "bot"))

      assert [_, _, %{name: "BEFORE"}] = Ops.games(days: 2)
      assert [%{name: "OLDER"}] = Ops.games(until: ago(25))
      assert [%{name: "NEWER"}] = Ops.games(limit: 1)
    end

    test "a pause ends when Abandon is pressed, not when the game does" do
      game!(
        "PRESSED",
        [
          %{"t" => 60_000, "e" => "pause", "empty" => true, "phase" => "Playing"},
          %{"t" => 80_000, "e" => "abandon", "p" => 0, "phase" => "Playing"},
          %{"t" => 80_100, "e" => "end", "r" => "left_to_bots"}
        ],
        %{ended: "abandoned"}
      )

      assert [%{open_pause: nil, pauses: [%{reason: "empty", ms: 20_000}]}] =
               Ops.games(filter: :paused)
    end

    test "the arrival pause at the start is not a pause" do
      game!(
        "PAUSED",
        [
          %{"t" => 0, "e" => "deal"},
          %{"t" => 10, "e" => "pause", "empty" => true, "phase" => "Bidding"},
          %{"t" => 900, "e" => "unpause", "empty" => true},
          %{"t" => 60_000, "e" => "pause", "p" => 0, "away" => true, "phase" => "Playing"},
          %{"t" => 75_000, "e" => "unpause", "away" => true},
          %{"t" => 90_000, "e" => "pause", "empty" => true, "phase" => "Playing"}
        ]
      )

      game!("CALM", @played)

      assert [game] = Ops.games(filter: :paused)
      assert game.name == "PAUSED"

      assert [%{reason: "away", seat: 0, phase: "Playing", ms: 15_000, at: at}] = game.pauses
      assert at == ~U[2026-12-18 10:01:00.000Z]
      assert %{reason: "empty", t_ms: 90_000, ms: nil} = game.open_pause
    end

    test "filters" do
      game!("GONE", @played, %{ended: "abandoned"})
      game!("FRIENDS", @played, %{queue: "private", lobby: "KWPX"})

      game!("BOTTED", [
        %{"t" => 0, "e" => "deal"},
        %{"t" => 2_000, "e" => "bid", "p" => 0, "v" => 0, "b" => true},
        %{"t" => 3_000, "e" => "play", "p" => 0, "c" => "5_hearts", "b" => true}
      ])

      assert [%{name: "GONE"}] = Ops.games(filter: :abandoned)
      assert [%{name: "FRIENDS", lobby: "KWPX"}] = Ops.games(filter: :private)
      assert [%{name: "BOTTED", bot_moves: 2, own_moves: 0}] = Ops.games(filter: :bot_heavy)
      assert length(Ops.games(filter: :all)) == 3
      assert_raise ArgumentError, fn -> Ops.games(filter: :nope) end
    end

    test "a game whose events were pruned has its summary columns" do
      log = game!("PRUNED", @played)
      Repo.update_all(from(g in GameLog, where: g.id == ^log.id), set: [events: nil])

      assert [%{name: "PRUNED", events: false, players: [], human_count: 1}] = Ops.games()
    end
  end

  describe "game/1" do
    test "by name or id, with taps and the timeline on the UTC clock" do
      log = game!("TABLE1", @played)
      replay = Repo.insert!(%Replay{game_name: "TABLE1", player_id: "p", display_name: "Ann"})
      at = DateTime.to_unix(~U[2026-12-18 10:00:02.500Z], :millisecond)

      Repo.insert!(%ReplayClick{
        replay_id: replay.id,
        at_ms: at,
        data: %{"el" => "div.table", "dead" => true, "phase" => "Bidding"}
      })

      event!("game_view", %{game_name: "TABLE1", player_id: "p-human-0-0001"})

      game = Ops.game("TABLE1")
      assert game.id == log.id
      assert Ops.game(log.id).name == "TABLE1"
      assert Ops.game(Integer.to_string(log.id)).name == "TABLE1"

      assert game.taps == 1

      assert [%{name: "Ann", el: "div.table", t_ms: 2_500, at: at}] = game.dead_taps
      assert at == ~U[2026-12-18 10:00:02.500Z]

      assert [%{visitor: "visitor-", player: "p-human-", events: 1}] = game.visitors
      assert game.text =~ "10:00:02.0  00:02.0  Human0 bids 15 hearts"
      assert game.text =~ "10:00:02.5  00:02.5  Ann clicked div.table DEAD CLICK"
    end

    test "nil for a game that is not logged" do
      assert Ops.game("NOPE") == nil
      assert Ops.game(-1) == nil
    end
  end

  describe "visitor/2" do
    test "the events in order, with each change of player id marked" do
      event!("page_view", %{path: "/play", player_id: "seat-aaaa-1", inserted_at: ago(9)})
      event!("queue_join", %{player_id: "seat-aaaa-1", inserted_at: ago(8)})
      event!("page_leave", %{inserted_at: ago(7)})
      event!("page_view", %{path: "/play", player_id: "seat-bbbb-2", inserted_at: ago(6)})
      event!("page_view", %{visitor_id: "someone-else", inserted_at: ago(6)})

      assert [trail] = Ops.visitor("visitor")
      assert trail.visitor == "visitor-"
      assert trail.players == ["seat-aaa", "seat-bbb"]
      assert length(trail.events) == 4

      assert [%{from: "seat-aaa", to: "seat-bbb", event: "page_view", path: "/play"}] =
               trail.player_changes

      assert [_header, _, _, _, last] = String.split(trail.text, "\n")
      assert last =~ "<< player"
      assert Ops.visitor("visitor", until: ago(7)) |> hd() |> Map.get(:player_changes) == []
    end

    test "needs at least 4 characters" do
      assert_raise ArgumentError, fn -> Ops.visitor("v") end
    end
  end

  describe "lobby/2" do
    test "a friend table by its code: games, events and a summary" do
      Repo.insert!(%TableCodes{
        code: "KWPX",
        last_used_at: DateTime.truncate(DateTime.utc_now(), :second)
      })

      game!("T1", @played, %{queue: "private", lobby: "KWPX", at: ago(40)})
      game!("T2", @played, %{queue: "private", lobby: "KWPX", ended: "abandoned", at: ago(20)})
      game!("ELSEWHERE", @played, %{queue: "private", lobby: "BCDF"})

      event!("private_created", %{data: %{"lobby" => "KWPX"}, inserted_at: ago(45)})
      event!("refused", %{data: %{"lobby" => "KWPX", "action" => "join", "reason" => "full"}})
      event!("game_view", %{game_name: "T2"})

      lobby = Ops.lobby("kwpx")
      assert lobby.lobby == "KWPX"
      assert %{code: "KWPX", remembered: true} = lobby.code
      assert Enum.map(lobby.games, & &1.name) == ["T1", "T2"]
      assert Enum.map(lobby.events, & &1.name) == ["private_created", "refused", "game_view"]

      assert %{
               games: 2,
               ended: %{"finished" => 1, "abandoned" => 1},
               players: [%{id: "p-human-", name: "Human0"}],
               refused: [%{"reason" => "full"}]
             } = lobby.summary

      assert Ops.lobby("fortyfives.net/play/KWPX").lobby == "KWPX"
    end

    test "an older lobby by its tag, which is never read as a code" do
      game!("OLD", @played, %{queue: "private", lobby: "b3c9d2f1"})

      lobby = Ops.lobby("b3c9d2f1")
      assert lobby.lobby == "b3c9d2f1"
      assert lobby.code == nil
      assert [%{name: "OLD"}] = lobby.games
      assert Ops.lobby("b3c9d2f1-0000-0000-0000-000000000000").lobby == "b3c9d2f1"
    end

    test "a code nobody used" do
      assert %{code: %{remembered: false}, games: [], events: [], summary: %{games: 0}} =
               Ops.lobby("ZZZZ")
    end
  end

  describe "anomalies/1" do
    test "what went wrong in the period" do
      game!("GONE", [%{"t" => 0, "e" => "deal"}], %{ended: "abandoned", humans: 2})

      game!(
        "WAITED",
        [
          %{"t" => 0, "e" => "deal"},
          %{"t" => 100, "e" => "join", "p" => 0},
          %{"t" => 30_000, "e" => "idle", "p" => 0, "phase" => "Bidding"},
          %{"t" => 31_000, "e" => "bid", "p" => 0, "v" => 0, "b" => true},
          %{"t" => 40_000, "e" => "leave", "p" => 0},
          %{"t" => 41_000, "e" => "pause", "empty" => true, "phase" => "Playing"}
        ],
        %{ended: "abandoned"}
      )

      game!("FINE", @played)
      game!("LATER", [%{"t" => 0, "e" => "deal"}], %{ended: "abandoned", at: ago(1)})

      event!("client_error", %{data: %{"message" => "boom"}})
      event!("refused", %{data: %{"action" => "join", "reason" => "full"}})
      event!("signup_error", %{data: %{"field" => "email"}})
      event!("no_connect", %{})
      event!("page_view", %{visitor_id: "lost-0001", player_id: "seat-one", inserted_at: ago(9)})
      event!("page_view", %{visitor_id: "lost-0001", player_id: "seat-two", inserted_at: ago(8)})
      # Untracked visitors have a new id on every page: never a change.
      event!("page_view", %{visitor_id: "a-1", player_id: "seat-x", inserted_at: ago(9)})

      report = Ops.anomalies(until: ago(3))

      assert report.games == 3
      assert Enum.map(report.abandoned, & &1.name) == ["GONE", "WAITED"]
      assert report.crashed == []

      assert [%{game: "GONE", seat: 0}, %{game: "GONE", seat: 1}] = report.no_show_seats
      assert [%{game: "WAITED", seat: 0}] = report.first_turn_timeouts

      assert ["GONE", "GONE", "WAITED"] = Enum.map(report.bot_heavy_seats, & &1.game)

      assert [%{name: "WAITED", reason: "empty", phase: "Playing"}] = report.pause_timeouts

      assert [%{visitor: "lost-000", from: "seat-one", to: "seat-two"}] =
               report.player_id_changes

      assert [%{data: %{"message" => "boom"}}] = report.client_error
      assert [_] = report.refused
      assert [_] = report.signup_error
      assert [_] = report.no_connect

      assert %{abandoned: 2, no_show_seats: 2, player_id_changes: 1, client_error: 1} =
               report.counts

      assert Ops.anomalies(limit: 1).abandoned |> length() == 1
      assert Ops.anomalies(limit: 1).counts.abandoned == 3
    end
  end

  describe "json/1" do
    test "prints any answer as JSON" do
      game!("TABLE1", @played)

      for data <- [Ops.games(), Ops.game("TABLE1"), Ops.anomalies(), Ops.lobby("KWPX")] do
        output = capture_io(fn -> assert Ops.json(data) == :ok end)
        assert {:ok, _decoded} = Jason.decode(output)
      end

      assert capture_io(fn -> Ops.json(%{a: 1}, pretty: true) end) == "{\n  \"a\": 1\n}\n"
    end
  end

  test "periods take ISO 8601 strings and dates" do
    game!("TODAY", @played, %{at: ~N[2026-12-18 10:00:00]})

    assert [_] = Ops.games(since: "2026-12-18", until: "2026-12-19T00:00:00Z")
    assert [] = Ops.games(since: ~D[2026-12-17], until: "2026-12-18T10:00:00")
    assert [_] = Ops.games(since: ~U[2026-12-18 09:00:00Z], until: ~N[2026-12-18 10:00:01])
  end

  test "reads only" do
    game!("TABLE1", @played)
    event!("page_view", %{})
    counts = fn -> {Repo.aggregate(GameLog, :count), Repo.aggregate(SiteEvent, :count)} end
    before = counts.()

    Ops.games()
    Ops.game("TABLE1")
    Ops.visitor("visitor")
    Ops.lobby("KWPX")
    Ops.anomalies()

    assert counts.() == before
  end
end
