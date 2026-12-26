Code.require_file("rules_oracle_helper.exs", __DIR__)

defmodule Website45sV3.Game.VariantTest do
  @moduledoc """
  The games a private table can play: the rules that depend on how many
  play and who with whom, and whole games of bots in every one of them,
  their event logs replayed against the rules page (`RulesOracle`).
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.Partners
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.RulesOracle, as: O
  alias Website45sV3.Game.Variant

  describe "the list" do
    test "two to six players, both ways for four and six, four in two teams by default" do
      assert Enum.map(Variant.all(), &Variant.label/1) == [
               "2 players",
               "3 players",
               "4 players, 2 teams",
               "4 players, cutthroat",
               "5 players",
               "6 players, 3 teams",
               "6 players, cutthroat"
             ]

      assert %{id: "team4", players: 4, sides: 2} = Variant.default()
      assert Variant.get("ct9") == nil
      assert Variant.get(nil) == nil
    end

    test "partners sit across from each other" do
      assert Variant.groups(Variant.get("team4")) == [[0, 2], [1, 3]]
      assert Variant.groups(Variant.get("team6")) == [[0, 3], [1, 4], [2, 5]]
      assert Variant.groups(Variant.get("ct5")) == [[0, 1, 2, 3, 4]]

      for variant <- Variant.all(), Variant.partners?(variant), seat <- Variant.seats(variant) do
        across = Variant.across(variant, seat)
        assert across != seat
        assert Variant.side(variant, across) == Variant.side(variant, seat)
        assert Variant.across(variant, across) == seat
      end
    end
  end

  describe "changing partners" do
    test "six players go through all five partners and come back" do
      variant = Variant.get("team6")
      seats = Map.new(~w(a b c d e f), &{&1, :binary.first(&1) - ?a})

      {partners, last} =
        Enum.map_reduce(1..5, seats, fn _tap, seats ->
          seats = Partners.next(seats, variant)
          assert Enum.sort(Map.values(seats)) == Enum.to_list(0..5)
          {partner(seats, "a", variant), seats}
        end)

      assert Enum.sort(partners) == ~w(b c d e f)
      assert partner(last, "a", variant) == partner(seats, "a", variant)
    end

    test "there are none to change in cutthroat" do
      seats = %{"a" => 0, "b" => 1, "c" => 2}
      assert Partners.next(seats, Variant.get("ct4")) == seats
    end

    defp partner(seats, id, variant) do
      across = Variant.across(variant, seats[id])
      Enum.find_value(seats, fn {other, seat} -> seat == across && other end)
    end
  end

  describe "who wins" do
    test "nobody short of 120, then the highest" do
      assert Rules.winning_team(%{team1: 115, team2: 100, team3: 0}, :team1) == nil
      assert Rules.winning_team(%{team1: 120, team2: 100, team3: 0}, :team2) == :team1
      assert Rules.winning_team(%{team1: 120, team2: 125, team3: 0}, :team3) == :team2
    end

    test "the bidder, when they are one of several to get there" do
      assert Rules.winning_team(%{team1: 120, team2: 135, team3: 130}, :team1) == :team1
    end

    test "nobody yet when two others are level at the top" do
      assert Rules.winning_team(%{team1: 125, team2: 125, team3: 60}, :team3) == nil
    end
  end

  test "with six players a keep of one card is refused" do
    hand = for value <- 6..10, do: %Card{suit: :hearts, value: value}
    assert Rules.validate_discard(["6_hearts"], hand, 2) == :error
    assert {:ok, [_, _]} = Rules.validate_discard(["6_hearts", "7_hearts"], hand, 2)
    assert {:ok, [_]} = Rules.validate_discard(["6_hearts"], hand)
  end

  test "a game starts with its variant's players only" do
    players = for n <- 1..4, do: {"Bot#{n}", "bot_vt_count_#{n}"}
    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_players, _}} =
             GenServer.start(GameController, {"vt_count", players, [variant: "ct5"]})

    assert {:error, {:unknown_variant, "ct9"}} =
             GenServer.start(GameController, {"vt_count", players, [variant: "ct9"]})
  end

  for variant <- Variant.all() do
    @variant variant
    test "bots play #{Variant.label(variant)} to the end by the rules" do
      1..4
      |> Task.async_stream(&play(@variant, &1), timeout: 60_000)
      |> Enum.each(fn {:ok, state} -> verify(state) end)
    end
  end

  # A game of bots from its first deal to its final scores, everyone close
  # enough to 120 for it to take a few hands.
  defp play(variant, n) do
    players =
      for s <- Variant.seats(variant), do: {"Bot#{s + 1}", "bot_vt_#{variant.id}_#{n}_#{s}"}

    name = "vt_#{variant.id}_#{n}"
    # Not linked, and killed before it closes: terminate/2 writes to the database.
    {:ok, pid} = GenServer.start(GameController, {name, players, [variant: variant.id]})

    :sys.replace_state(pid, fn state ->
      %{state | team_scores: Variant.for_teams(variant, 80)}
    end)

    state = wait_for_end(pid, System.monotonic_time(:millisecond) + 45_000)
    Process.exit(pid, :kill)
    state
  end

  defp wait_for_end(pid, deadline) do
    state = GameController.get_game_state(pid)

    cond do
      state.phase == :final_scoring ->
        state

      System.monotonic_time(:millisecond) > deadline ->
        flunk("no end in #{state.phase}, scores #{inspect(state.team_scores)}")

      true ->
        Process.sleep(10)
        wait_for_end(pid, deadline)
    end
  end

  ## The log, replayed

  defp verify(%{variant: variant} = state) do
    assert {:ok, document} =
             state |> GameEvents.finalize(:normal) |> Map.get(:events) |> GameEvents.decode()

    assert GameEvents.variant(document) == variant

    hands =
      document["events"]
      |> Enum.chunk_while([], &chunk_deal/2, &{:cont, Enum.reverse(&1), []})
      |> Enum.filter(&match?([%{"e" => "deal"} | _], &1))

    totals = List.duplicate(80, variant.sides)
    {totals, winner} = Enum.reduce(hands, {totals, nil}, &verify_hand(&1, &2, variant))

    assert winner != nil
    assert state.winning_team == Variant.team(variant.sides, winner)
    assert Enum.map(Variant.teams(variant), &state.team_scores[&1]) == totals
    assert Enum.all?(state.history, fn {_team, entries} -> length(entries) == length(hands) end)
    assert state.tally[state.winning_team] == 1
  end

  defp chunk_deal(%{"e" => "deal"} = e, []), do: {:cont, [e]}
  defp chunk_deal(%{"e" => "deal"} = e, acc), do: {:cont, Enum.reverse(acc), [e]}
  defp chunk_deal(e, acc), do: {:cont, [e | acc]}

  defp verify_hand([deal | _] = events, {totals, winner}, variant) do
    n = variant.players
    assert winner == nil, "a hand was dealt after the game was won"
    by = fn type -> Enum.filter(events, &(&1["e"] == type)) end

    dealt = Enum.map(deal["hands"], &parse/1)
    assert Enum.map(dealt, &length/1) == List.duplicate(5, n)

    # Everyone bids once, the dealer last.
    bids = by.("bid")
    assert Enum.map(bids, & &1["p"]) == for(k <- 1..n, do: rem(deal["dealer"] + k, n))
    [%{"p" => bidder, "v" => bid, "s" => suit, "c" => kitty}] = by.("kitty")
    trump = String.to_existing_atom(suit)

    # Keeps, and the draw back up to five.
    keeps = by.("discard")
    assert Enum.sort(Enum.map(keeps, & &1["p"])) == Variant.seats(variant)
    assert Enum.all?(keeps, &(length(&1["keep"]) in variant.min_keep..5))
    [%{"hands" => hands}] = by.("play_start")
    hands = Enum.map(hands, &parse/1)
    assert Enum.map(hands, &length/1) == List.duplicate(5, n)
    seen = Enum.concat(dealt) ++ parse(kitty)
    assert Enum.uniq(seen) == seen
    in_play = Enum.concat(hands)
    assert Enum.uniq(in_play) == in_play

    for %{"p" => seat, "keep" => keep} <- keeps do
      assert parse(keep) -- Enum.at(hands, seat) == []
      drawn = Enum.at(hands, seat) -- parse(keep)
      assert drawn -- seen == drawn
    end

    tricks = verify_tricks(by.("play"), by.("trick"), hands, bidder, trump, n)
    [score] = by.("score")
    verify_score(score, tricks, {bid, bidder, trump}, totals, variant)
  end

  # Five tricks of one legal card each, the bidder leading the first.
  defp verify_tricks(plays, tricks, hands, bidder, trump, n) do
    assert length(plays) == 5 * n
    assert length(tricks) == 5

    {won, _} =
      plays
      |> Enum.chunk_every(n)
      |> Enum.zip(tricks)
      |> Enum.map_reduce({bidder, hands}, fn {cards, trick}, {leader, hands} ->
        order = for k <- 0..(n - 1), do: rem(leader + k, n)
        assert Enum.map(cards, & &1["p"]) == order
        [lead | _] = played = Enum.map(cards, &card(&1["c"]))

        lead_and_follow = [nil | List.duplicate(lead, n - 1)]

        for {seat, played_card, led} <- Enum.zip([order, played, lead_and_follow]),
            do: assert(played_card in O.legal(Enum.at(hands, seat), led, trump))

        at = O.trick_winner(played, trump)
        winner = Enum.at(order, at)
        assert trick["w"] == winner

        {{winner, Enum.at(played, at)}, {winner, Enum.map(hands, &(&1 -- played))}}
      end)

    won
  end

  # 5 a trick, 5 for the highest trump, the bidder's side set back when
  # short, and the first to 120.
  defp verify_score(score, tricks, {bid, bidder, trump}, totals, variant) do
    side = &Variant.side(variant, &1)

    high =
      tricks
      |> Enum.filter(fn {_seat, card} -> O.trump?(card, trump) end)
      |> Enum.max_by(fn {_seat, card} -> O.trump_strength(card, trump) end, fn -> nil end)

    winners = Enum.map(tricks, &elem(&1, 0)) ++ if(high, do: [elem(high, 0)], else: [])
    points = Enum.frequencies_by(winners, side)

    changes =
      for s <- 0..(variant.sides - 1) do
        made = 5 * Map.get(points, s, 0)
        if s == side.(bidder) and made < bid, do: -bid, else: made
      end

    assert Enum.map(1..variant.sides, &score["d#{&1}"]) == changes
    totals = Enum.zip_with(totals, changes, &+/2)
    assert Enum.map(1..variant.sides, &score["t#{&1}"]) == totals

    winner = expected_winner(totals, side.(bidder))
    assert score["win"] == (winner && Atom.to_string(Variant.team(variant.sides, winner)))
    {totals, winner}
  end

  defp expected_winner(totals, bidders) do
    top = Enum.max(totals)

    cond do
      Enum.at(totals, bidders) >= 120 -> bidders
      top < 120 or Enum.count(totals, &(&1 == top)) > 1 -> nil
      true -> Enum.find_index(totals, &(&1 == top))
    end
  end

  defp parse(cards), do: Enum.map(cards, &card/1)

  defp card(text) do
    {:ok, card} = Card.parse(text)
    card
  end
end
