defmodule Website45sV3Web.SeatCookieController do
  @moduledoc """
  Renews the seat cookie (`ff_seat`, see `Website45sV3Web.UserAuth`) for a
  game table as it opens (`assets/js/keep_seat.mjs`). A table's next game
  opens over the socket, which cannot set a cookie, so without this the
  cookie would run out on friends who play on for hours.

  The answer is always an empty 204. A request without a session, or without
  the page's CSRF token, renews nothing, and no request is given a new id.
  """
  use Website45sV3Web, :controller

  alias Website45sV3Web.UserAuth

  def renew(conn, _params) do
    conn
    |> UserAuth.renew_player_id_cookie()
    |> send_resp(:no_content, "")
  end
end
