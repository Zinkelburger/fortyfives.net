defmodule Website45sV3Web.SeatCookieControllerTest do
  use Website45sV3Web.ConnCase, async: true

  @cookie "ff_seat"

  defp csrf_token(conn) do
    [token] =
      Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(conn, 200),
        capture: :all_but_first
      )

    token
  end

  # ConnTest skips the CSRF check unless told not to.
  defp renew(conn, token) do
    conn = put_private(conn, :plug_skip_csrf_protection, false)
    conn = if token, do: put_req_header(conn, "x-csrf-token", token), else: conn
    post(conn, ~p"/site/seat")
  end

  test "starts the 4 hours again for the same player id", %{conn: conn} do
    page = get(conn, ~p"/play")
    renewed = page |> recycle() |> renew(csrf_token(page))

    assert response(renewed, 204) == ""

    assert %{value: signed, max_age: 14_400, http_only: true, same_site: "Lax"} =
             renewed.resp_cookies[@cookie]

    # What it set brings the same player back without the session cookie.
    returned = build_conn() |> put_req_cookie(@cookie, signed) |> get(~p"/play")
    assert returned.assigns.user_id == page.assigns.user_id
  end

  test "never gives out an id to a browser without a session", %{conn: conn} do
    refused = renew(conn, nil)

    assert response(refused, 204) == ""
    assert get_resp_header(refused, "set-cookie") == []
    assert get_session(refused, :user_id) == nil
  end

  test "renews nothing without the page's CSRF token", %{conn: conn} do
    page = get(conn, ~p"/play")

    for bad <- [nil, "forged"] do
      refused = page |> recycle() |> renew(bad)
      assert response(refused, 204) == ""
      assert get_resp_header(refused, "set-cookie") == []
    end
  end
end
