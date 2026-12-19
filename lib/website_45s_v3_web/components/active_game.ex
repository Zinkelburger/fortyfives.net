defmodule Website45sV3Web.ActiveGame do
  @moduledoc """
  The running game a visitor is seated in, and the card that takes them back
  to it or out of it (Abandon): in the lobby and on the home page.
  """
  use Website45sV3Web, :html

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.PrivateQueueManager

  @doc """
  The user's running game as the card draws it, or `nil`. `alone` is true
  when nobody else at the table is a person still in the game, so leaving
  it ends it; `private` when it is a friend table's, where a seat that was
  left can be taken back; `left_behind` when the user has been at it and
  nobody's page is there now (`GameController.left_behind?/2`).
  """
  def fetch(user_id) do
    with game_name when is_binary(game_name) <- ActiveGames.find_game(user_id),
         [{game_pid, _}] <- Registry.lookup(Website45sV3.Registry, game_name) do
      describe(game_name, GameController.get_game_state(game_pid), user_id)
    else
      _ -> nil
    end
  catch
    # The game ended between the lookup and the read.
    :exit, _ -> nil
  end

  @doc """
  The player leaves the card's game for good: a bot takes the seat, and
  `/play` no longer leads to its table.

  The card can be a game behind: a private table that has started its next
  game since has the player in it, or moves on while this leave waits on
  it. The table's `rematch_id` finds the seat in its next game (see
  `GameController.leave/3`). Any other game the player is in by now is not
  the card's and is left alone.

  `moving: true` when they leave to sit down at another table: a game they
  were the last person at waits a moment for them, in case that table
  refuses them (`GameController.leave/4`).
  """
  def abandon(user_id, %{id: game_id} = game, opts \\ []) do
    GameController.leave(game_id, user_id, game[:rematch_id], opts)
    # A game that is gone drops its seat records a moment later; an
    # immediate "Join Queue" click must not be refused meanwhile.
    ActiveGames.remove_player(user_id, game_id)
    PrivateQueueManager.forget_table(user_id)
    :ok
  end

  defp describe(game_name, state, user_id) do
    others = Enum.reject(state.player_ids, &(&1 == user_id))

    people =
      Enum.reject(others, fn id ->
        MapSet.member?(state.seat_bots, id) or MapSet.member?(state.abandoned_players, id)
      end)

    %{
      id: game_name,
      players: Enum.map(others, &Map.get(state.player_map, &1, "Anonymous")),
      rematch_id: state.rematch_id,
      private: state.queue == "private",
      alone: people == [],
      left_behind: GameController.left_behind?(state, user_id)
    }
  end

  attr :game, :map, required: true

  def card(assigns) do
    ~H"""
    <div class="active-game-card">
      <p class="active-game-title">You have a game in progress</p>
      <p :if={@game.players != []} class="active-game-players">
        Playing with {Enum.join(@game.players, ", ")}
      </p>
      <div class="active-game-actions">
        <.link
          id="rejoin-game-button"
          href={~p"/game/#{@game.id}"}
          class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 green-button"
        >
          Rejoin Game
        </.link>
        <button
          id="abandon-game-button"
          type="button"
          phx-click="abandon_game"
          data-confirm={
            if @game[:alone],
              do: "Abandon and end this game?",
              else: "Abandon this game? A bot takes your seat."
          }
          class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 red-button"
        >
          Abandon
        </button>
      </div>
    </div>
    """
  end
end
