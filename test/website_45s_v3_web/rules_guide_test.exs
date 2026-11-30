defmodule Website45sV3Web.RulesGuideTest do
  @moduledoc """
  The rules page's cards and examples, checked against the game. The page
  takes its card orders, score rows and trick winners from the game's own
  functions; what is written by hand (which cards are played, what a case
  says may be played) is replayed here through `Rules`.
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Rules
  alias Website45sV3Web.RulesGuide

  defp ranks(cards) do
    Enum.map_join(cards, " ", fn card ->
      rank = Map.get(%{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}, card.value, card.value)
      if Card.ace_of_hearts?(card), do: "AH", else: "#{rank}"
    end)
  end

  describe "card orders" do
    test "trumps run 5, Jack, Ace of Hearts, then high in red and low in black" do
      assert ranks(RulesGuide.trump_order(:hearts)) == "5 J AH K Q 10 9 8 7 6 4 3 2"
      assert ranks(RulesGuide.trump_order(:diamonds)) == "5 J AH A K Q 10 9 8 7 6 4 3 2"
      assert ranks(RulesGuide.trump_order(:spades)) == "5 J AH A K Q 2 3 4 6 7 8 9 10"
    end

    test "off suit the red aces are low and the black aces sit under the Jack" do
      assert ranks(RulesGuide.off_suit_order(:hearts)) == "K Q J 10 9 8 7 6 5 4 3 2"
      assert ranks(RulesGuide.off_suit_order(:diamonds)) == "K Q J 10 9 8 7 6 5 4 3 2 A"
      assert ranks(RulesGuide.off_suit_order(:spades)) == "K Q J A 2 3 4 5 6 7 8 9 10"
    end

    test "clubs and spades share a row because they rank alike" do
      assert ranks(RulesGuide.trump_order(:clubs)) == ranks(RulesGuide.trump_order(:spades))
      assert ranks(RulesGuide.off_suit_order(:clubs)) == ranks(RulesGuide.off_suit_order(:spades))
    end

    test "each order is the order tricks are won in" do
      for trump <- Rules.suits() do
        for [higher, lower] <- Enum.chunk_every(RulesGuide.trump_order(trump), 2, 1, :discard) do
          assert Card.less_than(lower, higher, trump, trump)
        end
      end

      for suit <- Rules.suits(), trump = hd(Rules.suits() -- [suit]) do
        for [higher, lower] <- Enum.chunk_every(RulesGuide.off_suit_order(suit), 2, 1, :discard) do
          assert Card.less_than(lower, higher, suit, trump)
        end
      end
    end
  end

  test "every renege case allows exactly the cards the page says" do
    for %{led: led, hand: hand, may_play: may_play} <- RulesGuide.renege_cases() do
      expected = if may_play == :any, do: hand, else: may_play

      assert Enum.sort(Rules.legal_moves(hand, led, :spades)) == Enum.sort(expected),
             "led #{Card.to_string(led)} into #{Enum.map_join(hand, ", ", &Card.to_string/1)}"
    end
  end

  test "the scoring table's rows are the ones the page describes" do
    assert RulesGuide.score_rows() == [
             %{bid: 20, took: 25, other_took: 5, bidders: 25, others: 5},
             %{bid: 25, took: 20, other_took: 10, bidders: -25, others: 10},
             %{bid: 30, took: 30, other_took: 0, bidders: 30, others: 0},
             %{bid: 15, took: 10, other_took: 20, bidders: -15, others: 20}
           ]

    for row <- RulesGuide.score_rows(), do: assert(row.took + row.other_took == 30)
  end

  test "the cheat sheet's hand names the game's own bids" do
    facts = Map.new(RulesGuide.hand_facts())

    for bid <- Rules.bid_values(), do: assert(facts["Bid"] =~ Integer.to_string(bid))
    assert facts["Bagged"] =~ Integer.to_string(hd(Rules.bid_values()))
  end

  test "the card order rows cover every suit once" do
    for rows <- [RulesGuide.trump_rows(), RulesGuide.off_suit_rows()] do
      assert rows |> Enum.flat_map(&elem(&1, 0)) |> Enum.sort() == Enum.sort(Rules.suits())
    end
  end

  test "the questions and the cheat sheet's place are valid JSON for the page head" do
    assert %{"@type" => "FAQPage", "mainEntity" => questions} =
             Jason.decode!(RulesGuide.questions_json_ld())

    assert length(questions) == length(RulesGuide.questions())

    assert %{"@type" => "BreadcrumbList", "itemListElement" => [_home, _rules, sheet]} =
             Jason.decode!(RulesGuide.cheat_sheet_json_ld())

    assert sheet["item"] == "https://fortyfives.net/rules/cheat-sheet"
  end

  test "the example hand is the hand the page plays along with" do
    assert RulesGuide.example() == Website45sV3Web.PlayAlong.script()
  end
end
