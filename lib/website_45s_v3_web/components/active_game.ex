defmodule Website45sV3Web.ActiveGame do
  @moduledoc """
  The running game a visitor is seated in, and the card that takes them back
  to it: in the lobby, with Abandon, and on the home page.
  """
  use Website45sV3Web, :html

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameController

  @doc """
  The user's running game as the card draws it, or `nil`. `alone` is true
  when nobody else at the table is a person still in the game, so leaving
  it ends it; `private` when it is a friend table's, where a seat that was
  left can be taken back.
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
      alone: people == []
    }
  end

  attr :game, :map, required: true
  attr :abandon, :boolean, default: true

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
          :if={@abandon}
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
