defmodule Website45sV3.Game.QueueTest do
  # Exercises the globally named queue processes, so it must not run
  # alongside other tests.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueStarter
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3Web.Presence

  setup do
    :ok = RateLimiter.reset()
  end

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  # Marks a user as seated in a running game, backed by a stub process so
  # ActiveGames' monitor cleanup works as in production.
  defp seat_in_game(user_id) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)

    game_name = "stub_game_" <> Integer.to_string(System.unique_integer([:positive]))
    :ok = ActiveGames.register_game(pid, game_name, [user_id])
    game_name
  end

  # Creates a private lobby owned by a fresh user (lobby creation is rate
  # limited per owner).
  defp create_lobby do
    private_id = Ecto.UUID.generate()
    :ok = PrivateQueueManager.create_queue(private_id, unique("owner_"))
    private_id
  end

  # Runs `join` in a fresh process that then stays alive, as a lobby tab
  # would, and returns the process with join's result.
  defp tab(join) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:joined, self(), join.()})
        serve_tab(test)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:joined, ^pid, result}
    {pid, result}
  end

  defp serve_tab(test) do
    receive do
      {:run, fun} -> send(test, {:ran, self(), fun.()})
    end

    serve_tab(test)
  end

  # Runs `fun` inside a tab started by `tab/1`.
  defp in_tab(pid, fun) do
    send(pid, {:run, fun})
    assert_receive {:ran, ^pid, result}
    result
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

  # Every game slot is taken until `capacity_back/0`.
  defp at_game_cap do
    previous = Application.get_env(:website_45s_v3, :max_concurrent_games)
    Application.put_env(:website_45s_v3, :max_concurrent_games, 0)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:website_45s_v3, :max_concurrent_games, previous),
        else: Application.delete_env(:website_45s_v3, :max_concurrent_games)
    end)
  end

  defp capacity_back, do: Application.delete_env(:website_45s_v3, :max_concurrent_games)

  # How often the public queue sends the places in its line, once the tick
  # of an earlier test has passed.
  defp line_tick(ms) do
    previous = Application.fetch_env!(:website_45s_v3, :queue_line_tick_ms)
    wait_until(fn -> :sys.get_state(QueueStarter).tick == nil end)
    Application.put_env(:website_45s_v3, :queue_line_tick_ms, ms)
    on_exit(fn -> Application.put_env(:website_45s_v3, :queue_line_tick_ms, previous) end)
  end

  defp kill_game_on_exit(game_name) do
    [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
    on_exit(fn -> Process.exit(game_pid, :kill) end)
  end

  defp flush_lobby_changes do
    receive do
      :lobby_changed -> flush_lobby_changes()
    after
      0 -> :ok
    end
  end

  describe "QueueStarter" do
    test "the same user cannot occupy two queue slots" do
      user_id = unique("queue_user_")
      on_exit(fn -> QueueStarter.remove_player({"Alice", user_id}) end)

      before = QueueStarter.player_count()

      :ok = QueueStarter.add_player({"Alice", user_id})
      :ok = QueueStarter.add_player({"Alice (tab 2)", user_id})

      assert QueueStarter.player_count() == before + 1
    end

    test "removing a player empties their slot" do
      user_id = unique("queue_user_")
      before = QueueStarter.player_count()

      :ok = QueueStarter.add_player({"Alice", user_id})
      assert QueueStarter.player_count() == before + 1

      :ok = QueueStarter.remove_player({"Alice", user_id})
      assert QueueStarter.player_count() == before
    end

    test "a player seated in a running game cannot queue for another" do
      user_id = unique("in_game_")
      seat_in_game(user_id)
      before = QueueStarter.player_count()

      assert {:error, :already_in_game} = QueueStarter.add_player({"Alice", user_id})
      assert QueueStarter.player_count() == before
    end

    test "a player whose tab dies without leaving is dropped from the queue" do
      user_id = unique("queue_user_")
      test = self()
      before = QueueStarter.player_count()

      {pid, :ok} =
        tab(fn ->
          QueueStarter.add_player({"Alice", user_id}, nil,
            on_drop: fn -> send(test, {:dropped, user_id}) end
          )
        end)

      assert QueueStarter.player_count() == before + 1

      # What Phoenix does to a LiveView on a live navigation: an exit signal
      # it does not trap, so terminate/2 never runs.
      Process.exit(pid, :kill)

      wait_until(fn -> QueueStarter.player_count() == before end)
      assert_receive {:dropped, ^user_id}
    end

    test "a player stays queued while any of their tabs is open" do
      user_id = unique("queue_user_")
      before = QueueStarter.player_count()

      {tab_a, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)
      {tab_b, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)
      assert QueueStarter.player_count() == before + 1

      assert :held_elsewhere = in_tab(tab_a, fn -> QueueStarter.release_player(user_id) end)
      assert QueueStarter.player_count() == before + 1

      Process.exit(tab_b, :kill)
      wait_until(fn -> QueueStarter.player_count() == before end)
    end

    test "removing a player lets every holder go and announces it" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user_id = unique("queue_user_")

      holders = fn ->
        :sys.get_state(QueueStarter).holders |> Map.values() |> Enum.map(& &1.key)
      end

      {_tab_a, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)
      {tab_b, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)
      assert holders.() == [user_id, user_id]

      Phoenix.PubSub.subscribe(Website45sV3.PubSub, QueueStarter.topic())
      {version, [{_name, ^user_id}]} = QueueStarter.players()

      assert :ok = in_tab(tab_b, fn -> QueueStarter.remove_player({"Alice", user_id}) end)
      assert holders.() == []
      assert QueueStarter.player_count() == 0
      assert_receive {:queue_seats, new_version, [nil, nil, nil, nil]}
      assert new_version > version
    end

    test "the seats are announced as they are taken, in join order" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, QueueStarter.topic())
      [first, second] = for _ <- 1..2, do: unique("queue_user_")

      {_tab, :ok} = tab(fn -> QueueStarter.add_player({"Anonymous", first}) end)
      assert_receive {:queue_seats, v1, [{"Anonymous1", ^first}, nil, nil, nil]}
      {_tab, :ok} = tab(fn -> QueueStarter.add_player({"Anonymous", second}) end)

      assert_receive {:queue_seats, v2,
                      [{"Anonymous1", ^first}, {"Anonymous2", ^second}, nil, nil]}

      assert v2 == v1 + 1
      assert {^v2, [{_, ^first}, {_, ^second}]} = QueueStarter.players()
      assert {^v2, [{_, ^first}, {_, ^second}, nil, nil], :seated} = QueueStarter.lineup(second)
      assert {^v2, _seats, nil} = QueueStarter.lineup(unique("queue_user_"))

      for id <- [first, second], do: QueueStarter.remove_player({"", id})
    end

    test "behind a full server's four seats the rest stand in a line and hear only their place" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      [a, b, c, d, e, f, g] = players = for n <- 1..7, do: {"P#{n}", unique("queue_user_")}
      {e_id, f_id, g_id} = {elem(e, 1), elem(f, 1), elem(g, 1)}
      on_exit(fn -> for player <- players, do: QueueStarter.remove_player(player) end)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, QueueStarter.topic())

      for id <- [e_id, f_id, g_id],
          do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{id}")

      line_tick(300)
      at_game_cap()

      # One warning for the four whose game cannot start, however many
      # join behind them before the next try.
      log =
        capture_log(fn -> for player <- players, do: :ok = QueueStarter.add_player(player) end)

      assert length(String.split(log, "the server is full")) == 2

      # Every page hears of the four seats being taken, and nothing of a
      # join behind them.
      for _seat <- 1..3, do: assert_received({:queue_seats, _version, [^a, _, _, nil]})
      assert_received {:queue_seats, full, [^a, ^b, ^c, ^d]}
      refute_received {:queue_seats, _version, _seats}
      assert {_version, [^a, ^b, ^c, ^d], 1} = QueueStarter.lineup(e_id)
      assert {_version, [^a, ^b, ^c, ^d], 3} = QueueStarter.lineup(g_id)
      assert {:queued, _version, [^a, ^b, ^c, ^d], 2} = QueueStarter.hold_if_queued(f_id)

      # Each hears their own place: the first at once, the two who joined
      # right behind when the line's tick comes round.
      assert_received {:queue_place, version, 1} when version > full
      refute_received {:queue_place, _version, _place}
      assert_receive {:queue_place, _version, 2}
      assert_receive {:queue_place, _version, 3}

      # One leaves the line: their pages hear it at once, and those behind
      # move up.
      :ok = QueueStarter.remove_player(e)
      assert_received {:queue_place, _version, nil}
      assert {_version, _seats, nil} = QueueStarter.lineup(e_id)
      assert_receive {:queue_place, _version, 1}
      assert_receive {:queue_place, _version, 2}
      refute_received {:queue_seats, _version, _seats}

      # A seat opens: the front of the line takes it, and the seats are sent.
      capture_log(fn ->
        :ok = QueueStarter.remove_player(b)
        assert_receive {:queue_seats, _version, [^a, ^f, ^c, ^d]}
        assert {_version, _seats, :seated} = QueueStarter.lineup(f_id)
        assert_receive {:queue_place, _version, 1}
        assert {_version, _seats, 1} = QueueStarter.lineup(g_id)

        # Still at the cap, so no game starts as they go.
        for player <- players, do: QueueStarter.remove_player(player)
      end)
    end

    test "a page catching up holds a queued player's place but never adds one" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      user_id = unique("queue_user_")

      {late, {:not_queued, _version, [nil, nil, nil, nil]}} =
        tab(fn -> QueueStarter.hold_if_queued(user_id) end)

      assert QueueStarter.player_count() == 0

      {joined, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)

      assert {:queued, _version, [{"Alice", ^user_id}, nil, nil, nil], :seated} =
               in_tab(late, fn -> QueueStarter.hold_if_queued(user_id) end)

      # The page that joined goes away (a reconnect): the other keeps the place.
      ref = Process.monitor(joined)
      Process.exit(joined, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      assert {_version, [{"Alice", ^user_id}]} = QueueStarter.players()

      # Once the player has left, catching up does not put them back.
      :ok = QueueStarter.remove_player({"Alice", user_id})

      assert {:not_queued, _, [nil, nil, nil, nil]} =
               in_tab(late, fn -> QueueStarter.hold_if_queued(user_id) end)

      assert QueueStarter.player_count() == 0
    end

    test "the last tab releasing its place leaves the queue" do
      user_id = unique("queue_user_")
      before = QueueStarter.player_count()

      {tab_a, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)
      {tab_b, :ok} = tab(fn -> QueueStarter.add_player({"Alice", user_id}) end)

      # The queue hears of the closed tab on its own time: only once it has
      # is the other tab the last one.
      Process.exit(tab_a, :kill)
      wait_until(fn -> not Map.has_key?(:sys.get_state(QueueStarter).holders, tab_a) end)
      assert :ok = in_tab(tab_b, fn -> QueueStarter.release_player(user_id) end)
      assert QueueStarter.player_count() == before
      assert :not_queued = in_tab(tab_b, fn -> QueueStarter.release_player(user_id) end)
    end

    test "a full queue whose game could not start starts it once the server has room" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      players = for n <- 1..4, do: {"P#{n}", unique("queue_user_")}
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{elem(hd(players), 1)}")
      at_game_cap()

      # Warned about once, not on every retry.
      log =
        capture_log(fn ->
          for player <- players, do: :ok = QueueStarter.add_player(player)
          refute_receive {:redirect, _}, 1_300
        end)

      assert length(String.split(log, "the server is full")) == 2
      assert QueueStarter.player_count() == 4

      # Nobody else joins; a game somewhere ends.
      capacity_back()

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      kill_game_on_exit(game_name)
      assert QueueStarter.player_count() == 0
    end

    test "a waiting player who sat down in another game is not dealt into a second one" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      [{_, busy} = first | rest] = players = for n <- 1..4, do: {"P#{n}", unique("queue_user_")}
      for {_name, id} <- players, do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{id}")
      on_exit(fn -> for player <- players, do: QueueStarter.remove_player(player) end)

      :ok = QueueStarter.add_player(first)
      # A seat at a friend's table, taken from its link while still queued.
      other_game = seat_in_game(busy)

      capture_log(fn -> for player <- rest, do: :ok = QueueStarter.add_player(player) end)

      assert ActiveGames.find_game(busy) == other_game
      refute_receive {:redirect, _}, 200
      assert {_version, ^rest} = QueueStarter.players()
    end

    test "a full queue on a draining slot starts no game; taken back, it does" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      players = for n <- 1..4, do: {"P#{n}", unique("queue_user_")}
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{elem(hd(players), 1)}")
      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)

      log =
        capture_log(fn ->
          for player <- players, do: :ok = QueueStarter.add_player(player)
          # Past the first retry.
          refute_receive {:redirect, _}, 1_300
        end)

      refute log =~ "[error]"
      assert QueueStarter.player_count() == 4

      # A rollback takes the slot back.
      :persistent_term.erase({Website45sV3.Slot, :draining})
      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      kill_game_on_exit(game_name)
      assert QueueStarter.player_count() == 0
    end

    test "two tables' worth of players waiting on the server all get a game" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      players = for n <- 1..8, do: {"P#{n}", unique("queue_user_")}
      for {_name, id} <- players, do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{id}")
      at_game_cap()

      capture_log(fn ->
        for player <- players, do: :ok = QueueStarter.add_player(player)
        wait_until(fn -> QueueStarter.player_count() == 8 end)
      end)

      capacity_back()

      games =
        for _player <- players do
          assert_receive {:redirect, "/game/" <> game_name}, 2_000
          game_name
        end

      for game_name <- Enum.uniq(games), do: kill_game_on_exit(game_name)
      assert length(Enum.uniq(games)) == 2
      assert QueueStarter.player_count() == 0
    end

    test "swapping partners turns seats 1-3, and the game is dealt in seat order" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      [a, b, c, d] = for name <- ~w(A B C D), do: {name, unique("queue_user_")}
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{elem(a, 1)}")
      seats = fn -> QueueStarter.lineup() |> elem(1) |> Enum.map(&(&1 && elem(&1, 0))) end

      for player <- [a, b, c], do: :ok = QueueStarter.add_player(player)
      assert seats.() == ["A", "B", "C", nil]

      # Not in the queue: nothing moves.
      assert {:error, :not_swapped} = QueueStarter.swap_partners(unique("queue_user_"))

      assert :ok = QueueStarter.swap_partners(elem(b, 1))
      assert seats.() == ["A", nil, "B", "C"]
      assert :ok = QueueStarter.swap_partners(elem(a, 1))
      assert seats.() == ["A", "C", nil, "B"]

      # A leaving frees a seat without moving anyone; the next to join takes it.
      :ok = QueueStarter.remove_player(c)
      assert seats.() == ["A", nil, nil, "B"]
      :ok = QueueStarter.add_player(c)
      assert seats.() == ["A", "C", nil, "B"]

      :ok = QueueStarter.add_player(d)
      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      kill_game_on_exit(game_name)
      [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)

      assert GameController.get_game_state(game_pid).player_ids ==
               Enum.map([a, c, d, b], &elem(&1, 1))

      assert seats.() == [nil, nil, nil, nil]
    end

    test "a tapped open seat is the joiner's, and a seated player moves to an open one" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      [a, b, c] = players = for name <- ~w(A B C), do: {name, unique("queue_user_")}
      on_exit(fn -> for player <- players, do: QueueStarter.remove_player(player) end)
      seats = fn -> QueueStarter.lineup() |> elem(1) |> Enum.map(&(&1 && elem(&1, 0))) end

      :ok = QueueStarter.add_player(a, nil, seat: 2)
      assert seats.() == [nil, nil, "A", nil]

      # A seat that is taken: the first open one, as without a tap.
      :ok = QueueStarter.add_player(b, nil, seat: 2)
      assert seats.() == ["B", nil, "A", nil]

      assert :ok = QueueStarter.move_player(elem(b, 1), 3)
      assert seats.() == [nil, nil, "A", "B"]
      assert {:error, :not_moved} = QueueStarter.move_player(elem(b, 1), 2)
      assert {:error, :not_moved} = QueueStarter.move_player(elem(b, 1), 7)
      assert {:error, :not_moved} = QueueStarter.move_player(elem(c, 1), 0)
      assert seats.() == [nil, nil, "A", "B"]

      # Another tab of a queued player moves them.
      :ok = QueueStarter.add_player(a, nil, seat: 0)
      assert seats.() == ["A", nil, nil, "B"]
    end

    test "two players swap between partners and opponents; one alone cannot swap" do
      wait_until(fn -> QueueStarter.player_count() == 0 end)
      [a, b] = players = for name <- ~w(A B), do: {name, unique("queue_user_")}
      on_exit(fn -> for player <- players, do: QueueStarter.remove_player(player) end)
      seats = fn -> QueueStarter.lineup() |> elem(1) |> Enum.map(&(&1 && elem(&1, 0))) end

      :ok = QueueStarter.add_player(a)
      assert {:error, :not_swapped} = QueueStarter.swap_partners(elem(a, 1))

      :ok = QueueStarter.add_player(b)
      assert seats.() == ["A", "B", nil, nil]

      # Every tap changes the teams, as fast as they come.
      assert :ok = QueueStarter.swap_partners(elem(b, 1))
      assert seats.() == ["A", nil, "B", nil]
      assert :ok = QueueStarter.swap_partners(elem(a, 1))
      assert seats.() == ["A", nil, nil, "B"]
      assert :ok = QueueStarter.swap_partners(elem(a, 1))
      assert seats.() == ["A", nil, "B", nil]
    end

    test "a player's bots leave the queue with them" do
      on_exit(fn ->
        for {_, pid, _, _} <- DynamicSupervisor.which_children(BotSupervisor),
            is_pid(pid),
            do: Process.exit(pid, :kill)
      end)

      wait_until(fn -> QueueStarter.player_count() == 0 end)
      ids = fn -> :sys.get_state(QueueStarter).players |> Enum.map(&elem(&1, 1)) end

      # One player leaves.
      leaver = unique("queue_user_")
      {leaver_tab, :ok} = tab(fn -> QueueStarter.add_player({"Leaver", leaver}) end)
      {:ok, bot} = BotSupervisor.start_bot("Bot1", leaver)
      assert length(ids.()) == 2

      ref = Process.monitor(bot)
      assert :ok = in_tab(leaver_tab, fn -> QueueStarter.release_player(leaver) end)
      assert ids.() == []
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      # Another's page closes without leaving.
      closer = unique("queue_user_")
      {closer_tab, :ok} = tab(fn -> QueueStarter.add_player({"Closer", closer}) end)
      {:ok, _bot} = BotSupervisor.start_bot("Bot1", closer)
      assert length(ids.()) == 2

      Process.exit(closer_tab, :kill)
      wait_until(fn -> ids.() == [] end)
      wait_until(fn -> BotSupervisor.bot_count() == 0 end)

      # A third leaves from one page while another still holds the place.
      two_tabs = unique("queue_user_")
      {_tab_a, :ok} = tab(fn -> QueueStarter.add_player({"TwoTabs", two_tabs}) end)
      {tab_b, :ok} = tab(fn -> QueueStarter.add_player({"TwoTabs", two_tabs}) end)
      {:ok, bot} = BotSupervisor.start_bot("Bot1", two_tabs)
      ref = Process.monitor(bot)
      assert length(ids.()) == 2

      assert :ok = in_tab(tab_b, fn -> QueueStarter.remove_player({"TwoTabs", two_tabs}) end)
      assert ids.() == []
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    end
  end

  describe "PrivateQueueManager" do
    test "a player whose tab dies without leaving loses their seat" do
      private_id = create_lobby()
      user_id = unique("user_")
      test = self()

      {pid, :ok} =
        tab(fn ->
          PrivateQueueManager.add_player(private_id, {"Alice", user_id}, nil,
            on_drop: fn -> send(test, {:dropped, user_id}) end
          )
        end)

      assert [{_, ^user_id}] = PrivateQueueManager.queue_players(private_id)

      Process.exit(pid, :kill)

      wait_until(fn -> PrivateQueueManager.queue_players(private_id) == [] end)
      assert_receive {:dropped, ^user_id}
      assert PrivateQueueManager.queue_exists?(private_id)
    end

    test "a page that loses its connection frees the seat, and coming back takes one" do
      private_id = create_lobby()
      user_id = unique("user_")
      test = self()

      {pid, :ok} =
        tab(fn ->
          PrivateQueueManager.add_player(private_id, {"Alice", user_id}, nil,
            on_drop: fn -> send(test, {:dropped, user_id}) end
          )
        end)

      # What a LiveView exits with when its socket closes: the phone went to
      # another app to send the link.
      Process.exit(pid, {:shutdown, :closed})

      wait_until(fn -> PrivateQueueManager.queue_players(private_id) == [] end)
      assert_receive {:dropped, ^user_id}
      refute PrivateQueueManager.seated?(private_id, user_id)
      assert PrivateQueueManager.seating(private_id) == [nil, nil, nil, nil]

      # Back on the page.
      {_pid, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, {"Alice", user_id}) end)
      assert [{"Alice", ^user_id}] = PrivateQueueManager.queue_players(private_id)
    end

    test "a table does not fill with a player whose page is gone" do
      private_id = create_lobby()
      gone = unique("user_")

      {pid, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, {"Alice", gone}) end)
      Process.exit(pid, {:shutdown, :closed})
      wait_until(fn -> PrivateQueueManager.queue_players(private_id) == [] end)

      others = for n <- 1..3, do: {"P#{n}", unique("user_")}

      for player <- others do
        {_pid, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, player) end)
      end

      assert PrivateQueueManager.queue_exists?(private_id)
      assert PrivateQueueManager.queue_players(private_id) == others
      assert ActiveGames.find_game(gone) == nil
    end

    test "a seat is given up once its player sits down in another game" do
      private_id = create_lobby()
      busy = unique("user_")

      {_pid, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, {"Alice", busy}) end)

      other_game = seat_in_game(busy)

      others = for n <- 1..3, do: {"P#{n}", unique("user_")}

      for player <- others do
        {_pid, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, player) end)
      end

      assert PrivateQueueManager.queue_exists?(private_id)
      assert PrivateQueueManager.queue_players(private_id) == others
      refute PrivateQueueManager.seated?(private_id, busy)
      assert ActiveGames.find_game(busy) == other_game
    end

    test "a seat is kept while another tab of the player holds it" do
      private_id = create_lobby()
      user_id = unique("user_")

      {tab_a, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, {"Alice", user_id}) end)
      {tab_b, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, {"Alice", user_id}) end)

      assert :held_elsewhere =
               in_tab(tab_a, fn -> PrivateQueueManager.release_player(private_id, user_id) end)

      Process.exit(tab_b, :kill)
      wait_until(fn -> PrivateQueueManager.queue_players(private_id) == [] end)
    end

    test "a double tap makes one lobby, and another can be made two seconds later" do
      owner = unique("owner_")

      assert :ok = PrivateQueueManager.create_queue(Ecto.UUID.generate(), owner)
      assert {:error, :too_soon} = PrivateQueueManager.create_queue(Ecto.UUID.generate(), owner)
      Process.sleep(2_000)
      assert :ok = PrivateQueueManager.create_queue(Ecto.UUID.generate(), owner)
    end

    test "a lobby id cannot be created twice" do
      private_id = create_lobby()

      assert {:error, :already_exists} =
               PrivateQueueManager.create_queue(private_id, unique("owner_"))
    end

    test "rotating session IDs cannot bypass the private-lobby network limit" do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)

      Application.put_env(:website_45s_v3, :security_rate_limits,
        login: [window_ms: 60_000, max_ip: 100, max_account: 100],
        queue: [window_ms: 60_000, max_ip: 100, max_create_ip: 1]
      )

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous)
        RateLimiter.reset()
      end)

      ip = "203.0.113.7"

      assert :ok = PrivateQueueManager.create_queue(Ecto.UUID.generate(), unique("owner_"), ip)

      assert {:error, :rate_limited} =
               PrivateQueueManager.create_queue(Ecto.UUID.generate(), unique("owner_"), ip)
    end

    test "an empty lobby survives an unmount so the share link keeps working" do
      private_id = create_lobby()
      owner = unique("owner_")

      # A repeated/no-op cleanup preserves the link and reports that no
      # membership ended, so analytics cannot count a phantom departure.
      assert :not_queued = PrivateQueueManager.remove_player(private_id, owner)

      assert PrivateQueueManager.queue_exists?(private_id)

      # ...and the owner can still join after coming back.
      assert :ok = PrivateQueueManager.add_player(private_id, {"Alice", owner})
    end

    test "the last player can leave and rejoin their own lobby" do
      private_id = create_lobby()
      user_id = unique("user_")

      :ok = PrivateQueueManager.add_player(private_id, {"Alice", user_id})
      :ok = PrivateQueueManager.remove_player(private_id, user_id)
      assert PrivateQueueManager.queue_players(private_id) == []

      assert :ok = PrivateQueueManager.add_player(private_id, {"Alice", user_id})
      assert PrivateQueueManager.queue_players(private_id) == [{"Alice", user_id}]
    end

    test "coming back to your table is not another join against the network's budget" do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)

      Application.put_env(:website_45s_v3, :security_rate_limits,
        queue: [window_ms: 60_000, max_ip: 1, max_create_ip: 100]
      )

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous)
        RateLimiter.reset()
      end)

      private_id = create_lobby()
      user_id = unique("user_")
      ip = "203.0.113.8"

      # A phone going to another app and back, again and again.
      for _ <- 1..5 do
        assert :ok = PrivateQueueManager.add_player(private_id, {"Alice", user_id}, ip)
        :ok = PrivateQueueManager.remove_player(private_id, user_id)
      end

      # Someone new on the same network is a join, and the budget is spent.
      assert {:error, :rate_limited} =
               PrivateQueueManager.add_player(private_id, {"Bob", unique("user_")}, ip)

      # Leave Game forgets the table: coming back by its code is a join.
      :ok = PrivateQueueManager.forget_table(user_id)

      assert {:error, :rate_limited} =
               PrivateQueueManager.add_player(private_id, {"Alice", user_id}, ip)
    end

    test "a lobby left empty is reaped by the sweeper well before the full TTL" do
      long_ago = System.monotonic_time(:millisecond) - 30 * 60 * 1000

      state = %{
        queues: %{
          "abandoned" => %{
            players: [],
            owner: nil,
            created_at: System.monotonic_time(:millisecond),
            empty_since: long_ago
          },
          "occupied" => %{
            players: [{"Alice", "user_1"}],
            owner: nil,
            created_at: System.monotonic_time(:millisecond),
            empty_since: nil
          }
        },
        last_created: %{},
        holders: %{},
        tables: %{}
      }

      {:noreply, state} = PrivateQueueManager.handle_info(:sweep, state)

      assert Map.keys(state.queues) == ["occupied"]
    end

    test "the same user cannot join a lobby twice" do
      private_id = create_lobby()
      user_id = unique("user_")

      :ok = PrivateQueueManager.add_player(private_id, {"Alice", user_id})
      :ok = PrivateQueueManager.add_player(private_id, {"Alice", user_id})

      assert PrivateQueueManager.queue_players(private_id) == [{"Alice", user_id}]
    end

    test "joining an unknown or malformed lobby never allocates it" do
      unknown = Ecto.UUID.generate()

      assert {:error, :queue_not_found} =
               PrivateQueueManager.add_player(unknown, {"Alice", unique("user_")})

      refute PrivateQueueManager.queue_exists?(unknown)

      assert {:error, :invalid_id} =
               PrivateQueueManager.create_queue("not-a-uuid", unique("owner_"))

      refute PrivateQueueManager.queue_exists?("not-a-uuid")
    end

    test "a player seated in a running game cannot join a lobby" do
      user_id = unique("in_game_")
      seat_in_game(user_id)
      private_id = create_lobby()

      assert {:error, :already_in_game} =
               PrivateQueueManager.add_player(private_id, {"Alice", user_id})

      assert PrivateQueueManager.queue_players(private_id) == []
    end

    test "a private lobby can be filled with bots and starts a game" do
      private_id = create_lobby()
      user_id = unique("lobby_human_")

      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user_id}")

      :ok = PrivateQueueManager.add_player(private_id, {"Host", user_id})

      bots =
        for n <- 1..3 do
          {:ok, pid} = BotSupervisor.start_private_bot(private_id, "Bot#{n}")
          pid
        end

      assert_receive {:redirect, "/game/" <> game_name}, 2_000

      assert [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
      state = GameController.get_game_state(game_pid)

      assert user_id in state.player_ids
      assert MapSet.size(state.seat_bots) == 3

      on_exit(fn ->
        Process.exit(game_pid, :kill)
        Enum.each(bots, fn pid -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      end)

      # Every bot — including the one whose join started the game — heard
      # about the redirect: they left the lobby and sit at the table.
      wait_until(fn -> Presence.list("private_queue:#{private_id}") == %{} end)
      wait_until(fn -> map_size(Presence.list(game_name)) == 3 end)

      # Bots follow the game's life: a killed game must not leak them.
      Process.exit(game_pid, :kill)
      wait_until(fn -> Enum.all?(bots, &(not Process.alive?(&1))) end)
    end

    test "bots sit beside a player, and leave the seat across to a friend" do
      private_id = create_lobby()
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end
      bot = fn name -> {name, unique("bot_")} end

      a = unique("user_")
      :ok = PrivateQueueManager.add_player(private_id, {"A", a})
      :ok = PrivateQueueManager.add_player(private_id, bot.("Bot1"))
      :ok = PrivateQueueManager.add_player(private_id, bot.("Bot2"))
      assert names.() == ["A", "Bot1", nil, "Bot2"]

      # Wherever the player sits.
      private_id = create_lobby()
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end
      :ok = PrivateQueueManager.add_player(private_id, {"A", a}, nil, seat: 3)
      :ok = PrivateQueueManager.add_player(private_id, bot.("Bot1"))
      :ok = PrivateQueueManager.add_player(private_id, bot.("Bot2"))
      assert names.() == ["Bot1", nil, "Bot2", "A"]

      # Two players who chose to be opponents have a bot each.
      private_id = create_lobby()
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end
      :ok = PrivateQueueManager.add_player(private_id, {"A", a})
      :ok = PrivateQueueManager.add_player(private_id, {"B", unique("user_")}, nil, seat: 1)
      :ok = PrivateQueueManager.add_player(private_id, bot.("Bot1"))
      assert names.() == ["A", "B", "Bot1", nil]
    end

    test "a friend sits across from the first player, then the others beside them" do
      private_id = create_lobby()
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end
      [a, b, c] = for name <- ~w(A B C), do: {name, unique("user_")}

      :ok = PrivateQueueManager.add_player(private_id, a)
      :ok = PrivateQueueManager.add_player(private_id, b)
      assert names.() == ["A", nil, "B", nil]
      :ok = PrivateQueueManager.add_player(private_id, c)
      assert names.() == ["A", "C", "B", nil]

      # Back from another app: a partner again.
      :ok = PrivateQueueManager.remove_player(private_id, elem(b, 1))
      :ok = PrivateQueueManager.add_player(private_id, b)
      assert names.() == ["A", "C", "B", nil]
    end

    test "players get the open seat they ask for" do
      private_id = create_lobby()
      [a, b, c] = for name <- ~w(A B C), do: {name, unique("user_")}
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end

      :ok = PrivateQueueManager.add_player(private_id, a)
      :ok = PrivateQueueManager.add_player(private_id, b, nil, seat: 2)
      assert names.() == ["A", nil, "B", nil]

      # A taken seat is not given away.
      :ok = PrivateQueueManager.add_player(private_id, c, nil, seat: 2)
      assert names.() == ["A", "C", "B", nil]
    end

    test "a seated player moves to an open seat, and everyone else stays put" do
      private_id = create_lobby()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "private_queue:#{private_id}")
      [a, b, c] = for name <- ~w(A B C), do: {name, unique("user_")}
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end

      for player <- [a, b, c], do: :ok = PrivateQueueManager.add_player(private_id, player)
      assert names.() == ["A", "C", "B", nil]

      assert {:error, :seat_not_open} = PrivateQueueManager.move_player(private_id, elem(a, 1), 1)
      assert {:error, :seat_not_open} = PrivateQueueManager.move_player(private_id, elem(a, 1), 4)

      assert {:error, :seat_not_open} =
               PrivateQueueManager.move_player(private_id, unique("user_"), 3)

      flush_lobby_changes()
      assert :ok = PrivateQueueManager.move_player(private_id, elem(a, 1), 3)
      assert_receive :lobby_changed
      assert names.() == [nil, "C", "B", "A"]

      # Leaving frees a seat without moving anyone.
      :ok = PrivateQueueManager.remove_player(private_id, elem(c, 1))
      assert names.() == [nil, nil, "B", "A"]
    end

    test "the seats decide the partners: 0 and 2 play 1 and 3" do
      private_id = create_lobby()
      [a, b, c, d] = for name <- ~w(A B C D), do: {name, unique("user_")}
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{elem(a, 1)}")

      # A and B, the first two to join, would be partners.
      :ok = PrivateQueueManager.add_player(private_id, a)
      :ok = PrivateQueueManager.add_player(private_id, b)
      :ok = PrivateQueueManager.move_player(private_id, elem(b, 1), 1)
      :ok = PrivateQueueManager.add_player(private_id, c, nil, seat: 3)
      :ok = PrivateQueueManager.add_player(private_id, d)

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      [{game_pid, _}] = Registry.lookup(Website45sV3.Registry, game_name)
      on_exit(fn -> Process.exit(game_pid, :kill) end)

      assert GameController.get_game_state(game_pid).player_ids ==
               Enum.map([a, b, d, c], &elem(&1, 1))
    end

    test "swapping partners goes through the three pairings" do
      private_id = create_lobby()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "private_queue:#{private_id}")
      [a, b, c] = for name <- ~w(A B C), do: {name, unique("user_")}
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end

      for player <- [a, b, c], do: :ok = PrivateQueueManager.add_player(private_id, player)
      assert names.() == ["A", "C", "B", nil]

      assert {:error, :not_swapped} =
               PrivateQueueManager.swap_partners(private_id, unique("user_"))

      flush_lobby_changes()
      assert :ok = PrivateQueueManager.swap_partners(private_id, elem(c, 1))
      assert_receive :lobby_changed
      assert names.() == ["A", nil, "C", "B"]
      assert :ok = PrivateQueueManager.swap_partners(private_id, elem(a, 1))
      assert names.() == ["A", "B", nil, "C"]
      assert :ok = PrivateQueueManager.swap_partners(private_id, elem(a, 1))
      assert names.() == ["A", "C", "B", nil]
    end

    test "a lobby swaps two players between partners and opponents" do
      private_id = create_lobby()
      [a, b] = for name <- ~w(A B), do: {name, unique("user_")}
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end

      :ok = PrivateQueueManager.add_player(private_id, a)
      assert {:error, :not_swapped} = PrivateQueueManager.swap_partners(private_id, elem(a, 1))

      :ok = PrivateQueueManager.add_player(private_id, b)
      assert :ok = PrivateQueueManager.swap_partners(private_id, elem(a, 1))
      assert names.() == ["A", nil, nil, "B"]
      assert :ok = PrivateQueueManager.swap_partners(private_id, elem(b, 1))
      assert names.() == ["A", nil, "B", nil]
      assert :ok = PrivateQueueManager.swap_partners(private_id, elem(b, 1))
      assert names.() == ["A", nil, nil, "B"]
    end

    test "a seated player asking for another open seat moves to it" do
      private_id = create_lobby()
      user_id = unique("user_")

      # The tab that sat down, then another tab of the same player.
      {_tab_a, :ok} = tab(fn -> PrivateQueueManager.add_player(private_id, {"A", user_id}) end)

      {_tab_b, :ok} =
        tab(fn -> PrivateQueueManager.add_player(private_id, {"A", user_id}, nil, seat: 2) end)

      assert Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.id)) ==
               [nil, nil, user_id, nil]
    end

    test "players who would show the same name show the names the game deals them in as" do
      private_id = create_lobby()
      names = fn -> Enum.map(PrivateQueueManager.seating(private_id), &(&1 && &1.name)) end

      :ok = PrivateQueueManager.add_player(private_id, {"Anonymous", unique("user_")})
      assert names.() == ["Anonymous", nil, nil, nil]

      :ok = PrivateQueueManager.add_player(private_id, {"Anonymous", unique("user_")})
      :ok = PrivateQueueManager.add_player(private_id, {"Dana", unique("user_")})
      assert names.() == ["Anonymous1", "Dana", "Anonymous2", nil]

      assert Enum.map(PrivateQueueManager.queue_players(private_id), &elem(&1, 0)) ==
               ["Anonymous1", "Anonymous2", "Dana"]
    end

    test "a full lobby whose game could not start refuses a fifth player and starts it once the server has room" do
      private_id = create_lobby()
      players = for n <- 1..4, do: {"P#{n}", unique("user_")}
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{elem(hd(players), 1)}")
      at_game_cap()

      # Warned about once, not on every retry.
      log =
        capture_log(fn ->
          for player <- players, do: :ok = PrivateQueueManager.add_player(private_id, player)
          refute_receive {:redirect, _}, 1_300
        end)

      assert length(String.split(log, "the server is full")) == 2
      assert length(PrivateQueueManager.queue_players(private_id)) == 4

      assert {:error, :table_full} =
               PrivateQueueManager.add_player(private_id, {"P5", unique("user_")})

      assert length(PrivateQueueManager.queue_players(private_id)) == 4

      capacity_back()

      assert_receive {:redirect, "/game/" <> game_name}, 2_000
      kill_game_on_exit(game_name)
      refute PrivateQueueManager.queue_exists?(private_id)
    end

    test "stale lobbies are swept and their players notified" do
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:sweep_test_user")

      three_hours_ago = System.monotonic_time(:millisecond) - 3 * 60 * 60 * 1000

      state = %{
        queues: %{
          "old" => %{
            players: [{"Alice", "sweep_test_user"}],
            owner: nil,
            created_at: three_hours_ago
          },
          "fresh" => %{
            players: [],
            owner: nil,
            created_at: System.monotonic_time(:millisecond)
          }
        },
        last_created: %{"someone" => 0},
        holders: %{},
        tables: %{}
      }

      {:noreply, state} = PrivateQueueManager.handle_info(:sweep, state)

      assert Map.keys(state.queues) == ["fresh"]
      assert state.last_created == %{}
      assert_receive :queue_closed
    end

    test "a new code names no lobby that is open" do
      code = PrivateQueueManager.new_code()
      assert TableCode.valid?(code)
      refute PrivateQueueManager.queue_exists?(code)

      :ok = PrivateQueueManager.create_queue(code, unique("owner_"))
      codes = for _ <- 1..200, do: PrivateQueueManager.new_code()
      refute code in codes
    end
  end
end
