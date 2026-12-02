defmodule Website45sV3Web.PageLeavesTest do
  use Website45sV3Web.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Repo
  alias Website45sV3Web.PageLeaves

  # Off for the suite (config/test.exs). Every page a test here opens is
  # closed, and its leave written, before the test ends: see `close/1`.
  setup do
    Application.put_env(:website_45s_v3, PageLeaves, enabled: true)
    on_exit(fn -> Application.put_env(:website_45s_v3, PageLeaves, enabled: false) end)
  end

  defp events, do: Repo.all(from(e in SiteEvent, order_by: e.id))

  # Whatever PageLeaves had in its mailbox is handled once this returns.
  defp settle, do: :sys.get_state(PageLeaves)

  # Closes a page the way a phone that locks does: the socket closes under it.
  defp close(view) do
    # The test is linked to the view through LiveViewTest's proxy.
    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    GenServer.stop(view.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    settle()
  end

  test "a page that closes leaves a page_leave with its route and its seconds", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/rules")
    settle()
    assert [%SiteEvent{name: "page_view", path: "/rules", visitor_id: visitor}] = events()

    close(view)

    assert [_view, %SiteEvent{name: "page_leave", path: "/rules", visitor_id: ^visitor} = leave] =
             events()

    assert %{"seconds" => seconds} = leave.data
    assert seconds in 0..5
    assert leave.device == "desktop"
  end

  test "each page of a visit gets its own leave", %{conn: conn} do
    {:ok, home, _html} = live(conn, ~p"/")
    close(home)
    {:ok, rules, _html} = live(conn, ~p"/rules")
    close(rules)

    assert [
             {"page_view", "/"},
             {"page_leave", "/"},
             {"page_view", "/rules"},
             {"page_leave", "/rules"}
           ] =
             Enum.map(events(), &{&1.name, &1.path})
  end

  test "a process that moves to another route leaves the first" do
    context = %{visitor_id: Ecto.UUID.generate(), device: "desktop"}

    test = self()

    page =
      spawn(fn ->
        PageLeaves.watch(context, "/play")
        PageLeaves.watch(context, "/play/private/:id")
        # Its own casts are handled before this call returns.
        settle()
        send(test, :watched)
        receive do: (:close -> :ok)
      end)

    assert_receive :watched
    assert [%SiteEvent{name: "page_leave", path: "/play"}] = events()

    ref = Process.monitor(page)
    send(page, :close)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    settle()

    assert ["/play", "/play/private/:id"] = Enum.map(events(), & &1.path)
  end

  test "a crawler's page is not watched", %{conn: conn} do
    conn = put_req_header(conn, "user-agent", "Mozilla/5.0 (compatible; Googlebot/2.1)")
    {:ok, view, _html} = live(conn, ~p"/rules")
    close(view)

    assert events() == []
  end

  test "nothing is watched while it is turned off", %{conn: conn} do
    Application.put_env(:website_45s_v3, PageLeaves, enabled: false)
    {:ok, view, _html} = live(conn, ~p"/rules")
    close(view)

    assert [%SiteEvent{name: "page_view"}] = events()
  end
end
