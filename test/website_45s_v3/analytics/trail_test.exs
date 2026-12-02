defmodule Website45sV3.Analytics.TrailTest do
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.Timeline
  alias Website45sV3.Analytics.Trail
  alias Website45sV3.Repo

  @visitor "6f1c2a0e-1111-4222-8333-444455556666"

  defp event!(name, at, attrs) do
    %SiteEvent{inserted_at: at}
    |> SiteEvent.changeset(Map.merge(%{visitor_id: @visitor, name: name}, attrs))
    |> Repo.insert!()
  end

  defp seconds_ago(n),
    do: NaiveDateTime.utc_now() |> NaiveDateTime.add(-n) |> NaiveDateTime.truncate(:second)

  test "a visitor's events read as one line each, in order" do
    phone = %{device: "mobile", browser: "messenger", os: "ios", viewport_w: 390, viewport_h: 844}

    event!(
      "page_view",
      ~N[2026-12-02 15:20:36],
      Map.merge(phone, %{
        path: "/play",
        referrer: "facebook.com",
        data: %{nav: "navigate", connect_ms: 412}
      })
    )

    event!("queue_join", ~N[2026-12-02 15:20:40], Map.put(phone, :data, %{queue: "public"}))

    event!(
      "tap",
      ~N[2026-12-02 15:20:41],
      Map.merge(phone, %{path: "/play", data: %{el: "div.lobby", text: "Add a bot", dead: true}})
    )

    event!(
      "page_hidden",
      ~N[2026-12-02 15:21:00],
      Map.merge(phone, %{path: "/game/:id", game_name: "ABC123"})
    )

    assert Trail.text(@visitor, days: 3650) == """
           Visitor 6f1c2a0e · mobile · messenger on ios · 390x844
           12-02 15:20:36  page_view    /play      connect_ms=412 nav=navigate
           12-02 15:20:40  queue_join              queue=public
           12-02 15:20:41  tap          /play      dead=true el=div.lobby text="Add a bot"
           12-02 15:21:00  page_hidden  /game/:id  game=ABC123\
           """
  end

  test "a visitor with nothing recorded says so" do
    assert Trail.text(@visitor) == "Visitor 6f1c2a0e: nothing recorded"
  end

  test "the recent trails start with the latest visitor and leave out older events" do
    other = "aaaaaaaa-1111-4222-8333-444455556666"
    event!("page_view", seconds_ago(3 * 3600), %{path: "/rules"})
    event!("page_view", seconds_ago(600), %{path: "/play", visitor_id: other})
    event!("page_view", seconds_ago(60), %{path: "/"})

    text = Trail.recent(hours: 1)

    assert [first, second] = String.split(text, "\n\n")
    assert first =~ "Visitor 6f1c2a0e"
    assert first =~ "  /"
    refute first =~ "/rules"
    assert second =~ "Visitor aaaaaaaa"

    assert Trail.recent(hours: 1, visitors: 1) == first
    assert Trail.recent(hours: 0) == ""
  end

  describe "a game's table" do
    setup do
      started_at = ~U[2026-12-02 15:00:00.000000Z]

      players = [
        %{"seat" => 0, "id" => "p-me", "name" => "Me", "bot" => false},
        %{"seat" => 1, "id" => "p-ann", "name" => "Ann", "bot" => false}
      ]

      table = %{path: "/game/:id", game_name: "ABC123"}
      event!("page_hidden", ~N[2026-12-02 15:00:10], Map.put(table, :player_id, "p-ann"))

      event!(
        "page_shown",
        ~N[2026-12-02 15:00:52],
        Map.merge(table, %{player_id: "p-ann", data: %{hidden_ms: 42_300}})
      )

      event!(
        "page_exit",
        ~N[2026-12-02 15:01:30],
        Map.merge(table, %{player_id: "p-me", data: %{how: "back"}})
      )

      event!(
        "page_exit",
        ~N[2026-12-02 15:02:00],
        Map.merge(table, %{player_id: "p-gone", data: %{how: "link", to: "/play", by_site: true}})
      )

      event!("page_hidden", ~N[2026-12-02 15:00:20], %{path: "/game/:id", game_name: "OTHER"})
      event!("game_view", ~N[2026-12-02 15:00:00], table)

      %{started_at: started_at, players: players}
    end

    test "what the players' pages did is told on the game's clock", context do
      assert Trail.game_notes("ABC123", context.players, context.started_at) == [
               {10_000, "Ann's page went to the background"},
               {52_000, "Ann's page came back after 42.3s in the background"},
               {90_000, "Me left the page with back"},
               {120_000, "A player left the page for /play (the site's doing)"}
             ]

      assert Trail.game_notes("ABC123", context.players, nil) == []
      assert Trail.game_notes(nil, context.players, context.started_at) == []
    end

    test "the game's timeline has them among its own lines", context do
      document = %{
        "players" => context.players,
        "events" => [
          %{"t" => 5_000, "e" => "bid", "p" => 0, "v" => 20, "s" => "hearts"},
          %{"t" => 40_000, "e" => "idle", "p" => 1, "phase" => "Bidding"}
        ]
      }

      notes = Trail.game_notes("ABC123", context.players, context.started_at)

      assert Timeline.lines(document, [], notes) |> Enum.take(4) == [
               "00:05.0  Me bids 20 hearts",
               "00:10.0  [+5.0s] Ann's page went to the background",
               "00:40.0  [+30.0s] Ann timed out in Bidding; a bot takes over",
               "00:52.0  [+12.0s] Ann's page came back after 42.3s in the background"
             ]

      assert Timeline.lines(document) == [
               "00:05.0  Me bids 20 hearts",
               "00:40.0  [+35.0s] Ann timed out in Bidding; a bot takes over"
             ]
    end
  end
end
