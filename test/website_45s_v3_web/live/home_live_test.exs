defmodule Website45sV3Web.HomeLiveTest do
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Game.GameSupervisor

  test "GET / renders the home page with a strict CSP", %{conn: conn} do
    conn = get(conn, ~p"/")
    response = html_response(conn, 200)

    assert response =~ "Forty Fives | Play the 45s Card Game Online Free"
    assert response =~ "Play Online"
    assert response =~ ~s(<nav aria-label="Main")
    assert response =~ ~s(<link rel="canonical" href="https://fortyfives.net/")
    refute response =~ ~s(<meta name="robots" content="noindex")

    assert get_resp_header(conn, "content-security-policy") |> List.first() =~
             "object-src 'none'"
  end

  test "account pages are kept out of search results", %{conn: conn} do
    for path <- [~p"/users/log_in", ~p"/users/register", ~p"/users/reset_password"] do
      assert conn |> get(path) |> html_response(200) =~
               ~s(<meta name="robots" content="noindex")
    end

    refute conn |> get(~p"/learn") |> html_response(200) =~ ~s(content="noindex")
  end

  test "the rules page leads to a table", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/learn")

    assert has_element?(view, ~s(.learn-hero a.btn[href="/play"]), "Play Online")
    assert has_element?(view, ~s(.learn-step a[href="/play?tab=private"]), "Play a Friend")
  end

  test "the page description feeds the social previews", %{conn: conn} do
    response = conn |> get(~p"/learn") |> html_response(200)

    assert response =~
             ~s(<meta property="og:description" content="Learn how to play the 45s card game)

    assert response =~
             ~s(<meta name="twitter:description" content="Learn how to play the 45s card game)
  end

  test "the home page links to the private lobby tab", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ ~s(href="/play?tab=private")
  end

  test "a visitor with a game running is offered the way back to it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#rejoin-game-button")

    user = "home_user_#{System.unique_integer([:positive])}"
    n = System.unique_integer([:positive])
    game_name = "home_game_#{n}"
    players = [{"Me", user} | for(s <- 1..3, do: {"Bot#{s}", "bot_#{n}_#{s}"})]
    {:ok, pid} = GameSupervisor.start_game(game_name, players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    conn =
      conn |> Phoenix.ConnTest.init_test_session(%{}) |> Plug.Conn.put_session(:user_id, user)

    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "You have a game in progress"
    assert has_element?(view, ~s(#rejoin-game-button[href="/game/#{game_name}"]), "Rejoin Game")
    refute has_element?(view, "#abandon-game-button")

    # The card goes when the game does.
    send(pid, :terminate_game)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
    refute has_element?(view, "#rejoin-game-button")
  end
end
