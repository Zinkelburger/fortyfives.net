defmodule Website45sV3Web.ClientEventsTest do
  use Website45sV3Web.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Repo

  # What the page recorded besides its page view.
  defp events do
    Repo.all(from(e in SiteEvent, where: e.name != "page_view", order_by: e.id))
  end

  defp track(view, name, data),
    do: render_hook(view, "site_track", %{"name" => name, "data" => data})

  test "how far a reader got through the rules is recorded with the page's route", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/rules")

    track(view, "rules_read", %{"section" => "bid", "index" => 7, "of" => 13, "seconds" => 41})

    assert [%SiteEvent{name: "rules_read", path: "/rules", data: data, visitor_id: visitor}] =
             events()

    assert data == %{
             "section" => "bid",
             "index" => 7,
             "of" => 13,
             "seconds" => 41,
             "layout" => Website45sV3Web.RulesGuide.layout()
           }

    assert is_binary(visitor)
  end

  # The rules report counts the readers of one layout of the page: while a
  # release is replaced, the other one is served too.
  test "the rules page view says which layout of the page it is", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/rules")

    layout = Website45sV3Web.RulesGuide.layout()
    assert html =~ ~s(data-layout="#{layout}")

    assert [%SiteEvent{data: %{"layout" => ^layout}}] =
             Repo.all(from(e in SiteEvent, where: e.name == "page_view" and e.path == "/rules"))
  end

  test "a link to an exercise, or the page opened at one, opens it and closes none", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/rules")

    render_hook(view, "play_along_open", %{"scene" => "bidding"})
    assert has_element?(view, "#play-bidding.play-open")

    render_hook(view, "play_along_open", %{"scene" => "bidding"})
    assert has_element?(view, "#play-bidding.play-open")

    render_hook(view, "play_along_open", %{"scene" => "no_such_scene"})
    assert has_element?(view, "#play-bidding.play-open")
  end

  test "only the known fields are kept, and strings are cut short", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/play")

    track(view, "client_error", %{
      "kind" => "error",
      "message" => String.duplicate("x", 5_000),
      "source" => "app.js",
      "line" => 1,
      "col" => -4,
      "cookie" => "secret",
      "stack" => %{"deep" => "map"}
    })

    assert [%SiteEvent{name: "client_error", path: "/play", data: data}] = events()
    assert Map.keys(data) |> Enum.sort() == ["kind", "line", "message", "source"]
    assert String.length(data["message"]) == 200
  end

  test "names the browser may not report, and garbled events, are dropped", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/rules")

    track(view, "queue_join", %{"queue" => "public"})
    track(view, "page_view", %{})
    track(view, "nonsense", %{})
    render_hook(view, "site_track", %{})
    render_hook(view, "site_track", %{"name" => "rules_jump", "data" => "not a map"})

    assert [%SiteEvent{name: "rules_jump", data: data}] = events()
    assert data == %{"layout" => Website45sV3Web.RulesGuide.layout()}
    # The page is still up.
    assert render(view) =~ "45s Rules"
  end

  test "one page records a limited number of them", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/rules")

    for n <- 1..70, do: track(view, "rules_jump", %{"section" => "s#{n}", "from" => "bar"})

    assert length(events()) == 60
  end

  test "a crawler's page handles the event and records nothing", %{conn: conn} do
    conn = put_req_header(conn, "user-agent", "Mozilla/5.0 (compatible; Googlebot/2.1)")
    {:ok, view, _html} = live(conn, ~p"/rules")

    track(view, "rules_print", %{})

    assert Repo.all(SiteEvent) == []
    assert render(view) =~ "45s Rules"
  end

  describe "the rules' play-along" do
    defp tap(view, scene, action, arg \\ nil) do
      render_click(view, "play_along", %{"scene" => scene, "do" => action, "arg" => arg})
    end

    test "records the first tap in a scene and finishing it, once each", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/rules")
      view |> element("#play-bidding .play-toggle") |> render_click()

      tap(view, "bidding", "bid", "15")
      tap(view, "bidding", "bid", "20")
      assert [%SiteEvent{name: "play_along", path: "/rules", data: started}] = events()
      assert %{"scene" => "bidding", "stage" => "started"} = started

      tap(view, "bidding", "suit", "spades")
      tap(view, "bidding", "confirm")
      tap(view, "bidding", "reset")
      tap(view, "bidding", "bid", "20")

      assert [_started, %SiteEvent{name: "play_along", data: done}] = events()
      assert %{"scene" => "bidding", "stage" => "done"} = done
    end

    test "only one exercise opens and Next waits until after the result", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/rules")
      refute has_element?(view, ".play-open")

      # The page is told which one opened, to bring it into view.
      view |> element("#play-discarding .play-toggle") |> render_click()
      assert has_element?(view, "#play-discarding.play-open")
      assert_push_event(view, "rules:play-along-shown", %{id: "play-discarding"})

      view |> element("#play-bidding .play-toggle") |> render_click()
      assert has_element?(view, "#play-bidding.play-open")
      refute has_element?(view, "#play-discarding.play-open")
      assert_push_event(view, "rules:play-along-shown", %{id: "play-bidding"})

      tap(view, "bidding", "bid", "20")
      tap(view, "bidding", "suit", "spades")
      tap(view, "bidding", "confirm")

      # The two seats after the reader pass in turn, then the bid is theirs.
      assert has_element?(view, "#play-bidding .play-seat-left[data-late='1'] .play-bid", "Pass")
      assert has_element?(view, "#play-bidding .play-seat-top[data-late='2'] .play-bid", "Pass")
      assert has_element?(view, "#play-bidding .play-seat-bidder.play-seat-you", "high bidder")
      assert has_element?(view, "#play-bidding.play-open .play-why", "You won the bid")
      refute has_element?(view, "#play-discarding.play-open")

      # The way on goes to the Keep heading, over the rules the next
      # exercise is about, with that exercise open under them.
      assert has_element?(view, "#play-bidding a.play-next[href='#keep']")
      view |> element("#play-bidding .play-next") |> render_click()

      assert has_element?(view, "#keep #play-discarding.play-open .play-instruction")
      refute has_element?(view, "#play-bidding.play-open")
      assert_push_event(view, "rules:play-along-next", %{id: "keep"})
    end

    test "picking up the kitty is the keep's first tap", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/rules")
      view |> element("#play-discarding .play-toggle") |> render_click()
      assert has_element?(view, "#play-discarding[data-stage='pickup'] .play-middle .play-back")
      assert events() == []

      view |> element("#play-discarding-pickup", "Pick up the kitty") |> render_click()

      assert has_element?(
               view,
               "#play-discarding[data-stage='turn'] .play-hand button[data-from]"
             )

      refute has_element?(view, "#play-discarding-pickup")
      assert [%SiteEvent{data: %{"scene" => "discarding", "stage" => "started"}}] = events()

      tap(view, "discarding", "toggle", "5_spades")
      assert [_started] = events()
    end

    test "the why row opens and closes, and is not a tap in the scene", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/rules")
      view |> element("#play-bidding .play-toggle") |> render_click()
      assert has_element?(view, "#play-bidding-why[aria-expanded='false']")
      assert has_element?(view, "#play-bidding-reasons[hidden]")

      view |> element("#play-bidding-why") |> render_click()
      assert has_element?(view, "#play-bidding-why[aria-expanded='true']")
      refute has_element?(view, "#play-bidding-reasons[hidden]")
      assert has_element?(view, "#play-bidding-reasons li", "5 of Spades:")

      # It stays open through the bid, and nothing is there to start over.
      assert has_element?(view, "#play-bidding .play-reasons-row .play-reset[disabled]")
      tap(view, "bidding", "bid", "20")
      assert has_element?(view, "#play-bidding-why[aria-expanded='true']")

      view |> element("#play-bidding-why") |> render_click()
      assert has_element?(view, "#play-bidding-reasons[hidden]")
      assert [%SiteEvent{data: %{"scene" => "bidding", "stage" => "started"}}] = events()
    end

    test "a tap that names no scene records nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/rules")

      tap(view, "no-such-scene", "bid", "15")

      assert events() == []
    end
  end
end
