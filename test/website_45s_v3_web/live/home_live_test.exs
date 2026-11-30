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

    refute conn |> get(~p"/rules") |> html_response(200) =~ ~s(content="noindex")
  end

  test "the rules page leads to a table", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/rules")

    assert has_element?(view, ~s(.learn-end a.btn[href="/play"]), "Play Online")
    refute has_element?(view, ~s(.learn-hero a[href="/play"]))
    refute has_element?(view, ~s(.learn-bar a[href="/play"]))
    assert has_element?(view, ~s(.learn-step a[href="/play?tab=private"]), "Play a Friend")
  end

  test "the rules page's old address moves to the new one for good", %{conn: conn} do
    assert conn |> get("/learn") |> redirected_to(301) == "/rules"
  end

  test "the cheat sheet has the card orders, a hand and the scoring", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/rules/cheat-sheet")

    assert html =~ "45s Cheat Sheet"
    assert has_element?(view, "#trump-order .learn-rank")
    assert has_element?(view, "#off-suit-order .learn-card-mark")
    assert has_element?(view, ".learn-facts-rows dt", "Renege")
    assert has_element?(view, ".learn-table td", "−25")
    assert has_element?(view, ~s(.learn-end a.btn[href="/play"]), "Play Online")
  end

  test "the rules and the cheat sheet link to each other", %{conn: conn} do
    {:ok, rules, _html} = live(conn, ~p"/rules")
    assert has_element?(rules, ~s(.learn-hero a[href="/rules/cheat-sheet"]))

    {:ok, sheet, _html} = live(conn, ~p"/rules/cheat-sheet")
    assert has_element?(sheet, ~s(.learn-hero a[href="/rules"]))

    assert conn |> get(~p"/") |> html_response(200) =~ ~s(href="/rules/cheat-sheet")
  end

  test "the cheat sheet has its own title, address and place under the rules", %{conn: conn} do
    response = conn |> get(~p"/rules/cheat-sheet") |> html_response(200)

    assert response =~ "45s Cheat Sheet: Trump Order, Card Ranks and Scoring (Forty Fives)"
    assert response =~ ~s(<link rel="canonical" href="https://fortyfives.net/rules/cheat-sheet")
    assert response =~ ~s("@type":"BreadcrumbList")
    refute response =~ ~s(content="noindex")
  end

  test "the sitemap lists every page a search should find, and each one loads", %{conn: conn} do
    sitemap = File.read!(Application.app_dir(:website_45s_v3, "priv/static/sitemap.xml"))

    paths =
      Regex.scan(~r{<loc>https://fortyfives\.net([^<]*)</loc>}, sitemap, capture: :all_but_first)

    assert List.flatten(paths) == ["/", "/rules", "/rules/cheat-sheet"]
    for [path] <- paths, do: assert(conn |> get(path) |> html_response(200))
  end

  test "the page description feeds the social previews", %{conn: conn} do
    response = conn |> get(~p"/rules") |> html_response(200)

    assert response =~ "45s Rules: How to Play the 45s Card Game (Forty Fives)"

    assert response =~
             ~s(<meta property="og:description" content="45s rules for the partners game)

    assert response =~
             ~s(<meta name="twitter:description" content="45s rules for the partners game)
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
