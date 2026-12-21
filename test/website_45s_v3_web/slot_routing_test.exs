defmodule Website45sV3Web.SlotRoutingTest do
  # Sets the app's slot and drains it: global state, so not async.
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueStarter
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Slot

  setup do
    Application.put_env(:website_45s_v3, :slot, "blue")

    on_exit(fn ->
      Application.delete_env(:website_45s_v3, :slot)
      # Also calls off a drain's delayed work, which would reach later tests.
      Slot.undrain()

      for {_, pid, _, _} <- DynamicSupervisor.which_children(BotSupervisor), is_pid(pid) do
        Process.exit(pid, :kill)
      end
    end)

    :ok
  end

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  # A browser with the page in front of its visitor (`on_screen/1`).
  defp anon_conn(conn, user_id) do
    conn
    |> on_screen()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user_id)
  end

  defp seat_in_game(user_id) do
    n = System.unique_integer([:positive])
    game = "slot_game_#{n}"
    players = [{"Me", user_id}, {"A", "bot_#{n}_a"}, {"B", "bot_#{n}_b"}, {"C", "bot_#{n}_c"}]
    {:ok, pid} = GameSupervisor.start_game(game, players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    game
  end

  # Simulates draining without the broadcast reaching anyone first.
  defp set_draining, do: :persistent_term.put({Slot, :draining}, true)

  # A code no table has, remembered as a table that existed is.
  defp remembered_code do
    code = PrivateQueueManager.new_code()
    TableCodes.remember(code)
    code
  end

  # A friend table that is playing: its owner and three bots.
  defp playing_table(owner) do
    code = remembered_code()
    n = System.unique_integer([:positive])
    players = [{"Owner", owner}] ++ for(seat <- 1..3, do: {"Bot#{seat}", "bot_#{n}_#{seat}"})

    :ok =
      Matchmaking.start_game(players,
        rematch_id: Ecto.UUID.generate(),
        queue: "private",
        lobby: PrivateQueueManager.lobby_tag(code),
        table: %{id: code}
      )

    wait_until(fn -> GameController.table_game(code) != nil end)
    pid = GameController.table_game(code)
    on_exit(fn -> Process.exit(pid, :kill) end)
    {code, pid}
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  describe "the plug" do
    test "names the slot in a cookie and a header", %{conn: conn} do
      conn = get(anon_conn(conn, unique("anon_")), ~p"/")

      assert conn.status == 200
      assert get_resp_header(conn, "x-ff-slot") == ["blue"]
      assert conn.resp_cookies["ff_slot"].value == "blue"
    end

    test "does nothing without a slot", %{conn: conn} do
      Application.delete_env(:website_45s_v3, :slot)
      conn = get(anon_conn(conn, unique("anon_")), ~p"/")

      assert get_resp_header(conn, "x-ff-slot") == []
      refute Map.has_key?(conn.resp_cookies, "ff_slot")
    end

    test "a draining slot sends a pinned visitor on to the live one", %{conn: conn} do
      set_draining()

      conn =
        anon_conn(conn, unique("anon_"))
        |> put_req_cookie("ff_slot", "blue")
        |> get("/play?tab=private")

      assert redirected_to(conn, 302) == "/play?tab=private"
      assert conn.resp_cookies["ff_slot"].max_age == 0
    end

    test "a draining slot keeps a player seated in one of its games", %{conn: conn} do
      user = unique("anon_")
      game = seat_in_game(user)
      set_draining()

      conn = anon_conn(conn, user) |> put_req_cookie("ff_slot", "blue") |> get(~p"/game/#{game}")

      assert conn.status == 200
      assert conn.resp_cookies["ff_slot"].value == "blue"
    end

    test "a draining slot serves a request nginx sent it as the live slot", %{conn: conn} do
      set_draining()
      conn = get(anon_conn(conn, unique("anon_")), ~p"/play")
      assert conn.status == 200
      # ...without pinning the browser to it.
      refute Map.has_key?(conn.resp_cookies, "ff_slot")
    end
  end

  describe "a friend table's link" do
    test "the live slot asks the other slot about a table it does not have", %{conn: conn} do
      code = remembered_code()
      conn = get(anon_conn(conn, unique("anon_")), "/play/#{code}")

      assert redirected_to(conn, 302) == "/play/#{code}?b=1"
      assert conn.resp_cookies["ff_slot"].value == "green"
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      refute PrivateQueueManager.queue_exists?(code)
    end

    test "the mark is added to the query as it came", %{conn: conn} do
      code = remembered_code()
      conn = get(anon_conn(conn, unique("anon_")), "/play/#{code}?a[b]=1")

      assert redirected_to(conn, 302) == "/play/#{code}?a[b]=1&b=1"
    end

    test "a network out of wrong codes is not shown which codes have a table", %{conn: conn} do
      ip = "203.0.113.77"
      on_exit(&RateLimiter.reset/0)
      for n <- 1..20, do: RateLimiter.check_table_code_miss(ip, "wrong#{n}")
      assert RateLimiter.table_codes_exhausted?(ip)

      # Asked nothing on the live slot.
      code = remembered_code()

      guesser = fn ->
        conn |> anon_conn(unique("anon_")) |> put_req_header("x-forwarded-for", ip)
      end

      assert get(guesser.(), "/play/#{code}").status == 200

      # Not kept by a draining slot whose table is playing.
      {playing, _pid} = playing_table(unique("anon_"))
      set_draining()
      conn = guesser.() |> put_req_cookie("ff_slot", "blue") |> get("/play/#{playing}?b=1")
      assert redirected_to(conn, 302) == "/play/#{playing}?b=1"
    end

    test "asked a second time, the live slot opens the table", %{conn: conn} do
      code = remembered_code()
      user = unique("anon_")

      # The other slot is not draining, or has no such table: the marked
      # link is back, with whatever cookie it left with.
      conn =
        anon_conn(conn, user) |> put_req_cookie("ff_slot", "green") |> get("/play/#{code}?b=1")

      assert conn.status == 200
      assert conn.resp_cookies["ff_slot"].value == "blue"

      # The page seats its player. (It also drops the mark from its
      # address, which the deploy rehearsal checks in a browser.)
      {:ok, view, _html} = live(anon_conn(build_conn(), user), "/play/#{code}?b=1")
      assert has_element?(view, ".seat-mine")
    end

    test "the live slot does not ask about a table it has, or a code nobody had",
         %{conn: conn} do
      {playing, _pid} = playing_table(unique("anon_"))
      filling = PrivateQueueManager.new_code()
      :ok = PrivateQueueManager.create_queue(filling, unique("anon_"))
      TableCodes.remember(filling)
      [unknown] = [PrivateQueueManager.new_code()]

      for code <- [playing, filling, unknown] do
        conn = get(anon_conn(conn, unique("anon_")), "/play/#{code}")
        assert conn.status == 200
        assert conn.resp_cookies["ff_slot"].value == "blue"
      end
    end

    test "a handoff or a rematch is the live slot's to open", %{conn: conn} do
      code = remembered_code()
      r = Slot.rematch_token(code)
      conn = get(anon_conn(conn, unique("anon_")), "/play/#{code}?" <> URI.encode_query(r: r))

      assert conn.status == 200
    end

    test "a draining slot keeps a latecomer to a table playing on it", %{conn: conn} do
      {code, pid} = playing_table(unique("anon_"))
      late = unique("anon_")
      set_draining()

      conn =
        anon_conn(conn, late) |> put_req_cookie("ff_slot", "blue") |> get("/play/#{code}?b=1")

      assert conn.status == 200
      assert conn.resp_cookies["ff_slot"].value == "blue"

      # A bot's seat is theirs to take.
      {:ok, view, _html} = live(anon_conn(build_conn(), late), "/play/#{code}?b=1")
      view |> element("#seat-1") |> render_click()
      game = GameController.get_game_state(pid).game_name
      assert_redirect(view, "/game/#{game}")
      assert ActiveGames.find_game(late) == game

      # Seated, every page of theirs stays on this slot.
      conn = anon_conn(build_conn(), late) |> put_req_cookie("ff_slot", "blue") |> get(~p"/play")
      assert conn.resp_cookies["ff_slot"].value == "blue"
    end

    test "a draining slot sends on a link to a table it does not have", %{conn: conn} do
      code = remembered_code()
      set_draining()

      conn =
        anon_conn(conn, unique("anon_"))
        |> put_req_cookie("ff_slot", "blue")
        |> get("/play/#{code}?b=1")

      # The mark goes with it, so the live slot does not ask again.
      assert redirected_to(conn, 302) == "/play/#{code}?b=1"
      assert conn.resp_cookies["ff_slot"].max_age == 0
    end

    test "a draining slot's table that has finished its game is the live slot's",
         %{conn: conn} do
      {code, _pid} = playing_table(unique("anon_"))
      set_draining()
      r = Slot.rematch_token(code)

      conn =
        anon_conn(conn, unique("anon_"))
        |> put_req_cookie("ff_slot", "blue")
        |> get("/play/#{code}?" <> URI.encode_query(r: r))

      assert redirected_to(conn, 302) =~ "/play/#{code}?r="
    end

    test "a latecomer's page on a draining slot follows the table when it closes",
         %{conn: conn} do
      {code, pid} = playing_table(unique("anon_"))
      set_draining()

      {:ok, view, _html} = live(anon_conn(conn, unique("anon_")), "/play/#{code}")
      assert has_element?(view, "#seat-1")

      # To the table's own lobby, under the same code.
      send(pid, :terminate_game)
      assert_push_event(view, "ff-reload", %{to: to})
      assert %URI{path: path, query: query} = URI.parse(to)
      assert path == "/play/#{code}"
      assert Slot.verify_rematch(URI.decode_query(query)["r"], code) == :ok
    end
  end

  describe "draining" do
    test "reloads an open page", %{conn: conn} do
      {:ok, view, _html} = live(anon_conn(conn, unique("anon_")), ~p"/")
      assert Slot.drain() =~ ~r/^\d+ \d+ draining$/
      assert_push_event(view, "ff-reload", %{})
    end

    test "leaves a seated player's pages alone", %{conn: conn} do
      user = unique("anon_")
      game = seat_in_game(user)
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/game/#{game}")
      {:ok, lobby, _html} = live(anon_conn(conn, user), ~p"/play")

      Slot.drain()
      refute_push_event(view, "ff-reload", %{}, 200)
      refute_push_event(lobby, "ff-reload", %{})
    end

    test "carries a queued player and their bots to the other slot", %{conn: conn} do
      user = unique("anon_")
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play")
      view |> element("#join-queue-button") |> render_click()
      view |> element("#add-bot-button") |> render_click()

      Slot.drain()
      assert_push_event(view, "ff-reload", %{to: "/play?h=" <> token})

      assert {:ok, %{user: ^user, lobby: nil, join: true, bots: 1}} =
               Slot.verify_handoff(token, user)

      assert Slot.verify_handoff(token, unique("other_")) == :error
    end

    test "carries the seat a queued player chose", %{conn: conn} do
      user = unique("anon_")
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play")
      view |> element("button#queue-seat-2") |> render_click()

      Slot.drain()
      assert_push_event(view, "ff-reload", %{to: "/play?h=" <> token})
      assert {:ok, %{lobby: nil, join: true, seat: 2}} = Slot.verify_handoff(token, user)
    end

    test "carries a private table's seats: the player's and their bots'", %{conn: conn} do
      user = unique("anon_")
      lobby = Ecto.UUID.generate()
      :ok = PrivateQueueManager.create_queue(lobby, user)
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play/private/#{lobby}")
      render_click(view, "join")
      render_click(view, "request_bot")
      view |> element("#seat-2") |> render_click()

      Slot.drain()
      assert_push_event(view, "ff-reload", %{to: "/play/private/" <> _ = to})
      %{"h" => token} = URI.decode_query(URI.parse(to).query)

      assert {:ok, %{join: true, bots: 1, seat: 2, bot_seats: [1]}} =
               Slot.verify_handoff(token, user)
    end

    test "a player who left the table carries none of the bots they added", %{conn: conn} do
      user = unique("anon_")
      lobby = Ecto.UUID.generate()
      :ok = PrivateQueueManager.create_queue(lobby, user)
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play/private/#{lobby}")
      render_click(view, "join")
      render_click(view, "request_bot")
      render_click(view, "leave")

      Slot.drain()
      assert_push_event(view, "ff-reload", %{to: "/play/private/" <> _ = to})
      %{"h" => token} = URI.decode_query(URI.parse(to).query)
      assert {:ok, %{join: false, bots: 0, bot_seats: []}} = Slot.verify_handoff(token, user)
    end

    test "a click on a draining slot hands off instead", %{conn: conn} do
      user = unique("anon_")
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play")
      set_draining()

      view |> element("#join-queue-button") |> render_click()
      assert_push_event(view, "ff-reload", %{to: "/play?h=" <> token})
      assert {:ok, %{join: true}} = Slot.verify_handoff(token, user)
      assert QueueStarter.player_count() == 0
    end

    test "a tap on an open seat on a draining slot hands off with the seat", %{conn: conn} do
      user = unique("anon_")
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play")
      set_draining()

      view |> element("button#queue-seat-3") |> render_click()
      assert_push_event(view, "ff-reload", %{to: "/play?h=" <> token})
      assert {:ok, %{join: true, seat: 3}} = Slot.verify_handoff(token, user)
      assert QueueStarter.player_count() == 0
    end
  end

  describe "taken back after a drain" do
    setup do
      Application.put_env(:website_45s_v3, :slot_drain_bots_after_ms, 100)
      on_exit(fn -> Application.delete_env(:website_45s_v3, :slot_drain_bots_after_ms) end)
    end

    test "a quick rollback keeps the queued bots; a drain that stands sends them off" do
      {:ok, bot} = BotSupervisor.start_bot("Bot1")
      ref = Process.monitor(bot)

      Slot.drain()
      Slot.undrain()
      refute_receive {:DOWN, ^ref, :process, ^bot, _reason}, 400

      # Drained twice, the first drain's task leaves it to the second's.
      Slot.drain()
      assert_receive {:DOWN, ^ref, :process, ^bot, _reason}, 1_000
    end
  end

  describe "arriving from the other slot" do
    test "opens the lobby and seats the player with their bots", %{conn: conn} do
      user = unique("anon_")
      lobby = Ecto.UUID.generate()
      token = Slot.handoff_token(%{user: user, lobby: lobby, join: true, bots: 2})

      {:ok, _view, _html} = live(anon_conn(conn, user), ~p"/play/private/#{lobby}?#{[h: token]}")

      wait_until(fn -> length(PrivateQueueManager.queue_players(lobby)) == 3 end)
      assert Enum.any?(PrivateQueueManager.queue_players(lobby), &(elem(&1, 1) == user))
    end

    test "a second tab arriving with the same token does not bring the bots again",
         %{conn: conn} do
      user = unique("anon_")
      lobby = Ecto.UUID.generate()
      token = Slot.handoff_token(%{user: user, lobby: lobby, join: true, bots: 1})
      path = ~p"/play/private/#{lobby}?#{[h: token]}"

      {:ok, _first, _html} = live(anon_conn(conn, user), path)
      wait_until(fn -> length(PrivateQueueManager.queue_players(lobby)) == 2 end)

      {:ok, second, _html} = live(anon_conn(conn, user), path)
      assert has_element?(second, ".seat-mine")
      Process.sleep(150)

      assert length(PrivateQueueManager.queue_players(lobby)) == 2
    end

    test "seats the player and their bots where they sat", %{conn: conn} do
      user = unique("anon_")
      lobby = Ecto.UUID.generate()

      token =
        Slot.handoff_token(%{
          user: user,
          lobby: lobby,
          join: true,
          bots: 1,
          seat: 2,
          bot_seats: [3]
        })

      {:ok, _view, _html} = live(anon_conn(conn, user), ~p"/play/private/#{lobby}?#{[h: token]}")

      wait_until(fn -> length(PrivateQueueManager.queue_players(lobby)) == 2 end)

      assert [nil, nil, %{id: ^user}, %{id: "bot_" <> _}] = PrivateQueueManager.seating(lobby)
    end

    test "brings no bots for a player who is not seated", %{conn: conn} do
      user = unique("anon_")
      token = Slot.handoff_token(%{user: user, lobby: nil, join: false, bots: 2})

      {:ok, _view, _html} = live(anon_conn(conn, user), ~p"/play?#{[h: token]}")

      assert QueueStarter.player_count() == 0
      assert BotSupervisor.bot_count() == 0
    end

    test "rejoins the public queue", %{conn: conn} do
      user = unique("anon_")
      token = Slot.handoff_token(%{user: user, lobby: nil, join: true, bots: 0})

      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play?#{[h: token]}")

      assert render(view) =~ ~s(id="leave-queue-button")
      QueueStarter.release_player(user)
    end

    test "rejoins the public queue in the seat the player had", %{conn: conn} do
      user = unique("anon_")
      token = Slot.handoff_token(%{user: user, lobby: nil, join: true, bots: 0, seat: 2})

      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play?#{[h: token]}")

      assert has_element?(view, "#queue-seat-2.seat-mine")
      assert {_version, [nil, nil, {_name, ^user}, nil], nil} = QueueStarter.lineup()
      QueueStarter.release_player(user)
    end

    test "ignores a handoff made for someone else", %{conn: conn} do
      lobby = Ecto.UUID.generate()
      token = Slot.handoff_token(%{user: "someone", lobby: lobby, join: true, bots: 0})

      {:ok, view, _html} =
        live(anon_conn(conn, unique("anon_")), ~p"/play/private/#{lobby}?#{[h: token]}")

      assert render(view) =~ "That table has closed"
    end

    test "opens the lobby a finished game on the other slot offered", %{conn: conn} do
      lobby = Ecto.UUID.generate()
      r = Slot.rematch_token(lobby)

      {:ok, _view, _html} =
        live(anon_conn(conn, unique("anon_")), ~p"/play/private/#{lobby}?#{[r: r]}")

      assert PrivateQueueManager.queue_exists?(lobby)
      assert Slot.verify_rematch(r, Ecto.UUID.generate()) == :error
    end
  end

  test "a game that ends on a draining slot frees the seat at once", %{conn: conn} do
    user = unique("anon_")
    game = seat_in_game(user)
    {:ok, view, _html} = live(anon_conn(conn, user), ~p"/game/#{game}")
    set_draining()

    send(view.pid, {:game_end, game})
    assert_redirect(view, "/play")
    assert ActiveGames.find_game(user) == nil
  end

  test "final scores stay up as their game ends on a draining slot, the seat free", %{conn: conn} do
    user = unique("anon_")
    game = seat_in_game(user)
    [{pid, _}] = Registry.lookup(Website45sV3.Registry, game)
    :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
    {:ok, view, _html} = live(anon_conn(conn, user), ~p"/game/#{game}")
    set_draining()

    send(view.pid, {:game_end, game})
    assert render(view) =~ "Game over"
    assert ActiveGames.find_game(user) == nil
  end

  describe "a page that slept through a release" do
    setup do
      latest = %{"assets/app.js" => "assets/app-#{String.duplicate("a", 32)}.js"}
      Phoenix.Config.put(Website45sV3Web.Endpoint, :cache_static_manifest_latest, latest)

      on_exit(fn ->
        Phoenix.Config.put(Website45sV3Web.Endpoint, :cache_static_manifest_latest, nil)
      end)
    end

    # The page's socket joins, naming the JavaScript it runs.
    defp join_with(conn, path, hash) do
      js = "https://fortyfives.net/assets/app-#{String.duplicate(hash, 32)}.js?vsn=d"
      conn = put_connect_params(conn, %{"_track_static" => [js], "_mounts" => 1})
      {:ok, view, _html} = live(conn, path)
      view
    end

    test "loads again, with the new release's files", %{conn: conn} do
      for path <- ["/", "/play", "/rules"] do
        assert_push_event(join_with(conn, path, "b"), "ff-reload", %{})
      end
    end

    test "is left alone when its files are the current ones", %{conn: conn} do
      refute_push_event(join_with(conn, "/play", "a"), "ff-reload", %{}, 100)
    end
  end

  test "browsers keep no copy of a page, which names one release's files", %{conn: conn} do
    assert conn |> get(~p"/rules") |> get_resp_header("cache-control") == ["no-store"]
  end
end
