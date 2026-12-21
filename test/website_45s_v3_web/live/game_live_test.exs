defmodule Website45sV3Web.GameLiveTest do
  # Drives real game processes registered globally, so it must not run
  # alongside other tests.
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Security.RateLimiter

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  # A browser with the page in front of its visitor (`on_screen/1`).
  defp anon_conn(conn, user_id) do
    conn
    |> on_screen()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user_id)
  end

  # Starts a four-human game seating `user_id` first. Nobody else acts, so
  # the game only moves when the test drives it.
  defp start_game(user_id) do
    n = System.unique_integer([:positive])
    game_name = "glt_game_#{n}"

    players = [
      {"Me", user_id},
      {"Ann", "glt_#{n}_a"},
      {"Ben", "glt_#{n}_b"},
      {"Cat", "glt_#{n}_c"}
    ]

    {:ok, pid} = GameSupervisor.start_game(game_name, players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {game_name, pid}
  end

  # A user is seated in one game at a time: the next `start_game/1` for
  # them waits for this one to be gone.
  defp stop_game(pid, user_id) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    wait_until(fn -> ActiveGames.find_game(user_id) == nil end)
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never became true")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # Makes the game a private table's and ends it: the player's team lost
  # this one and has won one game of three at the table.
  defp finish_private_table(pid, table \\ %{}) do
    send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", table})

    :sys.replace_state(pid, fn state ->
      %{
        state
        | phase: :final_scoring,
          winning_team: :team2,
          tally: %{team1: 1, team2: 2},
          team_scores: %{team1: 40, team2: 125},
          team_1_history: ["40 -20"],
          team_2_history: ["125 +25"]
      }
    end)
  end

  # A public game of `user_id` against three bots, its `{name, id}` seats.
  defp start_bots_game(user_id) do
    n = System.unique_integer([:positive])
    players = [{"Me", user_id} | for(b <- 1..3, do: {"Bot#{b}", "bot_glt_#{n}_#{b}"})]
    {:ok, pid} = GameSupervisor.start_game("glt_bots_#{n}", players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {"glt_bots_#{n}", pid, players}
  end

  defp finish_public_game(pid) do
    :sys.replace_state(pid, fn state ->
      %{
        state
        | phase: :final_scoring,
          winning_team: :team1,
          team_scores: %{team1: 125, team2: 40},
          team_1_history: ["125 +25"],
          team_2_history: ["40 -20"]
      }
    end)
  end

  defp kill_game(game_name) do
    case Registry.lookup(Website45sV3.Registry, game_name) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end
  end

  # Whether `player_id`'s GameController.leave/3 call waits in the game's
  # mailbox.
  defp leave_queued?(pid, player_id) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, {:leave, ^player_id, _, _}}, &1))
  end

  # Bids through to the discard phase: the first bidder takes 15 hearts.
  defp drive_to_discard(pid) do
    wait_until(fn ->
      state = GameController.get_game_state(pid)

      case state do
        %{phase: :discard} ->
          true

        %{phase: :bidding, current_player_id: player, winning_bid: {0, _, _}} ->
          send(pid, {:player_bid, player, "15", :hearts})
          false

        %{phase: :bidding, current_player_id: player} ->
          send(pid, {:player_bid, player, "0", :pass})
          false
      end
    end)
  end

  # Makes `user_id` the dealer, on turn, facing a 20 hearts bid.
  defp set_up_dealer_turn(pid, user_id) do
    :sys.replace_state(pid, fn state ->
      bidder = Enum.find(state.player_ids, &(&1 != user_id))

      %{
        state
        | dealing_player_id: user_id,
          current_player_id: user_id,
          winning_bid: {20, bidder, :hearts},
          bids: %{bidder => {20, :hearts}},
          bids_placed: 3,
          actions: ["Cat passed"],
          bagged: false
      }
    end)
  end

  # Discards for everyone so the game enters the Playing phase.
  defp drive_to_playing(pid) do
    drive_to_discard(pid)

    wait_until(fn ->
      state = GameController.get_game_state(pid)

      case {state.phase, state.player_ids -- state.received_discards_from} do
        {:playing, _} ->
          true

        {:discard, [player | _]} ->
          keep = state.hands[player] |> Enum.take(5) |> Enum.map(&Card.encode/1)
          send(pid, {:confirm_discard, player, keep})
          false

        _ ->
          false
      end
    end)
  end

  describe "mount" do
    test "renders the seated player's hand with accessible cards", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      state = GameController.get_game_state(pid)
      assert html =~ ~s(id="game-container")
      assert html =~ ~s(data-phase="Bidding")

      for card <- state.hands[user] do
        assert html =~ ~s(data-card-value="#{Card.encode(card)}")
        assert html =~ ~s(alt="#{Card.to_string(card)}")
        assert html =~ ~s(aria-label="#{Card.to_string(card)}")
      end

      # Other players' cards are never rendered.
      for {id, hand} <- state.hands, id != user, card <- hand do
        refute html =~ ~s(data-card-value="#{Card.encode(card)}")
      end

      # Native buttons provide Enter/Space activation through one click path.
      [card | _] = state.hands[user]
      assert html =~ ~s(class="card-button")
      assert html =~ ~s(aria-pressed="false")
      assert html =~ ~s(id="hand-card-#{Card.encode(card)}")
    end

    test "a friend table's game that is over sends its page to the table's link", %{conn: conn} do
      game = "GONE" <> Integer.to_string(System.unique_integer([:positive]))

      Website45sV3.Repo.insert!(%GameLog{
        game_name: game,
        queue: "private",
        lobby: "KWPX",
        player_usernames: ["A", "B", "C", "D"]
      })

      conn = anon_conn(conn, unique("gone_user_"))

      # Its code is not remembered: the lobby, as for any game that is gone.
      assert {:error, {:redirect, %{to: "/play"}}} = live(conn, ~p"/game/#{game}")

      TableCodes.remember("KWPX")
      assert {:error, {:redirect, %{to: "/play/KWPX"}}} = live(conn, ~p"/game/#{game}")
    end

    test "a user who is not seated is sent back to the lobby", %{conn: conn} do
      {game_name, _pid} = start_game(unique("glt_user_"))

      assert {:error, {:redirect, %{to: "/play"}}} =
               conn |> anon_conn(unique("stranger_")) |> live(~p"/game/#{game_name}")
    end

    test "an unknown game is sent back to the lobby", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/play"}}} =
               conn |> anon_conn(unique("glt_user_")) |> live(~p"/game/nope")
    end

    test "a player whose seat record names a game that does not seat them goes to the lobby",
         %{conn: conn} do
      {game_name, pid} = start_game(unique("glt_user_"))
      stranger = unique("stranger_")
      :ok = ActiveGames.register_game(pid, game_name, [stranger])

      assert {:error, {:redirect, %{to: "/play"}}} =
               conn |> anon_conn(stranger) |> live(~p"/game/#{game_name}")
    end

    test "a game that ends as the page asks for the player's view sends the player on",
         %{conn: conn} do
      game_name = unique("glt_game_")
      test = self()

      # Found in the registry, gone by the time it is asked.
      spawn(fn ->
        Registry.register(Website45sV3.Registry, game_name, [])
        send(test, :registered)
        receive do: ({:"$gen_call", _from, _request} -> exit(:normal))
      end)

      assert_receive :registered

      assert {:error, {:redirect, %{to: "/play"}}} =
               conn |> anon_conn(unique("glt_user_")) |> live(~p"/game/#{game_name}")
    end
  end

  describe "events" do
    test "malformed play-card payloads are ignored", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      before = GameController.get_game_state(pid)

      render_hook(view, "play-card", %{"cards" => ["x_hearts"]})
      render_hook(view, "play-card", %{"cards" => [123]})
      render_hook(view, "play-card", %{"cards" => "5_hearts"})
      render_hook(view, "play-card", %{"cards" => ["5_hearts", "6_hearts"]})
      render_hook(view, "play-card", %{})

      assert Process.alive?(view.pid)
      assert render(view) =~ ~s(id="game-container")
      assert GameController.get_game_state(pid).hands == before.hands
    end

    test "a stray :queue_closed message does not crash the view", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      send(view.pid, :queue_closed)
      send(view.pid, {:something, :unexpected})

      assert render(view) =~ ~s(id="game-container")
      assert Process.alive?(view.pid)
    end

    test "a view of another game is not shown", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # From a table the player left with this page still open.
      {:ok, other} = GameController.get_player_view(pid, user)
      send(view.pid, {:update_state, %{other | game_name: "a_game_they_left", phase: :discard}})

      assert render(view) =~ ~s(data-phase="Bidding")
    end

    test "a move to another table is ignored before the final scores", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      send(view.pid, {:redirect, "/game/another_table"})

      assert render(view) =~ ~s(data-phase="Bidding")
    end

    test "a card string longer than any card never reaches the game", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      :erlang.trace(pid, true, [:receive])
      huge = String.duplicate("9", 1_600_000) <> "_hearts"
      render_hook(view, "confirm_discard", %{"cards" => [huge]})
      state = GameController.get_game_state(pid)
      :erlang.trace(pid, false, [:receive])

      refute_received {:trace, ^pid, :receive, {:confirm_discard, _, _}}
      refute user in state.received_discards_from
    end
  end

  describe "the tap log" do
    alias Website45sV3.Analytics

    defp tap_batch(extra \\ %{}) do
      now = System.os_time(:millisecond)

      Map.merge(
        %{
          "taps" => [%{"ts" => now, "el" => "button#x", "dead" => false, "x" => 12, "y" => 34}],
          "now" => now,
          "device" => "mobile",
          "w" => 390,
          "h" => 800
        },
        extra
      )
    end

    test "taps are stored on the server's clock, with the screen they were made on",
         %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~s(phx-hook="TapLog")
      assert html =~ ~s(data-taps="true")
      # No film of the page: nothing names a recorder to load.
      refute html =~ "recorder.js"

      # The browser's clock is a minute slow; the tap was 1s before it sent.
      now = System.os_time(:millisecond)
      browser_now = now - 60_000

      render_hook(
        view,
        "taps",
        tap_batch(%{
          "taps" => [
            %{
              "ts" => browser_now - 1_000,
              "el" => "button#x",
              "dead" => false,
              "x" => 12,
              "y" => 34
            }
          ],
          "now" => browser_now
        })
      )

      render_hook(view, "taps", tap_batch())

      assert [log] = Analytics.list_replays(game_name: game_name)

      assert %{chunk_count: 0, display_name: "Me", device: "mobile", viewport_w: 390} = log
      assert log.bytes > 0

      assert [{"Me", %{"el" => "button#x", "dead" => false, "x" => 12, "y" => 34}, at_ms}, _] =
               Analytics.list_clicks(game_name)

      assert_in_delta at_ms, now - 1_000, 2_000
      assert render(view) =~ ~s(data-taps="true")
    end

    test "a page that comes back carries on in the same log", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      player = anon_conn(conn, user)

      {:ok, view, _html} = live(player, ~p"/game/#{game_name}")
      render_hook(view, "taps", tap_batch())

      {:ok, view, _html} = live(player, ~p"/game/#{game_name}")
      render_hook(view, "taps", tap_batch())

      assert [_one] = Analytics.list_replays(game_name: game_name)
      assert length(Analytics.list_clicks(game_name)) == 2
    end

    test "a batch that is not taps stores nothing and the table goes on", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      render_hook(view, "taps", %{"taps" => "all of them"})
      render_hook(view, "taps", tap_batch(%{"taps" => ["x", 3, %{"el" => "no time"}]}))
      # What a page left open from before the film was dropped still sends.
      render_hook(view, "replay_chunk", %{"seq" => 0, "data" => "[]", "clicks" => []})

      assert Analytics.list_clicks(game_name) == []
      assert Process.alive?(view.pid)
      assert render(view) =~ ~s(data-taps="true")
    end

    test "a log at its size cap ends and later batches are ignored", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      now = System.os_time(:millisecond)
      many = for _ <- 1..500, do: %{"ts" => now, "el" => String.duplicate("x", 120)}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..6, do: render_hook(view, "taps", tap_batch(%{"taps" => many}))
        end)

      assert log =~ "Tap log for game #{game_name} stopped: :replay_too_large"
      assert render(view) =~ ~s(data-taps="false")
      stored = length(Analytics.list_clicks(game_name))
      assert stored in 500..2_500

      render_hook(view, "taps", tap_batch())
      assert length(Analytics.list_clicks(game_name)) == stored
      assert Process.alive?(view.pid)
    end

    test "a network past its budget for the day logs no more", %{conn: conn} do
      alias Website45sV3.Security.RateLimiter

      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, limits)
        RateLimiter.reset()
      end)

      RateLimiter.reset()

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :recordings, max_network_bytes: 1)
      )

      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      player = anon_conn(conn, user)
      {:ok, view, html} = live(player, ~p"/game/#{game_name}")
      assert html =~ ~s(data-taps="true")

      ExUnit.CaptureLog.capture_log(fn -> render_hook(view, "taps", tap_batch()) end)
      assert render(view) =~ ~s(data-taps="false")
      assert Analytics.list_clicks(game_name) == []

      # The next page from that network does not log at all.
      {:ok, _view, html} = live(player, ~p"/game/#{game_name}")
      assert html =~ ~s(data-taps="false")
    end

    test "a page sending events faster than anyone taps has the excess dropped",
         %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # Forty at once are let through, and events nothing handles use them up.
      # After that twenty a second are, so how many of the batches are stored
      # depends on how long it all took: on a busy machine, one or two.
      started = System.monotonic_time(:millisecond)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..100, do: render_hook(view, "nothing", %{})
          for _ <- 1..20, do: render_hook(view, "taps", tap_batch())
        end)

      elapsed = System.monotonic_time(:millisecond) - started

      assert log =~ "events over 20 a second dropped"
      assert length(Analytics.list_clicks(game_name)) <= 1 + elapsed * 20 / 1000
      assert Process.alive?(view.pid)
    end

    test "a database failure ends the tap log instead of crashing the table",
         %{conn: conn} do
      user = unique("glt_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # Nobody may check out a connection any more: every query in the view
      # process raises, as it would with the pool exhausted.
      Sandbox.mode(Website45sV3.Repo, :manual)

      ExUnit.CaptureLog.capture_log(fn -> render_hook(view, "taps", tap_batch()) end)

      assert Process.alive?(view.pid)
      assert render(view) =~ ~s(id="game-container")
      assert render(view) =~ ~s(data-taps="false")
    end
  end

  describe "discard" do
    test "a refresh mid-discard shows the discard as already confirmed", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)

      keep =
        GameController.get_game_state(pid).hands[user] |> Enum.take(3) |> Enum.map(&Card.encode/1)

      send(pid, {:confirm_discard, user, keep})
      wait_until(fn -> user in GameController.get_game_state(pid).received_discards_from end)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      assert html =~ ~s(data-phase="Discard")
      assert html =~ ~s(data-confirm-discard-clicked="true")
      assert html =~ "Waiting for others"
      assert html =~ ~s(id="seat-chip-1")
      assert html =~ ~s(id="confirm-discard-button")
      assert html =~ ~r/id="confirm-discard-button"[^>]*disabled/
      # only the kept cards are shown
      assert length(Regex.scan(~r/data-card-value=/, html)) == 3
    end

    test "before confirming, the discard prompt is live", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      assert html =~ ~s(data-confirm-discard-clicked="false")
      assert html =~ "Choose cards to keep"
      # The local selection hook enables confirmation after a valid selection.
      assert html =~ ~r/id="confirm-discard-button"[^>]*disabled/
    end
  end

  describe "playing" do
    test "the table renders for the player on turn and for a waiting player", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)

      state = GameController.get_game_state(pid)
      on_turn = state.current_player_id
      waiting = Enum.find(state.player_ids, &(&1 != on_turn))

      {:ok, _view, html} = live(anon_conn(conn, on_turn), ~p"/game/#{game_name}")
      assert html =~ "Your turn"
      assert html =~ ~s(id="table")

      {:ok, _view, html} = live(anon_conn(conn, waiting), ~p"/game/#{game_name}")
      assert html =~ "#{state.player_map[on_turn]}&#39;s turn"
    end

    test "a played card is reflected in every seated view", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)

      state = GameController.get_game_state(pid)
      on_turn = state.current_player_id
      legal = Map.get(state.legal_moves, on_turn, state.hands[on_turn])
      card = List.first(legal)

      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/game/#{game_name}")

      send(pid, {:play_card, on_turn, card})
      wait_until(fn -> GameController.get_game_state(pid).played_cards != [] end)

      html = render(view)
      assert html =~ Card.encode(card)
    end
  end

  describe "bidding" do
    test "the dealer has to outbid too: the high bid cannot be matched", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      set_up_dealer_turn(pid, user)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # The high bid is under its bidder; dealing is on your own line.
      assert html =~ ~r/id="seat-chip-1".*Ann.*20.*♥/s
      assert html =~ ~r/class="hand-seat".*You.*Dealer/s
      assert html =~ ~s(data-dealer="true")
      assert html =~ ~s(data-current-bid="20")
      # 15 is below the bid, 20 matches it, 25 raises
      assert html =~ ~r/phx-value-bid-number="15"[^>]*disabled/
      assert html =~ ~r/phx-value-bid-number="20"[^>]*disabled/
      refute html =~ ~r/phx-value-bid-number="25"[^>]*disabled/

      # Even if the client forges the selection, the view and the game refuse it.
      render_click(view, "set_bid_number", %{"bid-number" => "20"})
      render_click(view, "set_bid_suit", %{"bid-suit" => "clubs"})
      assert render_click(view, "confirm_bid") =~ "Your bid must be higher than the current bid."
      send(pid, {:player_bid, user, "20", :clubs})
      assert {20, _bidder, :hearts} = GameController.get_game_state(pid).winning_bid

      view |> element(~s(button[phx-value-bid-number="25"])) |> render_click()
      view |> element(~s(button[phx-value-bid-suit="clubs"])) |> render_click()
      view |> element("#confirm-bid-button") |> render_click()

      wait_until(fn -> GameController.get_game_state(pid).phase == :discard end)
      state = GameController.get_game_state(pid)
      assert state.winning_bid == {25, user, :clubs}
      assert state.trump == :clubs

      assert render(view) =~ ~s(data-phase="Discard")
    end

    test "three passes leave the dealer bagged, and the table says so", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      [_me, ann, ben, cat] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, fn state ->
        %{state | dealing_player_id: user, current_player_id: ann}
      end)

      for id <- [ann, ben, cat], do: send(pid, {:player_bid, id, "0", :pass})
      wait_until(fn -> GameController.get_game_state(pid).bagged end)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      assert html =~
               ~r{<span class="turn-head">Bagged</span>\s*<span class="turn-rest"> · Choose trump</span>}

      assert html =~ ~r/class="hand-seat".*You.*Bagged/s
      assert html =~ ~r/id="pass-bid-button"[^>]*disabled/
      # 15 is the only bid, so the summary does not repeat it.
      view |> element(~s(button[phx-value-bid-number="15"])) |> render_click()
      refute render(view) =~ "15 · choose trump"

      {:ok, _ann_view, ann_html} = build_conn() |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      assert ann_html =~ "Me is bagged"
      assert ann_html =~ ~r/id="seat-chip-3".*Me.*Bagged/s

      # The bids held up before the keep: a bagged dealer did not win the bid.
      :sys.replace_state(pid, fn state ->
        %{
          state
          | current_player_id: nil,
            winning_bid: {15, user, :clubs},
            bids: Map.put(state.bids, user, {15, :clubs}),
            bids_placed: 4
        }
      end)

      {:ok, _view, html} = build_conn() |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "You were bagged · 15 ♣"
      {:ok, _view, html} = build_conn() |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      assert html =~ "Me was bagged · 15 ♣"
      refute html =~ "won the bid"
    end

    test "a bid selected but not confirmed does not go in when the clock runs out",
         %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, fn state -> %{state | current_player_id: user} end)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element(~s(button[phx-value-bid-number="20"])) |> render_click()
      view |> element(~s(button[phx-value-bid-suit="clubs"])) |> render_click()

      send(pid, {:idle_timeout, user, :bidding})

      wait_until(fn ->
        MapSet.member?(GameController.get_game_state(pid).auto_play_players, user)
      end)

      events = GameController.get_game_state(pid).events
      refute Enum.any?(events, &(&1["e"] == "bid" and &1["b"] == false))
    end

    test "a non-dealer must outbid", %{conn: conn} do
      user = unique("glt_user_")
      {game_name, pid} = start_game(user)

      :sys.replace_state(pid, fn state ->
        bidder = Enum.find(state.player_ids, &(&1 != user))
        dealer = Enum.find(state.player_ids, &(&1 not in [user, bidder]))

        %{
          state
          | dealing_player_id: dealer,
            current_player_id: user,
            winning_bid: {20, bidder, :hearts},
            bids_placed: 1
        }
      end)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      assert html =~ ~r/phx-value-bid-number="20"[^>]*disabled/
      refute html =~ ~r/phx-value-bid-number="25"[^>]*disabled/

      # Even if the client forges the selection, the view refuses it.
      render_click(view, "set_bid_number", %{"bid-number" => "20"})
      render_click(view, "set_bid_suit", %{"bid-suit" => "clubs"})
      assert render_click(view, "confirm_bid") =~ "Your bid must be higher than the current bid."

      state = GameController.get_game_state(pid)
      assert {20, bidder, :hearts} = state.winning_bid
      assert bidder != user
      assert state.current_player_id == user
    end
  end

  describe "mobile game controls" do
    test "a rejected discard does not falsely lock the player's hand", %{conn: conn} do
      user = unique("mobile_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      render_hook(view, "confirm_discard", %{"cards" => ["not-a-card"]})
      html = render_hook(view, "refresh_hand", %{})
      assert html =~ ~s(data-confirm-discard-clicked="false")
      refute user in GameController.get_game_state(pid).received_discards_from

      [card | _] = GameController.get_game_state(pid).hands[user]
      render_hook(view, "confirm_discard", %{"cards" => [Card.encode(card)]})
      html = render_hook(view, "refresh_hand", %{})
      assert html =~ ~s(data-confirm-discard-clicked="true")
    end

    test "scores and rules have one explicit close path", %{conn: conn} do
      user = unique("mobile_user_")
      {game_name, _} = start_game(user)
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-scores") |> render_click()
      assert has_element?(view, "[role=dialog]", "Scores")
      assert has_element?(view, "#close-score-overlay")
      render_click(view, "close_game_dialog")
      refute has_element?(view, "#game-dialog")
      view |> element("#open-rules") |> render_click()
      assert has_element?(view, ".quick-rules", "Keep")
      view |> element("#close-score-overlay") |> render_click()
      refute has_element?(view, "#game-dialog")
    end

    test "final results respect the bidding team when both teams reach 120", %{conn: conn} do
      user = unique("mobile_user_")
      {game_name, pid} = start_game(user)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: :final_scoring,
            team_scores: %{team1: 130, team2: 120},
            winning_bid: {15, Enum.at(state.player_ids, 1), :hearts},
            team_1_history: List.duplicate("10 (+5)", 30),
            team_2_history: List.duplicate("15 (+10)", 30)
        }
      end)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "Opponents win"
      assert has_element?(view, ".score-history tbody tr:nth-child(30)")
      assert has_element?(view, "button[phx-click=exit_game]", "Back to lobby")
      refute has_element?(view, "#scoring-countdown")
      view |> element("#open-scores") |> render_click()
      refute has_element?(view, "#scoring-countdown")
    end
  end

  describe "table information" do
    test "a pass only goes in on Confirm, and a bid replaces it", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user, dealing_player_id: "nobody"})

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      html = view |> element("#pass-bid-button") |> render_click()
      assert html =~ "Confirm Pass"
      assert GameController.get_game_state(pid).bids_placed == 0

      html = view |> element(~s(button[phx-value-bid-number="20"])) |> render_click()
      assert html =~ "Confirm Bid"

      assert html =~ ~s(aria-pressed="false" disabled id="pass-bid-button") or
               html =~ ~r/id="pass-bid-button"[^>]*aria-pressed="false"/

      view |> element("#pass-bid-button") |> render_click()
      view |> element("#confirm-bid-button") |> render_click()
      wait_until(fn -> GameController.get_game_state(pid).bids[user] == {0, :pass} end)

      html = render(view)
      refute html =~ "Confirm Pass"
    end

    test "under the bid buttons only a half-made bid gets words", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user, dealing_player_id: "nobody"})

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      summary = fn ->
        html = view |> element(".selection-summary") |> render()
        ~r/<[^>]*>/ |> Regex.replace(html, "") |> String.trim()
      end

      assert summary.() == ""
      view |> element("#pass-bid-button") |> render_click()
      assert summary.() == ""
      view |> element(~s(button[phx-value-bid-number="20"])) |> render_click()
      assert summary.() == "20 · choose trump"
      view |> element(~s(button[phx-value-bid-suit="clubs"])) |> render_click()
      assert summary.() == ""
    end

    test "other players' bids show at their seats", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      state = GameController.get_game_state(pid)
      [_me, ann, ben, _cat] = state.player_ids

      :sys.replace_state(pid, fn state ->
        %{state | bids: %{ann => {20, :spades}, ben => {0, :pass}}}
      end)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      # Ann sits to the left, Ben (partner) across.
      assert html =~ ~r/id="seat-chip-1".*Ann.*20.*♠/s
      assert html =~ ~r/id="seat-chip-2".*Ben.*partner.*Pass/s
    end

    test "bidder goes on the bidder's name line once the bid is won", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      [_me, ann, ben, _cat] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, fn state -> %{state | current_player_id: ann} end)
      send(pid, {:player_bid, ann, "20", :spades})
      drive_to_discard(pid)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~s(data-phase="Discard")
      assert html =~ ~r/id="seat-chip-1".*Ann.*· bidder.*id="seat-chip-2"/s
      # Passes, bids and Dealer are not kept once the bidding is over.
      refute html =~ "Pass"
      refute html =~ ~r/seat-note">\s*Dealer/
      # The trick's places and trump are set out before the first card.
      assert html =~ ~s(id="table")
      assert html =~ ~s(id="trump-chip")

      keep =
        GameController.get_game_state(pid).hands[ben] |> Enum.take(5) |> Enum.map(&Card.encode/1)

      send(pid, {:confirm_discard, ben, keep})
      wait_until(fn -> ben in GameController.get_game_state(pid).received_discards_from end)
      # While everyone keeps, a seat shows how many cards it kept.
      assert render(view) =~ ~r/id="seat-chip-2".*Ben.*Kept 5.*id="seat-chip-3"/s

      # In the tricks only bidder stays.
      drive_to_playing(pid)
      html = render(view)
      assert html =~ ~s(data-phase="Playing")
      assert html =~ ~r/id="seat-chip-1".*Ann.*· bidder.*id="seat-chip-2"/s
      refute html =~ "Kept"
    end

    test "a partner who wins the bid reads bidder in place of partner", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      [_me, _ann, ben, _cat] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, fn state -> %{state | current_player_id: ben} end)
      send(pid, {:player_bid, ben, "20", :spades})
      drive_to_discard(pid)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert seat_chip(html, 2) =~ ~r/Ben.*· bidder/s
      refute seat_chip(html, 2) =~ "partner"
    end

    test "Bidder shows above your hand when the bid is yours", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)

      :sys.replace_state(pid, fn state -> %{state | current_player_id: user} end)
      send(pid, {:player_bid, user, "25", :diamonds})
      drive_to_playing(pid)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~r/class="hand-seat".*You.*Bidder/s
      # The top bar has this hand's points; the hand panel does not repeat them.
      refute html =~ "Tricks:"
    end

    test "the hand keeps its height after the last card is played", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)

      :sys.replace_state(pid, fn state -> %{state | hands: Map.put(state.hands, user, [])} end)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "hand-placeholder"
    end

    test "the hand is sorted: trump first, best to worst", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)

      hand = [
        Card.new(2, :clubs),
        Card.new(13, :diamonds),
        Card.new(1, :hearts),
        Card.new(5, :spades),
        Card.new(11, :spades)
      ]

      :sys.replace_state(pid, fn state ->
        %{state | trump: :spades, hands: Map.put(state.hands, user, hand)}
      end)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      order =
        ~r/data-card-value="([^"]+)"/
        |> Regex.scan(html, capture: :all_but_first)
        |> List.flatten()

      # 5 and J of trump, then the ace of hearts (always trump), then the
      # other suits alternating colour.
      assert order == ["5_spades", "11_spades", "1_hearts", "2_clubs", "13_diamonds"]

      # Trump is a chip on the table: the suit and the word, no bid and no
      # bidder. The hand's order is the only thing that sets its trump
      # cards apart.
      assert html =~
               ~r/id="trump-chip"[^>]*>\s*<span class="trump-chip-suit"[^>]*>♠<\/span>\s*<span class="trump-chip-label">Trump/

      refute html =~ "trump-chip-bid"

      refute html =~ ~s(class="trump-chip red-suit")
      refute html =~ "trump-card"
    end

    test "no trump is shown before it is named", %{conn: conn} do
      user = unique("info_user_")
      {game_name, _pid} = start_game(user)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~s(data-phase="Bidding")
      refute html =~ "trump-chip"
    end

    test "a seat taken by a bot says so and offers to resume", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([user])})

      # The first render: joining the table again hands the seat back.
      html = conn |> anon_conn(user) |> get(~p"/game/#{game_name}") |> html_response(200)
      assert html =~ "Bot playing · Tap to resume"
      assert html =~ ~s(data-auto-playing="true")
      assert html =~ ~r/id="resume-control-overlay"[^>]*>Resume playing</
      refute html =~ ~s(id="play-card-button")
    end

    test "on your turn the countdown knows when a bot takes over", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      [ms] = Regex.run(~r/data-ms-left="(\d+)"/, html, capture: :all_but_first)
      assert String.to_integer(ms) in 1..GameController.timing(:idle_timeout)
    end

    test "the turn line's edge knows the whole turn, and shows only on your turn", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      edge = ~r/<span[^>]*id="turn-edge"[^>]*>/
      total = GameController.timing(:idle_timeout)

      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      [mine] = Regex.run(edge, html)
      assert mine =~ ~s(data-ms-total="#{total}")
      [ms] = Regex.run(~r/data-ms-left="(\d+)"/, mine, capture: :all_but_first)
      assert String.to_integer(ms) in 1..total

      [_me, ann | _] = GameController.get_game_state(pid).player_ids
      :sys.replace_state(pid, &%{&1 | current_player_id: ann})
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      [theirs] = Regex.run(edge, html)
      refute theirs =~ "data-ms-left"
    end

    test "a finished trick names and marks its winner", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      state = GameController.get_game_state(pid)
      [_me, ann | _] = state.player_ids
      card = Card.new(5, :hearts)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | current_player_id: nil,
            played_cards: [%{player_id: ann, card: card}],
            trick_winning_cards: [%{player_id: ann, card: card}]
        }
      end)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "Ann won the trick"
      assert html =~ "trick-done"
      assert html =~ ~r/id="seat-1"[^>]*trick-winner/
      # Ann's 5 of hearts is the high trump: her trick and the high card.
      assert html =~ ~r/This hand: your team 0, opponents 10\. [^"]*High card 5 of Hearts, theirs/
    end

    test "a private table left waiting sends its players to one shared lobby", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      rematch_id = Ecto.UUID.generate()
      send(pid, {:private_table, rematch_id, "abcd1234"})

      # The game log records where the table came from and where it went.
      attrs = pid |> :sys.get_state() |> GameEvents.finalize(:normal)
      assert attrs.queue == "private"
      assert attrs.lobby == "abcd1234"
      assert {:ok, document} = GameEvents.decode(attrs.events)
      assert document["rematch_lobby"] == String.slice(rematch_id, 0, 8)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: :final_scoring,
            team_scores: %{team1: 125, team2: 40},
            team_1_history: ["125 +25"],
            team_2_history: ["40 -20"]
        }
      end)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "Your team wins!"
      assert html =~ "−20"

      # Nobody started a next game before the table gave up waiting.
      send(pid, :terminate_game)
      assert_redirect(view, "/play/private/#{rematch_id}")
      assert PrivateQueueManager.queue_exists?(rematch_id)
    end

    test "a table with a code gathers again under its code", %{conn: conn} do
      user = unique("info_user_")
      {game_name, pid} = start_game(user)
      code = TableCodes.fresh()
      send(pid, {:private_table, Ecto.UUID.generate(), code, %{id: code}})

      attrs = pid |> :sys.get_state() |> GameEvents.finalize(:normal)
      assert {:ok, document} = GameEvents.decode(attrs.events)
      assert document["rematch_lobby"] == code

      :sys.replace_state(
        pid,
        &%{&1 | phase: :final_scoring, team_scores: %{team1: 125, team2: 40}}
      )

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # The lobby its players land in is the one its code opens: a friend
      # they read the code to finds them there.
      send(pid, :terminate_game)
      assert_redirect(view, "/play/#{code}")
      assert PrivateQueueManager.queue_exists?(code)
    end

    test "a player who left the table is not sent to the lobby its players gather in",
         %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      rematch_id = Ecto.UUID.generate()
      send(pid, {:private_table, rematch_id, "abcd1234"})

      :sys.replace_state(
        pid,
        &%{&1 | phase: :final_scoring, team_scores: %{team1: 125, team2: 40}}
      )

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # They abandoned from another page; this one is still open.
      {:ok, state} = GameController.get_player_view(pid, user)
      send(view.pid, {:update_state, %{state | abandoned: true}})
      send(view.pid, {:game_end, game_name})

      assert_redirect(view, "/play")
      refute PrivateQueueManager.queue_exists?(rematch_id)
    end

    test "a public game's final scores stay up when it closes, and come back later", %{conn: conn} do
      user = unique("public_user_")
      {game_name, pid} = start_game(user)

      # Two hands: ours for 25, then the one that ends it.
      :sys.replace_state(pid, fn state ->
        [_, bidder | _] = state.player_ids

        state
        |> GameEvents.log("bid", %{p: 1, v: 20, s: :hearts, b: false})
        |> GameEvents.log("score", %{hand: 1, d1: 25, d2: -20, t1: 25, t2: -20, win: nil})
        |> GameEvents.log("score", %{hand: 2, d1: 95, d2: 0, t1: 120, t2: -20, win: :team1})
        |> Map.merge(%{
          phase: :final_scoring,
          winning_team: :team1,
          winning_bid: {20, bidder, :hearts},
          team_scores: %{team1: 120, team2: -20},
          team_1_history: ["25 +25", "120 +95"],
          team_2_history: ["-20 -20", "-20 0"]
        })
      end)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      sheet = view |> element(".score-sheet") |> render()

      ref = Process.monitor(pid)
      send(pid, :terminate_game)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert render(view) =~ "Your team wins!"
      assert view |> element(".score-sheet") |> render() == sheet
      refute has_element?(view, "#scoring-countdown")
      # Nobody is at the table, and the page does not follow the player on.
      assert Website45sV3Web.Presence.list(game_name) == %{}

      Phoenix.PubSub.broadcast(
        Website45sV3.PubSub,
        "user:#{user}",
        {:redirect, "/game/their_next_game"}
      )

      assert render_click(view, "refresh_hand") =~ "Your team wins!"

      {:ok, later, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "Your team wins!"
      assert later |> element(".score-sheet") |> render() == sheet
      refute has_element?(later, "#scoring-countdown")
      later |> element("#open-scores") |> render_click()
      later |> element("#open-rules") |> render_click()
      assert has_element?(later, "#game-dialog")

      for page <- [view, later] do
        page |> element("button[phx-click=exit_game]", "Back to lobby") |> render_click()
        assert_redirect(page, "/play")
      end

      # Not for anyone who did not play it.
      assert {:error, {:redirect, %{to: "/play"}}} =
               conn |> anon_conn(unique("stranger_")) |> live(~p"/game/#{game_name}")
    end

    test "a private table plays its next game with the same seats", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234"})

      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: :final_scoring,
            winning_team: :team2,
            tally: %{team1: 1, team2: 2},
            team_scores: %{team1: 40, team2: 125},
            team_1_history: ["40 -20"],
            team_2_history: ["125 +25"]
        }
      end)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "Opponents win"
      # Games won at this table, the player's team first.
      assert view |> element(".table-tally") |> render() =~ ~r/Games.*>1<.*>2</s
      refute has_element?(view, "#play-again-button")
      refute has_element?(view, "#scoring-countdown")

      view |> element("#next-game-button") |> render_click()
      {path, _flash} = assert_redirect(view)
      assert "/game/" <> next = path
      assert next != game_name
      [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, next)
      on_exit(fn -> if Process.alive?(next_pid), do: Process.exit(next_pid, :kill) end)

      # A page still open on the finished game follows its player there.
      assert {:error, {:redirect, %{to: ^path}}} =
               conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      {:ok, view, _html} = conn |> anon_conn(user) |> live(path)
      view |> element("#open-scores") |> render_click()
      assert view |> element(".table-tally") |> render() =~ ~r/Games.*>1<.*>2</s
      refute has_element?(view, "#next-game-button")
    end

    test "a newcomer who takes a seat at a finished table is at it for everyone",
         %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid, %{id: Ecto.UUID.generate()})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # Cat left the table; Mary opened its link and took the seat.
      cat = Enum.at(GameController.get_game_state(pid).player_ids, 3)
      send(pid, {:abandon_game, cat})
      {:ok, ^game_name} = GameController.take_seat(pid, 3, {"Mary", unique("late_")})

      assert has_element?(view, ".next-pairs", "Mary")
      refute render(view) =~ "Cat"
    end

    test "the swap button is offered only at a private table waiting for its next game",
         %{conn: conn} do
      user = unique("table_user_")

      # A public game's final scores.
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      refute has_element?(view, "#swap-partners")

      # A private table still playing.
      stop_game(pid, user)
      {game_name, pid} = start_game(user)
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{}})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      refute has_element?(view, "#swap-partners")

      # Once it has finished: between the pairs, and no way back to the
      # lobby but the logo.
      finish_private_table(pid)
      GameController.get_game_state(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert has_element?(view, "#swap-partners[aria-label='Change partners']")
      assert has_element?(view, ".final-actions #next-game-button")
      refute has_element?(view, "button[phx-click=exit_game]")

      # The slot drains: no next game here, so no partners for it.
      wait_until(fn -> user in GameController.get_game_state(pid).active_players end)
      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(pid, :slot_draining)
      GameController.get_game_state(pid)

      refute has_element?(view, "#swap-partners")
    end

    test "each tap of the swap button is the next pairing, on every page at the table",
         %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      ann = Enum.at(GameController.get_game_state(pid).player_ids, 1)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, ann_view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      wait_until(fn -> ann in GameController.get_game_state(pid).active_players end)

      # With Ben; a tap pairs the player with Cat, and only the player moves.
      assert has_element?(view, ".next-pairs .seat-pair:first-child", "Ben")
      view |> element("#swap-partners") |> render_click()
      GameController.get_game_state(pid)
      assert has_element?(view, ".next-pairs .seat-pair:first-child", "Cat")
      # As in the lobby, the names just change: no notice of who did it.
      assert has_element?(ann_view, ".next-pairs .seat-pair:first-child", "Ben")
      refute render(ann_view) =~ "changed partners"

      # A change of partners takes back no Next game tapped before it.
      ann_view |> element("#next-game-button") |> render_click()
      GameController.get_game_state(pid)
      assert has_element?(ann_view, "#next-game-button[aria-pressed=true]", "Ready")
      assert has_element?(view, ".next-pairs .player-card-ready", "Ann")

      # The next tap pairs the player with Ann, the third with Ben again.
      view |> element("#swap-partners") |> render_click()
      GameController.get_game_state(pid)
      assert has_element?(view, ".next-pairs .seat-pair:first-child", "Ann")
      assert has_element?(ann_view, "#next-game-button[aria-pressed=true]", "Ready")
      assert has_element?(view, ".next-pairs .player-card-ready", "Ann")
      view |> element("#swap-partners") |> render_click()
      GameController.get_game_state(pid)
      assert has_element?(view, ".next-pairs .seat-pair:first-child", "Ben")

      events =
        Website45sV3.Repo.all(
          from(e in Website45sV3.Analytics.SiteEvent,
            where: e.player_id == ^user,
            select: e.name
          )
        )

      assert "partners_changed" in events

      # The next game starts once both pages at the table have tapped.
      view |> element("#next-game-button") |> render_click()
      {"/game/" <> next, _flash} = assert_redirect(view)
      on_exit(fn -> kill_game(next) end)
    end

    test "trading places is limited like moving seats in the lobby", %{conn: conn} do
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)
      RateLimiter.reset()

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :seats, max_player: 1)
      )

      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      render_click(view, "swap_seat", %{"position" => "1"})
      render_click(view, "swap_seat", %{"position" => "3"})
      render_click(view, "swap_seat", %{"position" => "nope"})
      assert GameController.get_game_state(pid).next_order == [1, 0, 2, 3]
    end

    test "a private table's Scores title has the table's code, and no link to copy", %{conn: conn} do
      user = unique("table_user_")
      code = "KWPX"

      # While its game is played, and at its final scores.
      {game_name, pid} = start_game(user)
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{id: code}})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-scores") |> render_click()
      assert view |> element("#game-dialog-title") |> render() =~ "Scores"
      assert has_element?(view, "#game-dialog-title #table-code", "· KWPX")
      refute has_element?(view, "#copy-table-link")
      refute render(view) =~ "Copy table link"

      finish_private_table(pid, %{id: code})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-scores") |> render_click()
      assert has_element?(view, "#game-dialog-title #table-code", "· KWPX")

      # Help's title has none; its Table part gives the code.
      view |> element("#open-rules") |> render_click()
      refute has_element?(view, "#table-code")

      # Not at a public game.
      stop_game(pid, user)
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-scores") |> render_click()
      refute has_element?(view, "#table-code")
    end

    test "the score sheet's columns have no visible Score label", %{conn: conn} do
      user = unique("table_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-scores") |> render_click()

      assert has_element?(view, "#game-dialog .score-cols th .sr-only", "Score")
      refute view |> element("#game-dialog .score-cols") |> render() =~ ~r{<th[^>]*>\s*Score}
    end

    test "a draining slot's table code is not offered", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid, %{id: "KWPX"})
      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-scores") |> render_click()
      assert has_element?(view, "#game-dialog")
      refute has_element?(view, "#table-code")
    end

    test "Next game tapped just after another player's goes to the next game", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # The table has moved on and the old game is gone; the redirect to the
      # next one has not reached this page yet.
      stop_game(pid, user)
      wait_until(fn -> Registry.lookup(Website45sV3.Registry, game_name) == [] end)
      {next, _next_pid} = start_game(user)

      render_click(view, "next_game")
      assert {path, flash} = assert_redirect(view)
      assert path == "/game/#{next}"
      assert flash == %{}
    end

    @tag :capture_log
    test "a Next game that cannot start says so and leaves the button", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      # One player in two seats: no game starts with that.
      :sys.replace_state(pid, &%{&1 | next_order: [0, 0, 1, 2]})
      render_click(view, "next_game")

      wait_until(fn -> render(view) =~ "Could not start the next game. Try again." end)
      assert has_element?(view, "#next-game-button")
      assert Process.alive?(pid)
    end

    test "the Games tally puts the player's own team first on team 2", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      ann = Enum.at(GameController.get_game_state(pid).player_ids, 1)

      {:ok, view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")

      assert view |> element(".table-tally") |> render() =~
               "Games: You <strong>2</strong> · Them <strong>1</strong>"
    end

    test "Play again after a game against bots deals the same seats at once", %{conn: conn} do
      user = unique("again_user_")
      {game_name, pid, players} = start_bots_game(user)
      finish_public_game(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      assert has_element?(view, "#play-again-button + button[phx-click=exit_game]")
      assert has_element?(view, "#play-again-button svg")
      refute has_element?(view, ".final-actions-shared")
      refute has_element?(view, "#next-pairs")

      view |> element("#play-again-button") |> render_click()
      {"/game/" <> next, _flash} = assert_redirect(view)
      on_exit(fn -> kill_game(next) end)
      [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, next)
      state = GameController.get_game_state(next_pid)
      assert next != game_name
      assert Enum.map(state.player_ids, &{state.player_map[&1], &1}) == players
      assert %{queue: "public", rematch_id: nil, phase: :bidding} = state
      assert ActiveGames.find_game(user) == next

      assert [%{data: %{"queue" => "public"}}] =
               Website45sV3.Repo.all(
                 from(e in Website45sV3.Analytics.SiteEvent,
                   where: e.player_id == ^user and e.name == "next_game"
                 )
               )
    end

    test "Play again against bots still works once the game has closed", %{conn: conn} do
      user = unique("again_user_")
      {game_name, pid, _players} = start_bots_game(user)
      finish_public_game(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      ref = Process.monitor(pid)
      send(pid, :terminate_game)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      view |> element("#play-again-button") |> render_click()
      assert_redirect(view, "/play?start=again")
    end

    test "Play again against bots goes to the live slot from one being replaced", %{conn: conn} do
      user = unique("again_user_")
      {game_name, pid, _players} = start_bots_game(user)
      finish_public_game(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(pid, :slot_draining)
      GameController.get_game_state(pid)

      view |> element("#play-again-button") |> render_click()
      assert_redirect(view, "/play?start=again")
      assert ActiveGames.find_game(user) == nil
    end

    test "Play again waits for the other people in a public game, or starts with bots",
         %{conn: conn} do
      user = unique("again_user_")
      {game_name, pid} = start_game(user)
      finish_public_game(pid)
      [_, ann, ben, cat] = GameController.get_game_state(pid).player_ids
      for id <- [ben, cat], do: send(pid, {:abandon_game, id})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, ann_view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      wait_until(fn -> ann in GameController.get_game_state(pid).active_players end)

      assert has_element?(view, ".final-actions-shared > #play-again-button", "Play again")
      view |> element("#play-again-button") |> render_click()
      assert has_element?(view, "#play-again-button[aria-pressed=true]", "Ready 3/4 ✓")
      assert has_element?(ann_view, ".next-pairs .player-card-ready", "Me")
      refute has_element?(ann_view, "#swap-partners")

      view |> element("#start-now-button", "Start with bot for Ann →") |> render_click()
      {"/game/" <> next, _flash} = assert_redirect(view)
      on_exit(fn -> kill_game(next) end)
      [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, next)
      state = GameController.get_game_state(next_pid)
      assert [^user, ^ann, "bot_" <> _, "bot_" <> _] = state.player_ids
      assert MapSet.member?(state.auto_play_players, ann)

      # Ann can still join it, or leave it for good.
      assert has_element?(ann_view, "#play-again-button", "Join game →")
      ann_view |> element("button[phx-click=exit_game]") |> render_click()
      assert_redirect(ann_view, "/play")
      assert MapSet.member?(GameController.get_game_state(next_pid).abandoned_players, ann)
      assert ActiveGames.find_game(ann) == nil
    end

    test "a public game starts again once everyone there has tapped Play again", %{conn: conn} do
      user = unique("again_user_")
      {game_name, pid} = start_game(user)
      finish_public_game(pid)
      [_, ann, ben, cat] = GameController.get_game_state(pid).player_ids
      for id <- [ben, cat], do: send(pid, {:abandon_game, id})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, ann_view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      wait_until(fn -> ann in GameController.get_game_state(pid).active_players end)

      view |> element("#play-again-button") |> render_click()
      ann_view |> element("#play-again-button") |> render_click()
      {"/game/" <> next = path, _flash} = assert_redirect(view)
      on_exit(fn -> kill_game(next) end)
      assert_redirect(ann_view, path)
    end

    test "a public game more than one person played cannot be played again once closed",
         %{conn: conn} do
      user = unique("again_user_")
      {game_name, pid} = start_game(user)
      finish_public_game(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert has_element?(view, "#play-again-button")
      ref = Process.monitor(pid)
      send(pid, :terminate_game)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
      refute has_element?(view, "#play-again-button")
      assert has_element?(view, "button[phx-click=exit_game]", "Back to lobby")
    end

    test "a public game's final scores have no Next game and no Games tally", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)

      :sys.replace_state(pid, fn state ->
        %{state | phase: :final_scoring, winning_team: :team1, tally: %{team1: 1, team2: 0}}
      end)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      assert has_element?(view, "button[phx-click=exit_game]", "Back to lobby")
      refute has_element?(view, "#next-game-button")
      refute has_element?(view, ".table-tally")
    end

    test "every page at the table follows to the next game", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      ann = Enum.at(GameController.get_game_state(pid).player_ids, 1)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, second_tab, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, ann_view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      wait_until(fn -> ann in GameController.get_game_state(pid).active_players end)

      # One tap is not enough while Ann's page is at the table, and a
      # second takes it back.
      view |> element("#next-game-button") |> render_click()
      GameController.get_game_state(pid)
      assert has_element?(second_tab, "#next-game-button[aria-pressed=true]")
      view |> element("#next-game-button") |> render_click()
      GameController.get_game_state(pid)
      assert has_element?(second_tab, "#next-game-button[aria-pressed=false]")

      view |> element("#next-game-button") |> render_click()
      ann_view |> element("#next-game-button") |> render_click()
      {"/game/" <> next = path, _flash} = assert_redirect(view)
      on_exit(fn -> kill_game(next) end)

      assert {^path, _flash} = assert_redirect(second_tab)
      assert {^path, _flash} = assert_redirect(ann_view)
    end

    test "a ready player starts the next game with bots for the players who have not tapped",
         %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      ann = Enum.at(GameController.get_game_state(pid).player_ids, 1)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, ann_view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      wait_until(fn -> ann in GameController.get_game_state(pid).active_players end)

      # The button counts the table's ready seats, and the offer is there.
      assert has_element?(view, "#next-game-button", "Ready for next game")
      view |> element("#next-game-button") |> render_click()
      assert has_element?(view, "#next-game-button", "Ready 1/4 ✓")
      assert has_element?(view, "#start-now-button", "Start with bots for Ann, Ben, Cat →")
      refute has_element?(ann_view, "#start-now-button")

      view |> element("#start-now-button") |> render_click()
      {"/game/" <> next = path, _flash} = assert_redirect(view)
      on_exit(fn -> kill_game(next) end)

      # Ann's page keeps the final scores, with the game in progress to join.
      [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, next)
      assert has_element?(ann_view, "#next-game-button", "Join game in progress →")
      assert has_element?(ann_view, "#swap-partners[disabled]")
      refute render(ann_view) =~ "Bot playing"
      assert MapSet.member?(GameController.get_game_state(next_pid).auto_play_players, ann)

      # Joining takes her seat back from the bot.
      ann_view |> element("#next-game-button") |> render_click()
      assert {^path, _flash} = assert_redirect(ann_view)
      refute MapSet.member?(GameController.get_game_state(next_pid).auto_play_players, ann)
    end

    test "Back to lobby tapped as the next game starts gives up the seat in it", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      ann = Enum.at(GameController.get_game_state(pid).player_ids, 1)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {:ok, _ann_view, _html} = conn |> anon_conn(ann) |> live(~p"/game/#{game_name}")
      wait_until(fn -> ann in GameController.get_game_state(pid).active_players end)
      view |> element("#next-game-button") |> render_click()

      # The page's leave reaches the game just behind Ann's Next game, the
      # last one the table waits for: the game moves the table on and stops
      # without answering it.
      ref = Process.monitor(pid)
      :sys.suspend(pid)
      send(pid, {:next_game, ann})
      tap = Task.async(fn -> render_click(view, "exit_game") end)
      wait_until(fn -> leave_queued?(pid, user) end)
      :sys.resume(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert {:error, {:redirect, _}} = Task.await(tap)
      next = ActiveGames.find_game(ann)
      on_exit(fn -> kill_game(next) end)

      [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, next)
      assert MapSet.member?(GameController.get_game_state(next_pid).abandoned_players, user)
      assert ActiveGames.find_game(user) == nil
    end

    test "a slot draining under a waiting table offers Play again and counts down",
         %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)
      finish_private_table(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert has_element?(view, "#next-game-button")
      wait_until(fn -> user in GameController.get_game_state(pid).active_players end)

      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(pid, :slot_draining)
      GameController.get_game_state(pid)

      refute has_element?(view, "#next-game-button")
      assert has_element?(view, "#play-again-button")
      assert has_element?(view, "#scoring-countdown")
    end

    test "a seat a bot took is not shown as Bot playing at the final scores", %{conn: conn} do
      user = unique("table_user_")
      {game_name, pid} = start_game(user)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: :final_scoring,
            winning_team: :team1,
            auto_play_players: MapSet.new([user])
        }
      end)

      # The first render: joining the table would hand the seat back.
      html = conn |> anon_conn(user) |> get(~p"/game/#{game_name}") |> html_response(200)
      assert html =~ ~s(data-auto-playing="false")
      refute html =~ "Bot playing"
    end

    test "a crash of another game does not take a player from this one", %{conn: conn} do
      user = unique("table_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      send(view.pid, {:game_crash, "a_game_they_left", :boom})

      assert render(view) =~ ~s(data-phase="Bidding")
    end

    test "a crash of the player's own game sends them to the lobby", %{conn: conn} do
      user = unique("table_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      send(view.pid, {:game_crash, game_name, :boom})

      assert_redirect(view, "/play")
    end

    test "the end of another game does not take a player from this one", %{conn: conn} do
      user = unique("table_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      send(view.pid, {:game_end, "a_game_they_left"})
      assert render(view) =~ "game-container"
    end
  end

  describe "your turn and won hands" do
    # Ends a hand with `bid` won by the seat at `bidder` (0 is the viewer,
    # 2 their partner) and these histories; team 1 is the viewer's team.
    defp end_hand(pid, phase, bidder, bid, mine, theirs, scores \\ %{team1: 0, team2: 0}) do
      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: phase,
            current_player_id: nil,
            winning_bid: {bid, Enum.at(state.player_ids, bidder), :hearts},
            team_1_history: mine,
            team_2_history: theirs,
            team_scores: scores
        }
      end)
    end

    # What a seated view gets when the game process broadcasts.
    defp push_state(view, pid, user) do
      {:ok, state} = GameController.get_player_view(pid, user)
      send(view.pid, {:update_state, state})
      render(view)
    end

    defp turn_line(html), do: hd(Regex.run(~r/<div[^>]*id="turn-line"[^>]*>/, html))

    defp scoring_panel(html) do
      case Regex.run(~r/<div[^>]*class="scoring-panel"[^>]*>/, html) do
        [tag] -> tag
        nil -> nil
      end
    end

    test "the turn line is marked only while the seat is yours to act on", %{conn: conn} do
      user = unique("turn_user_")
      {game_name, pid} = start_game(user)
      [_me, ann | _] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert turn_line(html) =~ ~s(data-your-turn="true")
      assert turn_line(html) =~ ~s(phx-hook="TurnAttention")

      :sys.replace_state(pid, &%{&1 | current_player_id: ann})
      assert push_state(view, pid, user) |> turn_line() =~ ~s(data-your-turn="false")

      # A bot holding the seat is not the player's turn, even when it is.
      :sys.replace_state(
        pid,
        &%{&1 | current_player_id: user, auto_play_players: MapSet.new([user])}
      )

      html = push_state(view, pid, user)
      assert turn_line(html) =~ ~s(data-your-turn="false")
      assert html =~ "Bot playing · Tap to resume"
    end

    test "everyone keeps at once, so the keep is your turn until you confirm", %{conn: conn} do
      user = unique("turn_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert turn_line(html) =~ ~s(data-your-turn="true")

      keep =
        GameController.get_game_state(pid).hands[user] |> Enum.take(5) |> Enum.map(&Card.encode/1)

      render_hook(view, "confirm_discard", %{"cards" => keep})
      html = render_hook(view, "refresh_hand", %{})
      assert turn_line(html) =~ ~s(data-your-turn="false")
    end

    test "a hand your team bid and made is won; bid and set is lost", %{conn: conn} do
      user = unique("score_user_")
      {game_name, pid} = start_game(user)

      end_hand(pid, :scoring, 2, 20, ["25 +25"], ["5 +5"])
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert scoring_panel(html) =~ ~s(data-hand-result="won")

      end_hand(pid, :scoring, 0, 25, ["-25 -25"], ["15 +15"])
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert scoring_panel(html) =~ ~s(data-hand-result="lost")
    end

    test "setting the other team's bid is a win; letting them make it is not", %{conn: conn} do
      user = unique("score_user_")
      {game_name, pid} = start_game(user)

      end_hand(pid, :scoring, 1, 30, ["15 +15"], ["-30 -30"])
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert scoring_panel(html) =~ ~s(data-hand-result="won")

      end_hand(pid, :scoring, 3, 15, ["10 +10"], ["15 +15"])
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert scoring_panel(html) =~ ~s(data-hand-result="lost")
    end

    test "the results say what the bidders bid and what they made", %{conn: conn} do
      user = unique("score_user_")
      {game_name, pid} = start_game(user)
      bot3 = Enum.at(GameController.get_game_state(pid).player_ids, 3)
      name = GameController.get_game_state(pid).player_map[bot3]

      end_hand(pid, :scoring, 3, 20, ["10 +10"], ["-20 -20"])
      :sys.replace_state(pid, &%{&1 | round_scores: %{team1: 10, team2: 15}})
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~r/id="hand-bid".*#{name}.*bid 20.*, made 15/s

      end_hand(pid, :scoring, 0, 15, ["20 +20"], ["5 +5"])
      :sys.replace_state(pid, &%{&1 | round_scores: %{team1: 20, team2: 10}})
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~r/id="hand-bid".*You.*bid 15.*, made 20/s
    end

    test "a won hand is celebrated once, when the view sees the hand end", %{conn: conn} do
      user = unique("score_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      end_hand(pid, :scoring, 0, 20, ["35 +35"], ["-5 -5"])
      html = push_state(view, pid, user)
      panel = scoring_panel(html)
      assert panel =~ ~s(id="scoring-panel")
      assert panel =~ ~s(phx-hook="Celebrate")
      assert panel =~ ~s(data-celebrate="hand")
      assert panel =~ ~s(data-hand="1")

      # The bid is the line under the headline; the sheet has no hand column.
      assert html =~
               ~r/id="hand-bid"[^>]*>\s*<span class="facts-name">You<\/span><span>bid 20<\/span>/

      # The hand's points are on the sheet only, not on a line above it.
      assert html =~ ~r/class="turn-line turn-line-empty"/
      refute html =~ "You +35"

      refute html =~ "score-hand-col"
      refute html =~ ~r/<th[^>]*>Hand</

      # Later broadcasts in the same scores keep it; the browser plays it once.
      assert push_state(view, pid, user) |> scoring_panel() =~ ~s(data-celebrate="hand")

      # The Scores dialog shows the same table, with nothing to celebrate.
      html = view |> element("#open-scores") |> render_click()
      assert length(Regex.scan(~r/data-celebrate=/, html)) == 1
      assert length(Regex.scan(~r/phx-hook="Celebrate"/, html)) == 1

      # Reloading or reconnecting into the scores does not celebrate again.
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert scoring_panel(html) =~ ~s(data-hand-result="won")
      refute html =~ "data-celebrate"
    end

    test "a lost hand is not celebrated", %{conn: conn} do
      user = unique("score_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      end_hand(pid, :scoring, 1, 20, ["5 +5"], ["25 +25"])
      html = push_state(view, pid, user)
      assert scoring_panel(html) =~ ~s(data-hand-result="lost")
      refute html =~ "data-celebrate"
    end

    test "winning the game gets the big celebration; losing it gets none", %{conn: conn} do
      user = unique("score_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      end_hand(pid, :final_scoring, 0, 25, ["125 +30"], ["60 +5"], %{team1: 125, team2: 60})
      html = push_state(view, pid, user)
      assert html =~ "Your team wins!"
      panel = scoring_panel(html)
      assert panel =~ ~s(data-game-result="won")
      assert panel =~ ~s(data-celebrate="game")

      # The last hand was theirs to lose, but the game is the opponents'.
      user = unique("score_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      end_hand(pid, :final_scoring, 1, 30, ["100 +10"], ["120 +30"], %{team1: 100, team2: 120})
      html = push_state(view, pid, user)
      assert html =~ "Opponents win"
      assert scoring_panel(html) =~ ~s(data-game-result="lost")
      refute html =~ "data-celebrate"
    end
  end

  describe "top bar, kept cards and pausing" do
    # The bots of a solo table wait for the test to move them.
    defp hold_bots do
      previous = Application.get_env(:website_45s_v3, :game_timings, [])

      Application.put_env(
        :website_45s_v3,
        :game_timings,
        Keyword.merge(previous, bot_move_delay: 60_000)
      )

      on_exit(fn -> Application.put_env(:website_45s_v3, :game_timings, previous) end)
    end

    # `user_id` first, then `humans` more people, the rest bots.
    defp start_solo_game(user_id, humans \\ 0) do
      hold_bots()
      n = System.unique_integer([:positive])
      game_name = "glt_solo_#{n}"

      others =
        for {name, i} <- Enum.with_index(["Ann", "Ben", "Cat"]) do
          {name, if(i < humans, do: "glt_#{n}_#{i}", else: "bot_#{n}_#{i}")}
        end

      {:ok, pid} = GameSupervisor.start_game(game_name, [{"Me", user_id} | others])
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      {game_name, pid}
    end

    defp score_bar(html), do: hd(Regex.run(~r/<div[^>]*id="game-score".*?<\/div>/s, html))

    # A seat in the row above the table, by the player's name.
    defp seat_of(html, name) do
      html
      |> String.split(~s(id="seat-chip-))
      |> Enum.find(&(&1 =~ ~s(title="#{name}")))
    end

    # The line over your own hand.
    defp my_seat(html), do: hd(Regex.run(~r/<p class="hand-seat">.*?<\/p>/s, html))

    defp seat_chip(html, position) do
      hd(Regex.run(~r/id="seat-chip-#{position}".*?<\/div>/s, html))
    end

    # A place on the table, up to the next one (or trump, after the last).
    defp slot(html, position) do
      hd(Regex.run(~r/id="seat-#{position}".*?(?=id="seat-\d"|id="trump-chip")/s, html))
    end

    defp paused?(html), do: html =~ ~s(data-paused="true")

    # The words on the bar over a paused table, without its clock.
    defp pause_bar(html) do
      [bar] = Regex.run(~r{<button id="pause-bar".*?</button>}s, html)

      bar
      |> String.replace(~r{<[^>]*>}, " ")
      |> String.replace(~r/\d+:\d\d/, "")
      |> String.split()
      |> Enum.join(" ")
    end

    test "the top bar has the totals outside play and this hand's points during it",
         %{conn: conn} do
      user = unique("bar_user_")
      {game_name, pid} = start_game(user)
      [_me, ann, ben, _cat] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, fn state ->
        %{
          state
          | team_scores: %{team1: 35, team2: 40},
            team_1_history: ["35 +35"],
            team_2_history: ["40 +40"]
        }
      end)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      bar = score_bar(html)
      assert bar =~ ~s(aria-label="Game: your team 35, opponents 40")
      assert bar =~ ~r/You\s*<strong>35<\/strong>.*Them\s*<strong>40<\/strong>/s
      refute bar =~ "score-hand"
      refute bar =~ "High"

      # Bidding and the keep still show the totals.
      drive_to_discard(pid)
      assert push_state(view, pid, user) |> score_bar() =~ "Game: your team 35"

      # In play, before any trump: this hand's points, the bidders' out of
      # their bid, no high card.
      drive_to_playing(pid)
      :sys.replace_state(pid, fn state -> %{state | winning_bid: {20, ann, :hearts}} end)
      bar = view |> push_state(pid, user) |> score_bar()
      assert bar =~ ~s(aria-label="This hand: your team 0, opponents 0. Opponents bid 20")
      assert bar =~ ~s(class="game-score score-hand")
      refute bar =~ "score-tag"

      assert bar =~
               ~r/You\s*<strong>0<\/strong>.*Them\s*<strong>0\/20<\/strong>/s

      refute bar =~ "High"

      # Trump is hearts. Ben (partner) took a trick with a club; Ann has
      # the high trump on the table: 5 each.
      :sys.replace_state(pid, fn state ->
        %{
          state
          | trump: :hearts,
            trick_winning_cards: [%{player_id: ben, card: Card.new(13, :clubs)}],
            played_cards: [%{player_id: ann, card: Card.new(2, :hearts)}]
        }
      end)

      html = push_state(view, pid, user)
      bar = score_bar(html)

      assert bar =~
               "This hand: your team 5, opponents 5. Opponents bid 20. High card 2 of Hearts, theirs"

      # The star is under the name of whoever played it.
      assert seat_of(html, "Ann") =~ "seat-high"
      refute my_seat(html) =~ "seat-high"

      assert bar =~
               ~r/You\s*<strong>5<\/strong>.*Them\s*<strong>5\/20<\/strong>/s

      assert bar =~ ~r/id="high-card"[^>]*>\s*High\s*<strong class="suit-red">\s*2♥\s*</

      # The jack beats it, and the 5 goes to this side as it lands.
      :sys.replace_state(pid, fn state ->
        played = state.played_cards ++ [%{player_id: user, card: Card.new(11, :hearts)}]
        %{state | played_cards: played}
      end)

      html = push_state(view, pid, user)
      bar = score_bar(html)
      assert bar =~ "your team 10, opponents 0. Opponents bid 20. High card Jack of Hearts, yours"
      assert my_seat(html) =~ ~r/class="seat-high">.*★.*High card/s
      refute seat_of(html, "Ann") =~ "seat-high"
      assert bar =~ ~r/<strong class="suit-red">\s*J♥\s*</

      # A black trump is not red.
      :sys.replace_state(pid, fn state ->
        %{state | trump: :spades, played_cards: [%{player_id: ann, card: Card.new(10, :spades)}]}
      end)

      bar = view |> push_state(pid, user) |> score_bar()
      assert bar =~ ~r/<strong[^>]*>\s*10♠\s*</
      refute bar =~ "suit-red"

      # Scores keeps the totals: the latest hand's row.
      html = view |> element("#open-scores") |> render_click()

      assert html =~
               ~r/<td class="score-you score-total">\s*35\s*</

      # The hand's results: the totals again.
      end_hand(pid, :scoring, 1, 20, ["40 0"], ["60 +20"], %{team1: 40, team2: 60})
      html = push_state(view, pid, user)
      bar = score_bar(html)
      assert bar =~ ~s(aria-label="Game: your team 40, opponents 60")
      refute bar =~ "High"

      # A hand that scored nothing is a 0 on the sheet.
      assert html =~
               ~r/<td class="score-you score-total">\s*40\s*<\/td>\s*<td class="score-change score-you">\s*0\s*</
    end

    test "each seat shows how many cards it kept while keeping, and not in the tricks",
         %{conn: conn} do
      user = unique("kept_user_")
      {game_name, pid} = start_game(user)
      [_me, ann, _ben, _cat] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, fn state -> %{state | current_player_id: ann} end)
      send(pid, {:player_bid, ann, "20", :spades})
      drive_to_discard(pid)

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      # Before the keep: bidder on the bidder's name, a dash for the others.
      assert seat_chip(html, 1) =~ "· bidder"
      assert seat_chip(html, 2) =~ ~s(aria-label="Not yet")
      refute html =~ "Kept"

      keep = GameController.get_game_state(pid).hands[ann] |> Enum.take(2)
      send(pid, {:confirm_discard, ann, Enum.map(keep, &Card.encode/1)})
      wait_until(fn -> ann in GameController.get_game_state(pid).received_discards_from end)
      html = render(view)
      # bidder with the name, the count alone under it.
      assert seat_chip(html, 1) =~ ~r/class="seat-name">.*· bidder.*class="seat-line">.*Kept 2/s
      refute seat_chip(html, 1) =~ "Bidder"
      assert seat_chip(html, 2) =~ ~s(aria-label="Not yet")

      mine = GameController.get_game_state(pid).hands[user] |> Enum.take(3)
      render_hook(view, "confirm_discard", %{"cards" => Enum.map(mine, &Card.encode/1)})
      html = render_hook(view, "refresh_hand", %{})
      assert html =~ ~r/class="hand-seat".*You.*Kept 3/s

      # As at a real table, nobody's count is written down in the tricks.
      drive_to_playing(pid)
      html = render(view)
      assert html =~ ~s(data-phase="Playing")
      assert seat_chip(html, 1) =~ "· bidder"
      refute html =~ "Kept"
    end

    test "the deal lays each hand kept on the table and the dealer's pack; counts stay on the names",
         %{conn: conn} do
      user = unique("deal_user_")
      {game_name, pid} = start_game(user)
      [me, ann, ben, cat] = GameController.get_game_state(pid).player_ids

      :sys.replace_state(pid, fn state -> %{state | current_player_id: ann} end)
      send(pid, {:player_bid, ann, "20", :spades})
      drive_to_playing(pid)

      # The table as it is a second into a deal by Ben: Cat kept 3, you 4,
      # Ann 1, Ben all five.
      hand = GameController.get_game_state(pid).hands[me]
      dealt = List.last(hand)

      :sys.replace_state(pid, fn state ->
        %{
          state
          | current_player_id: nil,
            dealing_player_id: ben,
            kept: %{cat => 3, me => 4, ann => 1, ben => 5},
            deal: %{
              started_at: System.system_time(:millisecond) - 1_000,
              throws:
                [%{to: cat, at: 600}, %{to: cat, at: 700}, %{to: me, at: 1200}] ++
                  for(n <- 0..3, do: %{to: ann, at: 1700 + n * 100}),
              total: 3_120,
              dealt: %{me => [dealt]}
            }
        }
      end)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ "Ben deals"
      assert html =~ ~r/id="deal-clock"[^>]*data-total="3120"/s
      [elapsed] = Regex.run(~r/data-elapsed="(\d+)"/, html, capture: :all_but_first)
      assert String.to_integer(elapsed) in 1_000..3_000

      # Ann (left): one card kept, four to come; her count is under her name.
      ann_spot = slot(html, 1)
      assert length(Regex.scan(~r/class="deal-card"/, ann_spot)) == 5
      assert length(Regex.scan(~r/data-deal-at=/, ann_spot)) == 4
      refute ann_spot =~ "Kept"
      assert seat_chip(html, 1) =~ "Kept 1"

      # Ben (partner) deals: his five and the pack.
      ben_spot = slot(html, 2)
      assert ben_spot =~ ~s(id="deal-pack")
      assert seat_chip(html, 2) =~ "Kept 5"
      refute ben_spot =~ "data-deal-at"

      # Your count is over your hand; your card comes to your hand.
      mine = slot(html, 0)
      refute mine =~ "Kept"
      assert html =~ ~r/class="hand-seat".*You.*Kept 4/s
      refute mine =~ "deal-hand"
      assert html =~ ~r/id="card-button-#{Card.encode(dealt)}"[^>]*data-deal-at="1200"/s
      # Nobody leads and no card can be played yet.
      buttons = Regex.scan(~r/<button[^>]*data-card=[^>]*>/s, html) |> List.flatten()
      assert length(buttons) == 5
      assert Enum.all?(buttons, &(&1 =~ "disabled"))
      refute html =~ "deal-kept"

      # The lead clears the table.
      send(pid, {:end_deal, 1})
      wait_until(fn -> GameController.get_game_state(pid).current_player_id == ann end)
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      refute html =~ "deal-spot"
      refute html =~ "Kept"
    end

    test "the player alone with bots can redeal until they bid", %{conn: conn} do
      user = unique("redeal_user_")
      {game_name, pid} = start_solo_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      hand = GameController.get_game_state(pid).hands[user]

      assert has_element?(view, "#redeal-button", "Redeal")
      view |> element("#redeal-button") |> render_click()
      GameController.get_game_state(pid)
      refute GameController.get_game_state(pid).hands[user] == hand
      assert has_element?(view, "#redeal-button")

      # Gone once they have bid.
      :sys.replace_state(pid, &%{&1 | bids: Map.put(&1.bids, user, {0, :pass})})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      refute has_element?(view, "#redeal-button")

      # Never with another person at the table.
      user = unique("redeal_user_")
      {game_name, _pid} = start_solo_game(user, 1)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      refute has_element?(view, "#redeal-button")
    end

    test "only the player alone with bots gets the pause control", %{conn: conn} do
      user = unique("pause_user_")
      {game_name, _pid} = start_solo_game(user)
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert has_element?(view, ~s(#pause-button[phx-click="pause"]), "Pause")
      refute paused?(html)

      # With another person at the table there is no trace of it.
      for start <- [&start_solo_game(&1, 1), &start_game/1] do
        user = unique("pause_user_")
        {game_name, pid} = start.(user)
        {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
        refute has_element?(view, "#pause-button")
        refute html =~ ~r/\bPause\b/
        refute html =~ ~r/\bResume\b/

        # A pause sent anyway changes nothing and says nothing.
        html = render_hook(view, "pause", %{})
        refute paused?(html)
        refute GameController.get_game_state(pid).pause
        refute html =~ ~s(id="flash-error")
      end
    end

    test "at a private table every player pauses, and resumes another's pause", %{conn: conn} do
      user = unique("pause_user_")
      {game_name, pid} = start_game(user)
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{}})
      [_me, other | _] = GameController.get_game_state(pid).player_ids
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert has_element?(view, ~s(#pause-button[phx-click="pause"]), "Pause")
      refute has_element?(view, "#redeal-button")

      :ok = GameController.pause(game_name, other)
      wait_until(fn -> paused?(render(view)) end)
      assert has_element?(view, "#resume-game-button", "Resume game")

      view |> element("#resume-game-button") |> render_click()
      refute GameController.get_game_state(pid).pause
      wait_until(fn -> not paused?(render(view)) end)
    end

    test "paused for a friend who left, the bar says so and offers a bot", %{conn: conn} do
      user = unique("pause_user_")
      {game_name, pid} = start_game(user)
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{}})
      %{player_ids: ids, player_map: names} = GameController.get_game_state(pid)
      [_me, friend | others] = ids
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      wait_until(fn -> user in GameController.get_game_state(pid).active_players end)

      :sys.replace_state(
        pid,
        &%{&1 | current_player_id: friend, active_players: [user | others]}
      )

      send(pid, {:idle_timeout, friend, :bidding})
      wait_until(fn -> paused?(render(view)) end)
      assert pause_bar(render(view)) == "Paused #{names[friend]} left Resume with bot"
      assert has_element?(view, "#resume-game-button", "Resume with bot")

      view |> element("#pause-bar") |> render_click()
      state = GameController.get_game_state(pid)
      assert {state.pause, MapSet.to_list(state.auto_play_players)} == {nil, [friend]}
      wait_until(fn -> not paused?(render(view)) end)
    end

    test "a second tap on Pause straight after the first does not resume", %{conn: conn} do
      Application.put_env(:website_45s_v3, :pause_double_tap_ms, 60_000)
      on_exit(fn -> Application.put_env(:website_45s_v3, :pause_double_tap_ms, 0) end)
      user = unique("pause_user_")
      {game_name, pid} = start_solo_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      view |> element("#pause-button") |> render_click()
      assert GameController.get_game_state(pid).pause

      # The button is Resume by now; the second tap of a double tap lands on it.
      view |> element("#pause-button") |> render_click()
      assert GameController.get_game_state(pid).pause
      assert paused?(render(view))
    end

    test "pausing holds the table and Resume lets it go on", %{conn: conn} do
      user = unique("pause_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert turn_line(html) =~ ~s(data-your-turn="true")
      view |> element(~s(button[phx-value-bid-number="20"])) |> render_click()

      view |> element("#pause-button") |> render_click()
      html = render(view)
      assert GameController.get_game_state(pid).pause
      assert paused?(html)
      assert has_element?(view, ~s(#pause-button[phx-click="unpause"]), "Resume")

      assert pause_bar(html) == "Paused Resume"

      # No turn: no bar, no title, no draining edge, no bid keys.
      assert turn_line(html) =~ ~s(data-your-turn="false")
      refute hd(Regex.run(~r/<span[^>]*id="turn-edge"[^>]*>/, html)) =~ "data-ms-left"
      refute hd(Regex.run(~r/<span[^>]*id="turn-clock"[^>]*>/, html)) =~ "data-ms-left"
      assert has_element?(view, ~s(button[phx-value-bid-number="25"][disabled]))
      assert has_element?(view, "#pass-bid-button[disabled]")
      # Under the hand, Resume takes Confirm's place.
      refute has_element?(view, "#confirm-bid-button")
      assert has_element?(view, "#resume-game-button", "Resume game")

      # The time left before the game ends, ticking from the server's reading.
      [ms] =
        Regex.run(~r/id="pause-clock"[^>]*data-ms-left="(\d+)"/, html, capture: :all_but_first)

      timeout = GameController.timing(:pause_timeout)
      assert String.to_integer(ms) in (timeout - 5_000)..timeout
      assert html =~ ~r/id="pause-clock"[^>]*>(30:00|29:5\d)</

      # A second pause, or a move, changes nothing.
      render_hook(view, "pause", %{})
      render_click(view, "confirm_bid")
      assert GameController.get_game_state(pid).bids == %{}
      assert paused?(render(view))

      view |> element("#pause-button") |> render_click()
      html = render(view)
      refute GameController.get_game_state(pid).pause
      refute paused?(html)
      refute html =~ "pause-clock"
      assert has_element?(view, ~s(#pause-button[phx-click="pause"]), "Pause")
      assert turn_line(html) =~ ~s(data-your-turn="true")
      assert hd(Regex.run(~r/<span[^>]*id="turn-edge"[^>]*>/, html)) =~ "data-ms-left"

      refute has_element?(view, "#pause-bar")

      # The bar is one large button.
      view |> element("#pause-button") |> render_click()
      view |> element("#pause-bar") |> render_click()
      refute GameController.get_game_state(pid).pause

      # Unpausing a running game is refused quietly too.
      refute render_hook(view, "unpause", %{}) |> paused?()
    end

    test "a paused hand's cards are out of reach and a selection is dropped", %{conn: conn} do
      user = unique("pause_user_")
      {game_name, pid} = start_solo_game(user)
      drive_to_playing(pid)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      [version] = Regex.run(~r/data-selection-version="([^"]+)"/, html, capture: :all_but_first)
      assert html =~ ~r/id="player-hand"[^>]*data-locked="false"/

      view |> element("#pause-button") |> render_click()
      html = render(view)
      assert html =~ ~r/id="player-hand"[^>]*data-locked="true"/
      refute html =~ ~r/class="card-button"[^>]*aria-disabled="false"/
      [paused] = Regex.run(~r/data-selection-version="([^"]+)"/, html, capture: :all_but_first)
      assert paused != version
    end

    test "a page opened onto a paused game shows it paused", %{conn: conn} do
      user = unique("pause_user_")
      {game_name, pid} = start_solo_game(user)
      drive_to_discard(pid)
      assert GameController.pause(game_name, user) == :ok

      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert paused?(html)
      assert has_element?(view, "#pause-button", "Resume")

      assert pause_bar(html) == "Paused Resume"

      assert html =~ ~s(id="pause-clock")
      assert html =~ ~r/id="player-hand"[^>]*data-locked="true"/
    end

    test "a pause on the hand's results holds their countdown; the win is celebrated once",
         %{conn: conn} do
      user = unique("pause_user_")
      {game_name, pid} = start_solo_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      end_hand(pid, :scoring, 0, 20, ["35 +35"], ["-5 -5"])
      html = push_state(view, pid, user)
      assert scoring_panel(html) =~ ~s(data-celebrate="hand")
      assert html =~ ~r/id="scoring-countdown"[^>]*data-paused="false"/

      view |> element("#pause-button") |> render_click()
      html = render(view)
      assert html =~ ~r/id="scoring-countdown"[^>]*data-paused="true"/

      assert pause_bar(html) == "Paused Resume"

      # The same scores the view saw arrive: the browser has played it
      # already (the hook keys it to the hand), and nothing re-arms it.
      assert scoring_panel(html) =~ ~s(data-celebrate="hand")
      assert scoring_panel(html) =~ ~s(data-hand="1")

      view |> element("#pause-button") |> render_click()
      html = render(view)
      assert html =~ ~r/id="scoring-countdown"[^>]*data-paused="false"/
      assert scoring_panel(html) =~ ~s(data-celebrate="hand")

      # Coming back to the paused scores later is not a fresh win.
      assert GameController.pause(game_name, user) == :ok
      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert paused?(html)
      refute html =~ "data-celebrate"
    end
  end

  describe "help at the table" do
    defp my_bid(conn, user) do
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      {view, html, pid}
    end

    defp marks(html), do: Regex.scan(~r/id="(step-[a-z]+)"/, html, capture: :all_but_first)

    test "the steps of a bid come up when the player has sat on it, one at a time",
         %{conn: conn} do
      {view, html, _pid} = my_bid(conn, unique("help_user_"))
      assert marks(html) == []

      send(view.pid, {:coach, :bid})
      html = render(view)
      assert marks(html) == [["step-bid"]]
      assert html =~ ~r/id="step-bid"[^>]*>\s*<span class="step-num">\s*1/
      assert has_element?(view, ".bid-numbers.step-target #step-bid", "Tap a bid amount")
      # It points at 15, the lowest bid, not at 30.
      assert has_element?(view, "#step-bid.step-at-3")

      view |> element(~s(button[phx-value-bid-number="20"])) |> render_click()
      assert marks(render(view)) == [["step-trump"]]
      assert has_element?(view, ".bid-suits.step-target #step-trump", "Tap a trump suit")

      view |> element(~s(button[phx-value-bid-suit="clubs"])) |> render_click()
      assert marks(render(view)) == [["step-confirm"]]
      assert has_element?(view, "#step-confirm .step-num", "3")
      assert has_element?(view, "#confirm-bid-button.step-target")

      # Passing instead is two steps.
      view |> element("#pass-bid-button") |> render_click()
      assert has_element?(view, "#step-confirm .step-num", "2")

      # Once the bid is made the browser is told, and they are not shown again.
      view |> element("#confirm-bid-button") |> render_click()
      assert_push_event(view, "coach_done", %{kind: "bid"})
      assert marks(render(view)) == []
    end

    # A patch that takes a key out of the page between a tap's press and
    # release loses the tap, even if it puts the key back. A mark coming
    # in front of keys does that (without ids it rebuilds them, with ids it
    # moves them); a mark after them is only added or dropped.
    test "the marks come after the keys they point at, which have ids", %{conn: conn} do
      {view, _html, _pid} = my_bid(conn, unique("help_user_"))

      send(view.pid, {:coach, :bid})
      assert has_element?(view, ".bid-numbers > #bid-number-30 + #step-bid:last-child")

      view |> element("#bid-number-20") |> render_click()
      assert has_element?(view, ".bid-suits > #bid-suit-spades + #step-trump:last-child")

      view |> element("#bid-suit-clubs") |> render_click()
      assert has_element?(view, ".hand-actions > #confirm-bid-button + #step-confirm:last-child")
    end

    test "the bid mark points at the lowest bid there is to make", %{conn: conn} do
      {view, _html, pid} = my_bid(conn, user = unique("help_user_"))
      :sys.replace_state(pid, &%{&1 | winning_bid: put_elem(&1.winning_bid, 0, 20)})
      push_state(view, pid, user)

      send(view.pid, {:coach, :bid})
      assert has_element?(view, "#step-bid.step-at-1")
    end

    test "a bagged dealer's steps start at trump", %{conn: conn} do
      {view, _html, pid} = my_bid(conn, user = unique("help_user_"))
      :sys.replace_state(pid, &%{&1 | bagged: true, dealing_player_id: user})
      push_state(view, pid, user)

      send(view.pid, {:coach, :bid})
      assert has_element?(view, "#step-trump .step-num", "1")
      view |> element(~s(button[phx-value-bid-suit="hearts"])) |> render_click()
      assert has_element?(view, "#step-confirm .step-num", "2")
    end

    test "steps this browser has shown before stay away, until Help is opened",
         %{conn: conn} do
      {view, _html, _pid} = my_bid(conn, unique("help_user_"))
      render_hook(view, "coach_seen", %{"seen" => ["bid", "nonsense"]})

      send(view.pid, {:coach, :bid})
      assert marks(render(view)) == []

      view |> element("#open-rules") |> render_click()
      render_click(view, "close_game_dialog")
      assert marks(render(view)) == [["step-bid"]]
    end

    test "a report of steps already seen takes them off the table", %{conn: conn} do
      {view, _html, _pid} = my_bid(conn, unique("help_user_"))
      send(view.pid, {:coach, :bid})
      assert marks(render(view)) == [["step-bid"]]

      render_hook(view, "coach_seen", %{"seen" => ["bid"]})
      assert marks(render(view)) == []
    end

    test "a browser's first hand shows every step at once, each turn, until it is scored",
         %{conn: conn} do
      {view, _html, pid} = my_bid(conn, user = unique("help_user_"))
      render_hook(view, "coach_seen", %{"seen" => []})
      refute_push_event(view, "coach_done", %{kind: "hand"}, 50)
      assert marks(render(view)) == [["step-bid"]]

      view |> element("#pass-bid-button") |> render_click()
      view |> element("#confirm-bid-button") |> render_click()
      # Nothing is stored yet: a page that reconnects mid-hand is still new.
      refute_push_event(view, "coach_done", %{kind: "bid"}, 50)

      # Their turn again in the same hand: the steps again, with no wait.
      :sys.replace_state(pid, &%{&1 | current_player_id: user, bids: %{}})
      assert marks(push_state(view, pid, user)) == [["step-bid"]]

      # The hand is scored: the browser has played one and seen every step,
      # and the steps wait for a player who sits on a move, as before.
      :sys.replace_state(pid, &%{&1 | team_1_history: ["5 (+5)"], team_2_history: ["20 (+20)"]})
      html = push_state(view, pid, user)
      assert_push_event(view, "coach_done", %{kinds: ["bid", "keep", "play", "hand"]})
      assert marks(html) == []
      send(view.pid, {:coach, :bid})
      assert marks(render(view)) == []
    end

    test "the tutorial shows the play's steps on every turn of the first hand",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      drive_to_playing(pid)
      hold_bots()
      [other | _] = GameController.get_game_state(pid).player_ids -- [user]
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => []})
      assert has_element?(view, "#step-cards", "Tap a card to play")

      :sys.replace_state(pid, &%{&1 | current_player_id: other})
      assert marks(push_state(view, pid, user)) == []

      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      push_state(view, pid, user)
      assert has_element?(view, "#step-cards", "Tap a card to play")
    end

    test "a page that reconnects during the tutorial hand is still in it", %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => []})
      view |> element("#pass-bid-button") |> render_click()
      view |> element("#confirm-bid-button") |> render_click()
      :sys.replace_state(pid, &%{&1 | current_player_id: user, bids: %{}})

      # The new page's browser has stored nothing during the hand.
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => []})
      assert marks(render(view)) == [["step-bid"]]
    end

    test "a game from the rules page's Play vs bots coaches the first hand for anyone",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}?tutorial=1")
      render_hook(view, "coach_seen", %{"seen" => ["bid", "keep", "play", "hand"]})
      assert marks(render(view)) == [["step-bid"]]

      :sys.replace_state(pid, &%{&1 | team_1_history: ["5 (+5)"], team_2_history: ["20 (+20)"]})
      assert marks(push_state(view, pid, user)) == []
    end

    test "a browser that has played a hand, or been shown a step, gets no tutorial",
         %{conn: conn} do
      for seen <- [["hand"], ["play"]] do
        {view, _html, _pid} = my_bid(conn, unique("help_user_"))
        render_hook(view, "coach_seen", %{"seen" => seen})
        assert marks(render(view)) == []
      end
    end

    test "a new browser joining after the first hand gets no tutorial, and is remembered",
         %{conn: conn} do
      {view, _html, pid} = my_bid(conn, user = unique("help_user_"))
      :sys.replace_state(pid, &%{&1 | team_1_history: ["5 (+5)"], team_2_history: ["20 (+20)"]})
      push_state(view, pid, user)
      render_hook(view, "coach_seen", %{"seen" => []})
      assert_push_event(view, "coach_done", %{kind: "hand"})
      assert marks(render(view)) == []
    end

    test "the keep and the play have their own steps: the cards, then the button",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      send(view.pid, {:coach, :bid})
      assert marks(render(view)) == []

      send(view.pid, {:coach, :keep})
      assert marks(render(view)) == [["step-cards"], ["step-confirm"]]
      assert has_element?(view, ".hand-seat #step-cards.step-before-pick", "Tap cards to keep")
      assert has_element?(view, ".hand-actions #step-confirm.step-after-pick", "Keep")

      drive_to_playing(pid)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      push_state(view, pid, user)
      assert marks(render(view)) == []

      send(view.pid, {:coach, :play})
      assert has_element?(view, "#step-cards", "Tap a card to play")
      assert has_element?(view, "#step-confirm", "Play")
    end

    test "Help opens on the part of the hand in play, with the others beside it",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")

      view |> element("#open-rules") |> render_click()
      assert has_element?(view, "[role=dialog] h2", "Help")

      assert has_element?(
               view,
               ~s(#help-tab-bid[aria-selected="true"][aria-current="step"]),
               "Current"
             )

      assert has_element?(view, "#help-pane .help-now-pill", "Current phase")
      assert has_element?(view, "#help-pane h3", "Bid")
      assert has_element?(view, "#help-pane", "the dealer is bagged at 15")
      assert has_element?(view, "#help-pane .help-steps", "Confirm Bid")
      refute has_element?(view, "#help-pane", "A hand is five tricks")

      view |> element("#help-tab-play") |> render_click()
      assert has_element?(view, ~s(#help-tab-play[aria-selected="true"]))
      refute has_element?(view, "#help-tab-play", "Current")
      refute has_element?(view, "#help-pane .help-now-pill")
      assert has_element?(view, "#help-pane", "A hand is five tricks")
      refute has_element?(view, "#help-pane", "Trump this hand")

      view |> element("#help-tab-cards") |> render_click()
      assert has_element?(view, "#help-pane .help-rank", "5 J A♥ A K Q")

      view |> element("#help-tab-table") |> render_click()
      assert has_element?(view, "#help-pane", "30 s. Then a bot plays your seat.")
      refute has_element?(view, "#help-pane", "Redeal")
      render_hook(view, "help_tab", %{"tab" => "nonsense"})
      assert has_element?(view, ~s(#help-tab-table[aria-selected="true"]))
      render_click(view, "close_game_dialog")

      # In play it opens on Play, with this hand's trumps in order.
      drive_to_playing(pid)
      :sys.replace_state(pid, &%{&1 | trump: :spades})
      push_state(view, pid, user)
      view |> element("#open-rules") |> render_click()
      assert has_element?(view, ~s(#help-tab-play[aria-selected="true"]), "Current")
      assert has_element?(view, "#help-pane .help-rank", "5 J A♥ A K Q 2 3 4 6 7 8 9 10")
    end

    test "alone with bots the clock is longer and ends in a pause, with Resume under the hand",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      solo = GameController.timing(:solo_turn_timeout)

      assert html =~ ~r/id="turn-clock"[^>]*data-ends="pause"/
      assert html =~ ~r/id="turn-edge"[^>]*data-ms-total="#{solo}"/
      refute html =~ ~s(id="resume-game-button")

      view |> element("#open-rules") |> render_click()
      view |> element("#help-tab-table") |> render_click()
      assert has_element?(view, "#help-pane", "2 min. Then the game pauses.")
      assert has_element?(view, "#help-pane", "A new deal, until you bid.")
      render_click(view, "close_game_dialog")

      # Their clock runs out: no bot, a paused table, and any tap resumes.
      send(pid, {:idle_timeout, user, :bidding})
      html = push_state(view, pid, user)
      assert paused?(html)
      refute html =~ ~s(id="resume-control-overlay")
      assert pause_bar(html) == "Paused Resume"
      assert html =~ ~r/id="game-status"[^>]*data-auto-playing="true"/
      refute has_element?(view, ".resume-arrow")
      assert has_element?(view, "#resume-game-button", "Resume game")
      assert marks(html) == []

      render_hook(view, "resume_control", %{})
      html = push_state(view, pid, user)
      refute paused?(html)
      assert html =~ ~r/id="game-status"[^>]*data-auto-playing="false"/

      # A pause of their own waits for Resume.
      view |> element("#pause-button") |> render_click()
      html = push_state(view, pid, user)
      assert paused?(html)
      assert html =~ ~r/id="game-status"[^>]*data-auto-playing="false"/
      refute html =~ "Tap to resume"
      assert has_element?(view, "#resume-game-button")
    end

    test "with other people at the table a bot takes the seat until Resume playing",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      assert html =~ ~r/id="turn-clock"[^>]*data-ends="bot"/
      render_hook(view, "coach_seen", %{"seen" => []})

      send(view.pid, {:coach, :bid})
      assert marks(render(view)) == [["step-bid"]]

      # The bot takes the move. The steps stay, both keys at once and
      # nothing ringed, and are not counted as shown.
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([user])})
      html = push_state(view, pid, user)
      assert marks(html) == [["step-bid"], ["step-trump"]]
      refute html =~ "step-target"
      refute_push_event(view, "coach_done", %{}, 50)
      refute has_element?(view, ".resume-arrow")
      assert has_element?(view, "#resume-control-overlay", "Resume playing")

      # Back in the seat they are shown the first step at once.
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new()})
      html = push_state(view, pid, user)
      assert marks(html) == [["step-bid"]]
      assert has_element?(view, ".bid-numbers.step-target")
    end

    test "alone with bots, Help hands the seat to a bot to watch until Resume playing",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => []})

      view |> element("#open-rules") |> render_click()
      view |> element("#help-tab-table") |> render_click()
      assert has_element?(view, "#help-pane", "A bot plays your seat.")
      view |> element("#help-watch", "Watch bots") |> render_click()
      refute has_element?(view, "#help-pane")

      html = push_state(view, pid, user)
      assert html =~ "Watching bots"
      # Only the button takes the seat back, and nothing says what to tap.
      assert html =~ ~r/id="game-status"[^>]*data-auto-playing="false"/
      assert has_element?(view, "#resume-control-overlay", "Resume playing")
      assert marks(html) == []

      view |> element("#open-rules") |> render_click()
      refute has_element?(view, "#help-watch")
      render_click(view, "close_game_dialog")

      view |> element("#resume-control-overlay") |> render_click()
      html = push_state(view, pid, user)
      refute html =~ ~s(id="resume-control-overlay")
      refute MapSet.member?(GameController.get_game_state(pid).auto_play_players, user)
    end

    test "a table with other people has no Watch bots", %{conn: conn} do
      user = unique("help_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-rules") |> render_click()
      assert has_element?(view, "#help-tab-bid")
      refute has_element?(view, "#help-watch")
    end

    test "a bot in the seat shows the steps of the keep and the play too, until they are known",
         %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_game(user)
      drive_to_discard(pid)
      hold_bots()
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([user])})

      # Nothing before the browser has said what it has shown.
      assert marks(push_state(view, pid, user)) == []
      render_hook(view, "coach_seen", %{"seen" => ["play"]})
      assert has_element?(view, ".hand-seat #step-cards", "Tap cards to keep")
      refute has_element?(view, "#step-confirm")

      drive_to_playing(pid)
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([user])})
      html = push_state(view, pid, user)
      assert html =~ "Bot playing"
      assert marks(html) == []
    end

    test "a game paused on the clock keeps the steps on the table", %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => []})

      send(pid, {:idle_timeout, user, :bidding})
      html = push_state(view, pid, user)
      assert paused?(html)
      assert marks(html) == [["step-bid"], ["step-trump"]]

      render_hook(view, "resume_control", %{})
      assert marks(push_state(view, pid, user)) == [["step-bid"]]

      # In the first hand the steps are up on every turn, and a pause of
      # their own leaves them up.
      view |> element(~s(button[phx-value-bid-number="20"])) |> render_click()
      view |> element(~s(button[phx-value-bid-suit="clubs"])) |> render_click()
      view |> element("#confirm-bid-button") |> render_click()
      :sys.replace_state(pid, &%{&1 | current_player_id: user, bids: %{}})
      assert marks(push_state(view, pid, user)) == [["step-bid"]]
      view |> element("#pause-button") |> render_click()
      assert marks(push_state(view, pid, user)) == [["step-bid"], ["step-trump"]]
    end

    test "a pause of their own shows no steps to a player who was shown none", %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      # Played a hand before, but never sat on a bid long enough to be shown.
      render_hook(view, "coach_seen", %{"seen" => ["hand"]})

      view |> element("#pause-button") |> render_click()
      html = push_state(view, pid, user)
      assert paused?(html)
      assert marks(html) == []
    end

    test "Help's button closes it with the steps on the table", %{conn: conn} do
      {view, _html, _pid} = my_bid(conn, unique("help_user_"))
      render_hook(view, "coach_seen", %{"seen" => ["bid", "keep", "play", "hand"]})

      view |> element("#open-rules") |> render_click()
      # Under the body, not in it: it stays put whichever part is open.
      assert has_element?(
               view,
               ".dialog-body + .dialog-footer > #help-show",
               "Show me on the table"
             )

      view |> element("#help-tab-cards") |> render_click()

      html = view |> element("#help-show") |> render_click()
      refute has_element?(view, "#help-pane")
      assert marks(html) == [["step-bid"]]
    end

    test "Help is one size on every part, with the rules link in its header", %{conn: conn} do
      {view, _html, _pid} = my_bid(conn, unique("help_user_"))

      view |> element("#open-rules") |> render_click()
      assert has_element?(view, ".game-dialog-panel.help-dialog")
      assert has_element?(view, ~s(.dialog-header > a#help-rules[href="/rules"]), "Full rules")
      refute has_element?(view, "#help-pane a")

      # Scores, in the same dialog, is as tall as its sheet and has no link.
      view |> element("#open-scores") |> render_click()
      assert has_element?(view, ".game-dialog-panel")
      refute has_element?(view, ".help-dialog")
      refute has_element?(view, "#help-rules")
    end

    test "Help's Score part lists what scores what", %{conn: conn} do
      {view, _html, _pid} = my_bid(conn, unique("help_user_"))
      view |> element("#open-rules") |> render_click()
      view |> element("#help-tab-score") |> render_click()

      rows =
        ~r{<dt>([^<]+)</dt>\s*<dd>\s*(\d+)\s*</dd>}
        |> Regex.scan(render(view), capture: :all_but_first)

      assert rows == [
               ["Each trick", "5"],
               ["Highest trump", "5"],
               ["Available per hand", "30"],
               ["To win", "120"]
             ]
    end

    test "Help has no button to the table once the hand is over", %{conn: conn} do
      {view, _html, pid} = my_bid(conn, user = unique("help_user_"))
      :sys.replace_state(pid, &%{&1 | phase: :scoring})
      push_state(view, pid, user)

      view |> element("#open-rules") |> render_click()
      assert has_element?(view, "#help-pane")
      refute has_element?(view, "#help-show")
    end

    test "steps asked for in a paused game are on the table before Resume", %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => ["bid", "keep", "play", "hand"]})

      view |> element("#pause-button") |> render_click()
      assert marks(push_state(view, pid, user)) == []

      view |> element("#open-rules") |> render_click()
      html = view |> element("#help-show") |> render_click()
      assert paused?(html)
      assert marks(html) == [["step-bid"], ["step-trump"]]

      # Resumed, they go on from the first step.
      view |> element("#resume-game-button") |> render_click()
      assert marks(push_state(view, pid, user)) == [["step-bid"]]
    end

    test "steps on the table stay through a pause", %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      :sys.replace_state(pid, &%{&1 | current_player_id: user})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => ["hand"]})

      send(view.pid, {:coach, :bid})
      assert marks(render(view)) == [["step-bid"]]

      view |> element("#pause-button") |> render_click()
      html = push_state(view, pid, user)
      assert paused?(html)
      assert marks(html) == [["step-bid"], ["step-trump"]]
    end

    test "a pause on another player's turn shows no steps, asked for or not", %{conn: conn} do
      user = unique("help_user_")
      {game_name, pid} = start_solo_game(user)
      [_me, other | _] = GameController.get_game_state(pid).player_ids
      :sys.replace_state(pid, &%{&1 | current_player_id: other})
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      render_hook(view, "coach_seen", %{"seen" => []})
      refute_push_event(view, "coach_done", %{kind: "hand"}, 50)

      view |> element("#pause-button") |> render_click()
      view |> element("#open-rules") |> render_click()
      html = view |> element("#help-show") |> render_click()
      assert paused?(html)
      assert marks(html) == []
    end

    test "Help lists the four parts of a hand, then what is looked up", %{conn: conn} do
      user = unique("help_user_")
      {game_name, _pid} = start_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      view |> element("#open-rules") |> render_click()

      html = render(view)

      tabs =
        Regex.scan(~r/id="help-tab-([a-z]+)"[^>]*class="([^"]*)"/, html, capture: :all_but_first)

      assert Enum.map(tabs, &hd/1) == ~w(bid keep play score cards table)
      assert for([tab, class] <- tabs, class =~ "help-tab-ref", do: tab) == ~w(cards table)
    end
  end
end
