defmodule Website45sV3Web.QueueLiveTest do
  # These tests exercise globally named processes (QueueStarter,
  # BotSupervisor, ActiveGames), so they must not run alongside other tests.
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query
  import ExUnit.CaptureLog

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueStarter
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3Web.Presence

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  defp create_private_lobby(owner_id) do
    private_id = Ecto.UUID.generate()
    :ok = PrivateQueueManager.create_queue(private_id, owner_id)
    private_id
  end

  # A browser with the page in front of its visitor (`on_screen/1`).
  defp anon_conn(conn, user_id) do
    conn
    |> on_screen()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user_id)
  end

  # Starts a real game seating `user_id` with three bot seats, as the public
  # queue would after "Play vs Bots".
  defp start_active_game(user_id) do
    n = System.unique_integer([:positive])
    game_name = "qlt_game_#{n}"

    players = [
      {"Me", user_id},
      {"Ann", "bot_#{n}_a"},
      {"Ben", "bot_#{n}_b"},
      {"Cat", "bot_#{n}_c"}
    ]

    {:ok, pid} = GameSupervisor.start_game(game_name, players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {game_name, pid}
  end

  defp kill_all_bots do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(BotSupervisor), is_pid(pid) do
      Process.exit(pid, :kill)
    end
  end

  defp game_pid(game_name) do
    [{pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
    pid
  end

  defp kill_game(game_name) do
    case Registry.lookup(Website45sV3.Registry, game_name) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end
  end

  defp wait_until(fun, tries \\ 100) do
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

  # Shuts a LiveView down the way closing its browser tab does: the process
  # exits and `terminate/2` runs.
  defp close_tab(view) do
    GenServer.stop(view.pid, :normal)
    wait_until(fn -> not Process.alive?(view.pid) end)
  end

  # Closes a LiveView the way a phone does when its browser goes to the
  # background or the network drops: the socket closes under it.
  defp drop_connection(view) do
    # The test is linked to the view through LiveViewTest's proxy.
    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    GenServer.stop(view.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  # The player's page is at the game's table: only a tap on Next game from
  # someone there starts the next game.
  defp at_table(pid, user_id) do
    game = GameController.get_game_state(pid).game_name
    {:ok, _ref} = Presence.track(self(), game, user_id, %{})
    wait_until(fn -> user_id in GameController.get_game_state(pid).active_players end)
  end

  # Whether `player_id`'s GameController.leave/3 call waits in the game's
  # mailbox.
  defp leave_queued?(pid, player_id) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, {:leave, ^player_id, _, _}}, &1))
  end

  defp queue_metas(topic, user_id) do
    case Presence.get_by_key(topic, user_id) do
      %{metas: metas} -> metas
      [] -> []
    end
  end

  defp player_cards(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".player-card")
    |> Enum.map(&LazyHTML.text/1)
  end

  # The public queue's seats in seat order; an open seat reads "Open".
  defp seat_names(html) do
    doc = LazyHTML.from_fragment(html)

    for n <- 0..3,
        do: doc |> LazyHTML.query("#queue-seat-#{n}") |> LazyHTML.text() |> String.trim()
  end

  defp seat_count(view), do: view |> render() |> seat_boxes()

  defp seat_boxes(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#queue-seats .seat-pair > *")
    |> Enum.count()
  end

  defp holders_of(user) do
    QueueStarter
    |> :sys.get_state()
    |> Map.fetch!(:holders)
    |> Enum.count(&(elem(&1, 1).key == user))
  end

  describe "signing in from a lobby" do
    test "the private lobby's links return to it, through registering and logging in",
         %{conn: conn} do
      lobby = "/play/private/#{create_private_lobby(unique("owner"))}"
      query = URI.encode_query(return_to: lobby)

      {:ok, _lv, html} = live(conn, lobby)
      assert html =~ ~s(href="/users/register?#{Plug.HTML.html_escape(query)}")
      assert html =~ ~s(href="/users/log_in?#{Plug.HTML.html_escape(query)}")

      conn = get(conn, "/users/register?#{query}")
      assert get_session(conn, :user_return_to) == lobby

      user = Website45sV3.AccountsFixtures.user_fixture()

      conn =
        post(conn, ~p"/users/log_in", %{
          "user" => %{
            "username_or_email" => user.email,
            "password" => Website45sV3.AccountsFixtures.valid_user_password()
          }
        })

      assert redirected_to(conn) == lobby
    end

    test "the public lobby's links return to it", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/play")
      assert html =~ "/users/log_in?return_to=%2Fplay"
    end

    test "other pages' links carry no lobby", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/rules")
      assert html =~ ~s(href="/users/log_in")
    end
  end

  describe "session identity" do
    test "mounting without a session user id fails instead of sharing an identity" do
      conn = Phoenix.ConnTest.build_conn() |> Phoenix.ConnTest.init_test_session(%{})

      assert_raise RuntimeError, ~r/user_id missing from the session/, fn ->
        live_isolated(conn, Website45sV3Web.QueueLive, session: %{})
      end
    end
  end

  describe "tabs" do
    test "the tab is chosen by the URL and unknown tabs fall back to the queue", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/play?tab=private")
      assert html =~ "Create Private Game"
      refute html =~ "Join Queue"

      {:ok, _view, html} = live(conn, ~p"/play?tab=<script>")
      assert html =~ "Join Queue"
      refute html =~ "Create Private Game"
    end

    test "switching tabs patches the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/play")

      html = view |> element("a.tab", "Play a Friend") |> render_click()
      assert_patch(view, ~p"/play?tab=private")
      assert html =~ "Create Private Game"

      view |> element("a.tab", "Public Queue") |> render_click()
      assert_patch(view, ~p"/play")
      assert render(view) =~ "Join Queue"
    end

    test "a lobby's page keeps the tabs, and Play a Friend leads back to it", %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)
      {:ok, view, _} = live(conn, ~p"/play?tab=private")

      {:error, {:live_redirect, %{to: lobby_path}}} = render_click(view, "create_private")
      {:ok, lobby, html} = live(conn, lobby_path)
      assert has_element?(lobby, ~s(a.tab[href="/play?tab=public"]), "Public Queue")
      assert has_element?(lobby, ~s(.tab.active[aria-current="page"]), "Play a Friend")
      refute html =~ "Join Private Game"
      close_tab(lobby)

      {:ok, queue, _} = live(conn, ~p"/play?tab=public")

      assert {:error, {:live_redirect, %{to: ^lobby_path}}} =
               queue |> element("a.tab", "Play a Friend") |> render_click()

      assert {:error, {:live_redirect, %{to: ^lobby_path}}} = live(conn, ~p"/play?tab=private")
    end
  end

  describe "going back to a friend table" do
    setup do
      RateLimiter.reset()
      on_exit(&RateLimiter.reset/0)
    end

    test "/play leads to the table the player sat down at, once its page is gone", %{conn: conn} do
      code = code_lobby(unique("qlt_user_"))
      friend = unique("qlt_user_")
      conn = anon_conn(conn, friend)
      path = "/play/#{code}"

      assert {:ok, _queue, _html} = live(conn, ~p"/play")

      {:ok, lobby, _html} = live(conn, path)
      assert has_element?(lobby, ".seat-mine")
      close_tab(lobby)
      wait_until(fn -> not PrivateQueueManager.seated?(code, friend) end)

      # The request itself is sent on, and the page seats them again.
      assert conn |> get(~p"/play") |> redirected_to(302) == path
      assert {:error, {:live_redirect, %{to: ^path}}} = live(conn, ~p"/play")
      {:ok, back, _html} = live(conn, path)
      assert has_element?(back, ".seat-mine")
    end

    test "the Public Queue tab is the queue, and joining it leaves the table behind",
         %{conn: conn} do
      code = code_lobby(unique("qlt_user_"))
      friend = unique("qlt_user_")
      conn = anon_conn(conn, friend)
      {:ok, lobby, _html} = live(conn, "/play/#{code}")
      close_tab(lobby)

      {:ok, queue, html} = live(conn, ~p"/play?tab=public")
      assert html =~ "Join Queue"

      # The queue's own tab does not send them back either.
      queue |> element("a.tab", "Public Queue") |> render_click()
      assert render(queue) =~ "Join Queue"

      render_click(queue, "join")
      on_exit(fn -> QueueStarter.remove_player({"Anonymous", friend}) end)
      assert PrivateQueueManager.table_of(friend) == nil
      assert {:ok, _queue, _html} = live(conn, ~p"/play")
    end

    test "Leave Game gives up the seat and the table; its code brings them back", %{conn: conn} do
      code = code_lobby(unique("qlt_user_"))
      friend = unique("qlt_user_")
      conn = anon_conn(conn, friend)
      {:ok, lobby, _html} = live(conn, "/play/#{code}")
      assert has_element?(lobby, ".seat-mine")
      assert has_element?(lobby, "#add-bot-button")

      assert {:error, {:live_redirect, %{to: "/play?tab=private"}}} =
               lobby |> element("#leave-table-button", "Leave Game") |> render_click()

      refute PrivateQueueManager.seated?(code, friend)
      assert {:ok, _queue, html} = live(conn, ~p"/play")
      assert html =~ "Join Queue"

      {:ok, panel, html} = live(conn, ~p"/play?tab=private")
      assert html =~ "Create Private Game"

      assert {:error, {:live_redirect, %{to: to}}} =
               panel |> form("#code-form", code: code) |> render_submit()

      {:ok, back, _html} = live(conn, to)
      assert has_element?(back, ".seat-mine")
      assert PrivateQueueManager.table_of(friend) == code
    end

    test "a table that has closed is not gone back to", %{conn: conn} do
      owner = unique("qlt_user_")
      code = code_lobby(owner)
      conn = anon_conn(conn, owner)
      assert {:error, {:live_redirect, %{to: _path}}} = live(conn, ~p"/play")

      :sys.replace_state(PrivateQueueManager, &%{&1 | queues: Map.delete(&1.queues, code)})
      assert {:ok, _queue, html} = live(conn, ~p"/play")
      assert html =~ "Join Queue"
    end
  end

  describe "two tabs of one session" do
    setup do
      # Stragglers from other tests leave the queue asynchronously.
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      :ok
    end

    test "closing a tab that never joined keeps the other tab's queue entry", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(~p"/play")

      assert render_click(tab_a, "join") =~ ~s(id="leave-queue-button")
      assert QueueStarter.player_count() == 1

      close_tab(tab_b)

      assert QueueStarter.player_count() == 1
      wait_until(fn -> length(queue_metas("queue", user)) == 1 end)
      assert render(tab_a) =~ ~s(id="leave-queue-button")

      close_tab(tab_a)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
    end

    test "joining in one tab shows the player queued in the other", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(~p"/play")

      render_click(tab_a, "join")

      wait_until(fn -> has_element?(tab_b, "#leave-queue-button") end)
      assert render(tab_b) =~ ~s(id="leave-queue-button")
      assert seat_names(render(tab_b)) == ["You", "Open", "Open", "Open"]

      # The other tab holds the place too: closing the first keeps it.
      close_tab(tab_a)
      assert QueueStarter.player_count() == 1
      close_tab(tab_b)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
    end

    test "a player queued from two tabs stays queued until the last tab closes", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(~p"/play")

      render_click(tab_a, "join")
      render_click(tab_b, "join")
      assert QueueStarter.player_count() == 1
      assert [_, _] = queue_metas("queue", user)

      close_tab(tab_b)
      assert QueueStarter.player_count() == 1
      assert [_meta] = queue_metas("queue", user)

      close_tab(tab_a)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      assert queue_metas("queue", user) == []
    end

    test "a player with two tabs is shown as one seat", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(~p"/play")

      render_click(tab_a, "join")
      render_click(tab_b, "join")

      assert seat_names(render(tab_a)) == ["You", "Open", "Open", "Open"]
      assert seat_names(render(tab_b)) == ["You", "Open", "Open", "Open"]

      close_tab(tab_a)
      close_tab(tab_b)
    end

    test "closing one of two lobby tabs keeps the seat", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      path = ~p"/play/private/#{private_id}"

      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(path)
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(path)

      assert has_element?(tab_a, ".seat-mine")
      assert [{_name, ^user}] = PrivateQueueManager.queue_players(private_id)

      close_tab(tab_b)

      assert [{_name, ^user}] = PrivateQueueManager.queue_players(private_id)
      assert has_element?(tab_a, ".seat-mine")

      close_tab(tab_a)
      wait_until(fn -> PrivateQueueManager.queue_players(private_id) == [] end)
    end
  end

  describe "leaving" do
    test "leaving removes the player and their card", %{conn: conn} do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      render_click(view, "join")
      assert QueueStarter.player_count() == 1

      html = render_click(view, "leave")
      assert html =~ "Join Queue"
      assert player_cards(html) == []
      assert QueueStarter.player_count() == 0
      assert queue_metas("queue", user) == []
    end

    test "Leave takes the player out of every page that holds their place", %{conn: conn} do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(tab_a, "join")
      render_click(tab_b, "join")
      assert holders_of(user) == 2

      html = render_click(tab_a, "leave")

      assert QueueStarter.player_count() == 0
      assert holders_of(user) == 0
      assert html =~ ~s(id="join-queue-button")
      wait_until(fn -> has_element?(tab_b, "#join-queue-button") end)
      assert render(tab_b) =~ ~s(id="join-queue-button")
      refute has_element?(tab_b, ".seat-mine")
      wait_until(fn -> queue_metas("queue", user) == [] end)

      # Closing the other page later is no second departure.
      close_tab(tab_b)
      assert [%{data: %{"reason" => "explicit"}}] = departures(user)
    end

    test "Leave after a reconnect, while the page from before it is still alive",
         %{conn: conn} do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, before, _html} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(before, "join")

      # A phone's socket dropped; the server has not noticed yet, so the
      # old page still holds the place when the reconnected one mounts.
      {:ok, now, html} = conn |> anon_conn(user) |> live(~p"/play")
      assert html =~ ~s(id="leave-queue-button")
      assert has_element?(now, "#leave-queue-button")
      assert holders_of(user) == 2

      render_click(now, "leave")

      assert QueueStarter.player_count() == 0
      assert holders_of(user) == 0
      assert Process.alive?(before.pid)
      wait_until(fn -> has_element?(before, "#join-queue-button") end)

      # The old page finally closing changes nothing.
      close_tab(before)
      assert QueueStarter.player_count() == 0
    end

    test "Leave takes the player's bots out with them, whichever page holds them",
         %{conn: conn} do
      on_exit(&kill_all_bots/0)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      wait_until(fn -> BotSupervisor.bot_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, tab_a, _html} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, tab_b, _html} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(tab_a, "join")
      render_click(tab_a, "request_bot")
      render_click(tab_a, "request_bot")
      wait_until(fn -> has_element?(tab_b, "#leave-queue-button") end)
      assert QueueStarter.player_count() == 3

      render_click(tab_b, "leave")

      assert QueueStarter.player_count() == 0
      wait_until(fn -> BotSupervisor.bot_count() == 0 end)
      wait_until(fn -> seat_names(render(tab_a)) == ["Open", "Open", "Open", "Open"] end)
    end
  end

  describe "Play vs bots on the rules page" do
    setup do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      :ok
    end

    defp stop_after(game_name) do
      on_exit(fn ->
        case Registry.lookup(Website45sV3.Registry, game_name) do
          [{pid, _}] -> Process.exit(pid, :kill)
          _ -> :ok
        end
      end)
    end

    test "starts a game against three bots once the page is live, past a person waiting",
         %{conn: conn} do
      waiting = unique("qlt_user_")
      me = unique("qlt_user_")
      {:ok, theirs, _html} = conn |> anon_conn(waiting) |> live(~p"/play")
      render_click(theirs, "join")
      assert QueueStarter.player_count() == 1

      conn = anon_conn(conn, me)

      # A preview or prefetch only fetches the page.
      assert conn |> get(~p"/play?start=bots") |> html_response(200)
      assert ActiveGames.find_game(me) == nil

      {:ok, view, _html} = live(conn, ~p"/play?start=bots")
      game_name = ActiveGames.find_game(me)
      assert is_binary(game_name)
      stop_after(game_name)
      assert_redirect(view, "/game/#{game_name}?tutorial=1")

      state = GameController.get_game_state(game_pid(game_name))
      assert [^me | bots] = state.player_ids
      assert Enum.all?(bots, &String.starts_with?(&1, "bot_"))
      assert state.player_map |> Map.values() |> Enum.sort() == ~w(Anonymous1 Bot1 Bot2 Bot3)

      # The person waiting is still waiting, on their own.
      assert QueueStarter.player_count() == 1
      assert ActiveGames.find_game(waiting) == nil
    end

    test "Play again starts one with no hand coached", %{conn: conn} do
      me = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play?start=again")
      game_name = ActiveGames.find_game(me)
      assert is_binary(game_name)
      stop_after(game_name)
      assert_redirect(view, "/game/#{game_name}")
    end

    test "a player in the queue leaves it for the bots game", %{conn: conn} do
      me = unique("qlt_user_")
      conn = anon_conn(conn, me)
      {:ok, queued, _html} = live(conn, ~p"/play")
      render_click(queued, "join")
      assert QueueStarter.player_count() == 1

      {:ok, view, _html} = live(conn, ~p"/play?start=bots")
      game_name = ActiveGames.find_game(me)
      stop_after(game_name)
      assert_redirect(view, "/game/#{game_name}?tutorial=1")
      wait_until(fn -> QueueStarter.player_count() == 0 end)
    end

    test "a player already seated in a game gets no second game", %{conn: conn} do
      me = unique("qlt_user_")
      {game_name, _pid} = start_active_game(me)
      {:ok, _view, html} = conn |> anon_conn(me) |> live(~p"/play?start=bots")
      assert html =~ "Rejoin or abandon your current game first."
      assert ActiveGames.find_game(me) == game_name
    end

    test "the lobby has no Play vs bots button", %{conn: conn} do
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play")
      refute has_element?(view, "#play-bots-button")
    end
  end

  describe "a private lobby of the player expiring" do
    test "leaves their page on the public queue as it was", %{conn: conn} do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(view, "join")

      send(view.pid, :queue_closed)

      assert has_element?(view, "#leave-queue-button")
      assert QueueStarter.player_count() == 1
      render_click(view, "leave")
      assert QueueStarter.player_count() == 0
    end

    test "leaves their page in another lobby as it was", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")

      send(view.pid, :queue_closed)

      assert has_element?(view, ".seat-mine")
      refute render(view) =~ "expired"
    end
  end

  describe "a page that mounts while its player is queued" do
    setup do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      :ok
    end

    test "shows them queued, from its first render, and holds their place", %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)
      {:ok, first, _html} = live(conn, ~p"/play")
      render_click(first, "join")

      # The static render, before any socket.
      assert conn |> get(~p"/play") |> html_response(200) =~ ~s(id="leave-queue-button")

      {:ok, second, html} = live(conn, ~p"/play")
      assert html =~ ~s(id="leave-queue-button")
      assert seat_names(html) == ["You", "Open", "Open", "Open"]
      assert has_element?(second, "#leave-queue-button")

      close_tab(first)
      assert QueueStarter.player_count() == 1
      assert render(second) =~ ~s(id="leave-queue-button")

      close_tab(second)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
    end

    test "a player who is not queued is not put in by opening the page", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, view, html} = conn |> anon_conn(user) |> live(~p"/play")

      assert html =~ ~s(id="join-queue-button")
      assert has_element?(view, "#join-queue-button")
      assert QueueStarter.player_count() == 0
      assert holders_of(user) == 0
    end
  end

  describe "the public queue's seats" do
    setup do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      :ok
    end

    test "four seats, taken in join order, the player's own reading You", %{conn: conn} do
      me = unique("qlt_user_")
      other = unique("qlt_user_")
      {:ok, mine, html} = conn |> anon_conn(me) |> live(~p"/play")
      {:ok, theirs, _html} = conn |> anon_conn(other) |> live(~p"/play")

      assert seat_names(html) == ["Open", "Open", "Open", "Open"]
      assert seat_boxes(html) == 4

      render_click(theirs, "join")
      html = render_click(mine, "join")
      assert seat_names(html) == ["Anonymous1", "You", "Open", "Open"]
      assert has_element?(mine, "#queue-seat-1.seat-mine")
      assert seat_count(mine) == 4

      wait_until(fn -> seat_names(render(theirs)) == ["You", "Anonymous2", "Open", "Open"] end)

      # The first to join leaves: everyone else keeps their seat.
      render_click(theirs, "leave")
      wait_until(fn -> seat_names(render(mine)) == ["Open", "You", "Open", "Open"] end)
      assert seat_count(mine) == 4

      render_click(mine, "leave")
    end

    test "an open seat is a button: it seats a visitor there and moves a queued player",
         %{conn: conn} do
      me = unique("qlt_user_")
      other = unique("qlt_user_")
      {:ok, mine, _html} = conn |> anon_conn(me) |> live(~p"/play")
      {:ok, theirs, _html} = conn |> anon_conn(other) |> live(~p"/play")

      html = mine |> element("button#queue-seat-2") |> render_click()
      assert seat_names(html) == ["Open", "Open", "You", "Open"]
      assert has_element?(mine, "#leave-queue-button")
      assert seat_boxes(html) == 4

      wait_until(fn -> seat_names(render(theirs)) == ["Open", "Open", "Anonymous1", "Open"] end)

      # A taken seat is no button, and asking for it by hand moves nobody.
      refute has_element?(theirs, "button#queue-seat-2")
      html = theirs |> element("button#queue-seat-3") |> render_click()
      assert seat_names(html) == ["Open", "Open", "Anonymous1", "You"]
      html = render_hook(theirs, "sit", %{"seat" => "2"})
      assert seat_names(html) == ["Open", "Open", "Anonymous1", "You"]

      # In the queue, an open seat moves the player to it.
      html = mine |> element("button#queue-seat-0") |> render_click()
      assert seat_names(html) == ["You", "Open", "Open", "Anonymous2"]
      wait_until(fn -> seat_names(render(theirs)) == ["Anonymous1", "Open", "Open", "You"] end)

      render_click(mine, "leave")
      render_click(theirs, "leave")
    end

    test "the swap button changes partners for everyone, and only the queued can use it",
         %{conn: conn} do
      me = unique("qlt_user_")
      other = unique("qlt_user_")
      {:ok, mine, _html} = conn |> anon_conn(me) |> live(~p"/play")
      {:ok, theirs, _html} = conn |> anon_conn(other) |> live(~p"/play")
      {:ok, visitor, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play")

      render_click(theirs, "join")
      assert has_element?(theirs, "#swap-partners[disabled]")
      render_click(mine, "join")
      wait_until(fn -> has_element?(theirs, "#swap-partners:not([disabled])") end)
      assert has_element?(visitor, "#swap-partners[disabled]")

      html = mine |> element("#swap-partners") |> render_click()
      assert seat_names(html) == ["Anonymous1", "Open", "You", "Open"]
      wait_until(fn -> seat_names(render(theirs)) == ["You", "Open", "Anonymous2", "Open"] end)

      # A page that is not in the queue moves nobody.
      render_hook(visitor, "swap_partners", %{})
      assert seat_names(render(mine)) == ["Anonymous1", "Open", "You", "Open"]

      render_click(mine, "leave")
      render_click(theirs, "leave")
    end

    test "out of the queue, no seat reads You and the page says so", %{conn: conn} do
      me = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")
      render_click(view, "join")

      html = render_click(view, "leave")

      assert html =~ ~s(id="join-queue-button")
      refute html =~ ~s(id="leave-queue-button")
      assert seat_names(html) == ["Open", "Open", "Open", "Open"]
      refute has_element?(view, ".seat-mine")
      assert has_element?(view, "#join-queue-button")
      refute has_element?(view, "#leave-queue-button")
    end
  end

  describe "Join and Leave back to back" do
    setup do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
    end

    test "each tap counts", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      # The button holds itself until the server answers.
      assert view |> element("#join-queue-button[phx-disable-with]") |> has_element?()

      render_click(view, "join")
      assert QueueStarter.player_count() == 1
      render_click(view, "leave")
      assert QueueStarter.player_count() == 0
      render_click(view, "join")
      assert QueueStarter.player_count() == 1
      render_click(view, "leave")
      render_click(view, "request_bot")
      assert QueueStarter.player_count() == 2
    end
  end

  defp departures(user), do: site_events(user, "queue_leave")

  defp site_events(user, name) do
    Website45sV3.Repo.all(
      from(e in Website45sV3.Analytics.SiteEvent,
        where: e.player_id == ^user and e.name == ^name
      )
    )
  end

  describe "queue departure analytics" do
    test "a private lobby's events carry its tag", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      tag = PrivateQueueManager.lobby_tag(private_id)
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")
      render_click(view, "leave")

      assert [%{data: %{"lobby" => ^tag}}] = site_events(user, "page_view")
      assert [%{data: %{"lobby" => ^tag, "queue" => "private"}}] = site_events(user, "queue_join")

      assert [%{data: %{"lobby" => ^tag, "reason" => "explicit"}}] =
               site_events(user, "queue_leave")
    end

    test "creating a private lobby records its tag", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/play?tab=private")

      assert {:error, {:live_redirect, %{to: "/play/" <> private_id}}} =
               render_click(view, "create_private")

      tag = PrivateQueueManager.lobby_tag(private_id)
      assert [%{data: %{"lobby" => ^tag}}] = site_events(user, "private_created")
    end

    test "closing the public queue records the departure", %{conn: conn} do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(view, "join")
      close_tab(view)
      assert QueueStarter.player_count() == 0
      assert [%{data: %{"reason" => "disconnect", "queue" => "public"}}] = departures(user)
    end

    test "a lobby killed without terminate/2 still leaves the queue", %{conn: conn} do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user = unique("qlt_user_")
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(view, "join")
      assert QueueStarter.player_count() == 1

      # A live navigation to another lobby page: Phoenix shuts the old
      # LiveView down with an exit signal, and terminate/2 does not run.
      Process.flag(:trap_exit, true)
      Process.exit(view.pid, :kill)

      wait_until(fn -> QueueStarter.player_count() == 0 end)
      wait_until(fn -> departures(user) != [] end)

      # `hinted` is said here too: missing, it read as "no hint shown".
      assert [%{data: %{"reason" => "disconnect", "queue" => "public", "hinted" => false}}] =
               departures(user)
    end

    test "only the last tab closing records a departure with its wait", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      path = ~p"/play/private/#{private_id}"
      {:ok, tab_a, _} = conn |> anon_conn(user) |> live(path)
      {:ok, tab_b, _} = conn |> anon_conn(user) |> live(path)
      render_click(tab_a, "join")
      render_click(tab_b, "join")

      close_tab(tab_a)
      assert departures(user) == []
      close_tab(tab_b)

      assert [%{data: %{"reason" => "disconnect", "queue" => "private", "waited_ms" => wait}}] =
               departures(user)

      assert is_integer(wait) and wait >= 0
    end

    test "explicit leave is idempotent and closing the tab does not count twice", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      render_click(view, "leave")
      render_click(view, "leave")
      close_tab(view)
      assert [%{data: %{"reason" => "explicit"}}] = departures(user)
    end

    test "Leave at a private table is out on every tab; closing one tab is not",
         %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      path = ~p"/play/private/#{private_id}"
      {:ok, tab_a, _} = conn |> anon_conn(user) |> live(path)
      {:ok, tab_b, _} = conn |> anon_conn(user) |> live(path)
      render_click(tab_a, "join")
      render_click(tab_b, "join")
      {:ok, tab_c, _} = conn |> anon_conn(user) |> live(path)
      assert has_element?(tab_c, ".seat-mine")

      # A tab closing leaves the seat with the others.
      close_tab(tab_c)
      assert [{_, ^user}] = PrivateQueueManager.queue_players(private_id)
      assert departures(user) == []

      render_click(tab_a, "leave")

      assert PrivateQueueManager.queue_players(private_id) == []
      assert [%{data: %{"reason" => "explicit"}}] = departures(user)
      wait_until(fn -> not has_element?(tab_b, ".seat-mine") end)

      # Nothing more to record when the tabs close.
      close_tab(tab_a)
      close_tab(tab_b)
      assert length(departures(user)) == 1
    end

    test "a matched player leaving the lobby is not a queue drop-off", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user}")
      {:ok, view, _} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")
      for _ <- 1..3, do: render_click(view, "request_bot")
      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)
      wait_until(fn -> not Process.alive?(view.pid) end)
      assert departures(user) == []
    end
  end

  describe "rejoin banner" do
    test "the lobby offers rejoin instead of the queue while a game is running", %{conn: conn} do
      user = unique("qlt_user_")
      {game_name, _pid} = start_active_game(user)

      {:ok, _view, html} = conn |> anon_conn(user) |> live(~p"/play")

      assert html =~ "You have a game in progress"
      assert html =~ "Playing with Ann, Ben, Cat"
      assert html =~ "/game/#{game_name}"
      refute html =~ "Join Queue"
      refute html =~ "Play vs Bots"
    end

    test "Abandon says what leaving does to the table", %{conn: conn} do
      # Only bots with them: the game ends.
      alone = unique("qlt_user_")
      start_active_game(alone)
      {:ok, view, _html} = conn |> anon_conn(alone) |> live(~p"/play")

      assert view |> element("#abandon-game-button") |> render() =~
               ~s(data-confirm="Abandon and end this game?")

      # Another person at the table: a bot takes the seat.
      me = unique("qlt_user_")
      friend = unique("qlt_user_")
      n = System.unique_integer([:positive])
      players = [{"Me", me}, {"Ann", "bot_#{n}_a"}, {"Friend", friend}, {"Cat", "bot_#{n}_c"}]
      {:ok, pid} = GameSupervisor.start_game("qlt_game_#{n}", players)
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")

      assert view |> element("#abandon-game-button") |> render() =~
               ~s(data-confirm="Abandon this game? A bot takes your seat.")
    end

    test "the banner survives a page reload", %{conn: conn} do
      user = unique("qlt_user_")
      {game_name, _pid} = start_active_game(user)

      # Two independent mounts (e.g. closing the tab and coming back) both
      # find the game — no PubSub race involved.
      {:ok, _view, html1} = conn |> anon_conn(user) |> live(~p"/play")
      {:ok, _view, html2} = conn |> anon_conn(user) |> live(~p"/play")

      assert html1 =~ "/game/#{game_name}"
      assert html2 =~ "/game/#{game_name}"
    end

    test "joining the queue is refused while a game is running", %{conn: conn} do
      # Stragglers from other tests leave the queue asynchronously.
      wait_until(fn -> QueueStarter.player_count() == 0 end)

      user = unique("qlt_user_")
      {_game_name, _pid} = start_active_game(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      assert render_click(view, "join") =~ "Rejoin or abandon your current game first"
      assert QueueStarter.player_count() == 0

      assert [%{data: %{"action" => "join", "reason" => "already_in_game", "queue" => "public"}}] =
               site_events(user, "refused")
    end

    test "abandoning a game against bots ends it and frees the user to queue", %{conn: conn} do
      user = unique("qlt_user_")
      {_game_name, game_pid} = start_active_game(user)
      ref = Process.monitor(game_pid)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      html = render_click(view, "abandon_game")
      refute html =~ "Rejoin Game"

      assert_receive {:DOWN, ^ref, :process, ^game_pid, :normal}, 500
      assert ActiveGames.find_game(user) == nil

      assert render_click(view, "join") =~ ~s(id="leave-queue-button")
    end

    test "Abandon on a stale card leaves a newer game alone", %{conn: conn} do
      user = unique("qlt_user_")
      {_old, old_pid} = start_active_game(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      # The card's game is gone without a word to this tab; the player has
      # sat down in another since.
      ref = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}
      wait_until(fn -> ActiveGames.find_game(user) == nil end)
      {new_game, new_pid} = start_active_game(user)

      render_click(view, "abandon_game")

      assert ActiveGames.find_game(user) == new_game
      refute MapSet.member?(GameController.get_game_state(new_pid).abandoned_players, user)
    end

    test "an abandoned player cannot re-enter the game", %{conn: conn} do
      user = unique("qlt_user_")
      {game_name, game_pid} = start_active_game(user)

      ref = Process.monitor(game_pid)
      send(game_pid, {:abandon_game, user})
      assert_receive {:DOWN, ^ref, :process, ^game_pid, :normal}, 500

      assert {:error, {:redirect, %{to: "/play"}}} =
               conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
    end
  end

  describe "names" do
    test "a name someone at the table goes by gets a number" do
      players = [{"Mom", "a"}, {"Anonymous1", "b"}]
      assert Matchmaking.assign_display_name("mom", players) == "mom 2"
      assert Matchmaking.assign_display_name("Dad", players) == "Dad"
      assert Matchmaking.assign_display_name("Anonymous", players) == "Anonymous2"

      assert Matchmaking.rename([{"Mom", "a"}, {"Anonymous1", "b"}], "b", "Mom") ==
               [{"Mom", "a"}, {"Mom 2", "b"}]
    end

    test "a player without an account names themselves; their seat follows", %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)
      {:ok, view, _html} = live(conn, ~p"/play?tab=private")

      {:error, {:live_redirect, %{to: "/play/" <> private_id = path}}} =
        render_click(view, "create_private")

      {:ok, lobby, _html} = live(conn, path)
      # The name shows with a pencil; the field opens on a tap.
      refute has_element?(lobby, "#name-form")
      assert has_element?(lobby, "#edit-name-button", "Anonymous")
      lobby |> element("#edit-name-button") |> render_click()
      assert has_element?(lobby, "#name-input[placeholder=Anonymous]")

      lobby |> form("#name-form", %{name: "Mom"}) |> render_submit()
      assert_push_event(lobby, "store-name", %{name: "Mom"})
      # Saved, the field closes and the pencil shows the new name.
      refute has_element?(lobby, "#name-form")
      assert has_element?(lobby, "#edit-name-button", "Mom")
      assert [{"Mom", ^user}] = PrivateQueueManager.queue_players(private_id)
      assert player_cards(render(lobby)) == ["Mom"]
      assert [%{display_name: "Mom"}] = queue_metas("private_queue:#{private_id}", user)

      lobby |> element("#edit-name-button") |> render_click()
      lobby |> form("#name-form", %{name: "Bot2"}) |> render_submit()
      # Refused, the field stays open with the reason.
      assert has_element?(lobby, "#name-error", "Taken")
      # The refused name stays in the field, to be changed and not retyped.
      assert has_element?(lobby, "#name-input[value=Bot2]")
      # A site name is nobody's account: no sign-in offered.
      refute has_element?(lobby, "#name-error a")
      assert [{"Mom", ^user}] = PrivateQueueManager.queue_players(private_id)

      # An account's name may be theirs: sign-in, name filled in, back here.
      Website45sV3.AccountsFixtures.user_fixture(%{username: "Grandpa"})
      lobby |> form("#name-form", %{name: "grandpa"}) |> render_submit()
      assert has_element?(lobby, "#name-error", "Taken · Sign in")
      assert has_element?(lobby, "#name-input[value=grandpa]")

      href = "/users/log_in?" <> URI.encode_query(return_to: path, username: "grandpa")
      assert has_element?(lobby, ~s(#name-error a[href="#{href}"]), "Sign in")

      assert [{"Mom", ^user}] = PrivateQueueManager.queue_players(private_id)

      # Escape closes it unsaved.
      lobby |> element("#name-input") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(lobby, "#name-form")
      refute has_element?(lobby, "#name-error")

      # Emptied, it is Anonymous again.
      lobby |> element("#edit-name-button") |> render_click()
      # Reopened, the field holds the name in use, not the refused one.
      assert has_element?(lobby, "#name-input[value=Mom]")
      lobby |> form("#name-form", %{name: " "}) |> render_submit()
      assert_push_event(lobby, "store-name", %{name: ""})
      refute has_element?(lobby, "#name-error")
      assert [{"Anonymous1", ^user}] = PrivateQueueManager.queue_players(private_id)
    end

    test "the name saved on the device is the player's on the next visit", %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)

      {:ok, view, _html} =
        conn |> put_connect_params(%{"_name" => "Gran"}) |> live(~p"/play?tab=private")

      assert has_element?(view, "#edit-name-button", "Gran")
      view |> element("#edit-name-button") |> render_click()
      assert has_element?(view, "#name-input[value=Gran]")

      {:error, {:live_redirect, %{to: "/play/" <> private_id = path}}} =
        render_click(view, "create_private")

      {:ok, _lobby, _html} =
        conn |> put_connect_params(%{"_name" => "Gran"}) |> on_screen() |> live(path)

      assert [{"Gran", ^user}] = PrivateQueueManager.queue_players(private_id)

      # One that no longer passes is dropped.
      {:ok, view, _html} =
        conn |> put_connect_params(%{"_name" => "Bot3"}) |> live(~p"/play?tab=public")

      assert has_element?(view, "#edit-name-button", "Anonymous")
    end

    test "a player waiting in the public queue is renamed there", %{conn: conn} do
      user = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")
      render_click(view, "join")
      on_exit(fn -> QueueStarter.remove_player({"", user}) end)

      view |> element("#edit-name-button") |> render_click()
      view |> form("#name-form", %{name: "Uncle_Bob"}) |> render_submit()
      {_version, players} = QueueStarter.players()
      assert {"Uncle_Bob", user} in players
    end

    test "a signed-in player goes by their username, with no name to fill in", %{conn: conn} do
      user = Website45sV3.AccountsFixtures.user_fixture()
      {:ok, view, _html} = conn |> log_in_user(user) |> live(~p"/play")
      refute has_element?(view, "#name-form")
      refute has_element?(view, "#edit-name-button")
    end
  end

  # Codes of no table, handed out or not.
  defp free_codes(count) do
    Stream.repeatedly(&TableCode.generate/0)
    |> Stream.uniq()
    |> Stream.reject(&(TableCodes.known?(&1) or PrivateQueueManager.queue_exists?(&1)))
    |> Enum.take(count)
  end

  defp code_lobby(owner) do
    code = PrivateQueueManager.new_code()
    :ok = PrivateQueueManager.create_queue(code, owner)
    code
  end

  describe "table codes" do
    setup do
      RateLimiter.reset()
      on_exit(&RateLimiter.reset/0)
    end

    test "a new table is named by a code, its link shown without the scheme", %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)
      {:ok, view, _html} = live(conn, ~p"/play?tab=private")

      {:error, {:live_redirect, %{to: "/play/" <> code = path}}} =
        render_click(view, "create_private")

      assert code =~ ~r/\A[BCDFGHJKLMNPQRSTVWXZ]{4}\z/
      {:ok, lobby, _html} = live(conn, path)
      assert has_element?(lobby, "#share_link .share-link-code", code)
      assert has_element?(lobby, ~s(#share_link[data-url$="/play/#{code}"]))
      refute render(lobby) =~ ~r{share-link-base">https?://}
    end

    test "a code typed any way joins its table", %{conn: conn} do
      code = code_lobby(unique("qlt_user_"))
      friend = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(friend) |> live(~p"/play?tab=private")
      lower = String.downcase(code)
      typed = String.slice(lower, 0, 2) <> " " <> String.slice(lower, 2, 2)

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> form("#code-form", code: typed) |> render_submit()

      assert to == "/play/#{code}"
      {:ok, lobby, _html} = conn |> anon_conn(friend) |> live(to)
      assert Enum.any?(PrivateQueueManager.queue_players(code), &match?({_, ^friend}, &1))
      assert has_element?(lobby, ".seat-mine")
    end

    test "a player at their own table can go to a friend's by its code", %{conn: conn} do
      friend_code = code_lobby(unique("qlt_user_"))
      me = unique("qlt_user_")
      mine = code_lobby(me)
      {:ok, lobby, _html} = conn |> anon_conn(me) |> live("/play/#{mine}")
      render_click(lobby, "join")

      assert {:error, {:live_redirect, %{to: to}}} =
               lobby |> form("#code-form", code: friend_code) |> render_submit()

      assert to == "/play/#{friend_code}"
    end

    test "a code that opens nothing says why and stays in the field", %{conn: conn} do
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play?tab=private")

      assert view |> form("#code-form", code: "zz") |> render_submit() =~ "Codes are 4 letters"

      [missing] = free_codes(1)
      html = view |> form("#code-form", code: missing) |> render_submit()
      assert html =~ "No table #{missing}"
      assert has_element?(view, ~s(#code-input[value="#{missing}"][aria-invalid="true"]))
    end

    test "the code of the table you are at says so and keeps your seat", %{conn: conn} do
      me = unique("qlt_user_")
      mine = code_lobby(me)
      {:ok, lobby, _html} = conn |> anon_conn(me) |> live("/play/#{mine}")
      assert has_element?(lobby, ".seat-mine")

      lobby |> form("#code-form", code: String.downcase(mine)) |> render_submit()
      assert has_element?(lobby, "#code-error", "You're already at table #{mine}")
      assert has_element?(lobby, ".seat-mine")
      assert [%{data: %{"result" => "own", "lobby" => ^mine}}] = site_events(me, "code_typed")
      assert site_events(me, "queue_leave") == []
    end

    test "four letters no code is made of name no table", %{conn: conn} do
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play?tab=private")
      assert view |> form("#code-form", code: "wkca") |> render_submit() =~ "No table WKCA"
    end

    test "what was typed is recorded with what came of it", %{conn: conn} do
      me = unique("qlt_user_")
      friend_code = code_lobby(unique("qlt_user_"))
      [missing] = free_codes(1)
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play?tab=private")

      for typed <- ["", "1234", "wk c", "someone@example.com", String.duplicate("x", 30), missing],
          do: view |> form("#code-form", code: typed) |> render_submit()

      link = "https://fortyfives.net/play/#{friend_code}"

      assert {:error, {:live_redirect, _to}} =
               view |> form("#code-form", code: link) |> render_submit()

      assert for(%{data: d} <- site_events(me, "code_typed"), do: {d["typed"], d["result"]}) == [
               {"", "blank"},
               {"1234", "not_a_code"},
               {"wk c", "not_a_code"},
               {"19 characters", "not_a_code"},
               {"30 characters", "not_a_code"},
               {missing, "no_table"},
               {"link to #{friend_code}", "open"}
             ]
    end

    test "a new table's code is remembered", %{conn: conn} do
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play?tab=private")

      {:error, {:live_redirect, %{to: "/play/" <> code}}} = render_click(view, "create_private")
      assert TableCodes.known?(code)
    end

    test "a closed table's link opens it again and seats whoever comes back", %{conn: conn} do
      [code] = free_codes(1)
      TableCodes.remember(code)
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)

      # A link preview draws the empty table and opens nothing.
      html = conn |> get("/play/#{code}") |> html_response(200)
      refute html =~ "No table"
      assert html =~ ~s(id="seat-0")
      refute PrivateQueueManager.queue_exists?(code)

      {:ok, view, _html} = live(conn, "/play/#{code}")
      assert has_element?(view, ".seat-mine")
      assert has_element?(view, "#share_link .share-link-code", code)
      assert [{_name, ^user}] = PrivateQueueManager.queue_players(code)

      # A friend finds it open, as any lobby.
      friend = unique("qlt_user_")
      {:ok, _view, _html} = build_conn() |> anon_conn(friend) |> live("/play/#{code}")
      assert length(PrivateQueueManager.queue_players(code)) == 2
    end

    test "a closed table reached by the socket alone loads its link again", %{conn: conn} do
      [code] = free_codes(1)
      TableCodes.remember(code)
      conn = anon_conn(conn, unique("qlt_user_"))

      # A live navigation: no request has asked the other slot about the
      # table, which may be playing there (`SlotRouting`).
      assert {:error, {:redirect, %{to: to}}} =
               conn
               |> put_connect_params(%{"_live_referer" => "https://fortyfives.net/play"})
               |> live("/play/#{code}")

      assert to == "/play/#{code}"
      refute PrivateQueueManager.queue_exists?(code)
    end

    test "a closed table's code typed on the tab goes to its table", %{conn: conn} do
      [code] = free_codes(1)
      TableCodes.remember(code)
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play?tab=private")

      # A request, not this page's socket: the table can be playing on a
      # slot this one is replacing (`SlotRouting`).
      assert {:error, {:redirect, %{to: to}}} =
               view |> form("#code-form", code: code) |> render_submit()

      assert to == "/play/#{code}"
    end

    test "opening closed tables is held to the network's budget for new ones", %{conn: conn} do
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)
      queue = Keyword.merge(limits[:queue] || [], max_create_ip: 1)

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :queue, queue)
      )

      [first, second] = free_codes(2)
      for code <- [first, second], do: TableCodes.remember(code)
      conn = anon_conn(conn, unique("qlt_user_"))

      {:ok, view, _html} = live(conn, "/play/#{first}")
      assert has_element?(view, ".seat-mine")

      {:ok, view, _html} = live(conn, "/play/#{second}")
      refute has_element?(view, ".seat-mine")
      assert render(view) =~ "Too many private games created from your network"
      refute PrivateQueueManager.queue_exists?(second)
    end

    test "a closed table's link that cannot open it keeps its address and says why",
         %{conn: conn} do
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)
      queue = Keyword.merge(limits[:queue] || [], max_create_ip: 1)

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :queue, queue)
      )

      [first, second] = free_codes(2)
      for code <- [first, second], do: TableCodes.remember(code)
      conn = anon_conn(conn, unique("qlt_user_"))

      # Seated at a friend table of their own.
      {:ok, mine, _html} = live(conn, "/play/#{first}")
      assert has_element?(mine, ".seat-mine")

      # The link as it comes back from the other slot (`SlotRouting`).
      {:ok, view, _html} = live(conn, "/play/#{second}?b=1")

      # Not led away to the table they are at.
      assert render(view) =~ "Too many private games created from your network"
      refute_redirected(view, "/play/#{first}")
    end

    test "a link to no table is the Play a Friend tab, with the code to correct", %{conn: conn} do
      [code] = free_codes(1)
      {:ok, view, html} = conn |> anon_conn(unique("qlt_user_")) |> live("/play/#{code}")

      assert html =~ "No table #{code}"
      assert has_element?(view, ~s(#code-input[value="#{code}"]))
      assert has_element?(view, "#create-private-button")
    end

    test "a code written another way goes to its proper address", %{conn: conn} do
      code = code_lobby(unique("qlt_user_"))
      conn = anon_conn(conn, unique("qlt_user_"))

      assert {:error, {:redirect, %{to: to}}} = live(conn, "/play/#{String.downcase(code)}")
      assert to == "/play/#{code}"
    end

    test "a table named by a UUID keeps its address, whatever letters are in it", %{conn: conn} do
      id = "0f0f1b10-1111-4111-8111-1111111111d1"
      host = unique("qlt_user_")
      :ok = PrivateQueueManager.create_queue(id, host)
      {:ok, view, _html} = conn |> anon_conn(host) |> live("/play/private/#{id}")
      assert has_element?(view, ".seat-mine")
    end

    test "after too many wrong codes a right one is refused too, but not at your own table",
         %{conn: conn} do
      owner = unique("qlt_user_")
      code = code_lobby(owner)
      guesser = anon_conn(conn, unique("qlt_user_"))
      {:ok, view, _html} = live(guesser, ~p"/play?tab=private")

      for wrong <- free_codes(20), do: view |> form("#code-form", code: wrong) |> render_submit()

      assert view |> form("#code-form", code: code) |> render_submit() =~ "Too many codes tried"
      {:ok, _view, html} = live(guesser, "/play/#{code}")
      assert html =~ "Too many codes tried"

      :ok = PrivateQueueManager.add_player(code, {"Mom", owner})
      {:ok, lobby, _html} = conn |> anon_conn(owner) |> live("/play/#{code}")
      assert has_element?(lobby, "#share_link")
    end
  end

  describe "a private table's seats" do
    test "the table's page seats its creator", %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)

      {:ok, view, _html} = live(conn, ~p"/play?tab=private")

      {:error, {:live_redirect, %{to: "/play/" <> private_id = path}}} =
        render_click(view, "create_private")

      assert PrivateQueueManager.queue_players(private_id) == []

      {:ok, lobby, _html} = live(conn, path)
      html = render(lobby)

      assert [{"Anonymous1", ^user}] = PrivateQueueManager.queue_players(private_id)
      assert html =~ "seat-mine"
      assert has_element?(lobby, ".seat-mine")
      refute has_element?(lobby, "#leave-queue-button")
      assert player_cards(html) == ["Anonymous"]
      assert [%{display_name: "Anonymous"}] = queue_metas("private_queue:#{private_id}", user)
    end

    test "an open seat on the Play a Friend tab makes a table with its creator in that seat",
         %{conn: conn} do
      user = unique("qlt_user_")
      conn = anon_conn(conn, user)

      {:ok, view, _html} = live(conn, ~p"/play?tab=private")

      {:error, {:live_redirect, %{to: "/play/" <> private_id = path}}} =
        view |> element("button#friend-seat-2") |> render_click()

      {:ok, lobby, _html} = live(conn, path)
      render(lobby)

      assert [nil, nil, %{id: ^user}, nil] = PrivateQueueManager.seating(private_id)
    end

    test "a lost connection frees the seat and coming back takes one", %{conn: conn} do
      user = unique("qlt_user_")
      friend = unique("qlt_user_")
      private_id = create_private_lobby(user)
      path = ~p"/play/private/#{private_id}"

      {:ok, friend_view, _html} = conn |> anon_conn(friend) |> live(path)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(path)
      render_click(view, "join")
      assert length(PrivateQueueManager.queue_players(private_id)) == 2

      drop_connection(view)

      wait_until(fn -> not PrivateQueueManager.seated?(private_id, user) end)
      wait_until(fn -> friend_view |> element("#add-bot-button") |> render() =~ "1/4" end)
      refute render(friend_view) =~ "away"

      {:ok, back, _html} = conn |> anon_conn(user) |> live(path)

      assert has_element?(back, ".seat-mine")
      assert length(PrivateQueueManager.queue_players(private_id)) == 2
    end

    test "leaving the lobby still gives the seat up at once", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")
      render_click(view, "leave")

      assert PrivateQueueManager.queue_players(private_id) == []
      refute PrivateQueueManager.seated?(private_id, user)
    end

    test "opening the link seats a visitor; there is no Join or Leave", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))
      visitor = unique("qlt_user_")

      {:ok, view, _html} = conn |> anon_conn(visitor) |> live(~p"/play/private/#{private_id}")

      assert [{_name, ^visitor}] = PrivateQueueManager.queue_players(private_id)
      assert has_element?(view, ".seat-mine")
      refute has_element?(view, "#join-queue-button")
      refute has_element?(view, "#leave-queue-button")
      assert has_element?(view, "#add-bot-button")
    end

    test "an open seat moves a seated player", %{conn: conn} do
      owner = unique("qlt_user_")
      friend = unique("qlt_user_")
      private_id = create_private_lobby(owner)
      path = ~p"/play/private/#{private_id}"
      seated = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.id)) end

      {:ok, owner_view, _html} = conn |> anon_conn(owner) |> live(path)
      render_click(owner_view, "join")
      assert seated.() == [owner, nil, nil, nil]
      assert has_element?(owner_view, ".seat-pair:first-child .player-card.seat-mine")
      refute has_element?(owner_view, "#seat-0")

      # The friend is seated as the owner's partner.
      {:ok, friend_view, _html} = conn |> anon_conn(friend) |> live(path)
      assert seated.() == [owner, nil, friend, nil]
      assert has_element?(friend_view, ".seat-pair:first-child .player-card.seat-mine")

      wait_until(fn -> not has_element?(owner_view, "#seat-2") end)

      # Then moves across the table.
      friend_view |> element("#seat-3") |> render_click()
      assert seated.() == [owner, nil, nil, friend]
      assert has_element?(friend_view, ".seat-pair:nth-child(2) .player-card.seat-mine")
      wait_until(fn -> has_element?(owner_view, "#seat-2") end)
    end

    test "the swap button changes partners once two are seated", %{conn: conn} do
      owner = unique("qlt_user_")
      friend = unique("qlt_user_")
      private_id = create_private_lobby(owner)
      path = ~p"/play/private/#{private_id}"
      seated = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.id)) end

      {:ok, owner_view, _html} = conn |> anon_conn(owner) |> live(path)
      render_click(owner_view, "join")
      assert has_element?(owner_view, "#swap-partners[disabled]")

      {:ok, friend_view, _html} = conn |> anon_conn(friend) |> live(path)
      assert seated.() == [owner, nil, friend, nil]

      friend_view |> element("#swap-partners") |> render_click()
      assert seated.() == [owner, nil, nil, friend]
      assert has_element?(friend_view, ".seat-pair:nth-child(2) .player-card.seat-mine")
      wait_until(fn -> has_element?(owner_view, "#swap-partners:not([disabled])") end)

      owner_view |> element("#swap-partners") |> render_click()
      assert seated.() == [owner, nil, friend, nil]
    end

    test "a second tab of a seated player moves them", %{conn: conn} do
      me = unique("qlt_user_")
      private_id = create_private_lobby(unique("qlt_user_"))
      path = ~p"/play/private/#{private_id}"
      seated = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.id)) end

      {:ok, tab_a, _html} = conn |> anon_conn(me) |> live(path)
      {:ok, tab_b, _html} = conn |> anon_conn(me) |> live(path)
      render_click(tab_b, "join")
      assert seated.() == [me, nil, nil, nil]

      wait_until(fn -> has_element?(tab_a, ".seat-mine") end)
      refute has_element?(tab_a, "#join-queue-button")

      tab_a |> element("#seat-2") |> render_click()
      assert seated.() == [nil, nil, me, nil]
    end

    test "a full lobby turns a fifth visitor away", %{conn: conn} do
      previous = Application.get_env(:website_45s_v3, :max_concurrent_games)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:website_45s_v3, :max_concurrent_games, previous),
          else: Application.delete_env(:website_45s_v3, :max_concurrent_games)
      end)

      # The server is at its game cap, so the full table cannot start yet.
      Application.put_env(:website_45s_v3, :max_concurrent_games, 0)
      private_id = create_private_lobby(unique("qlt_user_"))

      for n <- 1..4,
          do: :ok = PrivateQueueManager.add_player(private_id, {"P#{n}", unique("qlt_user_")})

      fifth = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(fifth) |> live(~p"/play/private/#{private_id}")

      assert render_click(view, "join") =~ "Table full"
      refute PrivateQueueManager.seated?(private_id, fifth)
      assert length(PrivateQueueManager.queue_players(private_id)) == 4

      # Leaves no game behind when the start is retried.
      for {_name, id} <- PrivateQueueManager.queue_players(private_id),
          do: PrivateQueueManager.remove_player(private_id, id)
    end

    test "seat moves are limited per player, far above what choosing partners takes",
         %{conn: conn} do
      RateLimiter.reset()
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")

      # Back and forth between seats 1 and 2.
      seats =
        for i <- 1..150 do
          render_click(view, "sit", %{"seat" => Integer.to_string(rem(i, 2) + 1)})
          Enum.find_index(PrivateQueueManager.seating(private_id), &(&1 && &1.id == user))
        end

      assert Enum.take(seats, 100) == List.flatten(List.duplicate([2, 1], 50))
      assert Enum.drop(seats, 100) |> Enum.uniq() == [1]
      assert :sys.get_state(view.pid).socket.assigns.flash == %{}
    end

    test "a malformed sit is ignored", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(unique("qlt_user_"))

      {:ok, lobby, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
      {:ok, public, _html} = conn |> anon_conn(user) |> live(~p"/play?tab=public")
      seating = PrivateQueueManager.seating(private_id)

      for view <- [lobby, public], seat <- ["9", "-1", 2, %{"x" => 1}, nil] do
        render_hook(view, "sit", %{"seat" => seat})
      end

      render_hook(lobby, "sit", %{})
      assert Process.alive?(lobby.pid) and Process.alive?(public.pid)
      assert PrivateQueueManager.seating(private_id) == seating
    end

    test "a visitor watching the lobby is shown the table once its game starts",
         %{conn: conn} do
      on_exit(&kill_all_bots/0)
      owner = unique("qlt_user_")
      private_id = create_private_lobby(owner)
      path = ~p"/play/private/#{private_id}"

      # Someone has the link open but gave their seat up.
      {:ok, watcher, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(path)
      render_click(watcher, "leave")

      {:ok, owner_view, _html} = conn |> anon_conn(owner) |> live(path)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{owner}")
      render_click(owner_view, "join")
      for _ <- 1..3, do: render_click(owner_view, "request_bot")

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)

      wait_until(fn -> render(watcher) =~ "Game in progress" end)
      refute has_element?(watcher, "#join-queue-button")
    end

    test "a visitor watching a lobby that closes is told at its link", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))

      {:ok, watcher, _html} =
        conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play/private/#{private_id}")

      :sys.replace_state(
        PrivateQueueManager,
        &update_in(&1.queues, fn q -> Map.delete(q, private_id) end)
      )

      send(watcher.pid, :lobby_changed)

      path = "/play/private/#{private_id}"
      assert {^path, _flash} = assert_redirect(watcher)
    end

    test "Add a bot tapped as the last seat fills takes the seated player to the game",
         %{conn: conn} do
      on_exit(&kill_all_bots/0)
      mom = unique("qlt_user_")
      private_id = create_private_lobby(mom)
      test = self()

      # Sits in the lobby as `user` and holds the seat.
      sit = fn user ->
        spawn(fn ->
          send(test, {:seated, PrivateQueueManager.add_player(private_id, {user, user}, nil)})
          Process.sleep(:infinity)
        end)

        assert_receive {:seated, :ok}
      end

      {:ok, view, _html} = conn |> anon_conn(mom) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")
      sit.(unique("qlt_user_"))
      sit.(unique("qlt_user_"))

      # Her tap reaches the page just before the fourth player's join does.
      # The page answers a tap this test's client never sent, so the test
      # reads where it went from the page itself.
      Process.flag(:trap_exit, true)
      ref = Process.monitor(view.pid)
      :sys.suspend(view.pid)

      send(view.pid, %Phoenix.Socket.Message{
        topic: "lv:#{view.id}",
        event: "event",
        ref: "add-a-bot",
        payload: %{"type" => "click", "event" => "request_bot", "value" => %{}}
      })

      sit.(unique("qlt_user_"))
      wait_until(fn -> ActiveGames.find_game(mom) != nil end)
      game = ActiveGames.find_game(mom)
      on_exit(fn -> kill_game(game) end)
      :sys.resume(view.pid)

      assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, {:redirect, %{to: to}}}}, 2_000
      assert to == "/game/#{game}"
    end

    test "a page in the lobby ignores what a game tells its player's table page", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{user}", {:next_game_failed, "ABC"})
      assert render(view) =~ "Copy"
    end

    test "the link of a table that started takes a seated player to the game", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      path = ~p"/play/private/#{private_id}"
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user}")

      {:ok, view, _html} = conn |> anon_conn(user) |> live(path)
      render_click(view, "join")

      for n <- 1..3, do: {:ok, _pid} = BotSupervisor.start_private_bot(private_id, "Bot#{n}")

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)
      wait_until(fn -> GameController.lobby(game_pid(game_name)) != nil end)

      assert {:error, {:redirect, %{to: to}}} = conn |> anon_conn(user) |> live(path)
      assert to == "/game/#{game_name}"

      # Anyone else finds the table, playing.
      assert {:ok, _view, html} = conn |> anon_conn(unique("qlt_user_")) |> live(path)
      assert html =~ "Game in progress"
    end
  end

  # A friend table seats whoever opens its link, with nothing to tap. A link
  # sent in a message is opened by more than the person it was sent to: on
  # 2026-12-13 Meta's link checker was seated at a table as a guest's
  # partner, and the game started with it (docs/link-checkers.md). These
  # hold the rule that keeps it out: a seat is taken on arrival only by a
  # page that is on a screen and does not come from a link checker.
  describe "a link checker never takes a seat" do
    # What the checker looked like that day, and the two it has been before.
    @iphone "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 " <>
              "(KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1"
    @android "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) " <>
               "Chrome/150.0.0.0 Mobile Safari/537.36"
    @meta_address "2a03:2880:22ff:7::face:b00c"

    # The lobby says in the log whom it did not seat, at a level the tests
    # leave out.
    setup do
      Logger.put_module_level(Website45sV3Web.QueueLive, :info)
      on_exit(fn -> Logger.delete_module_level(Website45sV3Web.QueueLive) end)
    end

    # A page as the checker's browser makes it: `vis` is what it says of
    # being on a screen (`nil`: nothing).
    defp checker_conn(conn, user_id, opts) do
      params =
        %{"_ref" => "http://m.facebook.com", "_vw" => 440, "_vh" => 956}
        |> then(&if(opts[:vis] == nil, do: &1, else: Map.put(&1, "_vis", opts[:vis])))

      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:user_id, user_id)
      |> put_req_header("user-agent", opts[:agent] || @iphone)
      |> then(&if(opts[:from], do: put_req_header(&1, "x-forwarded-for", opts[:from]), else: &1))
      |> put_connect_params(params)
    end

    defp seated(private_id),
      do: private_id |> PrivateQueueManager.queue_players() |> Enum.map(&elem(&1, 1))

    test "a page that is not on a screen is not seated, and says so in the log", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))
      path = ~p"/play/private/#{private_id}"

      for vis <- [0, nil, "1", true, 2] do
        visitor = unique("qlt_user_")

        log =
          capture_log(fn ->
            {:ok, view, _html} = conn |> checker_conn(visitor, vis: vis) |> live(path)

            assert seated(private_id) == [], "seated a page that said #{inspect(vis)}"
            refute has_element?(view, ".seat-mine")
            # The lobby is drawn, with its open seats.
            assert has_element?(view, "#seat-0")
            assert has_element?(view, "#seat-when-shown[phx-hook=SeatWhenShown]")
            # Nobody is reading it: no line telling them to tap.
            refute has_element?(view, "#seat-held")
          end)

        assert log =~ "#{String.slice(visitor, 0, 8)} opened the link, no seat (hidden)"
      end
    end

    test "it takes its seat the moment it is shown", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))
      visitor = unique("qlt_user_")

      {:ok, view, _html} =
        conn |> checker_conn(visitor, vis: 0) |> live(~p"/play/private/#{private_id}")

      assert seated(private_id) == []

      render_hook(view, "on_screen", %{})

      assert seated(private_id) == [visitor]
      assert has_element?(view, ".seat-mine")
      refute has_element?(view, "#seat-when-shown")
      assert [%{data: %{"why" => "hidden"}}] = site_events(visitor, "seat_held")
      assert [_join] = site_events(visitor, "queue_join")

      # Said again, it changes nothing.
      render_hook(view, "on_screen", %{})
      assert seated(private_id) == [visitor]
    end

    test "a tap on an open seat seats a page that was not seated on arrival", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))
      visitor = unique("qlt_user_")

      {:ok, view, _html} =
        conn |> checker_conn(visitor, vis: nil) |> live(~p"/play/private/#{private_id}")

      view |> element("#seat-2") |> render_click()

      assert seated(private_id) == [visitor]
      refute has_element?(view, "#seat-when-shown")
    end

    test "a page from Meta's network is never seated on arrival, whatever it says", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))
      path = ~p"/play/private/#{private_id}"

      for agent <- [@iphone, @android],
          from <- [@meta_address, "173.252.127.9", "69.171.250.3"] do
        visitor = unique("qlt_user_")

        log =
          capture_log(fn ->
            {:ok, view, _html} =
              conn |> checker_conn(visitor, vis: 1, from: from, agent: agent) |> live(path)

            assert seated(private_id) == [], "seated a page from #{from}"
            # Nothing waits for it to be shown, and saying so seats nobody.
            refute has_element?(view, "#seat-when-shown")
            render_hook(view, "on_screen", %{})
            assert seated(private_id) == []
            # A person there (Meta's staff at work) is told how to sit.
            assert has_element?(view, "#seat-held", "Tap an open seat to join")
          end)

        # The line keeps what the page said of itself.
        assert log =~
                 "#{String.slice(visitor, 0, 8)} opened the link, no seat (checker), page on screen"

        # It is no visitor either.
        assert site_events(visitor, "page_view") == []
        assert site_events(visitor, "seat_held") == []
      end

      # As the checker came on 2026-12-13: hidden, and the line says so.
      log =
        capture_log(fn ->
          conn |> checker_conn(unique("qlt_user_"), vis: 0, from: @meta_address) |> live(path)
        end)

      assert log =~ "no seat (checker), page hidden"

      # The tap seats them, and the line goes.
      person = unique("qlt_user_")

      {:ok, view, _html} =
        conn |> checker_conn(person, vis: 1, from: @meta_address) |> live(path)

      view |> element("#seat-2") |> render_click()
      assert seated(private_id) == [person]
      assert has_element?(view, ".seat-mine")
      refute has_element?(view, "#seat-held")
    end

    test "a program that says it fetches previews is never seated on arrival", %{conn: conn} do
      private_id = create_private_lobby(unique("qlt_user_"))
      path = ~p"/play/private/#{private_id}"

      for agent <- [
            "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)",
            "meta-externalagent/1.1 (+https://developers.facebook.com/docs/sharing/webmasters/crawler)",
            "WhatsApp/2.23.20.0",
            "Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)",
            "Slackbot-LinkExpanding 1.0 (+https://api.slack.com/robots)"
          ] do
        {:ok, _view, _html} =
          conn |> checker_conn(unique("qlt_user_"), vis: 1, agent: agent) |> live(path)

        assert seated(private_id) == [], "seated #{agent}"
      end
    end

    test "a person arriving from the Facebook or Instagram app is seated at once", %{conn: conn} do
      in_app = [
        @iphone <> " Instagram 458.0.0.33.128 (iPhone14,5; iOS 26_6_1; en_US; en; scale=3.00)",
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 " <>
          "(KHTML, like Gecko) Mobile/15E148 [FBAN/FBIOS;FBAV/540.0.0;FBDV/iPhone14,5]",
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) " <>
          "Version/4.0 Chrome/150.0 Mobile Safari/537.36 [FB_IAB/FB4A;FBAV/540.0.0.0;]",
        @iphone
      ]

      # Home and mobile networks that Facebook's own preview fetches have
      # come through on a guest's phone.
      networks = ["2601:189:8000::17", "98.118.20.4", "2600:1000:b0a1::9", "2607:fb90::5"]

      for {agent, from} <- Enum.zip(in_app, networks) do
        private_id = create_private_lobby(unique("qlt_user_"))
        visitor = unique("qlt_user_")

        {:ok, view, _html} =
          conn
          |> checker_conn(visitor, vis: 1, from: from, agent: agent)
          |> live(~p"/play/private/#{private_id}")

        assert seated(private_id) == [visitor], "did not seat #{agent} from #{from}"
        assert has_element?(view, ".seat-mine")
        refute has_element?(view, "#seat-when-shown")
        refute has_element?(view, "#seat-held")
        assert site_events(visitor, "seat_held") == []
        assert [_view] = site_events(visitor, "page_view")
      end
    end

    # 2026-12-13, table QTRH: the host sent the link by Instagram. Her
    # friend and Meta's checker opened it in the same second, the host
    # added one bot, and the game started with the checker as the friend's
    # partner. Either sign alone has to be enough to keep it out.
    test "the table that started with the checker in a seat waits for a fourth", %{conn: conn} do
      on_exit(&kill_all_bots/0)

      for {name, checker} <- [
            {"as it came", [vis: 0, from: @meta_address]},
            {"hidden, from an address not on the list", [vis: 0, from: "203.0.113.80"]},
            {"saying it is on a screen, from Meta", [vis: 1, from: @meta_address]},
            {"saying nothing of itself", [vis: nil]}
          ] do
        host = unique("qlt_user_")
        friend = unique("qlt_user_")
        private_id = create_private_lobby(host)
        path = ~p"/play/private/#{private_id}"
        Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{host}")

        {:ok, host_view, _html} = conn |> anon_conn(host) |> live(path)
        {:ok, _friend_view, _html} = conn |> anon_conn(friend) |> live(path)

        capture_log(fn ->
          {:ok, _checker_view, _html} =
            conn |> checker_conn(unique("qlt_user_"), checker) |> live(path)
        end)

        assert Enum.sort(seated(private_id)) == Enum.sort([host, friend]), name

        render_click(host_view, "request_bot")

        # Three of four: no game, where that day's had started.
        wait_until(fn -> host_view |> element("#add-bot-button") |> render() =~ "3/4" end)
        refute_receive {:redirect, "/game/" <> _game}, 300
        assert PrivateQueueManager.queue_exists?(private_id), name
        assert ActiveGames.find_game(host) == nil, name
      end
    end

    test "only a filling lobby's link is held back: nothing else on the page changes", %{
      conn: conn
    } do
      host = unique("qlt_user_")
      private_id = create_private_lobby(host)
      path = ~p"/play/private/#{private_id}"
      {:ok, host_view, _html} = conn |> anon_conn(host) |> live(path)
      before = render(host_view)

      capture_log(fn ->
        {:ok, checker_view, _html} =
          conn |> checker_conn(unique("qlt_user_"), vis: 0, from: @meta_address) |> live(path)

        close_tab(checker_view)
      end)

      # The host's page never saw it come or go.
      assert render(host_view) == before
      assert seated(private_id) == [host]
    end
  end

  describe "a full table at the game cap" do
    setup do
      previous = Application.get_env(:website_45s_v3, :max_concurrent_games)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      Application.put_env(:website_45s_v3, :max_concurrent_games, 0)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:website_45s_v3, :max_concurrent_games, previous),
          else: Application.delete_env(:website_45s_v3, :max_concurrent_games)
      end)
    end

    test "the public queue says the server is full, until the player leaves", %{conn: conn} do
      me = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")
      render_click(view, "join")
      refute has_element?(view, "#server-full")

      others = for n <- 1..3, do: {"P#{n}", unique("qlt_user_")}
      for player <- others, do: :ok = QueueStarter.add_player(player)

      assert render(view) =~ "Server full. Waiting for a table."

      # Out of the queue, and back in a table that is not full.
      for player <- others, do: QueueStarter.remove_player(player)
      render_click(view, "leave")
      refute has_element?(view, "#server-full")
      render_click(view, "join")
      refute has_element?(view, "#server-full")
      render_click(view, "leave")
    end

    test "behind the four seats a player sees their place in the line, then their seat",
         %{conn: conn} do
      [first | _] = seated = for n <- 1..4, do: {"P#{n}", unique("qlt_user_")}
      ahead = {"P5", unique("qlt_user_")}
      me = unique("qlt_user_")
      on_exit(fn -> for player <- [ahead | seated], do: QueueStarter.remove_player(player) end)

      capture_log(fn ->
        for player <- seated ++ [ahead], do: :ok = QueueStarter.add_player(player)

        # A visitor sees the four seats; a page opened before the join
        # follows the one that joins.
        {:ok, view, html} = conn |> anon_conn(me) |> live(~p"/play")
        {:ok, other_tab, _html} = conn |> anon_conn(me) |> live(~p"/play")
        assert seat_names(html) == ~w(P1 P2 P3 P4)
        refute has_element?(view, "#queue-line")

        render_click(view, "join")
        assert has_element?(view, "#queue-place", "2")
        assert has_element?(view, "#server-full", "Server full. Waiting for a table.")
        assert has_element?(view, "#leave-queue-button")
        refute has_element?(view, "#queue-seats")
        refute has_element?(view, "#add-bot-button")
        assert [%{data: %{"waiting" => 5}}] = site_events(me, "queue_join")
        wait_until(fn -> has_element?(other_tab, "#queue-place", "2") end)

        # The first, static draw of a page has the place too.
        assert conn |> anon_conn(me) |> get(~p"/play") |> html_response(200) =~
                 ~s(id="queue-place")

        # No bot joins the line for them.
        render_click(view, "request_bot")
        assert QueueStarter.player_count() == 6

        # The one ahead leaves: next in line.
        :ok = QueueStarter.remove_player(ahead)
        wait_until(fn -> has_element?(view, "#queue-place", "1") end)

        # A seat opens: the page is the queue's usual one again.
        :ok = QueueStarter.remove_player(first)
        wait_until(fn -> has_element?(view, "#queue-seats") end)
        assert seat_names(render(view)) == ~w(You P2 P3 P4)
        assert has_element?(view, "#server-full")
        assert has_element?(view, "#add-bot-button")
        refute has_element?(view, "#queue-line")
        wait_until(fn -> has_element?(other_tab, "#queue-seats .seat-mine") end)

        # Still at the cap as everyone goes, so no game starts.
        render_click(view, "leave")
        wait_until(fn -> has_element?(other_tab, "#join-queue-button") end)
        for player <- seated, do: QueueStarter.remove_player(player)
      end)
    end

    test "Leave in the line takes the player's other page out of it too", %{conn: conn} do
      seated = for n <- 1..4, do: {"P#{n}", unique("qlt_user_")}
      me = unique("qlt_user_")
      on_exit(fn -> for player <- seated, do: QueueStarter.remove_player(player) end)

      capture_log(fn ->
        for player <- seated, do: :ok = QueueStarter.add_player(player)
        {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")
        render_click(view, "join")
        {:ok, other_tab, _html} = conn |> anon_conn(me) |> live(~p"/play")
        assert has_element?(other_tab, "#queue-place", "1")

        render_click(other_tab, "leave")
        assert QueueStarter.player_count() == 4
        assert seat_names(render(other_tab)) == ~w(P1 P2 P3 P4)
        wait_until(fn -> has_element?(view, "#join-queue-button") end)
        refute has_element?(view, "#queue-line")

        for player <- seated, do: QueueStarter.remove_player(player)
      end)
    end

    test "a private lobby says the server is full", %{conn: conn} do
      me = unique("qlt_user_")
      private_id = create_private_lobby(me)
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play/private/#{private_id}")
      render_click(view, "join")
      refute has_element?(view, "#server-full")

      others = for n <- 1..3, do: {"P#{n}", unique("qlt_user_")}
      for player <- others, do: :ok = PrivateQueueManager.add_player(private_id, player)

      assert has_element?(view, "#server-full", "Server full. Waiting for a table.")

      # Leaves no game behind when the start is retried.
      for {_name, id} <- PrivateQueueManager.queue_players(private_id),
          do: PrivateQueueManager.remove_player(private_id, id)
    end
  end

  describe "a network at its seat limit" do
    alias Website45sV3.Game.NetworkSeats

    # The address the lobby has for this page's visitor.
    defp network(view), do: :sys.get_state(view.pid).socket.assigns.client_ip

    defp limit_seats(opts) do
      before = Application.get_env(:website_45s_v3, :network_seats)
      Application.put_env(:website_45s_v3, :network_seats, Keyword.put(opts, :enabled, true))
      on_exit(fn -> Application.put_env(:website_45s_v3, :network_seats, before) end)
    end

    # Other people from the visitor's address, already holding `n` places.
    defp hold_seats(view, n) do
      ids = for _ <- 1..n, do: unique("qlt_user_")
      on_exit(fn -> Enum.each(ids, &NetworkSeats.release/1) end)
      for id <- ids, do: :ok = NetworkSeats.claim(id, network(view))
      ids
    end

    test "the queue says so under the buttons, and lets them in once there is room",
         %{conn: conn} do
      limit_seats(max: 2)
      me = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")
      [other | _] = hold_seats(view, 2)

      refute has_element?(view, "#network-limit")
      render_click(view, "join")

      assert has_element?(view, "#network-limit", "Your wifi is limited to 2 players.")
      refute render(view) =~ "Due to demand"
      refute has_element?(view, "#leave-queue-button")

      NetworkSeats.release(other)
      render_click(view, "join")
      refute has_element?(view, "#network-limit")
      assert has_element?(view, "#leave-queue-button")

      render_click(view, "leave")
      assert NetworkSeats.held(network(view)) == 1
    end

    test "says it is due to demand when the server filling set the limit", %{conn: conn} do
      limit_seats(max: 100)
      # Nothing may be seated, so the server counts as full: 4 a network.
      Application.put_env(:website_45s_v3, :max_seated_players, 0)
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_seated_players) end)

      me = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")
      hold_seats(view, 4)
      render_click(view, "join")

      assert has_element?(
               view,
               "#network-limit",
               "Due to demand, your wifi is limited to 4 players."
             )
    end

    test "creating a private table is refused the same way", %{conn: conn} do
      limit_seats(max: 2)
      me = unique("qlt_user_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play?tab=private")
      hold_seats(view, 2)
      render_click(view, "create_private")

      assert has_element?(view, "#network-limit", "Your wifi is limited to 2 players.")
    end

    test "a private lobby is refused the same way", %{conn: conn} do
      limit_seats(max: 2)
      owner = unique("qlt_user_")
      private_id = create_private_lobby(owner)
      me = unique("qlt_user_")
      {:ok, probe, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play")
      hold_seats(probe, 2)
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play/private/#{private_id}")

      assert has_element?(view, "#network-limit", "Your wifi is limited to 2 players.")
      refute Enum.any?(PrivateQueueManager.queue_players(private_id), fn {_n, id} -> id == me end)
    end
  end

  describe "the link of a table that is playing" do
    # A table that started from lobby `private_id`: `owner` and three bots.
    defp start_table(owner) do
      private_id = Ecto.UUID.generate()
      n = System.unique_integer([:positive])
      players = [{"Owner", owner}] ++ for(seat <- 1..3, do: {"Bot#{seat}", "bot_#{n}_#{seat}"})

      :ok =
        Matchmaking.start_game(players,
          rematch_id: Ecto.UUID.generate(),
          queue: "private",
          lobby: PrivateQueueManager.lobby_tag(private_id),
          table: %{id: private_id}
        )

      wait_until(fn -> GameController.table_game(private_id) != nil end)
      pid = GameController.table_game(private_id)
      on_exit(fn -> Process.exit(pid, :kill) end)
      {private_id, pid}
    end

    defp finish(pid) do
      :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
    end

    test "/play leads a seated player to the game; the queue shows its card", %{conn: conn} do
      owner = unique("qlt_user_")
      {_private_id, pid} = start_table(owner)
      game_path = "/game/#{GameController.get_game_state(pid).game_name}"
      conn = anon_conn(conn, owner)

      assert conn |> get(~p"/play") |> redirected_to(302) == game_path
      assert {:error, {:redirect, %{to: ^game_path}}} = live(conn, ~p"/play")

      {:ok, view, html} = live(conn, ~p"/play?tab=public")
      assert html =~ "You have a game in progress"

      # Play a Friend is where they make another table, or join one.
      {:ok, _panel, html} = live(conn, ~p"/play?tab=private")
      assert html =~ "You have a game in progress"
      assert html =~ "Create Private Game"

      # Abandoned from the card, the table is left for good.
      render_click(view, "abandon_game")
      assert {:ok, _queue, html} = live(conn, ~p"/play")
      assert html =~ "Join Queue"
    end

    test "a latecomer takes a bot's seat and plays at once", %{conn: conn} do
      owner = unique("qlt_user_")
      late = unique("qlt_user_")
      {private_id, pid} = start_table(owner)
      path = ~p"/play/private/#{private_id}"
      game_name = GameController.get_game_state(pid).game_name

      {:ok, view, html} = conn |> anon_conn(late) |> live(path)
      {:ok, watcher, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(path)

      assert html =~ "Game in progress"
      assert player_cards(html) == ["Owner"]
      refute has_element?(view, "#seat-0")
      refute has_element?(view, "#join-queue-button")
      refute has_element?(view, "#add-bot-button")

      # Across from the owner: their partner, in this game.
      view |> element("#seat-2") |> render_click()
      assert_redirect(view, "/game/#{game_name}")
      state = GameController.get_game_state(pid)
      assert Enum.at(state.player_ids, 2) == late
      assert state.player_map[late] == "Anonymous1"
      wait_until(fn -> player_cards(render(watcher)) == ["Owner", "Anonymous1"] end)

      # The link follows the table to its next game.
      finish(pid)
      at_table(pid, owner)
      send(pid, {:next_game, owner})
      wait_until(fn -> ActiveGames.find_game(owner) not in [nil, game_name] end)
      next = ActiveGames.find_game(owner)
      on_exit(fn -> kill_game(next) end)
      assert Enum.at(GameController.get_game_state(game_pid(next)).player_ids, 2) == late
      wait_until(fn -> has_element?(watcher, "#seat-1") end)

      # And is spent once the table closes.
      send(game_pid(next), :terminate_game)
      assert_redirect(watcher, path)
    end

    test "a link opened while its table is between two games waits for the next one",
         %{conn: conn} do
      {private_id, pid} = start_table(unique("qlt_user_"))
      registry = Website45sV3.Registry
      test = self()

      # The last game has let go of the link and the next has not taken it.
      last_game =
        spawn_link(fn ->
          Registry.register(registry, {:table_moving, private_id}, [])
          send(test, :moving)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :moving

      :sys.replace_state(pid, fn state ->
        Registry.unregister(registry, {:table, private_id})
        state
      end)

      assert GameController.table_game(private_id) == nil

      spawn_link(fn ->
        Process.sleep(300)

        :sys.replace_state(pid, fn state ->
          Registry.register(registry, {:table, private_id}, [])
          state
        end)

        send(last_game, :stop)
      end)

      assert {:ok, _view, html} =
               conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play/private/#{private_id}")

      assert html =~ "Game in progress"
    end

    test "a player whose seat was taken while away is sent to the link, and can sit again",
         %{conn: conn} do
      owner = unique("qlt_user_")
      late = unique("qlt_user_")
      later = unique("qlt_user_")
      {private_id, pid} = start_table(owner)
      path = ~p"/play/private/#{private_id}"
      game_name = GameController.get_game_state(pid).game_name

      {:ok, view, _html} = conn |> anon_conn(late) |> live(path)
      view |> element("#seat-3") |> render_click()
      assert_redirect(view, "/game/#{game_name}")

      # The link takes them back to their game.
      assert {:error, {:redirect, %{to: to}}} = conn |> anon_conn(late) |> live(path)
      assert to == "/game/#{game_name}"

      # Their page never came: once they have had their time, someone else
      # takes the seat.
      send(pid, :no_show_check)
      send(pid, {:arrival_check, late})
      {:ok, view, _html} = conn |> anon_conn(later) |> live(path)
      view |> element("#seat-3") |> render_click()
      assert_redirect(view, "/game/#{game_name}")
      assert List.last(GameController.get_game_state(pid).player_ids) == later

      # Their old game page sends them to the link, where a seat is open.
      assert {:error, {:redirect, %{to: to}}} =
               conn |> anon_conn(late) |> live(~p"/game/#{game_name}")

      assert to == path
      {:ok, view, _html} = conn |> anon_conn(late) |> live(path)
      assert has_element?(view, "#seat-1")
    end

    test "abandoning from the card as the table starts its next game leaves that game",
         %{conn: conn} do
      owner = unique("qlt_user_")
      {_private_id, pid} = start_table(owner)
      finish(pid)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{owner}")
      {:ok, view, html} = conn |> anon_conn(owner) |> live(~p"/play?tab=public")
      assert html =~ "You have a game in progress"

      # The card's leave reaches the game just behind the next game's start:
      # the game moves the table on and stops without answering it.
      at_table(pid, owner)
      ref = Process.monitor(pid)
      :sys.suspend(pid)
      send(pid, {:next_game, owner})
      tap = Task.async(fn -> render_click(view, "abandon_game") end)
      wait_until(fn -> leave_queued?(pid, owner) end)
      :sys.resume(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert_receive {:redirect, "/game/" <> next}
      on_exit(fn -> kill_game(next) end)
      refute Task.await(tap) =~ "Rejoin Game"

      # Bots alone at the next game: it ends.
      assert ActiveGames.find_game(owner) == nil
      wait_until(fn -> Registry.lookup(Website45sV3.Registry, next) == [] end)

      # The redirect to the game they left is not followed.
      assert render(view) =~ "Join Queue"
    end

    test "a rematch link opens the table that is playing, not a new lobby under it",
         %{conn: conn} do
      {private_id, _pid} = start_table(unique("qlt_user_"))
      token = Website45sV3.Slot.rematch_token(private_id)

      {:ok, _view, html} =
        conn
        |> anon_conn(unique("qlt_user_"))
        |> live(~p"/play/private/#{private_id}?#{[r: token]}")

      assert html =~ "Game in progress"
      refute PrivateQueueManager.queue_exists?(private_id)
    end

    test "a slot draining under the table keeps its seats open while it plays, and its page follows its players",
         %{conn: conn} do
      owner = unique("qlt_user_")
      {private_id, pid} = start_table(owner)

      {:ok, view, _html} =
        conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play/private/#{private_id}")

      assert has_element?(view, "#seat-2")

      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(pid, :slot_draining)
      send(view.pid, :slot_draining)

      # A latecomer the table's link brought here can still sit down
      # (`SlotRouting`); once the game is over the table is the live slot's.
      render(view)
      assert has_element?(view, "#seat-2")
      assert Enum.at(GameController.table(pid).seats, 2).open
      finish(pid)
      refute Enum.at(GameController.table(pid).seats, 2).open
      :sys.replace_state(pid, &%{&1 | phase: :playing})

      # The table closes: on to the lobby its players go back to, on the
      # live slot. It is the table's own, under the same link.
      send(pid, :terminate_game)
      assert_push_event(view, "ff-reload", %{to: to})
      assert %URI{path: path, query: query} = URI.parse(to)
      assert path == "/play/private/#{private_id}"
      assert Website45sV3.Slot.verify_rematch(URI.decode_query(query)["r"], private_id) == :ok
    end

    test "a player at another friend table takes a seat and leaves that table", %{conn: conn} do
      timings = Application.get_env(:website_45s_v3, :game_timings, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :game_timings, timings) end)
      Application.put_env(:website_45s_v3, :game_timings, Keyword.put(timings, :move_grace, 100))

      {private_id, pid} = start_table(unique("qlt_user_"))
      mover = unique("qlt_user_")
      {_other_id, other} = start_table(mover)
      other_game = GameController.get_game_state(other).game_name

      {:ok, view, html} = conn |> anon_conn(mover) |> live(~p"/play/private/#{private_id}")

      # Their game is still theirs to go back to, and no seat is locked.
      assert html =~ "You have a game in progress"
      refute view |> element("#seat-1") |> render() =~ "disabled"

      view |> element("#seat-1") |> render_click()
      game_name = GameController.get_game_state(pid).game_name
      assert_redirect(view, "/game/#{game_name}")
      assert Enum.at(GameController.get_game_state(pid).player_ids, 1) == mover
      assert ActiveGames.find_game(mover) == game_name

      # A bot has the seat they left, which is open for them to take back.
      # The table they left had only them: it is over, once it has waited
      # for them to be back.
      ref = Process.monitor(other)
      assert_receive {:DOWN, ^ref, :process, ^other, _reason}, 2_000
      refute ActiveGames.find_game(mover) == other_game
    end

    test "opening a friend's lobby from another friend table moves the player", %{conn: conn} do
      mover = unique("qlt_user_")
      friend = unique("qlt_user_")
      {_old_id, old} = start_table(mover)
      # Someone else at the old table, so it carries on without them.
      {:ok, _name} = GameController.take_seat(old, 1, {"Friend", friend})
      code = code_lobby(unique("qlt_user_"))

      {:ok, view, _html} = conn |> anon_conn(mover) |> live("/play/#{code}")

      assert has_element?(view, ".seat-mine")
      refute render(view) =~ "You have a game in progress"
      assert [{_name, ^mover}] = PrivateQueueManager.queue_players(code)
      assert ActiveGames.find_game(mover) == nil

      state = GameController.get_game_state(old)
      assert MapSet.member?(state.abandoned_players, mover)
      assert Enum.at(GameController.table(old).seats, 0).open
    end

    test "a seat someone else got to first leaves the player at their own table", %{conn: conn} do
      {private_id, pid} = start_table(unique("qlt_user_"))
      mover = unique("qlt_user_")
      friend = unique("qlt_user_")
      {old_id, old} = start_table(mover)
      {:ok, _name} = GameController.take_seat(old, 1, {"Friend", friend})
      old_game = GameController.get_game_state(old).game_name

      {:ok, view, _html} = conn |> anon_conn(mover) |> live(~p"/play/private/#{private_id}")

      # Someone takes the seat between the page drawing it and the tap.
      {:ok, _name} = GameController.take_seat(pid, 1, {"Quick", unique("qlt_user_")})
      html = render_click(view, "sit", %{"seat" => "1"})

      # Not at the new table, and back in the seat they had at their own.
      refute mover in GameController.get_game_state(pid).player_ids
      assert ActiveGames.find_game(mover) == old_game
      state = GameController.get_game_state(old)
      assert Enum.at(state.player_ids, 0) == mover
      refute MapSet.member?(state.abandoned_players, mover)
      assert PrivateQueueManager.table_of(mover) == old_id
      assert html =~ "You have a game in progress"
    end

    test "a refused move leaves a player who was alone at their table with their game",
         %{conn: conn} do
      {private_id, pid} = start_table(unique("qlt_user_"))
      mover = unique("qlt_user_")
      # Only bots at the table besides them: leaving it for good ends it.
      {old_id, old} = start_table(mover)
      old_game = GameController.get_game_state(old).game_name

      {:ok, view, _html} = conn |> anon_conn(mover) |> live(~p"/play/private/#{private_id}")

      {:ok, _name} = GameController.take_seat(pid, 1, {"Quick", unique("qlt_user_")})
      html = render_click(view, "sit", %{"seat" => "1"})

      assert Process.alive?(old)
      assert ActiveGames.find_game(mover) == old_game
      state = GameController.get_game_state(old)
      assert Enum.at(state.player_ids, 0) == mover
      refute MapSet.member?(state.abandoned_players, mover)
      assert state.moving == %{}
      assert PrivateQueueManager.table_of(mover) == old_id
      assert html =~ "You have a game in progress"
    end

    test "a lobby that refuses a player who was alone at their table leaves them their game",
         %{conn: conn} do
      mover = unique("qlt_user_")
      {_old_id, old} = start_table(mover)
      old_game = GameController.get_game_state(old).game_name

      # A full lobby whose game has not started.
      code = code_lobby(unique("qlt_user_"))

      :sys.replace_state(PrivateQueueManager, fn state ->
        update_in(state.queues[code], fn queue ->
          players = for n <- 1..4, do: {"P#{n}", unique("qlt_user_")}
          seats = players |> Enum.with_index() |> Map.new(fn {{_n, id}, seat} -> {id, seat} end)
          %{queue | players: players, seats: seats}
        end)
      end)

      {:ok, view, _html} = conn |> anon_conn(mover) |> live("/play/#{code}")

      refute has_element?(view, ".seat-mine")
      assert Process.alive?(old)
      assert ActiveGames.find_game(mover) == old_game
      refute MapSet.member?(GameController.get_game_state(old).abandoned_players, mover)
      assert render(view) =~ "You have a game in progress"
    end

    test "a lobby that refuses a player from another friend table leaves them at theirs",
         %{conn: conn} do
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)

      mover = unique("qlt_user_")
      friend = unique("qlt_user_")
      {_old_id, old} = start_table(mover)
      {:ok, _name} = GameController.take_seat(old, 1, {"Friend", friend})
      old_game = GameController.get_game_state(old).game_name
      code = code_lobby(unique("qlt_user_"))

      # The network's joins are spent.
      RateLimiter.reset()
      queue = Keyword.merge(limits[:queue] || [], max_ip: 1)

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :queue, queue)
      )

      RateLimiter.check_queue_join("127.0.0.1")

      {:ok, view, _html} = conn |> anon_conn(mover) |> live("/play/#{code}")

      refute has_element?(view, ".seat-mine")
      assert PrivateQueueManager.queue_players(code) == []
      assert ActiveGames.find_game(mover) == old_game
      refute MapSet.member?(GameController.get_game_state(old).abandoned_players, mover)
      assert render(view) =~ "You have a game in progress"
    end

    test "a code typed while seated at a friend table goes to that table", %{conn: conn} do
      mover = unique("qlt_user_")
      start_table(mover)
      code = code_lobby(unique("qlt_user_"))

      {:ok, view, _html} = conn |> anon_conn(mover) |> live(~p"/play?tab=private")

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> form("#code-form", code: code) |> render_submit()

      assert to == "/play/#{code}"
    end

    test "a player in a public game is not moved by a friend's link", %{conn: conn} do
      busy = unique("qlt_user_")
      {game_name, _pid} = start_active_game(busy)
      code = code_lobby(unique("qlt_user_"))

      {:ok, view, html} = conn |> anon_conn(busy) |> live("/play/#{code}")

      assert html =~ "You have a game in progress"
      refute has_element?(view, ".seat-mine")
      assert PrivateQueueManager.queue_players(code) == []
      assert ActiveGames.find_game(busy) == game_name
    end

    # The player has been at their game, and its page is gone.
    defp walk_away(conn, user, game_name, pid) do
      {:ok, game, _html} = conn |> anon_conn(user) |> live(~p"/game/#{game_name}")
      wait_until(fn -> user in GameController.get_game_state(pid).active_players end)
      drop_connection(game)
      wait_until(fn -> GameController.left_behind?(GameController.get_game_state(pid), user) end)
    end

    # 2026-12-19, table CHWC: 17 minutes after the host closed a game
    # against bots, its card kept them out of their own table.
    test "a friend's link takes a player out of a game they walked away from", %{conn: conn} do
      host = unique("qlt_user_")
      {game_name, game_pid} = start_active_game(host)
      walk_away(conn, host, game_name, game_pid)
      ref = Process.monitor(game_pid)
      code = code_lobby(unique("qlt_user_"))

      {:ok, view, _html} = conn |> anon_conn(host) |> live("/play/#{code}")

      assert_receive {:DOWN, ^ref, :process, ^game_pid, :normal}, 500
      assert has_element?(view, ".seat-mine")
      refute render(view) =~ "You have a game in progress"
      assert [{_name, ^host}] = PrivateQueueManager.queue_players(code)
      assert ActiveGames.find_game(host) == nil
      assert PrivateQueueManager.table_of(host) == code
      assert [%{data: %{"from" => "table_link"}}] = site_events(host, "abandon")
    end

    test "a game with its page still open is not left for a friend's link", %{conn: conn} do
      busy = unique("qlt_user_")
      {game_name, game_pid} = start_active_game(busy)
      {:ok, _game, _html} = conn |> anon_conn(busy) |> live(~p"/game/#{game_name}")
      wait_until(fn -> busy in GameController.get_game_state(game_pid).active_players end)
      code = code_lobby(unique("qlt_user_"))

      {:ok, view, html} = conn |> anon_conn(busy) |> live("/play/#{code}")

      assert html =~ "You have a game in progress"
      refute has_element?(view, ".seat-mine")
      assert ActiveGames.find_game(busy) == game_name
    end

    test "a page nobody is looking at leaves no game: it does once it is shown", %{conn: conn} do
      host = unique("qlt_user_")
      {game_name, game_pid} = start_active_game(host)
      walk_away(conn, host, game_name, game_pid)
      code = code_lobby(unique("qlt_user_"))

      hidden =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> Plug.Conn.put_session(:user_id, host)

      {:ok, view, _html} = live(hidden, "/play/#{code}")

      assert ActiveGames.find_game(host) == game_name
      assert PrivateQueueManager.queue_players(code) == []

      render_hook(view, "on_screen", %{})

      assert has_element?(view, ".seat-mine")
      assert ActiveGames.find_game(host) == nil
    end

    test "a held page shown after its player went back to the game leaves it alone",
         %{conn: conn} do
      host = unique("qlt_user_")
      {game_name, game_pid} = start_active_game(host)
      walk_away(conn, host, game_name, game_pid)
      code = code_lobby(unique("qlt_user_"))

      hidden =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> Plug.Conn.put_session(:user_id, host)

      {:ok, view, _html} = live(hidden, "/play/#{code}")
      {:ok, _game, _html} = conn |> anon_conn(host) |> live(~p"/game/#{game_name}")
      wait_until(fn -> host in GameController.get_game_state(game_pid).active_players end)

      html = render_hook(view, "on_screen", %{})

      assert html =~ "You have a game in progress"
      refute html =~ "Rejoin or abandon your current game first"
      refute has_element?(view, ".seat-mine")
      assert ActiveGames.find_game(host) == game_name
    end

    test "a public game with another person in it goes on with a bot in the seat",
         %{conn: conn} do
      mover = unique("qlt_user_")
      other = unique("qlt_user_")
      n = System.unique_integer([:positive])
      game_name = "qlt_game_#{n}"
      players = [{"Me", mover}, {"Ann", "bot_#{n}_a"}, {"Other", other}, {"Cat", "bot_#{n}_c"}]
      {:ok, pid} = GameSupervisor.start_game(game_name, players)
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      walk_away(conn, mover, game_name, pid)
      code = code_lobby(unique("qlt_user_"))

      {:ok, view, _html} = conn |> anon_conn(mover) |> live("/play/#{code}")

      assert has_element?(view, ".seat-mine")
      assert Process.alive?(pid)
      state = GameController.get_game_state(pid)
      assert MapSet.member?(state.abandoned_players, mover)
      refute MapSet.member?(state.abandoned_players, other)
      assert ActiveGames.find_game(other) == game_name
    end

    # 2026-12-19, table CHWC: the host played bots while a friend was on
    # the way, came back to the table's link, abandoned from its card and
    # was left unseated beside the friend. They made another table.
    test "Abandon on a friend's lobby page sits the player down at it", %{conn: conn} do
      host = unique("qlt_user_")
      friend = unique("qlt_user_")
      {_game_name, game_pid} = start_active_game(host)
      ref = Process.monitor(game_pid)
      code = code_lobby(unique("qlt_user_"))
      {:ok, _waiting, _html} = conn |> anon_conn(friend) |> live("/play/#{code}")

      {:ok, view, _html} = conn |> anon_conn(host) |> live("/play/#{code}")
      refute has_element?(view, ".seat-mine")

      html = view |> element("#abandon-game-button") |> render_click()

      assert_receive {:DOWN, ^ref, :process, ^game_pid, :normal}, 500
      refute html =~ "You have a game in progress"
      assert has_element?(view, ".seat-mine")
      assert has_element?(view, "#add-bot-button")
      ids = for {_name, id} <- PrivateQueueManager.queue_players(code), do: id
      assert Enum.sort(ids) == Enum.sort([host, friend])
      # Play leads back to this table.
      assert PrivateQueueManager.table_of(host) == code
    end

    test "Abandon on the page of a table that is playing seats nobody", %{conn: conn} do
      {private_id, pid} = start_table(unique("qlt_user_"))
      busy = unique("qlt_user_")
      start_active_game(busy)

      {:ok, view, _html} = conn |> anon_conn(busy) |> live(~p"/play/private/#{private_id}")
      html = render_click(view, "abandon_game")

      refute html =~ "You have a game in progress"
      refute busy in GameController.get_game_state(pid).player_ids
      refute view |> element("#seat-1") |> render() =~ "disabled"
    end

    test "a player with a game elsewhere cannot take a seat", %{conn: conn} do
      {private_id, pid} = start_table(unique("qlt_user_"))
      busy = unique("qlt_user_")
      start_active_game(busy)

      {:ok, view, html} = conn |> anon_conn(busy) |> live(~p"/play/private/#{private_id}")

      assert html =~ "You have a game in progress"
      assert view |> element("#seat-1") |> render() =~ "disabled"
      render_click(view, "sit", %{"seat" => "1"})
      assert Enum.at(GameController.table(pid).seats, 1).open
      refute busy in GameController.get_game_state(pid).player_ids
    end

    test "a seat is refused when the server is full of people", %{conn: conn} do
      {private_id, pid} = start_table(unique("qlt_user_"))
      Application.put_env(:website_45s_v3, :max_seated_players, ActiveGames.seated_count())
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_seated_players) end)
      late = unique("qlt_user_")

      {:ok, view, _html} = conn |> anon_conn(late) |> live(~p"/play/private/#{private_id}")

      assert render_click(view, "sit", %{"seat" => "1"}) =~ "Server full"
      assert Enum.at(GameController.table(pid).seats, 1).open
      refute late in GameController.get_game_state(pid).player_ids

      assert %{data: %{"action" => "join", "reason" => "server_full"}} =
               Website45sV3.Repo.get_by!(Website45sV3.Analytics.SiteEvent,
                 name: "refused",
                 player_id: late
               )
    end

    test "a table with no bot shows no seat to take", %{conn: conn} do
      private_id = Ecto.UUID.generate()
      players = for n <- 1..4, do: {"P#{n}", unique("qlt_user_")}

      :ok =
        Matchmaking.start_game(players,
          rematch_id: Ecto.UUID.generate(),
          table: %{id: private_id}
        )

      wait_until(fn -> GameController.table_game(private_id) != nil end)
      pid = GameController.table_game(private_id)
      on_exit(fn -> Process.exit(pid, :kill) end)

      {:ok, view, html} =
        conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play/private/#{private_id}")

      assert html =~ "Table full"
      assert player_cards(html) == ~w(P1 P3 P2 P4)
      refute has_element?(view, ".seat-open")
    end
  end

  describe "suggesting bots" do
    test "after a wait in the public queue the page says how many bots start the game",
         %{conn: conn} do
      on_exit(&kill_all_bots/0)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      wait_until(fn -> Presence.list("queue") == %{} end)

      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play")

      render_click(view, "join")
      refute has_element?(view, "#bot-hint")

      send(view.pid, :suggest_bots)
      assert has_element?(view, "#bot-hint", "Add 3 bots to start")
      assert has_element?(view, ".bot-hint-on #add-bot-button")

      render_click(view, "request_bot")
      wait_until(fn -> has_element?(view, "#bot-hint", "Add 2 bots to start") end)
      render_click(view, "request_bot")
      wait_until(fn -> has_element?(view, "#bot-hint", "Add 1 bot to start") end)

      hinted =
        Website45sV3.Repo.all(
          from(e in Website45sV3.Analytics.SiteEvent,
            where: e.name == "bot_added",
            select: e.data
          )
        )

      assert Enum.map(hinted, & &1["hinted"]) == [true, true]
    end

    test "a player who left the queue is not told to add bots", %{conn: conn} do
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play")

      render_click(view, "join")
      render_click(view, "leave")
      send(view.pid, :suggest_bots)

      refute has_element?(view, "#bot-hint")
    end

    test "a private table does not suggest bots", %{conn: conn} do
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      render_click(view, "join")
      send(view.pid, :suggest_bots)

      refute has_element?(view, "#bot-hint")
    end
  end

  describe "adding bots" do
    test "a player's bots leave the public queue with them", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      {:ok, view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(~p"/play")

      render_click(view, "join")
      render_click(view, "request_bot")
      render_click(view, "request_bot")
      assert QueueStarter.player_count() == 3

      render_click(view, "leave")
      assert QueueStarter.player_count() == 0
      wait_until(fn -> BotSupervisor.bot_count() == 0 end)

      # And when the page closes without leaving.
      render_click(view, "request_bot")
      assert QueueStarter.player_count() == 2
      close_tab(view)
      wait_until(fn -> QueueStarter.player_count() == 0 end)
    end

    test "bots can be added back-to-back without a cooldown", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      render_click(view, "request_bot")
      render_click(view, "request_bot")

      players = PrivateQueueManager.queue_players(private_id)

      assert players |> Enum.map(fn {name, _id} -> name end) |> Enum.sort() ==
               ["Anonymous1", "Bot1", "Bot2"]
    end

    test "a bot sits with the player who asked for it", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      render_click(view, "request_bot")
      assert [{_name, ^user}, {"Bot1", _bot}] = PrivateQueueManager.queue_players(private_id)
      assert has_element?(view, ".seat-mine")
    end

    # The failure this replaced: someone looking at the lobby without a seat
    # added bots until the table was full, and the game started without them.
    test "a table cannot be filled with bots without the player who added them",
         %{conn: conn} do
      on_exit(&kill_all_bots/0)
      owner = unique("qlt_user_")
      friend = unique("qlt_user_")
      private_id = create_private_lobby(owner)
      path = ~p"/play/private/#{private_id}"
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{owner}")

      {:ok, friend_view, _html} = conn |> anon_conn(friend) |> live(path)
      render_click(friend_view, "join")

      {:ok, owner_view, _html} = conn |> anon_conn(owner) |> live(path)
      for _ <- 1..2, do: render_click(owner_view, "request_bot")

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)

      [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
      state = GameController.get_game_state(game_pid)

      assert owner in state.player_ids
      assert friend in state.player_ids
      assert MapSet.size(state.seat_bots) == 2
    end

    test "asking for a bot with three players seated takes the last seat instead",
         %{conn: conn} do
      on_exit(&kill_all_bots/0)
      private_id = create_private_lobby(unique("qlt_user_"))
      path = ~p"/play/private/#{private_id}"

      # The fourth has the link open but gave their seat up.
      fourth = unique("qlt_user_")
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{fourth}")
      {:ok, view, _html} = conn |> anon_conn(fourth) |> live(path)
      render_click(view, "leave")

      for _ <- 1..3,
          do: {:ok, _view, _html} = conn |> anon_conn(unique("qlt_user_")) |> live(path)

      render_click(view, "request_bot")

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)

      [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
      assert MapSet.size(GameController.get_game_state(game_pid).seat_bots) == 0
      assert BotSupervisor.bot_count() == 0
    end

    test "bots are budgeted per network, not per session", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)
      RateLimiter.reset()

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :bots, max_ip: 2)
      )

      # Fresh sessions each time: the per-session cap never applies.
      for _ <- 1..2 do
        user = unique("qlt_user_")
        private_id = create_private_lobby(user)
        {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")
        refute render_click(view, "request_bot") =~ "added a lot of bots"
      end

      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      assert render_click(view, "request_bot") =~ "added a lot of bots"
      assert [{_name, ^user}] = PrivateQueueManager.queue_players(private_id)
    end

    test "the add-bot button counts filled seats", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      assert view |> element("#add-bot-button") |> render() =~ "1/4"
      render_click(view, "request_bot")

      wait_until(fn -> view |> element("#add-bot-button") |> render() =~ "2/4" end)
      refute has_element?(view, "#fill-bots-button")
    end

    test "adding a bot to the last seat starts a private game", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      user = unique("qlt_user_")
      private_id = create_private_lobby(user)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user}")

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play/private/#{private_id}")

      render_click(view, "join")
      for _ <- 1..3, do: render_click(view, "request_bot")

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)

      [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
      state = GameController.get_game_state(game_pid)

      assert user in state.player_ids
      assert MapSet.size(state.seat_bots) == 3
      assert ActiveGames.find_game(user) == game_name

      # The game knows it came from this lobby, for its game log.
      assert %{queue: "private", lobby: lobby} = :sys.get_state(game_pid)
      assert lobby == PrivateQueueManager.lobby_tag(private_id)
    end

    test "adding a bot to the last seat starts a public game", %{conn: conn} do
      on_exit(&kill_all_bots/0)
      # Straggler cleanup from earlier tests can lag by a moment.
      wait_until(fn -> QueueStarter.player_count() == 0 end)

      user = unique("qlt_user_")
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user}")

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      render_click(view, "join")
      for _ <- 1..3, do: render_click(view, "request_bot")

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      on_exit(fn -> kill_game(game_name) end)

      # The game page is in another live_session, so the lobby sends the
      # browser there with a full redirect rather than a live navigation.
      assert_redirect(view, "/game/#{game_name}")

      [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
      state = GameController.get_game_state(game_pid)

      assert user in state.player_ids
      assert ActiveGames.find_game(user) == game_name
    end

    test "bot requests are refused while a game is running", %{conn: conn} do
      # Bots killed by earlier tests can take a moment to leave the supervisor.
      wait_until(fn -> BotSupervisor.bot_count() == 0 end)

      user = unique("qlt_user_")
      {_game_name, _pid} = start_active_game(user)

      {:ok, view, _html} = conn |> anon_conn(user) |> live(~p"/play")

      assert render_click(view, "request_bot") =~ "Rejoin or abandon your current game first"
      assert BotSupervisor.bot_count() == 0
    end
  end
end
