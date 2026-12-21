defmodule Website45sV3.Game.SeatChangesTest do
  @moduledoc """
  Seats that change hands during a game, and tables nobody comes to.
  """
  # Games here end for real, so their GameLog rows need the shared sandbox.
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameLog
  alias Website45sV3Web.Presence

  defp timings(changes) do
    previous = Application.get_env(:website_45s_v3, :game_timings, [])
    Application.put_env(:website_45s_v3, :game_timings, Keyword.merge(previous, changes))
    on_exit(fn -> Application.put_env(:website_45s_v3, :game_timings, previous) end)
  end

  defp id(name), do: "#{name}_#{System.unique_integer([:positive])}"

  defp start(players, table \\ nil) do
    name = id("seats")
    {:ok, pid} = GameController.start_game(name, players)
    if table, do: :ok = GameController.private_table(pid, Ecto.UUID.generate(), "abcd1234", table)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {name, pid}
  end

  # A friend table of two people, `a` in seat 0 and `b` in seat 2.
  defp friends(a, b, table \\ %{}) do
    players = [{"A", a}, {"Bot1", id("bot")}, {"B", b}, {"Bot2", id("bot")}]
    start(players, Map.put(table, :id, Ecto.UUID.generate()))
  end

  defp state(pid), do: GameController.get_game_state(pid)

  defp arrive(name, pid, ids) do
    for id <- ids, do: Presence.track(self(), name, id, %{})
    settle(pid)
  end

  defp depart(name, pid, ids) do
    for id <- ids, do: Presence.untrack(self(), name, id)
    settle(pid)
  end

  defp settle(pid) do
    send(pid, %Phoenix.Socket.Broadcast{event: "presence_diff"})
    state(pid)
  end

  defp finish(pid) do
    :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
  end

  test "a game whose player never came ends after a minute and holds no place" do
    timings(unattended_timeout: 100, pause_timeout: 60_000, bot_move_delay: 60_000)
    bots = for n <- 1..3, do: {"Bot#{n}", id("bot")}
    {name, pid} = start([{"Al", id("al")} | bots])
    ref = Process.monitor(pid)

    refute arrive(name, pid, Enum.map(bots, &elem(&1, 1))).waiting_place
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000
  end

  test "a game its player came to and left waits at its place" do
    timings(unattended_timeout: 100, pause_timeout: 60_000, bot_move_delay: 60_000)
    al = id("al")
    {name, pid} = start([{"Al", al} | for(n <- 1..3, do: {"Bot#{n}", id("bot")})])
    arrive(name, pid, [al])

    assert depart(name, pid, [al]).waiting_place
    Process.sleep(200)
    assert Process.alive?(pid)
  end

  test "a newcomer plays the seat of a player the table started without" do
    timings(bot_move_delay: 60_000)
    [a, held, newcomer] = Enum.map(~w(a held new), &id/1)
    {name, pid} = friends(a, held, %{held: [held]})
    arrive(name, pid, [a])
    send(pid, :no_show_check)

    assert {:ok, _} = GameController.take_seat(pid, 2, {"N", newcomer})
    state = arrive(name, pid, [newcomer])
    refute newcomer in state.held
    refute newcomer in state.auto_play_players
  end

  test "a newcomer plays the seat of a player who was watching" do
    timings(bot_move_delay: 60_000)
    [watcher, newcomer] = Enum.map(~w(w new), &id/1)
    bots = for n <- 1..3, do: {"Bot#{n}", id("bot")}
    {name, pid} = start([{"W", watcher} | bots], %{id: Ecto.UUID.generate()})
    arrive(name, pid, [watcher])
    GameController.watch(name, watcher)
    depart(name, pid, [watcher])

    assert {:ok, _} = GameController.take_seat(pid, 0, {"N", newcomer})
    state = arrive(name, pid, [newcomer])
    refute newcomer in state.watching
    refute newcomer in state.auto_play_players
  end

  test "a newcomer has not tapped Next game because the seat's last player had" do
    [a, b, newcomer] = Enum.map(~w(a b new), &id/1)
    {name, pid} = friends(a, b)
    arrive(name, pid, [a, b])
    finish(pid)
    send(pid, {:next_game, b})
    assert b in state(pid).ready
    depart(name, pid, [b])

    {:ok, _} = GameController.take_seat(pid, 2, {"N", newcomer})
    refute newcomer in arrive(name, pid, [newcomer]).ready
  end

  test "a table paused for a friend goes on when the newcomer in that seat never comes" do
    timings(bot_move_delay: 60_000, idle_timeout: 60_000, pause_timeout: 60_000)
    [a, b, newcomer] = Enum.map(~w(a b new), &id/1)
    {name, pid} = friends(a, b)
    arrive(name, pid, [a, b])
    :sys.replace_state(pid, &%{&1 | current_player_id: b})
    depart(name, pid, [b])
    send(pid, {:idle_timeout, b, :bidding})
    assert %{pause: %{by: :away}} = state(pid)

    {:ok, _} = GameController.take_seat(pid, 2, {"N", newcomer})
    send(pid, {:arrival_check, newcomer})
    state = state(pid)
    refute state.pause
    refute GameController.player_view(state, a).paused
  end

  test "a player back in their seat with the table's page still open plays it" do
    timings(bot_move_delay: 60_000)
    [a, b] = Enum.map(~w(a b), &id/1)
    {name, pid} = friends(a, b)
    arrive(name, pid, [a, b])

    :ok = GameController.leave(name, a, nil, moving: true)
    {:ok, _} = GameController.take_seat(pid, 0, {"A", a})
    state = settle(pid)
    refute a in state.auto_play_players
    refute a in state.arriving
  end

  describe "the next game, for a player who closed the final scores" do
    defp next_seats(starter, name) do
      wait_until(fn -> ActiveGames.find_game(starter) not in [nil, name] end)
      [{pid, _}] = Registry.lookup(Website45sV3.Registry, ActiveGames.find_game(starter))
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      state(pid)
    end

    defp wait_until(fun, tries \\ 300) do
      cond do
        fun.() -> :ok
        tries == 0 -> flunk("condition never became true")
        true -> Process.sleep(10) && wait_until(fun, tries - 1)
      end
    end

    test "has a bot in their seat in public" do
      [a, b] = Enum.map(~w(a b), &id/1)
      {name, pid} = start([{"A", a}, {"Bot1", id("bot")}, {"B", b}, {"Bot2", id("bot")}])
      arrive(name, pid, [a, b])
      finish(pid)
      depart(name, pid, [b])
      send(pid, {:next_game, a})

      next = next_seats(a, name)
      refute b in next.player_ids
      assert "Bot3" in Map.values(next.player_map)
      assert ActiveGames.find_game(b) in [nil, name]
    end

    test "keeps their seat at a friend table" do
      [a, b] = Enum.map(~w(a b), &id/1)
      {name, pid} = friends(a, b)
      arrive(name, pid, [a, b])
      finish(pid)
      depart(name, pid, [b])
      send(pid, {:next_game, a})
      send(pid, {:start_now, a})

      assert b in next_seats(a, name).player_ids
    end
  end

  test "a game won on its last trick is finished, whoever leaves before the final scores" do
    timings(trick_transition: 60_000, bot_move_delay: 60_000, pause_timeout: 100)
    a = id("a")
    {name, pid} = start([{"A", a} | for(n <- 1..3, do: {"Bot#{n}", id("bot")})])
    arrive(name, pid, [a])
    ref = Process.monitor(pid)
    card = &Card.new/2

    :sys.replace_state(pid, fn state ->
      [p1, p2, p3, p4] = state.player_ids

      %{
        state
        | phase: :playing,
          current_player_id: p1,
          trump: :hearts,
          suit_led: :spades,
          bids_placed: 4,
          hands: %{p1 => [card.(5, :hearts)], p2 => [], p3 => [], p4 => []},
          played_cards: [
            %{player_id: p4, card: card.(2, :spades)},
            %{player_id: p3, card: card.(3, :spades)},
            %{player_id: p2, card: card.(4, :spades)}
          ],
          trick_winning_cards:
            for(value <- [11, 1, 13, 12], do: %{player_id: p1, card: card.(value, :hearts)}),
          round_scores: %{team1: 20, team2: 0},
          winning_bid: {15, p1, :hearts},
          team_scores: %{team1: 100, team2: 20}
      }
    end)

    send(pid, {:play_card, a, card.(5, :hearts)})
    assert %{phase: :playing, winning_team: :team1} = state(pid)
    depart(name, pid, [a])
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000

    assert %{ended: "finished", winner: "team1"} = Repo.get_by!(GameLog, game_name: name)
  end
end
