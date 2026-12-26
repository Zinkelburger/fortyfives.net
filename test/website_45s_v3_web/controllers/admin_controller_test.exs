defmodule Website45sV3Web.AdminControllerTest do
  use Website45sV3Web.ConnCase, async: false

  alias Website45sV3.Analytics
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.Variant
  alias Website45sV3.Repo

  setup :register_and_log_in_user

  defp make_admin(user) do
    Application.put_env(:website_45s_v3, :admin_user_ids, [user.id])
    on_exit(fn -> Application.put_env(:website_45s_v3, :admin_user_ids, []) end)
  end

  defp finished_game! do
    state =
      Map.merge(GameEvents.init(), %{
        game_name: "ADMIN1",
        player_ids: ["a", "b", "c", "d"],
        player_map: %{"a" => "Ann", "b" => "Bot1", "c" => "Bot2", "d" => "Bot3"},
        seat_bots: MapSet.new(["b", "c", "d"]),
        phase: :final_scoring,
        team_scores: %{team1: 120, team2: 30},
        winning_team: :team1,
        variant: Variant.default(),
        history: %{team1: ["x"]}
      })
      |> GameEvents.log("bid", %{p: 0, v: 20, s: :hearts, b: false})

    attrs =
      state
      |> GameEvents.finalize(:normal)
      |> Map.put(:player_usernames, ["Ann", "Bot1", "Bot2", "Bot3"])

    {:ok, log} = %GameLog{} |> GameLog.changeset(attrs) |> Repo.insert()
    log
  end

  test "non-admins are sent home", %{conn: conn} do
    conn = get(conn, ~p"/admin")
    assert redirected_to(conn) == ~p"/"
  end

  test "anonymous visitors are sent to log in" do
    conn = get(build_conn(), ~p"/admin")
    assert redirected_to(conn) == ~p"/users/log_in"
  end

  test "admins see games, timelines, tap logs and raw logs", %{conn: conn, user: user} do
    make_admin(user)
    log = finished_game!()

    {:ok, replay} =
      Analytics.open_tap_log(%{
        game_name: "ADMIN1",
        player_id: "a",
        display_name: "Ann",
        device: "mobile",
        viewport_w: 390,
        viewport_h: 800
      })

    # A click 8s into the game, reported by a browser whose clock is an
    # hour slow; it is stored on the server's clock so the timeline still
    # places it after the bid.
    {:ok, started_at, _} =
      DateTime.from_iso8601(Jason.decode!(:zlib.gunzip(log.events))["started_at"])

    start_ms = DateTime.to_unix(started_at, :millisecond)
    skew = 3_600_000

    clicks =
      Analytics.clicks_from_client(
        [
          %{
            "ts" => start_ms + 8_000 - skew,
            "el" => "button.blue-button",
            "dead" => true,
            "x" => 120,
            "y" => 640
          }
        ],
        start_ms + 9_000 - skew,
        start_ms + 9_000
      )

    {:ok, _} = Analytics.append_taps(replay, clicks)

    html = conn |> get(~p"/admin") |> html_response(200)
    assert html =~ "Ann, Bot1, Bot2, Bot3"
    assert html =~ "finished"
    assert html =~ "mobile 390x800"
    # A tap log has nothing to watch.
    refute html =~ ~p"/admin/replays/#{replay.id}"
    assert html =~ "/assets/admin.js"

    html = conn |> get(~p"/admin/games/#{log.id}") |> html_response(200)
    assert html =~ "Ann bids 20 hearts"
    assert html =~ "winner: team1"
    assert html =~ "Screens: Ann = mobile 390x800"
    assert html =~ "00:08.0  [+8.0s] Ann clicked button.blue-button DEAD CLICK at 120,640"
    refute html =~ ~p"/admin/replays/#{replay.id}"

    json = conn |> get(~p"/admin/games/#{log.id}/events.json") |> json_response(200)
    assert json["game"] == "ADMIN1"

    # A recording of the page from before the tap log replaced it still
    # plays, and is linked from both lists.
    Website45sV3.Repo.insert!(%Analytics.ReplayChunk{
      replay_id: replay.id,
      seq: 0,
      data: :zlib.gzip(~s([{"type":4,"timestamp":1}]))
    })

    replay |> Ecto.Changeset.change(chunk_count: 1) |> Website45sV3.Repo.update!()

    assert conn |> get(~p"/admin") |> html_response(200) =~ ~p"/admin/replays/#{replay.id}"

    assert conn |> get(~p"/admin/games/#{log.id}") |> html_response(200) =~
             ~p"/admin/replays/#{replay.id}"

    html = conn |> get(~p"/admin/replays/#{replay.id}") |> html_response(200)
    assert html =~ ~s(id="replay-player")

    assert [%{"type" => 4}] =
             conn |> get(~p"/admin/replays/#{replay.id}/events.json") |> json_response(200)
  end

  test "admins see the insights report", %{conn: conn, user: user} do
    make_admin(user)
    log = finished_game!()

    html = conn |> get(~p"/admin/insights") |> html_response(200)
    assert html =~ "Where visitors drop off"
    assert html =~ "Phones vs computers"

    html = conn |> get(~p"/admin/insights?days=bogus") |> html_response(200)
    assert html =~ "Last 14 days"
    assert log.id
  end

  test "non-admins cannot see insights", %{conn: conn} do
    conn = get(conn, ~p"/admin/insights")
    assert redirected_to(conn) == ~p"/"
  end
end
