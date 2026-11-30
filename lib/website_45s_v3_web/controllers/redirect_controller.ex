defmodule Website45sV3Web.RedirectController do
  @moduledoc """
  Addresses that have moved. The rules page was at `/learn`; search engines
  and old links still ask for it there.
  """
  use Website45sV3Web, :controller

  def rules(conn, _params) do
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: ~p"/rules")
  end
end
