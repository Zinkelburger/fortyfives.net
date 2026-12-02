defmodule Website45sV3Web.PageSignalsTest do
  use Website45sV3Web.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Repo
  alias Website45sV3.Security.RateLimiter

  setup do
    RateLimiter.reset()
    :ok
  end

  # What the page recorded besides its page view and the queue's own events.
  defp events(names) do
    Repo.all(from(e in SiteEvent, where: e.name in ^names, order_by: e.id))
  end

  defp signal(view, name, data \\ %{}),
    do: render_hook(view, "page_signal", %{"name" => name, "data" => data})

  # A browser that has been on the site: it has the session's visitor id.
  defp visitor(conn), do: conn |> get(~p"/rules") |> recycle()

  defp beacon(conn, params), do: post(conn, ~p"/site/signal", params)

  describe "over the page's socket" do
    test "the lobby going to the background and coming back is recorded", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/play")

      signal(view, "page_hidden")
      render_click(view, "join")
      signal(view, "page_hidden")
      signal(view, "page_shown", %{"hidden_ms" => 42_000, "other" => "x"})

      assert [
               %SiteEvent{name: "page_hidden", path: "/play", data: hidden},
               %SiteEvent{name: "page_hidden", data: %{"in_queue" => true}},
               %SiteEvent{name: "page_shown", path: "/play", data: shown}
             ] = events(~w(page_hidden page_shown))

      assert hidden == %{}
      assert shown == %{"hidden_ms" => 42_000, "in_queue" => true}
    end

    test "a tap in the lobby is recorded, cut to size", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/play")

      signal(view, "tap", %{
        "el" => "button#join-queue-button.green-button",
        "phx" => "join",
        "text" => "Join Queue",
        "dead" => false
      })

      signal(view, "tap", %{
        "el" => "div.lobby",
        "text" => String.duplicate("x", 500),
        "dead" => true
      })

      assert [%SiteEvent{path: "/play", data: live_tap}, %SiteEvent{data: dead_tap}] =
               events(~w(tap))

      assert live_tap == %{
               "el" => "button#join-queue-button.green-button",
               "phx" => "join",
               "text" => "Join Queue"
             }

      assert %{"el" => "div.lobby", "dead" => true, "text" => text} = dead_tap
      assert String.length(text) == 100
    end

    test "other pages record neither, and nothing unknown or garbled is kept", %{conn: conn} do
      {:ok, rules, _html} = live(conn, ~p"/rules")
      signal(rules, "page_hidden")
      signal(rules, "tap", %{"el" => "a"})

      {:ok, lobby, _html} = live(conn, ~p"/play")
      signal(lobby, "page_view")
      signal(lobby, "queue_join")
      render_hook(lobby, "page_signal", %{"name" => "page_shown", "data" => "soon"})
      render_hook(lobby, "page_signal", %{"data" => %{}})
      signal(lobby, "tap", "everything")

      assert [%SiteEvent{name: "page_shown", data: data}] =
               events(~w(page_hidden page_shown tap queue_join))

      assert data == %{}
      assert [_rules, _lobby] = events(~w(page_view))
    end

    test "one page records only so many", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/play")
      for _ <- 1..160, do: signal(view, "page_hidden")

      assert length(events(~w(page_hidden))) == 150
    end

    test "one visitor's pages together record only so many", %{conn: conn} do
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :page_signals, max_visitor: 5)
      )

      # The same browser opens the lobby again and again.
      conn = visitor(conn)

      for _ <- 1..3 do
        {:ok, view, _html} = live(conn, ~p"/play")
        for _ <- 1..3, do: signal(view, "page_hidden")
      end

      assert length(events(~w(page_hidden))) == 5

      # Another visitor is not held to it.
      {:ok, view, _html} = live(build_conn(), ~p"/play")
      signal(view, "page_hidden")
      assert length(events(~w(page_hidden))) == 6
    end
  end

  describe "as a beacon" do
    test "how a page was left is recorded for the session's visitor", %{conn: conn} do
      conn = get(conn, ~p"/rules")
      visitor_id = get_session(conn, :visitor_id)

      conn =
        conn
        |> recycle()
        |> put_req_header(
          "user-agent",
          "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 " <>
            "(KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        )
        |> beacon(%{
          "name" => "page_exit",
          "path" => "/play/private/0b5a2a6e-6a43-4b0c-9a3f-0e9a3c1f2d11",
          "how" => "back",
          "to" => "/game/ABC123",
          "by_site" => "1",
          "vw" => "390",
          "vh" => "844",
          "extra" => "x"
        })

      assert response(conn, 204) == ""

      assert [
               %SiteEvent{
                 visitor_id: ^visitor_id,
                 path: "/play/private/:id",
                 game_name: nil,
                 device: "mobile",
                 browser: "safari",
                 os: "ios",
                 viewport_w: 390,
                 data: data
               }
             ] = events(~w(page_exit))

      assert data == %{"how" => "back", "to" => "/game/:id", "by_site" => true}
    end

    test "leaving the table names the game, and another site only by its host", %{conn: conn} do
      conn
      |> visitor()
      |> beacon(%{
        "name" => "page_exit",
        "path" => "/game/ABC123",
        "how" => "link",
        "to_host" => "www.Facebook.com",
        "hidden" => "1",
        "cached" => "1"
      })

      assert [%SiteEvent{path: "/game/:id", game_name: "ABC123", data: data}] =
               events(~w(page_exit))

      assert data == %{
               "how" => "link",
               "to_host" => "facebook.com",
               "hidden" => true,
               "cached" => true
             }
    end

    test "a page with no live connection is recorded", %{conn: conn} do
      conn
      |> visitor()
      |> beacon(%{
        "name" => "no_connect",
        "path" => "/play",
        "waited_ms" => "10000",
        "offline" => "1"
      })

      assert [%SiteEvent{path: "/play", data: data}] = events(~w(no_connect))
      assert data == %{"waited_ms" => 10_000, "offline" => true}
    end

    test "is kept only with the page's CSRF token", %{conn: conn} do
      conn = get(conn, ~p"/rules")

      [token] =
        Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(conn, 200),
          capture: :all_but_first
        )

      params = %{"name" => "no_connect", "path" => "/play", "waited_ms" => "10000"}

      # ConnTest skips the check unless told not to.
      checked = fn conn -> conn |> recycle() |> put_private(:plug_skip_csrf_protection, false) end

      for bad <- [params, Map.put(params, "_csrf_token", "forged")] do
        refused = conn |> checked.() |> beacon(bad)
        assert response(refused, 204) == ""
        assert get_resp_header(refused, "set-cookie") == []
      end

      assert events(~w(no_connect)) == []

      conn |> checked.() |> beacon(Map.put(params, "_csrf_token", token))
      assert [%SiteEvent{path: "/play"}] = events(~w(no_connect))
    end

    test "one network's beacons stop at its budget for the day", %{conn: conn} do
      limits = Application.get_env(:website_45s_v3, :security_rate_limits, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, limits) end)

      Application.put_env(
        :website_45s_v3,
        :security_rate_limits,
        Keyword.put(limits, :site_events, max_network: 2)
      )

      params = %{"name" => "no_connect", "path" => "/play", "waited_ms" => "10000"}

      # New cookies do not help: every browser here is on 127.0.0.1.
      for _ <- 1..3, do: build_conn() |> visitor() |> beacon(params) |> response(204)
      assert length(events(~w(no_connect))) == 2

      conn
      |> visitor()
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> beacon(params)

      assert length(events(~w(no_connect))) == 3
    end

    test "nothing more is kept once the site's events for the day are used up", %{conn: conn} do
      import ExUnit.CaptureLog

      previous = Application.get_env(:website_45s_v3, Website45sV3.Analytics, [])
      on_exit(fn -> Application.put_env(:website_45s_v3, Website45sV3.Analytics, previous) end)

      Application.put_env(
        :website_45s_v3,
        Website45sV3.Analytics,
        Keyword.put(previous, :site_event_daily_rows, 0)
      )

      log =
        capture_log(fn ->
          conn
          |> visitor()
          |> beacon(%{"name" => "no_connect", "path" => "/play", "waited_ms" => "10000"})
          |> response(204)
        end)

      assert events(~w(no_connect)) == []
      # Said once a day; another test may already have said it today.
      assert log == "" or log =~ "Site event budget for"
    end

    test "what is not a signal of one of the site's pages is dropped", %{conn: conn} do
      conn = visitor(conn)

      for params <- [
            %{"name" => "page_exit", "path" => "/play", "how" => "teleport"},
            %{"name" => "page_exit", "path" => "/play"},
            %{"name" => "page_exit", "path" => "/no/such/page", "how" => "back"},
            %{"name" => "page_exit", "path" => ["/play"], "how" => "back"},
            %{"name" => "page_exit", "how" => "back"},
            %{"name" => "page_view", "path" => "/play"},
            %{"name" => "queue_join", "path" => "/play"},
            %{}
          ] do
        assert conn |> beacon(params) |> response(204) == ""
      end

      conn
      |> beacon(%{
        "name" => "page_exit",
        "path" => "/play",
        "how" => "link",
        "to" => "/no/such/page",
        "to_host" => "bad host/<script>",
        "vw" => "wide"
      })

      assert [%SiteEvent{path: "/play", viewport_w: nil, data: data}] =
               Repo.all(from(e in SiteEvent, where: e.name != "page_view"))

      assert data == %{"how" => "link"}
    end

    test "a browser without the site's cookie, a crawler and Meta's scanner are not recorded",
         %{conn: conn} do
      exit_params = %{"name" => "page_exit", "path" => "/play", "how" => "closed"}

      assert conn |> beacon(exit_params) |> response(204) == ""

      conn
      |> visitor()
      |> put_req_header("user-agent", "Mozilla/5.0 (compatible; Googlebot/2.1)")
      |> beacon(exit_params)

      conn
      |> visitor()
      |> beacon(
        Map.merge(exit_params, %{
          "vw" => "412",
          "vh" => "915",
          "ref" => "https://m.facebook.com/"
        })
      )

      assert events(~w(page_exit)) == []
    end

    test "one visitor's beacons are limited", %{conn: conn} do
      conn = visitor(conn)

      for _ <- 1..125 do
        beacon(conn, %{"name" => "page_exit", "path" => "/play", "how" => "closed"})
      end

      assert length(events(~w(page_exit))) == 120
    end
  end
end
