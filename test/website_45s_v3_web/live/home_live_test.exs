defmodule Website45sV3Web.HomeLiveTest do
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameSupervisor

  test "GET / renders the home page with a strict CSP", %{conn: conn} do
    conn = get(conn, ~p"/")
    response = html_response(conn, 200)

    assert response =~ "Play Forty Fives Online (45s)"
    assert response =~ "Play Online"
    assert response =~ ~s(<nav aria-label="Main")
    assert response =~ ~s(<link rel="canonical" href="https://fortyfives.net/")
    refute response =~ ~s(<meta name="robots" content="noindex")

    assert get_resp_header(conn, "content-security-policy") |> List.first() =~
             "object-src 'none'"

    assert get_resp_header(conn, "cross-origin-opener-policy") == ["same-origin"]
  end

  test "account pages are kept out of search results", %{conn: conn} do
    for path <- [~p"/users/log_in", ~p"/users/register", ~p"/users/reset_password"] do
      assert conn |> get(path) |> html_response(200) =~
               ~s(<meta name="robots" content="noindex")
    end

    refute conn |> get(~p"/rules") |> html_response(200) =~ ~s(content="noindex")
  end

  test "a friend table's link preview opens the table, not the lobby", %{conn: conn} do
    alias Website45sV3Web.Layouts

    for path <- ["/play/KWPX", "/play/private/0b0e5a3c-6f0e-4a4e-9a52-2f0f3c1d7e11"] do
      assigns = %{canonical_path: path}
      assert Layouts.share_url(assigns) == "https://fortyfives.net" <> path
      refute Layouts.canonical?(assigns)
      assert Layouts.noindex?(assigns)
    end

    assert Layouts.share_url(%{canonical_path: "/play"}) == "https://fortyfives.net/play"
    assert Layouts.share_url(%{canonical_path: "/rules"}) == "https://fortyfives.net/rules"
    assert Layouts.share_url(%{}) == "https://fortyfives.net/"
    assert Layouts.canonical?(%{canonical_path: "/play"})
    assert Layouts.canonical?(%{})

    lobby = conn |> get(~p"/play") |> html_response(200)
    assert lobby =~ ~s(<meta property="og:url" content="https://fortyfives.net/play")
    assert lobby =~ ~s(<link rel="canonical" href="https://fortyfives.net/play")

    table = conn |> get("/play/KWPX") |> html_response(200)
    assert table =~ ~s(<meta property="og:url" content="https://fortyfives.net/play/KWPX")
    refute table =~ ~s(rel="canonical")
  end

  test "the rules page's old address moves to the new one for good", %{conn: conn} do
    assert conn |> get("/learn") |> redirected_to(301) == "/rules"
  end

  test "the sitemap lists every page a search should find, and each one loads", %{conn: conn} do
    sitemap = File.read!(Application.app_dir(:website_45s_v3, "priv/static/sitemap.xml"))

    paths =
      Regex.scan(~r{<loc>https://fortyfives\.net([^<]*)</loc>}, sitemap, capture: :all_but_first)

    assert List.flatten(paths) == ["/", "/rules"]
    for [path] <- paths, do: assert(conn |> get(path) |> html_response(200))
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
    assert has_element?(view, "#abandon-game-button", "Abandon")

    # The card goes when the game does.
    send(pid, :terminate_game)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
    refute has_element?(view, "#rejoin-game-button")
  end

  test "Abandon on the home page's card leaves the game", %{conn: conn} do
    user = "home_user_#{System.unique_integer([:positive])}"
    n = System.unique_integer([:positive])
    game_name = "home_game_#{n}"
    players = [{"Me", user} | for(s <- 1..3, do: {"Bot#{s}", "bot_#{n}_#{s}"})]
    {:ok, pid} = GameSupervisor.start_game(game_name, players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    conn =
      conn |> Phoenix.ConnTest.init_test_session(%{}) |> Plug.Conn.put_session(:user_id, user)

    {:ok, view, _html} = live(conn, ~p"/")
    refute view |> element("#abandon-game-button") |> render_click() =~ "Rejoin Game"
    assert ActiveGames.find_game(user) == nil

    # A stray tap after the card has gone does nothing.
    render_hook(view, "abandon_game", %{})
    assert Process.alive?(view.pid)
  end
end
