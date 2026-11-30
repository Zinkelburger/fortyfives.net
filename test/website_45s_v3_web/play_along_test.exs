defmodule Website45sV3Web.PlayAlongTest do
  @moduledoc """
  The rules page's play-along hand, replayed through the game's own rules,
  and the taps a reader makes in each scene.
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Rules
  alias Website45sV3Web.PlayAlong

  defp tap(scenes, scene, action, arg \\ nil) do
    PlayAlong.handle(scenes, %{
      "scene" => to_string(scene),
      "do" => action,
      "arg" => arg && to_string(arg)
    })
  end

  defp code(value, suit), do: Card.encode(Card.new(value, suit))

  describe "the scripted hand" do
    setup do
      %{script: PlayAlong.script()}
    end

    test "is bid as the page tells it", %{script: script} do
      # Bidding starts on the dealer's left and goes around once.
      order = script.players
      start = Enum.find_index(order, &(&1 == script.dealer)) + 1

      assert Enum.map(script.bids, &elem(&1, 0)) ==
               for(i <- 0..3, do: Enum.at(order, rem(start + i, 4)))

      Enum.reduce(script.bids, 0, fn {player, bid}, highest ->
        suit = if bid == 0, do: :pass, else: script.trump
        assert Rules.valid_bid?(bid, suit, highest, false, player == script.dealer)
        max(bid, highest)
      end)

      assert {script.bid, script.bidder, script.trump} == {20, "You", :spades}
    end

    test "keeps and draws a legal hand, with every card dealt once", %{script: script} do
      held = script.dealt ++ script.kitty
      assert length(script.dealt) == 5 and length(script.kitty) == 3
      assert {:ok, _} = Rules.validate_discard(Enum.map(script.keep, &Card.encode/1), held)
      assert Enum.sort(script.keep ++ script.drawn) == Enum.sort(script.hands["You"])

      all = Enum.flat_map(Map.values(script.hands), & &1) ++ (held -- script.keep)
      assert length(all) == 25 and all == Enum.uniq(all)
      for hand <- Map.values(script.hands), do: assert(length(hand) == 5)
    end

    test "is five tricks of legal plays, each led by the last winner", %{script: script} do
      order = script.players

      {hands, _leader} =
        Enum.reduce(script.tricks, {script.hands, script.bidder}, fn trick, {hands, leader} ->
          assert trick.leader == leader

          # Play goes to the left from the leader.
          start = Enum.find_index(order, &(&1 == leader))

          assert Enum.map(trick.plays, &elem(&1, 0)) ==
                   for(i <- 0..3, do: Enum.at(order, rem(start + i, 4)))

          hands =
            Enum.reduce(trick.plays, hands, fn {player, card}, hands ->
              hand = Map.fetch!(hands, player)

              legal =
                if player == leader,
                  do: hand,
                  else: Rules.legal_moves(hand, trick.led, script.trump)

              assert card in legal,
                     "#{player} cannot play #{Card.to_string(card)} on #{Card.to_string(trick.led)}"

              Map.put(hands, player, hand -- [card])
            end)

          {hands, trick.winner}
        end)

      assert Enum.all?(Map.values(hands), &(&1 == []))
    end

    test "is won and scored as the page tells it", %{script: script} do
      assert Enum.map(script.tricks, & &1.winner) == [
               "You",
               "Opponent 2",
               "Opponent 2",
               "Partner",
               "You"
             ]

      assert script.tricks_taken == %{team1: 3, team2: 2}
      assert script.best_trump.player_id == "You"
      assert script.best_trump.card == Card.new(5, :spades)
      assert script.points == %{team1: 20, team2: 10}
      assert script.changes == %{team1: 20, team2: 10}
    end

    test "trick 3 makes the reader follow suit", %{script: script} do
      trick = PlayAlong.trick_at(:playing, 2)
      hand = PlayAlong.hand_before(trick)

      assert trick.number == 3 and trick.led == Card.new(11, :hearts)
      assert Card.new(4, :clubs) in hand

      assert Enum.sort(PlayAlong.legal(trick, hand)) ==
               Enum.sort([Card.new(1, :hearts), Card.new(9, :hearts)])

      assert script.trump == :spades
    end

    test "trick 4 is a renege: the Ace of Hearts may be kept or played", %{script: script} do
      trick = PlayAlong.trick_at(:reneging, 0)
      hand = PlayAlong.hand_before(trick)

      assert trick.number == 4 and trick.led == Card.new(8, :spades)
      assert Enum.filter(hand, &Card.trump?(&1, script.trump)) == [Card.new(1, :hearts)]
      assert Enum.sort(PlayAlong.legal(trick, hand)) == Enum.sort(hand)
    end
  end

  describe "the tricks to try" do
    # Each trick, the cards the game allows, and who wins with each.
    @tries [
      {:first, 0, [{{13, :spades}, "You"}]},
      {:more, 0, [{{12, :diamonds}, "Opponent 1"}, {{2, :spades}, "You"}]},
      {:more, 1, [{{3, :spades}, "You"}, {{1, :hearts}, "You"}, {{10, :diamonds}, "Opponent 2"}]}
    ]

    test "allow the cards the game allows, and the game names the winner" do
      for {scene, index, outcomes} <- @tries do
        trick = PlayAlong.try_trick(scene, index)
        legal = for {{value, suit}, _winner} <- outcomes, do: Card.new(value, suit)

        assert Enum.sort(PlayAlong.try_legal(trick)) == Enum.sort(legal)
        assert length(trick.plays) == 3 and length(trick.hand) == 3

        for {{value, suit}, winner} <- outcomes do
          result = PlayAlong.try_result(trick, Card.new(value, suit))
          assert result.winner == winner
          assert is_binary(result.note)
        end
      end
    end

    test "trump led leaves one card to play; the others are refused" do
      scenes = tap(PlayAlong.new(), :first, "select", code(8, :hearts))
      assert scenes.first.selected == nil
      assert scenes.first.hint == "Trump is led. You have to play a trump."
      assert tap(scenes, :first, "confirm").first.stage == :turn

      scenes = scenes |> tap(:first, "select", code(13, :spades)) |> tap(:first, "confirm")
      assert %{stage: :done, played: %Card{value: 13, suit: :spades}} = scenes.first
      assert tap(scenes, :first, "reset") == PlayAlong.new()
    end

    test "the later tricks come one after the other" do
      scenes =
        PlayAlong.new()
        |> tap(:more, "select", code(2, :spades))
        |> tap(:more, "confirm")

      assert %{stage: :played, index: 0} = scenes.more

      scenes = tap(scenes, :more, "next")
      assert scenes.more == %{stage: :turn, index: 1, selected: nil, played: nil, hint: nil}

      scenes = scenes |> tap(:more, "select", code(1, :hearts)) |> tap(:more, "confirm")
      assert %{stage: :done, index: 1} = scenes.more
      assert tap(scenes, :more, "next") == scenes
      assert tap(scenes, :more, "select", code(5, :spades)) == scenes
    end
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

  describe "discarding" do
    test "the scripted keep ends the scene; another keep is answered with a hint" do
      scenes = PlayAlong.new()
      assert tap(scenes, :discarding, "confirm").discarding.stage == :turn

      other = scenes |> tap(:discarding, "toggle", code(7, :clubs)) |> tap(:discarding, "confirm")
      assert other.discarding.stage == :turn and other.discarding.hint =~ "keep the 5 of Spades"

      kept =
        Enum.reduce([code(5, :spades), code(1, :hearts), code(13, :diamonds)], scenes, fn card,
                                                                                          scenes ->
          tap(scenes, :discarding, "toggle", card)
        end)

      assert tap(kept, :discarding, "confirm").discarding.stage == :done
    end

    test "no more than five cards can be kept, and only cards that are held" do
      scenes = PlayAlong.new()
      held = PlayAlong.script().dealt ++ PlayAlong.script().kitty

      scenes = Enum.reduce(held, scenes, &tap(&2, :discarding, "toggle", Card.encode(&1)))
      assert length(scenes.discarding.selected) == 5

      assert tap(PlayAlong.new(), :discarding, "toggle", code(2, :clubs)).discarding.selected ==
               []
    end
  end

  describe "the tricks" do
    defp at_trick(scenes, scene, index), do: put_in(scenes, [scene, :index], index)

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
end
