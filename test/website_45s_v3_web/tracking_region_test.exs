defmodule Website45sV3Web.TrackingRegionTest do
  use Website45sV3Web.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Repo
  alias Website45sV3Web.TrackingRegion

  defp events, do: Repo.all(from(e in SiteEvent, order_by: e.id))

  defp from_country(conn, country), do: put_req_header(conn, "cf-ipcountry", country)

  defp require_country(on) do
    previous = Application.get_env(:website_45s_v3, TrackingRegion)
    Application.put_env(:website_45s_v3, TrackingRegion, require_country: on)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:website_45s_v3, TrackingRegion, previous),
        else: Application.delete_env(:website_45s_v3, TrackingRegion)
    end)
  end

  describe "tracked_country?/1" do
    test "Europe, unknown and Tor are not tracked; elsewhere is" do
      for country <- ~w(IE GB DE FR CH NO IS LI JE GG IM GI RE GP AX EU XX T1 ie) do
        refute TrackingRegion.tracked_country?(country), country
      end

      for country <- ~w(US CA AU NZ IN PK PH MX BR) do
        assert TrackingRegion.tracked_country?(country), country
      end
    end

    test "a missing country counts as tracked only when the country is not required" do
      require_country(false)
      assert TrackingRegion.tracked_country?(nil)
      assert TrackingRegion.tracked_country?("")

      require_country(true)
      refute TrackingRegion.tracked_country?(nil)
      refute TrackingRegion.tracked_country?("")
      assert TrackingRegion.tracked_country?("US")
    end
  end

  describe "the visitor cookie" do
    test "a visitor from the US gets it", %{conn: conn} do
      conn = conn |> from_country("US") |> get(~p"/")
      assert {:ok, _} = Ecto.UUID.cast(conn.resp_cookies["ff_vid"].value)
      assert get_session(conn, :visitor_id)
      refute get_session(conn, :untracked)
    end

    test "a visitor from Ireland gets none, and loses one set before", %{conn: conn} do
      fresh = conn |> from_country("IE") |> get(~p"/")
      refute Map.has_key?(fresh.resp_cookies, "ff_vid")
      refute get_session(fresh, :visitor_id)
      assert get_session(fresh, :untracked) == true

      returning =
        conn
        |> put_req_cookie("ff_vid", Ecto.UUID.generate())
        |> from_country("IE")
        |> get(~p"/")

      assert %{max_age: 0} = returning.resp_cookies["ff_vid"]
      refute get_session(returning, :visitor_id)
    end

    test "in production a request without a country gets none", %{conn: conn} do
      require_country(true)
      conn = get(conn, ~p"/")
      refute Map.has_key?(conn.resp_cookies, "ff_vid")
      assert get_session(conn, :untracked) == true
    end

    test "moving from Ireland to the US turns tracking back on", %{conn: conn} do
      conn = conn |> from_country("IE") |> get(~p"/")
      assert get_session(conn, :untracked) == true

      again = conn |> recycle() |> from_country("US") |> get(~p"/")
      assert again.resp_cookies["ff_vid"]
      refute get_session(again, :untracked)
    end
  end

  describe "events" do
    test "an untracked page view has a one-connection id and nothing from the browser",
         %{conn: conn} do
      conn =
        conn
        |> from_country("IE")
        |> put_req_header("user-agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0) Mobile/15E148")
        |> put_connect_params(%{
          "_vw" => 390,
          "_vh" => 844,
          "_ref" => "https://www.google.com/",
          "_nav" => "navigate"
        })

      {:ok, _view, _html} = live(conn, ~p"/rules")
      {:ok, _view, _html} = live(conn, ~p"/rules")

      assert [
               %SiteEvent{name: "page_view", path: "/rules", device: "mobile", os: "ios"} = one,
               %SiteEvent{name: "page_view"} = two
             ] = events()

      assert "a-" <> _ = one.visitor_id
      refute one.visitor_id == two.visitor_id

      for event <- [one, two] do
        assert %{player_id: nil, viewport_w: nil, viewport_h: nil, referrer: nil} = event
        # Only the server's own: which layout of /rules it served.
        assert Map.delete(event.data, "layout") == %{}
      end
    end

    test "what the server sees of an untracked visitor is kept", %{conn: conn} do
      {:ok, view, _html} = conn |> from_country("DE") |> live(~p"/play")
      render_click(view, "join")

      assert [%SiteEvent{name: "page_view"}, %SiteEvent{name: "queue_join", player_id: nil}] =
               events()
    end

    test "what the browser reports of an untracked visitor is not kept", %{conn: conn} do
      {:ok, view, _html} = conn |> from_country("GB") |> live(~p"/rules")

      render_hook(view, "site_track", %{
        "name" => "rules_read",
        "data" => %{"section" => "bid", "index" => 3, "of" => 13, "seconds" => 9}
      })

      {:ok, lobby, _html} = conn |> from_country("GB") |> live(~p"/play")
      render_hook(lobby, "page_signal", %{"name" => "page_hidden"})

      assert events() |> Enum.map(& &1.name) == ["page_view", "page_view"]
    end

    test "a tracked visitor's browser reports are kept as before", %{conn: conn} do
      {:ok, view, _html} = conn |> from_country("US") |> live(~p"/rules")

      render_hook(view, "site_track", %{
        "name" => "rules_read",
        "data" => %{"section" => "bid", "index" => 3, "of" => 13, "seconds" => 9}
      })

      assert events() |> Enum.map(& &1.name) == ["page_view", "rules_read"]
    end
  end

  describe "the table's replay" do
    defp start_game(user_id) do
      n = System.unique_integer([:positive])
      game_name = "trt_game_#{n}"

      players = [
        {"Me", user_id},
        {"Ann", "trt_#{n}_a"},
        {"Ben", "trt_#{n}_b"},
        {"Cat", "trt_#{n}_c"}
      ]

      {:ok, pid} = GameSupervisor.start_game(game_name, players)
      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
      game_name
    end

    defp seated(conn, user_id, country) do
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session(:user_id, user_id)
      |> put_req_header("cf-ipcountry", country)
    end

    test "logs no taps for an untracked visitor", %{conn: conn} do
      user = "trt_user_#{System.unique_integer([:positive])}"
      game_name = start_game(user)

      {:ok, _view, html} =
        conn |> seated(user, "IE") |> live(~p"/game/#{game_name}")

      assert html =~ ~s(data-taps="false")
    end

    test "logs the taps of a tracked visitor", %{conn: conn} do
      user = "trt_user_#{System.unique_integer([:positive])}"
      game_name = start_game(user)

      {:ok, _view, html} =
        conn |> seated(user, "US") |> live(~p"/game/#{game_name}")

      assert html =~ ~s(data-taps="true")
    end
  end

  test "a page loaded in the US that says it closed from Germany leaves nothing", %{conn: conn} do
    us = conn |> from_country("US") |> get(~p"/rules") |> recycle()
    closed = %{"name" => "page_exit", "path" => "/play", "how" => "closed"}
    count = fn -> Enum.count(events(), &(&1.name == "page_exit")) end

    assert us |> from_country("DE") |> post(~p"/site/signal", closed) |> response(204)
    assert count.() == 0

    assert us |> from_country("US") |> post(~p"/site/signal", closed) |> response(204)
    assert count.() == 1
  end
end
