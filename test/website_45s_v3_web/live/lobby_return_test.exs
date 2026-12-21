defmodule Website45sV3Web.LobbyReturnTest do
  @moduledoc """
  Lobby pages that come back after a lost connection, a restart of the
  process that keeps the queue or the lobbies, or a deploy.
  """
  # Globally named processes, one of them restarted here.
  use Website45sV3Web.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueStarter
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Slot
  alias Website45sV3Web.Presence

  setup do
    RateLimiter.reset()
    clean()
    wait_until(fn -> QueueStarter.player_count() == 0 end)
    wait_until(fn -> Presence.list("queue") == %{} end)
    on_exit(&clean/0)
  end

  defp clean do
    for supervisor <- [BotSupervisor, GameSupervisor],
        {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor),
        is_pid(pid),
        do: Process.exit(pid, :kill)
  end

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  defp anon_conn(conn, user_id) do
    conn
    |> on_screen()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user_id)
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  defp drop_connection(view) do
    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    GenServer.stop(view.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  # The page's socket joining again, as LiveView's client does by itself. The
  # test client always says it joins for the first time, so a page of the
  # public queue is told otherwise and reads its address again.
  defp reconnect(page) do
    {:ok, view, _html} = live(page)

    if page.request_path == "/play" do
      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns[:returning], true)
      end)

      render_patch(view, "/play")
    end

    view
  end

  # A person waiting in the queue from a page of their own.
  defp waiting_player(name) do
    id = unique("waiting_")

    pid =
      spawn(fn ->
        :ok = QueueStarter.add_player({name, id})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    wait_until(fn -> queued?(id) or ActiveGames.find_game(id) != nil end)
    pid
  end

  defp queued, do: QueueStarter.players() |> elem(1) |> Enum.map(&elem(&1, 1))
  defp queued?(id), do: id in queued()

  # Through the supervisor: killed, it would count toward the restarts after
  # which the supervisor gives up and takes the app down.
  defp restart(name) do
    :ok = Supervisor.terminate_child(Website45sV3.Supervisor, name)
    {:ok, _pid} = Supervisor.restart_child(Website45sV3.Supervisor, name)
  end

  defp lobby(owner) do
    code = TableCodes.fresh()
    :ok = PrivateQueueManager.create_queue(code, owner)
    TableCodes.remember(code)
    code
  end

  describe "the public queue" do
    test "takes a page back after a lost connection, with its seat and its bots", %{conn: conn} do
      me = unique("me_")
      page = conn |> anon_conn(me) |> get(~p"/play")
      {:ok, view, _html} = live(page)
      render_click(view, "sit", %{"seat" => "2"})
      render_click(view, "request_bot")
      assert QueueStarter.player_count() == 2

      drop_connection(view)
      wait_until(fn -> QueueStarter.player_count() == 0 end)

      back = reconnect(page)
      assert has_element?(back, "#leave-queue-button")
      assert back |> element("#queue-seat-2") |> render() =~ "You"
      assert QueueStarter.player_count() == 2
    end

    test "does not put a page back that had left, or one that is opened anew", %{conn: conn} do
      me = unique("me_")
      page = conn |> anon_conn(me) |> get(~p"/play")
      {:ok, view, _html} = live(page)
      render_click(view, "join")
      render_click(view, "leave")
      drop_connection(view)
      back = reconnect(page)
      assert has_element?(back, "#join-queue-button")

      render_click(back, "join")
      drop_connection(back)
      wait_until(fn -> not queued?(me) end)
      {:ok, fresh, _html} = conn |> anon_conn(me) |> live(~p"/play")
      assert has_element?(fresh, "#join-queue-button")
    end

    test "leaves no bot behind when the last seat fills under a tap on Add a bot", %{conn: conn} do
      me = unique("me_")
      {:ok, view, _html} = conn |> anon_conn(me) |> live(~p"/play")
      render_click(view, "join")
      waiting_player("A")
      waiting_player("B")
      render(view)

      # The tap waits at the page while a person takes the seat.
      :sys.suspend(view.pid)

      send(view.pid, %Phoenix.Socket.Message{
        topic: "lv:" <> view.id,
        event: "event",
        ref: "900",
        payload: %{"type" => "click", "event" => "request_bot", "value" => %{}}
      })

      waiting_player("C")
      assert ActiveGames.find_game(me)
      :sys.resume(view.pid)

      assert_redirect(view, "/game/#{ActiveGames.find_game(me)}")
      Process.sleep(50)
      assert queued() == []
    end

    test "takes its bots with it when it goes down", %{conn: conn} do
      {:ok, view, _html} = conn |> anon_conn(unique("me_")) |> live(~p"/play")
      for _ <- 1..2, do: render_click(view, "request_bot")
      assert QueueStarter.player_count() == 3

      restart(QueueStarter)
      wait_until(fn -> BotSupervisor.bot_count() == 0 end)
    end

    test "stops saying the server is full once a seat is open", %{conn: conn} do
      previous = Application.get_env(:website_45s_v3, :max_concurrent_games)
      Application.put_env(:website_45s_v3, :max_concurrent_games, 0)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:website_45s_v3, :max_concurrent_games, previous),
          else: Application.delete_env(:website_45s_v3, :max_concurrent_games)
      end)

      {:ok, view, _html} = conn |> anon_conn(unique("me_")) |> live(~p"/play")
      render_click(view, "join")

      capture_log(fn ->
        others = for name <- ~w(A B C), do: waiting_player(name)
        wait_until(fn -> has_element?(view, "#server-full") end)
        others |> List.last() |> Process.exit(:kill)
        wait_until(fn -> not has_element?(view, "#server-full") end)
      end)
    end
  end

  describe "a friend table's lobby" do
    test "opens again for the pages on it when the lobbies' process goes down", %{conn: conn} do
      host = unique("host_")
      code = lobby(host)
      {:ok, view, _html} = conn |> anon_conn(host) |> live(~p"/play/#{code}")
      assert has_element?(view, ".seat-mine")

      restart(PrivateQueueManager)

      to =
        receive do
          {_ref, {:redirect, _topic, %{to: to}}} -> to
        after
          1_000 -> flunk("the page stayed on a lobby that is gone")
        end

      {:ok, back, _html} = conn |> anon_conn(host) |> live(to)
      assert has_element?(back, ".seat-mine")
      assert length(PrivateQueueManager.queue_players(code)) == 1
    end

    test "sends a page that slept through a deploy to the live slot", %{conn: conn} do
      Application.put_env(:website_45s_v3, :slot, "blue")

      on_exit(fn ->
        Application.delete_env(:website_45s_v3, :slot)
        Slot.undrain()
      end)

      host = unique("host_")
      code = lobby(host)
      page = conn |> anon_conn(host) |> get(~p"/play/#{code}")
      {:ok, view, _html} = live(page)
      assert has_element?(view, ".seat-mine")
      drop_connection(view)

      :persistent_term.put({Slot, :draining}, true)
      back = reconnect(page)
      assert_push_event(back, "ff-reload", %{to: "/play/" <> _})
    end

    test "an open seat at a code that names no table makes one", %{conn: conn} do
      {:ok, view, html} = conn |> anon_conn(unique("me_")) |> live("/play/ZZZZ")
      assert html =~ "No table ZZZZ"

      assert {:error, {:live_redirect, %{to: "/play/" <> code}}} =
               view |> element("button#friend-seat-1") |> render_click()

      assert PrivateQueueManager.queue_exists?(code)
    end

    test "a link of any bytes opens a page", %{conn: conn} do
      conn = anon_conn(conn, unique("me_"))

      for path <- ["/play/%FF", "/play/%FF%FE%FD%FC", "/play/private/%FF%FE", "/play/ZZZZ?r[a]=1"] do
        conn = get(conn, path)
        assert html_response(conn, 200) =~ ~r/No table|Codes are 4 letters/
        assert {:ok, _view, _html} = live(conn)
      end

      assert redirected_to(get(conn, "/play/zzzz?r[a]=1")) == "/play/ZZZZ"
    end
  end
end
