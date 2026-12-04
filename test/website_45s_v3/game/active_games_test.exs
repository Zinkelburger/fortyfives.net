defmodule Website45sV3.Game.ActiveGamesTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Game.ActiveGames

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  defp fake_game_process do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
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

  test "registers human players and ignores bot seats" do
    game = unique("ag_game_")
    human = unique("ag_user_")
    bot = "bot_" <> unique("")

    :ok = ActiveGames.register_game(fake_game_process(), game, [human, bot])

    assert ActiveGames.find_game(human) == game
    assert ActiveGames.find_game(bot) == nil
  end

  test "entries are cleaned up when the game process exits" do
    game = unique("ag_game_")
    human = unique("ag_user_")
    pid = fake_game_process()

    :ok = ActiveGames.register_game(pid, game, [human])
    assert ActiveGames.find_game(human) == game

    Process.exit(pid, :kill)
    wait_until(fn -> ActiveGames.find_game(human) == nil end)
  end

  test "remove_player frees only that seat" do
    game = unique("ag_game_")
    [a, b] = [unique("ag_user_"), unique("ag_user_")]

    :ok = ActiveGames.register_game(fake_game_process(), game, [a, b])
    :ok = ActiveGames.remove_player(a, game)

    assert ActiveGames.find_game(a) == nil
    assert ActiveGames.find_game(b) == game
  end

  test "remove_player leaves a seat in another game alone" do
    [old_game, new_game] = [unique("ag_game_"), unique("ag_game_")]
    user = unique("ag_user_")

    :ok = ActiveGames.register_game(fake_game_process(), old_game, [user])
    :ok = ActiveGames.register_game(fake_game_process(), new_game, [user])
    :ok = ActiveGames.remove_player(user, old_game)

    assert ActiveGames.find_game(user) == new_game
  end

  test "a newer game's entry survives the old game's exit" do
    user = unique("ag_user_")
    sentinel = unique("ag_user_")
    old_game = unique("ag_game_")
    new_game = unique("ag_game_")
    old_pid = fake_game_process()

    :ok = ActiveGames.register_game(old_pid, old_game, [user, sentinel])
    # The user abandons the old game and is seated in a new one.
    :ok = ActiveGames.remove_player(user, old_game)
    :ok = ActiveGames.register_game(fake_game_process(), new_game, [user])

    Process.exit(old_pid, :kill)

    # The sentinel going away proves the old game's DOWN cleanup ran; it must
    # not have clobbered the user's newer seat.
    wait_until(fn -> ActiveGames.find_game(sentinel) == nil end)
    assert ActiveGames.find_game(user) == new_game
  end

  describe "claim/4" do
    test "records the players when none is in another game" do
      game = unique("ag_game_")
      [a, b] = [unique("ag_user_"), unique("ag_user_")]

      assert :ok = ActiveGames.claim(fake_game_process(), game, [a, b, "bot_x"])
      assert ActiveGames.find_game(a) == game
      assert ActiveGames.find_game(b) == game
    end

    test "records nobody when one is seated in another game" do
      [first, second] = [unique("ag_game_"), unique("ag_game_")]
      [busy, free] = [unique("ag_user_"), unique("ag_user_")]
      :ok = ActiveGames.register_game(fake_game_process(), first, [busy])

      assert {:error, {:already_in_game, [^busy]}} =
               ActiveGames.claim(fake_game_process(), second, [free, busy])

      assert ActiveGames.find_game(busy) == first
      assert ActiveGames.find_game(free) == nil
    end

    test "a record of this game, or of the game it replaces, is no other game" do
      [old, new] = [unique("ag_game_"), unique("ag_game_")]
      user = unique("ag_user_")
      pid = fake_game_process()
      :ok = ActiveGames.register_game(pid, old, [user])

      assert :ok = ActiveGames.claim(pid, old, [user])
      assert :ok = ActiveGames.claim(fake_game_process(), new, [user], old)
      assert ActiveGames.find_game(user) == new
    end

    test "of two games claiming one person at once, only one gets them" do
      user = unique("ag_user_")
      games = for _ <- 1..20, do: {unique("ag_game_"), fake_game_process()}

      results =
        games
        |> Task.async_stream(fn {game, pid} -> ActiveGames.claim(pid, game, [user]) end)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == :ok)) == 1
      assert ActiveGames.find_game(user) in Enum.map(games, &elem(&1, 0))
    end
  end
end
