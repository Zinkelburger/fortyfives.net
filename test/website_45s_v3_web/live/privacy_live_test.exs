defmodule Website45sV3Web.PrivacyLiveTest do
  use Website45sV3Web.ConnCase, async: true

  import Phoenix.LiveViewTest

  test "the privacy page loads without signing in and names the contact", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/privacy")
    assert html =~ "<h1"
    assert html =~ "privacy@fortyfives.net"
    assert html =~ "ff_seat"
    assert html =~ "Delete account"
    refute html =~ ~s(name="robots" content="noindex")
  end

  test "the footer does not link to it", %{conn: conn} do
    refute conn |> get(~p"/") |> html_response(200) =~ ~s(href="/privacy")
  end

  test "sign-up and Settings link to it", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/users/register")
    assert html =~ ~s(href="/privacy")

    conn = log_in_user(conn, Website45sV3.AccountsFixtures.user_fixture())
    {:ok, _view, html} = live(conn, ~p"/users/settings")
    assert html =~ ~s(href="/privacy")
  end
end
