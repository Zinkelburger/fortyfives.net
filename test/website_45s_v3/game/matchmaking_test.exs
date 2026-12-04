defmodule Website45sV3.Game.MatchmakingTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Matchmaking

  describe "create_unique_game_name/0" do
    test "generates 12-character names with real entropy" do
      names = for _ <- 1..500, do: Matchmaking.create_unique_game_name()

      assert Enum.all?(names, &(String.length(&1) == 12))
      # With 48 bits of entropy 500 draws must not collide; the old
      # implementation only had 63 possible names in total.
      assert length(Enum.uniq(names)) == 500
    end
  end

  describe "assign_display_name/2" do
    test "keeps a real display name" do
      assert Matchmaking.assign_display_name("Andrew", []) == "Andrew"
    end

    test "numbers anonymous players uniquely" do
      assert Matchmaking.assign_display_name("Anonymous", []) == "Anonymous1"

      players = [{"Anonymous1", "a"}, {"Anonymous3", "b"}, {"Pat", "c"}]
      assert Matchmaking.assign_display_name("", players) == "Anonymous4"
      assert Matchmaking.assign_display_name("  ", players) == "Anonymous4"
    end
  end

  describe "start_game/2 with a player seated in another game" do
    # The queue or lobby looked and found them free, then they sat down at
    # a friend's table before the game started.
    test "starts no game, sends nobody, and keeps their seat where it is" do
      players = for n <- 1..4, do: {"P#{n}", "mm_user_#{System.unique_integer([:positive])}"}
      [{_name, busy}, {_name2, free} | _rest] = players
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{free}")
      other = fake_game(busy)

      log =
        capture_log(fn -> assert {:error, :already_in_game} = Matchmaking.start_game(players) end)

      refute log =~ "[error]"
      refute_receive {:redirect, _}, 100
      assert ActiveGames.find_game(busy) == other
      assert ActiveGames.find_game(free) == nil
    end
  end

  defp fake_game(user_id) do
    game = "mm_other_#{System.unique_integer([:positive])}"
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    :ok = ActiveGames.register_game(pid, game, [user_id])
    game
  end

  describe "start_game/2 for a private table" do
    # The lobby, or the table's previous game, is the caller: a new game
    # that fails to take its table must not take the caller down with it.
    test "a new game that fails to take its table is stopped and nobody is sent to it" do
      players = for n <- 1..4, do: {"P#{n}", "mm_user_#{System.unique_integer([:positive])}"}
      {_name, first} = hd(players)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")

      log =
        capture_log(fn ->
          # `away` must be a list: the new game crashes on this one.
          assert {:error, {:private_table, _reason}} =
                   Matchmaking.start_game(players,
                     rematch_id: Ecto.UUID.generate(),
                     queue: "private",
                     table: %{away: :not_a_list}
                   )
        end)

      assert log =~ "Failed to start game"
      refute_received {:redirect, _}
      wait_until(fn -> ActiveGames.find_game(first) == nil end)
    end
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
end
