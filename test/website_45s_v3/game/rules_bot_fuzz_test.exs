Code.require_file("rules_oracle_helper.exs", __DIR__)

defmodule Website45sV3.Game.RulesBotFuzzTest do
  @moduledoc """
  `BotPlayer` must never return a bid, keep or card the game would refuse:
  an illegal answer leaves the seat's turn unplayed and the table stalls.
  Fuzzed over seeded random game states against both the live rules
  (`Rules.valid_bid?/5`, `Rules.validate_discard/2`, the legal-move map)
  and the rules page (`RulesOracle`).
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Game.BotPlayer
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.RulesOracle, as: O

  @ids ["b0", "b1", "b2", "b3"]

  defp assert_none(failures, label, n) do
    assert failures == [],
           "#{length(failures)} of #{n} #{label} cases illegal. First ones:\n\n" <>
             Enum.map_join(Enum.take(Enum.reverse(failures), 8), "\n\n", & &1)
  end

  test "pick_bid: 60,000 random hands and bidding positions" do
    n = 60_000

    {failures, _} =
      Enum.reduce(1..n, {[], O.rng(11)}, fn i, {fails, r} ->
        {deck, r} = O.shuffle(O.deck(), r)
        hand = Enum.take(deck, 5)
        {seat, r} = O.pick([0, 1, 2, 3], r)
        {dealer, r} = O.pick([0, 1, 2, 3], r)
        {high, r} = O.pick([0, 0, 15, 20, 25, 30], r)
        dealer? = seat == dealer
        # Only the dealer bids with nothing bid yet after three passes.
        bagged = dealer? and high == 0
        me = Enum.at(@ids, seat)

        state = %{
          hands: %{me => hand},
          winning_bid:
            {high, if(high > 0, do: Enum.at(@ids, rem(seat + 1, 4))), if(high > 0, do: :spades)},
          dealing_player_id: Enum.at(@ids, dealer),
          current_player_id: me,
          bagged: bagged
        }

        {bid, suit} = BotPlayer.pick_bid(state, me)

        live_ok =
          match?({:ok, ^bid, ^suit}, Rules.parse_bid(Integer.to_string(bid), suit)) and
            Rules.valid_bid?(bid, suit, high, bagged, dealer?)

        if live_ok and {bid, suit} in O.legal_bids(high, dealer?) do
          {fails, r}
        else
          msg =
            "case #{i}: hand #{O.show(hand)}, high #{high}, dealer #{dealer?}, bagged #{bagged}: " <>
              "bot bid #{inspect({bid, suit})} (live accepts: #{live_ok})"

          {[msg | fails], r}
        end
      end)

    assert_none(failures, "bid", n)
  end

  test "pick_discard: 60,000 random hands of 5 and of 8 (the bidder with the kitty)" do
    n = 60_000

    {failures, _} =
      Enum.reduce(1..n, {[], O.rng(12)}, fn i, {fails, r} ->
        {deck, r} = O.shuffle(O.deck(), r)
        {size, r} = O.pick([5, 8], r)
        {trump, r} = O.pick(O.suits(), r)
        hand = Enum.take(deck, size)
        state = %{hands: %{"b0" => hand}, trump: trump}
        keep = BotPlayer.pick_discard(state, "b0")

        if match?({:ok, _}, Rules.validate_discard(keep, hand)) and
             length(Enum.uniq(keep)) == length(keep) do
          {fails, r}
        else
          {["case #{i}: trump #{trump}, hand #{O.show(hand)}: bot kept #{inspect(keep)}" | fails],
           r}
        end
      end)

    assert_none(failures, "keep", n)
  end

  test "pick_card: 80,000 random positions in a hand" do
    n = 80_000

    {failures, _} =
      Enum.reduce(1..n, {[], O.rng(13)}, fn i, {fails, r} ->
        {state, me, r} = random_position(r)
        card = BotPlayer.pick_card(state, me)
        hand = state.hands[me]

        lead =
          case Enum.reverse(state.played_cards) do
            [] -> nil
            [%{card: c} | _] -> c
          end

        legal = O.legal(hand, lead, state.trump)
        live_legal = Map.get(state.legal_moves, me, hand)

        if card in legal and card in live_legal and card in hand do
          {fails, r}
        else
          msg =
            "case #{i}: trump #{state.trump}, led #{lead && O.show(lead)}, on table " <>
              "#{O.show(Enum.reverse(Enum.map(state.played_cards, & &1.card)))}, hand #{O.show(hand)}: " <>
              "bot played #{inspect(card && O.show(card))}; legal #{O.show(legal)}"

          {[msg | fails], r}
        end
      end)

    assert_none(failures, "play", n)
  end

  # A random point in a hand: four random 5-card hands, some whole tricks
  # played at random (legally), then part of a trick, as the game process
  # would hold it (played cards newest first, legal moves fixed at the lead).
  defp random_position(r) do
    {trump, r} = O.pick(O.suits(), r)
    {deck, r} = O.shuffle(O.deck(), r)
    hands = for {id, k} <- Enum.with_index(@ids), into: %{}, do: {id, Enum.slice(deck, k * 5, 5)}
    {done, r} = O.uniform(5, r)
    {leader, r} = O.uniform(4, r)

    {hands, leader, r} =
      Enum.reduce(1..(done - 1)//1, {hands, leader - 1, r}, fn _, {hands, leader, r} ->
        {plays, hands, r} = play_some(hands, leader, trump, 4, r)
        cards = Enum.map(plays, & &1.card)
        w = Enum.at(plays, O.trick_winner(cards, trump)).seat
        {hands, w, r}
      end)

    {k, r} = O.uniform(4, r)
    {plays, hands, r} = play_some(hands, leader, trump, k - 1, r)
    me = Enum.at(@ids, rem(leader + k - 1, 4))

    legal_moves =
      case plays do
        [] ->
          %{}

        [first | _] ->
          Map.new(hands, fn {id, h} -> {id, Rules.legal_moves(h, first.card, trump)} end)
      end

    state = %{
      hands: hands,
      trump: trump,
      suit_led: if(plays == [], do: nil, else: Rules.suit_led(hd(plays).card, trump)),
      played_cards:
        plays |> Enum.map(&%{player_id: Enum.at(@ids, &1.seat), card: &1.card}) |> Enum.reverse(),
      legal_moves: legal_moves
    }

    {state, me, r}
  end

  defp play_some(hands, leader, trump, count, r) do
    Enum.reduce(0..(count - 1)//1, {[], hands, r}, fn k, {plays, hands, r} ->
      seat = rem(leader + k, 4)
      id = Enum.at(@ids, seat)
      lead = if plays == [], do: nil, else: hd(plays).card
      {card, r} = O.pick(O.legal(hands[id], lead, trump), r)
      {plays ++ [%{seat: seat, card: card}], Map.update!(hands, id, &List.delete(&1, card)), r}
    end)
  end

  test "the bot never bids above 30, even with the strongest possible hand" do
    for trump <- O.suits() do
      hand = Enum.take(O.trumps(trump), 5)

      state = %{
        hands: %{"b0" => hand},
        winning_bid: {0, nil, nil},
        dealing_player_id: "b3",
        current_player_id: "b0",
        bagged: false
      }

      {bid, _suit} = BotPlayer.pick_bid(state, "b0")
      assert bid in [0 | O.bid_values()], "#{O.show(hand)} bid #{bid}"
    end
  end
end
