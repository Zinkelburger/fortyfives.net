defmodule Website45sV3.Game.GameSupervisorTest do
  # Mutates global application env, so must not run alongside other tests.
  use ExUnit.Case, async: false

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameSupervisor

  test "start_game refuses new games at the concurrent-game cap" do
    Application.put_env(:website_45s_v3, :max_concurrent_games, 0)
    on_exit(fn -> Application.delete_env(:website_45s_v3, :max_concurrent_games) end)

    unique = System.unique_integer([:positive])
    players = for n <- 1..4, do: {"Player#{n}", "cap_user_#{n}_#{unique}"}

    assert {:error, :too_many_games} =
             GameSupervisor.start_game("cap_test_game_#{unique}", players)
  end

  test "start_game refuses a game that would seat more people than the cap; bots do not count" do
    Application.put_env(:website_45s_v3, :max_seated_players, ActiveGames.seated_count() + 1)
    on_exit(fn -> Application.delete_env(:website_45s_v3, :max_seated_players) end)

    unique = System.unique_integer([:positive])
    bots = for n <- 1..3, do: {"Bot#{n}", "bot_cap_#{n}_#{unique}"}
    two = [{"A", "cap_user_a_#{unique}"}, {"B", "cap_user_b_#{unique}"} | Enum.take(bots, 2)]

    assert {:error, :too_many_games} = GameSupervisor.start_game("cap_two_#{unique}", two)

    one = [{"A", "cap_user_a_#{unique}"} | bots]
    assert {:ok, game} = GameSupervisor.start_game("cap_one_#{unique}", one)
    on_exit(fn -> Process.exit(game, :kill) end)

    # That seat is the cap's last.
    other = [{"C", "cap_user_c_#{unique}"} | bots]
    assert {:error, :too_many_games} = GameSupervisor.start_game("cap_other_#{unique}", other)

    # A private table's next game replaces the one that starts it.
    assert {:ok, next} = GameSupervisor.start_game("cap_next_#{unique}", other, replacing: true)
    on_exit(fn -> Process.exit(next, :kill) end)
  end

  test "a draining slot starts no game, not even a table's next one" do
    :persistent_term.put({Website45sV3.Slot, :draining}, true)
    on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)

    unique = System.unique_integer([:positive])
    players = for n <- 1..4, do: {"Player#{n}", "drain_user_#{n}_#{unique}"}

    assert {:error, :draining} = GameSupervisor.start_game("drain_#{unique}", players)

    assert {:error, :draining} =
             GameSupervisor.start_game("drain_next_#{unique}", players, replacing: true)

    assert ActiveGames.find_game("drain_user_1_#{unique}") == nil
  end

  test "the bot pool has room for three bots at every game" do
    assert BotSupervisor.max_bots() >= 3 * GameSupervisor.max_games()
  end
end
