defmodule Website45sV3Web.SiteTrackingTest do
  use Website45sV3Web.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Repo

  defp events, do: Repo.all(from(e in SiteEvent, order_by: e.id))

  test "a browser gets a long-lived visitor cookie that is kept across requests", %{conn: conn} do
    conn = get(conn, ~p"/")
    %{value: visitor_id, max_age: max_age} = conn.resp_cookies["ff_vid"]
    assert {:ok, _} = Ecto.UUID.cast(visitor_id)
    assert max_age >= 60 * 60 * 24 * 300

    again = conn |> recycle() |> get(~p"/rules")
    assert again.resp_cookies["ff_vid"].value == visitor_id
  end

  test "a garbled visitor cookie is replaced", %{conn: conn} do
    conn = conn |> put_req_cookie("ff_vid", "not-a-uuid") |> get(~p"/")
    assert {:ok, _} = Ecto.UUID.cast(conn.resp_cookies["ff_vid"].value)
  end

  test "a connected page view is recorded with its route, device and referrer", %{conn: conn} do
    conn =
      conn
      |> put_req_header("user-agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0) Mobile/15E148")
      |> put_connect_params(%{
        "_vw" => 390,
        "_vh" => 844,
        "_ref" => "https://www.Google.com/search?q=45s"
      })

    {:ok, _view, _html} = live(conn, ~p"/rules")

    assert [
             %SiteEvent{
               name: "page_view",
               path: "/rules",
               device: "mobile",
               viewport_w: 390,
               viewport_h: 844,
               referrer: "google.com",
               visitor_id: visitor_id
             }
           ] = events()

    assert is_binary(visitor_id)
  end

  test "a page view says how the page was reached", %{conn: conn} do
    for params <- [
          %{"_nav" => "navigate", "_redir" => 0},
          %{"_nav" => "back", "_redir" => 1},
          %{"_nav" => "back_forward"},
          %{"_nav" => "reload", "_redir" => "2"},
          # Between live pages only Back and Forward come from the browser.
          %{"_nav" => "back", "_live_referer" => "http://localhost/rules", "_redir" => 1},
          %{"_nav" => "navigate", "_live_referer" => "http://localhost/rules"},
          %{"_nav" => "something else"},
          %{}
        ] do
      {:ok, _view, _html} = conn |> put_connect_params(params) |> live(~p"/rules")
    end

    # /rules also says which layout of the page it is.
    assert Enum.map(events(), &Map.delete(&1.data, "layout")) == [
             %{"nav" => "navigate"},
             %{"nav" => "back", "redirects" => 1},
             %{"nav" => "back_forward"},
             %{"nav" => "reload"},
             %{"nav" => "back"},
             %{"nav" => "link"},
             %{},
             %{}
           ]
  end

  test "a loaded page says how long it took to connect, a reconnect how long it was down",
       %{conn: conn} do
    for params <- [
          %{"_nav" => "navigate", "_ms" => 412, "_gap" => 9},
          %{"_nav" => "navigate", "_ms" => -5},
          %{"_nav" => "navigate", "_ms" => 412, "_live_referer" => "http://localhost/rules"}
        ] do
      {:ok, _view, _html} = conn |> put_connect_params(params) |> live(~p"/rules")
    end

    # /rules also says which layout of the page it is.
    assert Enum.map(events(), &Map.delete(&1.data, "layout")) == [
             %{"nav" => "navigate", "connect_ms" => 412},
             %{"nav" => "navigate"},
             %{"nav" => "link"}
           ]

    # The test client always joins for the first time; a page joining again
    # says so in "_mounts".
    again = %{"_nav" => "navigate", "_mounts" => 2, "_ms" => 90_000, "_gap" => 4_300, "_hid" => 1}

    assert Website45sV3Web.SiteTracking.arrival(again) ==
             %{nav: "reconnect", count: 2, offline_ms: 4_300, hidden: true}

    assert Website45sV3Web.SiteTracking.arrival(%{"_mounts" => 1, "_gap" => "long"}) ==
             %{nav: "reconnect", count: 1}
  end

  test "every event carries the browser's family and operating system", %{conn: conn} do
    conn =
      put_req_header(
        conn,
        "user-agent",
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 " <>
          "(KHTML, like Gecko) Mobile/15E148 [FBAN/MessengerForiOS;FBAV/465.0.0.38.107]"
      )

    {:ok, view, _html} = live(conn, ~p"/play")
    render_click(view, "join")

    assert [
             %SiteEvent{name: "page_view", browser: "messenger", os: "ios", device: "mobile"},
             %SiteEvent{name: "queue_join", browser: "messenger", os: "ios"}
           ] = events()
  end

  test "how the page was reached stays with the first page of a visit to the lobby", %{conn: conn} do
    {:ok, view, _html} = conn |> put_connect_params(%{"_nav" => "back"}) |> live(~p"/play")
    render_click(view, "join")
    render_click(view, "leave")

    assert [
             %SiteEvent{name: "page_view", data: %{"nav" => "back"}},
             %SiteEvent{name: "queue_join", data: join},
             %SiteEvent{name: "queue_leave", data: leave}
           ] = events()

    refute Map.has_key?(join, "nav")
    refute Map.has_key?(leave, "nav")
  end

  test "Meta's scan of a link sent in a message is not a visitor", %{conn: conn} do
    chrome =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/150.0 Safari/537.36"

    for {vw, vh, ref} <- [
          {1050, 1893, "https://www.facebook.com/"},
          {1050, 1837, "https://www.facebook.com/"},
          {412, 915, "https://m.facebook.com/"}
        ] do
      conn =
        conn
        |> put_req_header("user-agent", chrome)
        |> put_connect_params(%{"_vw" => vw, "_vh" => vh, "_ref" => ref})

      {:ok, _view, _html} = live(conn, ~p"/rules")
    end

    assert events() == []

    # A person arriving from Facebook is one.
    conn =
      conn
      |> put_req_header("user-agent", chrome)
      |> put_connect_params(%{"_vw" => 1280, "_vh" => 720, "_ref" => "https://www.facebook.com/"})

    {:ok, _view, _html} = live(conn, ~p"/rules")
    assert [%SiteEvent{referrer: "facebook.com"}] = events()
  end

  # 2026-12-13: it came as an iPhone's Safari in a size of its own, was
  # counted as a visitor and as a person at a table.
  test "a page from Meta's own network is not a visitor, whatever its browser looks like",
       %{conn: conn} do
    safari =
      "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 " <>
        "(KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1"

    scan = fn conn, from ->
      conn
      |> put_req_header("user-agent", safari)
      |> put_req_header("x-forwarded-for", from)
      |> put_connect_params(%{"_vw" => 440, "_vh" => 956, "_ref" => "http://m.facebook.com"})
      |> live(~p"/rules")
    end

    {:ok, _view, _html} = scan.(conn, "2a03:2880:22ff:7::face:b00c")
    {:ok, _view, _html} = scan.(conn, "173.252.127.9")
    assert events() == []

    # The same phone on its owner's network is one.
    {:ok, _view, _html} = scan.(conn, "2601:189:8000::17")
    assert [%SiteEvent{referrer: "m.facebook.com", device: "mobile"}] = events()
  end

  test "crawlers are not recorded", %{conn: conn} do
    conn = put_req_header(conn, "user-agent", "Mozilla/5.0 (compatible; Googlebot/2.1)")
    {:ok, _view, _html} = live(conn, ~p"/rules")

    assert events() == []
  end

  test "paths are stored as route patterns, without ids or tokens", %{conn: conn} do
    # A link that can still confirm: any other is redirected before the page
    # (and so its view) exists.
    user = Website45sV3.AccountsFixtures.user_fixture()

    token =
      Website45sV3.AccountsFixtures.extract_user_token(fn url ->
        Website45sV3.Accounts.deliver_user_confirmation_instructions(user, url)
      end)

    {:ok, _view, _html} = live(conn, ~p"/users/confirm/#{token}")

    assert [%SiteEvent{path: "/users/confirm/:token"}] = events()
  end

  test "joining the queue and adding a bot are recorded", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/play")
    render_click(view, "join")
    render_click(view, "leave")

    assert [
             %SiteEvent{name: "page_view", path: "/play"},
             %SiteEvent{name: "queue_join", data: %{"queue" => "public"}},
             %SiteEvent{name: "queue_leave", data: %{"waited_ms" => waited}}
           ] = events()

    assert is_integer(waited)
  end
end
