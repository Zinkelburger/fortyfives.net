defmodule Website45sV3.Analytics.InsightsReportTest do
  # What `Insights.report/1` reads from the database; what it makes of it
  # is in insights_test.exs.
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Analytics.Insights
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.ReplayClick
  alias Website45sV3.Analytics.SiteEvent

  defp replay!(device, inserted_at \\ nil) do
    replay = Repo.insert!(%Replay{game_name: "GAME", player_id: "p", device: device})

    if inserted_at do
      Repo.update_all(from(r in Replay, where: r.id == ^replay.id),
        set: [inserted_at: inserted_at]
      )
    end

    replay
  end

  defp click!(replay, data),
    do: Repo.insert!(%ReplayClick{replay_id: replay.id, at_ms: 1, data: data})

  test "every tap at the table is counted, and the ones that did nothing are grouped" do
    phone = replay!("mobile")
    computer = replay!("desktop")
    old = replay!("mobile", ~N[2026-01-01 00:00:00])

    click!(phone, %{"el" => "div.table", "dead" => true, "phase" => "Playing"})
    click!(phone, %{"el" => "button#play-card-button", "dead" => false, "phase" => "Playing"})
    click!(phone, %{"el" => "button#bid-15", "phase" => "Bidding"})
    click!(computer, %{"el" => "div.table", "dead" => true, "phase" => "Playing"})
    click!(computer, %{"el" => "button#bid-20", "phase" => "Bidding"})
    # Before the period.
    click!(old, %{"el" => "div.table", "dead" => true, "phase" => "Playing"})

    assert %{taps: 5, dead: 2, pct: 40, players: 2, rows: rows} =
             Insights.report(days: 14).dead_taps

    assert [%{what: "div.table", phase: "Playing", taps: 2, players: 2, mobile: 1, desktop: 1}] =
             rows
  end

  test "until: leaves out what was recorded at or after it" do
    phone = replay!("mobile", ~N[2026-12-10 12:00:00])
    later = replay!("mobile", ~N[2026-12-12 12:00:00])
    click!(phone, %{"el" => "div.table", "dead" => true, "phase" => "Playing"})
    click!(later, %{"el" => "div.table", "dead" => true, "phase" => "Playing"})

    Repo.insert!(%SiteEvent{
      visitor_id: "v1",
      name: "page_view",
      path: "/",
      inserted_at: ~N[2026-12-10 12:00:00]
    })

    Repo.insert!(%SiteEvent{
      visitor_id: "v2",
      name: "page_view",
      path: "/",
      inserted_at: ~N[2026-12-12 12:00:00]
    })

    report = Insights.report(days: 2, until: ~U[2026-12-11 00:00:00Z])
    assert %{taps: 1, dead: 1, players: 1} = report.dead_taps
    assert report.tracking_since == ~N[2026-12-10 12:00:00]
    assert Insights.report(days: 2, until: ~N[2026-12-13 00:00:00]).dead_taps.taps == 1
    assert Insights.report(days: 4, until: ~N[2026-12-13 00:00:00]).dead_taps.taps == 2
  end

  test "no recordings is no taps" do
    assert %{taps: 0, dead: 0, pct: nil, players: 0, rows: []} =
             Insights.report(days: 14).dead_taps
  end
end
