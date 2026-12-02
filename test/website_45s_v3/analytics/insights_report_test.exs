defmodule Website45sV3.Analytics.InsightsReportTest do
  # What `Insights.report/1` reads from the database; what it makes of it
  # is in insights_test.exs.
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Analytics.Insights
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.ReplayClick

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

  test "no recordings is no taps" do
    assert %{taps: 0, dead: 0, pct: nil, players: 0, rows: []} =
             Insights.report(days: 14).dead_taps
  end
end
