defmodule Website45sV3Web.PlayAlongTest do
  @moduledoc """
  The taps a reader makes in each scene of the rules page's play-along hand.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Website45sV3.Game.Card
  alias Website45sV3Web.PlayAlong

  defp tap(scenes, scene, action, arg \\ nil) do
    PlayAlong.handle(scenes, %{
      "scene" => to_string(scene),
      "do" => action,
      "arg" => arg && to_string(arg)
    })
  end

  defp code(value, suit), do: Card.encode(Card.new(value, suit))

  test "every scene sits under a section of the page" do
    anchors =
      for {_part, _title, sections} <- Website45sV3Web.RulesGuide.sections(),
          {anchor, _title} <- sections,
          do: anchor

    for scene <- PlayAlong.scenes(), do: assert(PlayAlong.section(scene) in anchors)
  end

  describe "bidding" do
    test "15 cannot be picked over the 15 already bid, and the scripted bid ends the scene" do
      assert PlayAlong.bid_options() == [{15, false}, {20, true}, {25, true}, {30, true}]

      scenes = PlayAlong.new()
      assert tap(scenes, :bidding, "bid", 15).bidding.bid == nil

      scenes = scenes |> tap(:bidding, "bid", 20) |> tap(:bidding, "confirm")
      assert scenes.bidding.stage == :turn, "a bid needs its suit"

      scenes = scenes |> tap(:bidding, "suit", :spades) |> tap(:bidding, "confirm")
      assert scenes.bidding.stage == :done
    end

    test "a bid that is not text is ignored" do
      scenes = PlayAlong.new()

      for arg <- [%{"a" => 1}, ["20"], 20, nil] do
        params = %{"scene" => "bidding", "do" => "bid", "arg" => arg}
        assert PlayAlong.handle(scenes, params) == scenes
      end
    end

    test "a pass or another bid is answered with a hint" do
      scenes = PlayAlong.new() |> tap(:bidding, "bid", 0) |> tap(:bidding, "confirm")
      assert scenes.bidding.stage == :turn and scenes.bidding.hint =~ "You may pass"

      scenes =
        scenes
        |> tap(:bidding, "bid", 30)
        |> tap(:bidding, "suit", :hearts)
        |> tap(:bidding, "confirm")

      assert scenes.bidding.stage == :turn and scenes.bidding.hint =~ "allowed"
    end
  end

  test "the bid's two best cards are outlined, with why they make 20, before and after it" do
    done = %{PlayAlong.new().bidding | stage: :done}

    for state <- [PlayAlong.new().bidding, done] do
      doc =
        render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
          scene: :bidding,
          state: state,
          open: true
        )
        |> LazyHTML.from_fragment()

      assert doc |> LazyHTML.query(".play-hand-card-lit img") |> LazyHTML.attribute("alt") ==
               ["5 of Spades", "Ace of Hearts"]

      assert doc |> LazyHTML.query(".play-reasons li") |> Enum.count() == 3
    end
  end

  test "Start over ends a row that is there anyway, never one of its own" do
    render = fn scene, state ->
      render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
        scene: scene,
        state: state,
        open: true
      )
      |> LazyHTML.from_fragment()
    end

    count = fn doc, selector -> doc |> LazyHTML.query(selector) |> Enum.count() end
    scenes = PlayAlong.new()

    # The bid: the why row, before and after the bid is in; its place is
    # kept, unseen, until there is something to start over.
    fresh = render.(:bidding, scenes.bidding)
    assert count.(fresh, ".play-reasons-row .play-reset[disabled]") == 1
    assert count.(fresh, ".play-reset") == 1
    assert count.(fresh, ".play-foot") == 0

    done = render.(:bidding, %{scenes.bidding | stage: :done})
    assert count.(done, ".play-reasons-row .play-reset:not([disabled])") == 1
    assert count.(done, ".play-reset") == 1
    assert count.(done, ".play-foot > *") == 1
    assert count.(done, ".play-foot > a.play-next") == 1

    # A trick: the button's row, then the way on once the scene is done.
    turn = render.(:playing, scenes.playing)
    assert count.(turn, ".play-actions > .play-confirm + .play-reset[disabled]") == 1

    played = render.(:playing, %{scenes.playing | stage: :played})
    assert count.(played, ".play-actions > .play-confirm + .play-reset:not([disabled])") == 1
    assert count.(played, ".play-reset") == 1
    assert count.(played, ".play-foot") == 0

    last = length(PlayAlong.prompts(:playing)) - 1
    over = render.(:playing, %{scenes.playing | stage: :done, index: last})
    assert count.(over, ".play-foot > a.play-next + .play-reset:not([disabled])") == 1
    assert count.(over, ".play-reset") == 1
  end

  test "why is a row under the exercise's button, closed until it is tapped" do
    for {scene, state, title} <- [
          {:bidding, PlayAlong.new().bidding, "Why 20 is a good bid on this hand"},
          {:discarding, tap(PlayAlong.new(), :discarding, "pickup").discarding,
           "Why keep only these two"}
        ] do
      render = fn why ->
        render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
          scene: scene,
          state: state,
          open: true,
          why: why
        )
        |> LazyHTML.from_fragment()
      end

      closed = render.(false)
      toggle = LazyHTML.query(closed, ".play-actions ~ .play-reasons .play-reasons-toggle")
      assert LazyHTML.text(toggle) =~ title
      assert LazyHTML.attribute(toggle, "aria-expanded") == ["false"]

      assert closed |> LazyHTML.query(".play-reasons ul[hidden]") |> Enum.count() == 1

      # Nothing but the instruction is over the table.
      assert closed |> LazyHTML.query(".play-reasons ~ .play-table") |> Enum.count() == 0

      open = render.(true)

      assert open
             |> LazyHTML.query(".play-reasons-toggle")
             |> LazyHTML.attribute("aria-expanded") == ["true"]

      assert open |> LazyHTML.query(".play-reasons ul[hidden]") |> Enum.count() == 0
    end

    # While the kitty is on the table there is nothing kept to explain.
    doc =
      render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
        scene: :discarding,
        state: PlayAlong.new().discarding,
        open: true
      )
      |> LazyHTML.from_fragment()

    assert doc |> LazyHTML.query(".play-reasons") |> Enum.count() == 0
  end

  describe "discarding" do
    test "the reader picks up the kitty before anything can be kept" do
      scenes = PlayAlong.new()
      assert scenes.discarding.stage == :pickup
      assert tap(scenes, :discarding, "toggle", code(5, :spades)) == scenes
      assert tap(scenes, :discarding, "confirm") == scenes

      held = tap(scenes, :discarding, "pickup")
      assert held.discarding.stage == :turn
      assert tap(held, :discarding, "pickup") == held

      # Picking it up is the reader's first tap; Start over puts it back.
      assert PlayAlong.untouched?(:discarding, scenes.discarding)
      refute PlayAlong.untouched?(:discarding, held.discarding)
      assert tap(held, :discarding, "reset") == scenes
    end

    test "the scripted keep ends the scene; another keep is answered with a hint" do
      scenes = tap(PlayAlong.new(), :discarding, "pickup")
      assert tap(scenes, :discarding, "confirm").discarding.stage == :turn

      other = scenes |> tap(:discarding, "toggle", code(7, :clubs)) |> tap(:discarding, "confirm")

      assert other.discarding.stage == :turn and
               other.discarding.hint =~ "the 5 of Spades and the Ace of Hearts"

      kept =
        Enum.reduce([code(5, :spades), code(1, :hearts)], scenes, fn card, scenes ->
          tap(scenes, :discarding, "toggle", card)
        end)

      assert tap(kept, :discarding, "confirm").discarding.stage == :done
    end

    test "both instructions hold one place, only the current one read" do
      start = PlayAlong.new()
      held = tap(start, :discarding, "pickup")

      for {scenes, read} <- [
            {start, "Pick up the kitty."},
            {held, "Keep the 5 of Spades and the Ace of Hearts."},
            {put_in(held.discarding.stage, :done), "Keep the 5 of Spades and the Ace of Hearts."}
          ] do
        doc =
          render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
            scene: :discarding,
            state: scenes.discarding,
            open: true
          )
          |> LazyHTML.from_fragment()

        shown = LazyHTML.query(doc, ".play-instructions > .play-instruction:not([aria-hidden])")

        assert doc |> LazyHTML.query(".play-instructions > .play-instruction") |> Enum.count() ==
                 2

        assert Enum.count(shown) == 1
        assert LazyHTML.text(shown) =~ read
      end
    end

    test "the deal goes from the dealer's left round to the dealer" do
      assert PlayAlong.deal_order() == ["Opponent 2", "You", "Opponent 1", "Partner"]
    end

    test "the table holds five a seat before the keep and after the deal" do
      render = fn state ->
        html =
          render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
            scene: :discarding,
            state: state,
            open: true
          )

        LazyHTML.from_fragment(html)
      end

      keys = fn doc, selector ->
        doc |> LazyHTML.query(selector) |> LazyHTML.attribute("data-flip")
      end

      attr = fn doc, selector, name ->
        doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)
      end

      # The kitty lies on the table, then is in the hand, each card naming
      # the one on the table it was.
      first = render.(PlayAlong.new().discarding)
      assert attr.(first, "#play-discarding", "phx-hook") == ["KeepDeal"]
      assert attr.(first, "#play-discarding", "data-stage") == ["pickup"]

      assert keys.(first, ".play-middle .play-backs-lit .play-back") ==
               ~w(kitty-0 kitty-1 kitty-2)

      assert length(keys.(first, ".play-hand-card")) == 5
      assert first |> LazyHTML.query(".play-hand button") |> Enum.count() == 0
      assert first |> LazyHTML.query(".play-hand-card-lit") |> Enum.count() == 0
      assert first |> LazyHTML.query(".play-foot") |> Enum.count() == 0

      # The one button is the way to pick it up.
      assert first |> LazyHTML.query(".play-actions button") |> LazyHTML.text() =~
               "Pick up the kitty"

      assert attr.(first, ".play-actions button", "phx-value-do") == ["pickup"]
      assert attr.(first, ".play-middle button.play-backs-lit", "phx-value-do") == ["pickup"]

      held = tap(PlayAlong.new(), :discarding, "pickup")
      before = render.(held.discarding)

      # The two trumps are outlined, with why only they are kept.
      assert before |> LazyHTML.query(".play-hand-card-lit img") |> LazyHTML.attribute("alt") ==
               ["5 of Spades", "Ace of Hearts"]

      assert before |> LazyHTML.query(".play-reasons li") |> Enum.count() == 2
      assert before |> LazyHTML.query(".play-middle") |> Enum.count() == 1
      assert keys.(before, ".play-middle .play-back") == []
      assert attr.(before, ".play-hand [data-from]", "data-from") == ~w(kitty-0 kitty-1 kitty-2)
      assert attr.(before, ".play-actions button", "phx-value-do") == ["confirm"]
      # Start over ends the why row; no row of its own.
      assert before
             |> LazyHTML.query(".play-reasons-row .play-reset:not([disabled])")
             |> Enum.count() == 1

      assert before |> LazyHTML.query(".play-foot") |> Enum.count() == 0

      assert before |> LazyHTML.query(".play-seat-top [data-deck]") |> Enum.count() == 1
      assert length(keys.(before, ".play-back")) == 15
      assert length(keys.(before, ".play-hand-card")) == 8
      assert attr.(before, "[data-deal]", "data-deal") == []

      kept =
        Enum.reduce([code(5, :spades), code(1, :hearts)], held, fn card, scenes ->
          tap(scenes, :discarding, "toggle", card)
        end)

      after_deal = render.(tap(kept, :discarding, "confirm").discarding)

      for place <- ~w(left top right) do
        assert length(keys.(after_deal, ".play-seat-#{place} .play-back")) == 5
      end

      # What each kept keeps its key; Opponent 2 (right) is dealt first, the
      # reader second, Opponent 1 (left) third and Partner, who deals, last.
      assert keys.(after_deal, ".play-seat-right .play-back") ==
               ~w(opponent-2-0 opponent-2-1 opponent-2-2 opponent-2-d0 opponent-2-d1)

      assert attr.(after_deal, ".play-seat-right [data-deal]", "data-deal") == ~w(0 0)
      assert attr.(after_deal, ".play-hand [data-deal]", "data-deal") == ~w(1 1 1)
      assert attr.(after_deal, ".play-hand [data-deal]", "data-deal-card") == ~w(0 1 2)
      assert attr.(after_deal, ".play-seat-left [data-deal]", "data-deal") == ~w(2 2 2 2)
      assert attr.(after_deal, ".play-seat-top [data-deal]", "data-deal") == ~w(3 3 3)

      assert keys.(after_deal, ".play-hand-card") ==
               Enum.map(PlayAlong.script().keep ++ PlayAlong.script().drawn, &Card.encode/1)
    end

    test "no more than five cards can be kept, and only cards that are held" do
      start = tap(PlayAlong.new(), :discarding, "pickup")
      held = PlayAlong.script().dealt ++ PlayAlong.script().kitty

      scenes = Enum.reduce(held, start, &tap(&2, :discarding, "toggle", Card.encode(&1)))
      assert length(scenes.discarding.selected) == 5

      assert tap(start, :discarding, "toggle", code(2, :clubs)).discarding.selected == []
    end
  end

  describe "the tricks" do
    defp at_trick(scenes, scene, index), do: put_in(scenes, [scene, :index], index)

    test "every instruction of a scene holds one place, only the current one read" do
      assert length(PlayAlong.prompts(:playing)) == 3

      for stage <- [:turn, :played] do
        state = %{PlayAlong.new().playing | stage: stage, index: 1}

        doc =
          render_component(&Website45sV3Web.PlayAlongComponents.play_along/1,
            scene: :playing,
            state: state,
            open: true
          )
          |> LazyHTML.from_fragment()

        shown = LazyHTML.query(doc, ".play-instructions > .play-instruction:not([aria-hidden])")
        assert LazyHTML.text(shown) =~ "Play the King of Diamonds."

        assert doc |> LazyHTML.query(".play-instructions > [aria-hidden=true]") |> Enum.count() ==
                 2

        # The card asked for is outlined until it is played.
        lit = doc |> LazyHTML.query(".play-hand-card-lit img") |> LazyHTML.attribute("alt")
        assert lit == if(stage == :turn, do: ["King of Diamonds"], else: [])

        # The reader's seat and their partner's keep room for what a card
        # did, so the table is one height before and after the trick.
        for place <- ~w(you top) do
          seat = LazyHTML.query(doc, ".play-seat-#{place}")
          assert seat |> LazyHTML.query(".play-tag-first") |> Enum.count() == 1
          assert seat |> LazyHTML.query(".play-wins") |> Enum.count() == 1
        end
      end
    end

    test "a card the game allows but the script does not want is answered with a hint" do
      scenes =
        PlayAlong.new()
        |> tap(:playing, "select", code(13, :diamonds))
        |> tap(:playing, "confirm")

      assert scenes.playing.stage == :turn and scenes.playing.hint =~ "Lead the 5 of Spades"
    end

    test "a card that cannot be played is refused with the reason" do
      # Trick 3: a heart is led and the reader holds one, so a club will not do.
      scenes =
        PlayAlong.new() |> at_trick(:playing, 2) |> tap(:playing, "select", code(4, :clubs))

      assert scenes.playing.selected == nil
      assert scenes.playing.hint == "A heart is led and you hold one. Play a heart or a trump."

      # A card the reader does not hold is ignored.
      assert tap(PlayAlong.new(), :reneging, "select", code(2, :clubs)).reneging ==
               PlayAlong.new().reneging
    end

    test "each scene plays its tricks in turn and ends on its last" do
      scenes =
        PlayAlong.new()
        |> tap(:playing, "select", code(5, :spades))
        |> tap(:playing, "confirm")

      assert %{stage: :played, index: 0} = scenes.playing

      scenes =
        scenes
        |> tap(:playing, "next")
        |> tap(:playing, "select", code(13, :diamonds))
        |> tap(:playing, "confirm")
        |> tap(:playing, "next")
        |> tap(:playing, "select", code(9, :hearts))
        |> tap(:playing, "confirm")

      assert %{stage: :done, index: 2} = scenes.playing
      assert tap(scenes, :playing, "next").playing == scenes.playing

      scenes = scenes |> tap(:reneging, "select", code(4, :clubs)) |> tap(:reneging, "confirm")
      assert scenes.reneging.stage == :done

      scenes = scenes |> tap(:scoring, "select", code(1, :hearts)) |> tap(:scoring, "confirm")
      assert scenes.scoring.stage == :done
      assert tap(scenes, :scoring, "reset").scoring == PlayAlong.new().scoring
    end

    test "taps the page never sends change nothing" do
      scenes = PlayAlong.new()

      for params <- [
            %{},
            %{"scene" => "nowhere", "do" => "confirm"},
            %{"scene" => "bidding", "do" => "bid", "arg" => "45"},
            %{"scene" => "bidding", "do" => "suit", "arg" => "stars"},
            %{"scene" => "discarding", "do" => "toggle", "arg" => "junk"},
            %{"scene" => "playing", "do" => "next"},
            %{"scene" => "playing", "do" => "select"},
            %{"scene" => "scoring", "do" => "launch"}
          ] do
        assert PlayAlong.handle(scenes, params) == scenes
      end
    end
  end

  describe "the hand the Setup figure plays back" do
    alias Website45sV3Web.RulesGuide

    test "everyone keeps 1 to 5 cards, the reader the scripted two" do
      script = PlayAlong.script()

      assert Map.keys(script.kept) == Enum.sort(script.players)
      assert Enum.all?(Map.values(script.kept), &(&1 in 1..5))
      assert script.kept["You"] == length(script.keep)
    end

    test "it is the example hand, with the players named by their seats" do
      replay = RulesGuide.replay()

      assert replay.seats == ~w(you left top right)
      assert %{dealer: "top", bidder: "you", bid: 20, trump: :spades} = replay

      # Bidding starts on the dealer's left and ends with the dealer.
      assert Enum.map(replay.bids, & &1.seat) == ~w(right you left top)
      assert Enum.map(replay.bids, & &1.bid) == [15, 20, 0, 0]

      assert replay.kept == %{"you" => 2, "left" => 1, "top" => 2, "right" => 3}
      assert Enum.map(replay.tricks, & &1.winner) == ~w(you right right top you)
      assert hd(replay.tricks).plays == ~w(you left top right)

      # Each trick is led by the bidder, then by whoever took the one before.
      leaders = Enum.map(replay.tricks, &hd(&1.plays))
      assert leaders == ["you" | replay.tricks |> Enum.map(& &1.winner) |> Enum.drop(-1)]

      assert replay.scores == %{us: 20, them: 10}
    end

    test "the player renders what the hand shows, hidden until it is played" do
      html =
        render_component(&Website45sV3Web.PageHTML.seats/1,
          hand: RulesGuide.replay(),
          steps: RulesGuide.glance()
        )

      doc = LazyHTML.from_fragment(html)
      count = fn selector -> doc |> LazyHTML.query(selector) |> Enum.count() end

      text = fn selector ->
        doc |> LazyHTML.query(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      assert Enum.sort(text.("[data-replay-say][hidden]")) == ["Bid 15", "Bid 20", "Pass", "Pass"]
      assert [bid] = text.(~s([data-seat="you"] [data-replay-bid][hidden]))
      assert bid =~ "20" and bid =~ "Spades"
      assert count.(~s([data-seat="top"] [data-replay-dealer][hidden] [data-replay-deck])) == 1
      assert [score] = text.("[data-replay-score][hidden]")
      assert score =~ "+20" and score =~ "+10"

      # The bar's buttons wait for the script.
      for button <- ~w(back button next) do
        assert count.("button[data-replay-#{button}][hidden]") == 1
      end

      # The screen-only phase picker waits for the script, with Setup current.
      assert text.("[data-replay-step] .learn-step-go") == ~w(Setup Deal Bid Keep Play Score)
      assert count.(~s(.learn-steps.learn-screen[hidden] .is-current[data-replay-step="0"])) == 1
      assert count.(".learn-steps.learn-screen[hidden] [data-replay-step]") == 6

      assert text.("[data-replay-caption][hidden]") == [
               "Setup. Partners sit across from each other. Play moves clockwise."
             ]

      # As dealt: five cards a seat and three in the kitty.
      assert count.(".learn-seat-card") == 23

      assert [json] = doc |> LazyHTML.query("#learn-player") |> LazyHTML.attribute("data-hand")
      assert %{"seats" => _, "dealer" => "top", "tricks" => [_ | _]} = Jason.decode!(json)
    end
  end
end
