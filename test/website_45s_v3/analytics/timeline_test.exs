defmodule Website45sV3.Analytics.TimelineTest do
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.ReplayClick
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.Timeline
  alias Website45sV3.Game.GameLog

  @started_at ~U[2026-12-18 10:00:00Z]

  defp game_log!(events) do
    document = %{
      "v" => 1,
      "game" => "G1",
      "started_at" => DateTime.to_iso8601(@started_at),
      "ended" => "finished",
      "players" => [
        %{"seat" => 0, "id" => "p-ann", "name" => "Ann", "bot" => false},
        %{"seat" => 1, "id" => "bot_1", "name" => "Bot1", "bot" => true},
        %{"seat" => 2, "id" => "bot_2", "name" => "Bot2", "bot" => true},
        %{"seat" => 3, "id" => "bot_3", "name" => "Bot3", "bot" => true}
      ],
      "events" => events
    }

    Repo.insert!(%GameLog{
      player_usernames: ["Ann", "Bot1", "Bot2", "Bot3"],
      game_name: "G1",
      ended: "finished",
      events: events && :zlib.gzip(Jason.encode!(document))
    })
  end

  describe "for_game/2" do
    test "the game's log, taps and page notes, as the admin page shows them" do
      log =
        game_log!([
          %{"t" => 0, "e" => "deal", "hand" => 1, "dealer" => 3, "hands" => []},
          %{"t" => 4_000, "e" => "bid", "p" => 0, "v" => 15, "s" => "hearts", "b" => false}
        ])

      replay =
        Repo.insert!(%Replay{
          game_name: "G1",
          player_id: "p-ann",
          display_name: "Ann",
          device: "mobile",
          viewport_w: 390,
          viewport_h: 844
        })

      Repo.insert!(%ReplayClick{
        replay_id: replay.id,
        at_ms: DateTime.to_unix(@started_at, :millisecond) + 2_000,
        data: %{"el" => "div.table", "dead" => true}
      })

      Repo.insert!(%SiteEvent{
        visitor_id: "v1",
        player_id: "p-ann",
        name: "page_hidden",
        game_name: "G1",
        inserted_at: ~N[2026-12-18 10:00:03]
      })

      assert {:ok, timeline} = Timeline.for_game(log)
      assert timeline.started_at == @started_at
      assert timeline.document["game"] == "G1"
      assert [{"Ann", %{"dead" => true}, 2_000}] = timeline.clicks
      assert [{3_000, "Ann's page went to the background"}] = timeline.notes

      assert timeline.text ==
               Timeline.text(timeline.document, timeline.clicks, timeline.notes, [replay])

      assert timeline.text =~ "Screens: Ann = mobile 390x844"
      assert timeline.text =~ "\n00:02.0  Ann clicked div.table DEAD CLICK"

      # The same with the replays handed in, and with the time of day.
      assert {:ok, %{text: text}} = Timeline.for_game(log, replays: [replay])
      assert text == timeline.text

      assert {:ok, %{text: clocked}} = Timeline.for_game(log, clock: true)
      assert clocked =~ "\n10:00:03.0  00:03.0  Ann's page went to the background"
      assert clocked =~ "\n10:00:04.0  00:04.0  Ann bids 15 hearts"
    end

    test "a pruned log has no timeline" do
      assert {:error, :no_events} = Timeline.for_game(game_log!(nil))
    end
  end

  test "started_at/1" do
    assert Timeline.started_at(%{"started_at" => "2026-12-18T10:00:00Z"}) == @started_at
    assert Timeline.started_at(%{"started_at" => "garbage"}) == nil
    assert Timeline.started_at(%{}) == nil
  end
end
