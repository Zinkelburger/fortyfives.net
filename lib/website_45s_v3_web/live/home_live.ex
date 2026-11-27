defmodule Website45sV3Web.HomeLive do
  use Website45sV3Web, :live_view

  alias Website45sV3Web.ActiveGame
  alias Website45sV3Web.PageHTML

  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       page_title: "Forty Fives | Play the 45s Card Game Online Free",
       meta_description:
         "Play the 45s card game online for free. Forty Fives (45s) is a classic trick-taking card game. Create a table, invite friends, and play in your browser. No download needed.",
       active_game: active_game(session)
     )}
  end

  # A visitor seated in a running game gets the way back to it here too.
  defp active_game(%{"user_id" => user_id}) when is_binary(user_id), do: ActiveGame.fetch(user_id)
  defp active_game(_session), do: nil

  def render(assigns), do: PageHTML.home(assigns)
end
