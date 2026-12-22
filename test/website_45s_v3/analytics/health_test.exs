defmodule Website45sV3.Analytics.HealthTest do
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Analytics.Health
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Game.GameLog

  # A game log with `humans` at seats 0.., bots in the rest, and a join event
  # for each seat in `joined`.
  defp game_log(game_name, ended, humans, joined, extra \\ %{}) do
    players =
      for seat <- 0..3,
          do: %{"seat" => seat, "id" => "p#{seat}", "bot" => seat >= humans}

    events = [
      %{"e" => "deal", "t" => 0} | Enum.map(joined, &%{"e" => "join", "p" => &1, "t" => 5})
    ]

    document = %{"v" => 1, "players" => players, "events" => events}

    %GameLog{}
    |> GameLog.changeset(
      Map.merge(
        %{
          player_usernames: ["a", "b", "c", "d"],
          game_name: game_name,
          ended: ended,
          human_count: humans,
          events: :zlib.gzip(Jason.encode!(document))
        },
        extra
      )
    )
    |> Repo.insert!()
  end

  defp site_event(name, data \\ %{}) do
    %SiteEvent{}
    |> SiteEvent.changeset(%{visitor_id: "v-#{name}", name: name, data: data})
    |> Repo.insert!()
  end

  test "counts how games ended and the human seats that never connected" do
    game_log("ALLHERE", "finished", 2, [0, 1, 2, 3])
    game_log("GHOST", "abandoned", 2, [0, 2, 3])
    game_log("CRASHED", "crash", 1, [0])

    report = Health.report(days: 1)

    assert %{total: 3, finished: 1, abandoned: 1, crash: 1} = report.games
    assert report.games.human_seats == 5
    assert report.games.no_show_seats == 1
    assert report.games.no_show_games == ["GHOST"]
  end

  test "a page that closed or went to the background by itself is not a visitor" do
    site_event("page_view")
    site_event("page_shown")
    for name <- SiteEvent.unattended(), do: site_event(name)

    assert Health.report(days: 1).visitors == 2
  end

  test "an untracked visitor's page views are not visitors" do
    site_event("page_view")

    for _ <- 1..3 do
      %SiteEvent{}
      |> SiteEvent.changeset(%{visitor_id: "a-" <> Ecto.UUID.generate(), name: "page_view"})
      |> Repo.insert!()
    end

    report = Health.report(days: 1)
    assert report.visitors == 1
    assert report.untracked_page_views == 3
    assert Health.text(days: 1) =~ "visitors: 1 (untracked page views: 3)"
  end

  test "counts queue departures by reason" do
    site_event("queue_join")
    site_event("queue_join")
    site_event("queue_leave", %{"reason" => "disconnect"})
    site_event("queue_leave", %{"reason" => "explicit"})

    assert %{joins: 2, departures: %{"disconnect" => 1, "explicit" => 1}} =
             Health.report(days: 1).queue
  end

  test "counts private lobbies, their games and refusals" do
    site_event("private_created", %{"lobby" => "aaaa1111"})
    site_event("refused", %{"action" => "join", "reason" => "already_in_game"})
    site_event("refused", %{"action" => "join", "reason" => "already_in_game"})
    game_log("PRIV1", "finished", 2, [0, 1], %{queue: "private", lobby: "aaaa1111"})
    game_log("PRIV2", "abandoned", 1, [0], %{queue: "private", lobby: "aaaa1111"})
    game_log("PUB", "finished", 1, [0], %{queue: "public"})

    assert %{
             lobbies: 1,
             games: 2,
             finished: 1,
             abandoned: 1,
             multi_human: 1,
             refused: %{"join already_in_game" => 2}
           } = Health.report(days: 1).private

    assert Health.text(days: 1) =~ "refused: join already_in_game 2"
  end

  # A one-human game (seat 0) with these events for the log.
  defp played_log(game_name, ended, events) do
    players = for seat <- 0..3, do: %{"seat" => seat, "id" => "p#{seat}", "bot" => seat > 0}
    document = %{"v" => 1, "players" => players, "events" => events}

    %GameLog{}
    |> GameLog.changeset(%{
      player_usernames: ["a", "b", "c", "d"],
      game_name: game_name,
      ended: ended,
      human_count: 1,
      events: :zlib.gzip(Jason.encode!(document))
    })
    |> Repo.insert!()
  end

  defp move(t, by_bot?, seat \\ 0), do: %{"e" => "play", "p" => seat, "t" => t, "b" => by_bot?}

  test "a finished game a bot mostly played for the human is counted apart" do
    join = %{"e" => "join", "p" => 0, "t" => 1}
    idle = %{"e" => "idle", "p" => 0, "t" => 40, "phase" => "Playing"}

    played_log("OWN", "finished", [join, move(10, false), move(20, false), move(30, true, 1)])

    played_log("WATCHED", "finished", [
      join,
      move(10, false),
      idle,
      move(50, true),
      move(60, true)
    ])

    # Not finished: not a finished game the bot played.
    played_log("GONE", "abandoned", [join, move(10, false), idle, move(50, true), move(60, true)])

    games = Health.report(days: 1).games

    assert games.finished == 2
    assert games.bot_played == 1
    assert games.first_turn_timeouts == 0
  end

  test "a first turn that ran out on a player whose page was open is counted" do
    join = %{"e" => "join", "p" => 0, "t" => 1}
    leave = %{"e" => "leave", "p" => 0, "t" => 5}
    idle = %{"e" => "idle", "p" => 0, "t" => 30_000, "phase" => "Bidding", "why" => "idle"}
    resume = %{"e" => "resume", "p" => 0, "t" => 40_000}

    # Timed out, watched the bot, never played.
    played_log("WATCHER", "abandoned", [join, idle, move(31_000, true)])
    # Timed out, took the seat back and played.
    played_log("BACK", "finished", [
      join,
      idle,
      move(31_000, true),
      resume,
      move(45_000, false),
      move(46_000, false)
    ])

    # Alone with bots the game pauses instead: timed out, came back, played.
    paused = %{"e" => "pause", "p" => 0, "t" => 120_000, "phase" => "Bidding", "idle" => true}
    unpause = %{"e" => "unpause", "p" => 0, "t" => 130_000}
    played_log("PAUSED", "finished", [join, paused, unpause, move(131_000, false)])
    # Pausing it themselves is not the clock running out.
    played_log("BREAK", "finished", [
      join,
      Map.delete(paused, "idle"),
      unpause,
      move(131_000, false)
    ])

    # Had already closed the page: someone who left, not a timeout.
    played_log("LEFT", "abandoned", [join, leave, idle, move(31_000, true)])
    # Timed out later, after playing: not a first turn.
    played_log("LATER", "finished", [
      join,
      move(10, false),
      move(20, false),
      idle,
      move(31_000, true)
    ])

    games = Health.report(days: 1).games

    assert games.first_turn_timeouts == 3
    assert games.first_turn_never_played == 1

    assert Health.text(days: 1) =~
             "who played: a bot made half or more of a human's moves in 0 of 4 finished; " <>
               "first-turn timeouts 3 (1 never played)"
  end

  describe "capacity" do
    defp ended(time, seconds, humans), do: {time, seconds * 1000, humans}

    test "the most games and seated people at once" do
      games = [
        # 10:00-10:10, 10:05-10:20 and 10:08-10:09 overlap; 10:30 is alone.
        ended(~N[2026-12-02 10:10:00], 600, 1),
        ended(~N[2026-12-02 10:20:00], 900, 4),
        ended(~N[2026-12-02 10:09:00], 60, 2),
        ended(~N[2026-12-02 10:40:00], 600, 3)
      ]

      assert Health.peaks(games) == {3, 7}
    end

    test "a game that ends as the next starts is not counted with it" do
      games = [ended(~N[2026-12-02 10:10:00], 600, 1), ended(~N[2026-12-02 10:20:00], 600, 1)]

      assert Health.peaks(games) == {1, 1}
      assert Health.peaks([]) == {0, 0}
    end

    test "is in the report and the text" do
      game_log("A", "finished", 1, [0], %{duration_ms: 600_000})
      game_log("B", "finished", 2, [0, 1], %{duration_ms: 300_000})
      game_log("NO-DURATION", "finished", 1, [0])

      assert %{peak_games: 2, peak_seated: 3, now: now} = Health.report(days: 1).capacity
      assert is_integer(now)
      assert Health.text(days: 1) =~ "capacity: at most 2 game(s) and 3 seated at once"
    end
  end

  test "renders as text" do
    game_log("GHOST", "abandoned", 2, [0])
    text = Health.text(days: 1)

    assert text =~ "no-show seats: 1 of 2 human seats (GHOST)"
    assert text =~ "crashed 0"
    assert text =~ "departures: none"
  end

  test "leaves out anything older than the window" do
    log = game_log("OLD", "finished", 1, [0])
    old = NaiveDateTime.add(NaiveDateTime.utc_now(), -3, :day)
    Repo.update_all(from(g in GameLog, where: g.id == ^log.id), set: [inserted_at: old])

    assert Health.report(days: 1).games.total == 0
    assert Health.report(days: 7).games.total == 1
  end

  test "until: ends the window, and the days count back from it" do
    at = fn days -> NaiveDateTime.add(NaiveDateTime.utc_now(), -days, :day) end
    log = game_log("TWO-AND-A-HALF-DAYS-AGO", "finished", 1, [0])
    game_log("TODAY", "abandoned", 1, [0])
    old = NaiveDateTime.add(NaiveDateTime.utc_now(), -60, :hour)
    Repo.update_all(from(g in GameLog, where: g.id == ^log.id), set: [inserted_at: old])

    until = at.(2)
    report = Health.report(days: 1, until: until)
    assert %{total: 1, finished: 1} = report.games
    assert report.until == NaiveDateTime.truncate(until, :second)
    assert report.since == NaiveDateTime.truncate(NaiveDateTime.add(until, -1, :day), :second)

    # A DateTime is read as UTC; `now:` still sets where the days start.
    until = DateTime.utc_now() |> DateTime.add(-1, :day)
    assert Health.report(days: 7, until: until).games.total == 1
    assert Health.report(days: 1, now: NaiveDateTime.utc_now(), until: until).games.total == 0
    assert Health.report(days: 7).games.total == 2

    assert Health.text(days: 1, until: until) =~ ~r/^Health for 1 day\(s\), from .+ to .+ UTC/
    assert Health.text(days: 1) =~ ~r/^Health for the last 1 day\(s\), since .+ UTC/
  end

  test "an account that signs in twice is one account" do
    user = Website45sV3.AccountsFixtures.user_fixture()
    before = Health.report(days: 1).accounts.sign_ins
    for _ <- 1..2, do: Website45sV3.Accounts.generate_user_session_token(user)
    assert Health.report(days: 1).accounts.sign_ins == before + 1
  end
end
