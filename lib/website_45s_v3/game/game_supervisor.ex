defmodule Website45sV3.Game.GameSupervisor do
  @moduledoc """
  Supervises running games. Games are `:temporary` so a crashing game is not
  restarted (players are notified instead), and starting games here keeps
  them unlinked from the queue managers — a crashing game can no longer take
  down the matchmaking processes and every other running game with them.
  """
  use DynamicSupervisor

  alias Website45sV3.Game.ActiveGames

  # What a new game is refused over, so the games already running stay
  # smooth however many people (or scripts) ask for one. A seated person
  # is what costs: their page is redrawn on every move and their browser
  # sends a recording batch every 10 s, which is a synced SQLite write. On
  # the production box (4 vCPU, 8 GB; load test of 2026-12-02 against the
  # deployed image) that came to about 4 ms of CPU a second and 0.1 writes
  # a second per seated person, and 1.6 MB a game: 500 seated people is
  # about half the CPU and a quarter of what the disk can sync.
  #
  # `:max_seated_players` is that limit: a new game is refused over it here,
  # and a person taking an open seat at a table that is playing is refused
  # over it by the game (`GameController.take_seat/3`).
  # `:max_concurrent_games` only bounds the game processes themselves (a
  # game nobody sits at any more). Both are application env. The
  # measurements and how to repeat them: docs/capacity.md.
  @default_max_players 500
  @default_max_games 500

  def start_link(_args) do
    DynamicSupervisor.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(:ok) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  # `replacing:` (the game it takes over from) is a private table's next game: the game that starts
  # it stops as soon as it has, so nothing grows and the caps do not apply.
  # A slot being replaced (`Website45sV3.Slot.drain/0`) starts no game at
  # all: a queue's retry or a lobby filling just then waits for the slot to
  # be taken back, or for its players' pages to move to the live slot.
  def start_game(game_name, player_tuples, opts \\ []) do
    cond do
      Website45sV3.Slot.draining?() ->
        {:error, :draining}

      !opts[:replacing] and full?(player_tuples) ->
        {:error, :too_many_games}

      true ->
        DynamicSupervisor.start_child(
          __MODULE__,
          {Website45sV3.Game.GameController,
           {game_name, player_tuples, Keyword.take(opts, [:replacing])}}
        )
    end
  end

  def game_count do
    DynamicSupervisor.count_children(__MODULE__).active
  end

  def max_games do
    Application.get_env(:website_45s_v3, :max_concurrent_games, @default_max_games)
  end

  def max_players do
    Application.get_env(:website_45s_v3, :max_seated_players, @default_max_players)
  end

  defp full?(player_tuples) do
    people = Enum.count(player_tuples, fn {_name, id} -> not String.starts_with?(id, "bot_") end)

    game_count() >= max_games() or ActiveGames.seated_count() + people > max_players()
  end
end
