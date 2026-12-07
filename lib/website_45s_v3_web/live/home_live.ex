defmodule Website45sV3Web.HomeLive do
  use Website45sV3Web, :live_view

  alias Website45sV3Web.ActiveGame
  alias Website45sV3Web.PageHTML
  alias Website45sV3Web.SiteTracking

  def mount(_params, session, socket) do
    # The card goes when its game does. Listening first: a game that ends
    # between the read and the subscription would be missed.
    if connected?(socket) and is_binary(session["user_id"]),
      do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{session["user_id"]}")

    active_game = active_game(session)

    {:ok,
     assign(socket,
       page_title: "Play Forty Fives Online (45s)",
       meta_description:
         "Play the 45s card game online for free. Forty Fives (45s) is a classic trick-taking card game. Create a table, invite friends, and play in your browser. No download needed.",
       active_game: active_game,
       user_id: session["user_id"]
     )}
  end

  # A visitor seated in a running game gets the way back to it here too.
  defp active_game(%{"user_id" => user_id}) when is_binary(user_id), do: ActiveGame.fetch(user_id)
  defp active_game(_session), do: nil

  # Abandon on the card, as in the lobby: Play leads a player seated at a
  # friend table straight to its game, so this is where they see the card.
  def handle_event("abandon_game", _params, socket) do
    case socket.assigns do
      %{active_game: %{id: game_id} = game, user_id: user_id} when is_binary(user_id) ->
        ActiveGame.abandon(user_id, game)
        SiteTracking.track(socket, "abandon", %{game_name: game_id, data: %{from: "home"}})
        {:noreply, assign(socket, active_game: nil)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:game_end, game}, socket), do: {:noreply, game_over(socket, game)}
  def handle_info({:game_crash, game, _reason}, socket), do: {:noreply, game_over(socket, game)}
  def handle_info(_message, socket), do: {:noreply, socket}

  defp game_over(%{assigns: %{active_game: %{id: game}}} = socket, game),
    do: assign(socket, active_game: nil)

  defp game_over(socket, _game), do: socket

  def render(assigns), do: PageHTML.home(assigns)
end
