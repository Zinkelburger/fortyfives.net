Code.require_file("rules_oracle_helper.exs", __DIR__)

defmodule Website45sV3.Game.RulesDifferentialTest do
  @moduledoc """
  Differential test of the 45s rules: the live game (`Game.Card`,
  `Game.Rules`), the analysis board's engine (`Analysis.Cards`,
  `Analysis.Engine`) and an independent oracle written from the rules page
  (`RulesOracle`) must agree on card ranking, trick winners, legal plays,
  legal bids and hand scoring.

  Every random case comes from a fixed seed; a failure prints the full case
  (trump, lead, hand, ...) so it can be replayed by hand.
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Analysis.Cards
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Engine.Setup
  alias Website45sV3.Analysis.Variant
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.RulesOracle, as: O

  @ids ["p0", "p1", "p2", "p3"]

  defp assert_none(failures, label, cases) do
    failures = Enum.reverse(failures)

    assert failures == [],
           "#{length(failures)} of #{cases} #{label} cases disagree. First ones:\n\n" <>
             Enum.map_join(Enum.take(failures, 8), "\n\n", & &1)
  end

  defp set(list), do: MapSet.new(list)

  # A random card pool where trumps (and the top trumps) turn up often, so
  # that renege situations are common rather than rare.
  defp biased_deck(trump, r) do
    {coin, r} = O.uniform(3, r)

    case coin do
      1 -> {O.deck(), r}
      _ -> {O.trumps(trump) ++ O.trumps(trump) ++ O.top_trumps(trump) ++ O.deck(), r}
    end
  end

  defp distinct_cards(pool, k, r) do
    Enum.reduce_while(Stream.cycle([1]), {[], r}, fn _, {acc, r} ->
      if length(acc) == k do
        {:halt, {Enum.reverse(acc), r}}
      else
        {c, r} = O.pick(pool, r)
        {:cont, {if(c in acc, do: acc, else: [c | acc]), r}}
      end
    end)
  end

  describe "card ranking" do
    test "every pair of cards, every trump, every suit led: live, engine and rules page agree" do
      {failures, cases} =
        for trump <- O.suits(),
            suit_led <- O.suits(),
            a <- O.deck(),
            b <- O.deck(),
            a != b,
            reduce: {[], 0} do
          {fails, n} ->
            led = if suit_led == trump, do: :trump, else: suit_led

            case O.beats(a, b, led, trump) do
              :neither ->
                {fails, n}

              expected ->
                live = Card.less_than(b, a, suit_led, trump)
                ti = O.suit_index(trump)
                si = O.suit_index(suit_led)
                engine = Cards.rank(O.to_id(a), si, ti) > Cards.rank(O.to_id(b), si, ti)

                if live == expected and engine == expected do
                  {fails, n + 1}
                else
                  msg =
                    "trump #{trump}, suit led #{suit_led}: does #{O.show(a)} beat #{O.show(b)}? " <>
                      "rules page #{expected}, live #{live}, engine #{engine}"

                  {[msg | fails], n + 1}
                end
            end
        end

      assert cases > 25_000
      assert_none(failures, "ranking", cases)
    end

    test "the live trump and off-suit orders are exactly the rules page lists" do
      for trump <- O.suits() do
        ranked =
          O.deck()
          |> Enum.filter(&Card.trump?(&1, trump))
          |> Enum.sort(&Card.less_than(&2, &1, trump, trump))

        assert ranked == O.trumps(trump), "trump order for #{trump}: #{O.show(ranked)}"

        for suit <- O.suits(), suit != trump do
          ranked =
            O.deck()
            |> Enum.filter(&(&1.suit == suit and not Card.trump?(&1, trump)))
            |> Enum.sort(&Card.less_than(&2, &1, suit, trump))

          assert ranked == O.offsuit(suit),
                 "#{suit} off-suit order, #{trump} trump: #{O.show(ranked)}"
        end
      end
    end
  end

  describe "trick winners" do
    test "60,000 random tricks: live, engine and rules page pick the same winner" do
      n = 60_000

      {failures, _r} =
        Enum.reduce(1..n, {[], O.rng(101)}, fn i, {fails, r} ->
          {trump, r} = O.pick(O.suits(), r)
          {pool, r} = biased_deck(trump, r)
          {cards, r} = distinct_cards(pool, 4, r)

          expected = O.trick_winner(cards, trump)

          # The live game keeps the trick newest first.
          entries =
            cards |> Enum.with_index() |> Enum.map(fn {c, s} -> %{player_id: s, card: c} end)

          suit_led = Rules.suit_led(hd(cards), trump)
          live = Rules.trick_winner(Enum.reverse(entries), suit_led, trump).player_id
          live_in_order = Rules.trick_winner(entries, suit_led, trump).player_id
          engine = Cards.trick_winner(Enum.map(cards, &O.to_id/1), O.suit_index(trump))

          if live == expected and live_in_order == expected and engine == expected do
            {fails, r}
          else
            msg =
              "case #{i}: trump #{trump}, played in order #{O.show(cards)}: " <>
                "rules page card #{expected + 1}, live #{live + 1} (in order #{live_in_order + 1}), " <>
                "engine #{engine + 1}"

            {[msg | fails], r}
          end
        end)

      assert_none(failures, "trick", n)
    end
  end

  describe "legal plays" do
    test "120,000 random hands and leads: live, engine and rules page allow the same cards" do
      n = 120_000

      {failures, stats, _r} =
        Enum.reduce(1..n, {[], %{}, O.rng(202)}, fn i, {fails, stats, r} ->
          {trump, r} = O.pick(O.suits(), r)
          {pool, r} = biased_deck(trump, r)
          {size, r} = O.uniform(5, r)
          {[lead | hand], r} = distinct_cards(pool, size + 1, r)

          expected = set(O.legal(hand, lead, trump))
          live = set(Rules.legal_moves(hand, lead, trump))

          engine =
            Cards.legal(Enum.map(hand, &O.to_id/1), O.to_id(lead), O.suit_index(trump))
            |> Enum.map(&O.from_id/1)
            |> set()

          stats = Map.update(stats, category(hand, lead, trump), 1, &(&1 + 1))

          if live == expected and engine == expected do
            {fails, stats, r}
          else
            msg =
              "case #{i}: trump #{trump}, led #{O.show(lead)}, hand #{O.show(hand)}\n" <>
                "  rules page #{O.show(Enum.sort(MapSet.to_list(expected)))}\n" <>
                "  live       #{O.show(Enum.sort(MapSet.to_list(live)))}\n" <>
                "  engine     #{O.show(Enum.sort(MapSet.to_list(engine)))}"

            {[msg | fails], stats, r}
          end
        end)

      # The interesting situations must actually have come up.
      for cat <- [
            :trump_led_may_renege,
            :trump_led_must_follow,
            :off_led_must_follow,
            :off_led_void
          ] do
        assert Map.get(stats, cat, 0) > 1_000, "only #{Map.get(stats, cat, 0)} #{cat} cases"
      end

      assert_none(failures, "legal-play", n)
    end

    test "every top-trump holding against every trump lead" do
      {failures, cases} =
        for trump <- O.suits(),
            lead <- O.trumps(trump),
            tops <- subsets(O.top_trumps(trump) -- [lead]),
            low <- [nil | Enum.take(O.trumps(trump) -- (O.top_trumps(trump) ++ [lead]), -2)],
            reduce: {[], 0} do
          {fails, n} ->
            filler = Enum.take(Enum.reject(O.deck(), &Card.trump?(&1, trump)), 2)
            hand = tops ++ List.wrap(low) ++ filler
            expected = set(O.legal(hand, lead, trump))
            live = set(Rules.legal_moves(hand, lead, trump))

            engine =
              Cards.legal(Enum.map(hand, &O.to_id/1), O.to_id(lead), O.suit_index(trump))
              |> Enum.map(&O.from_id/1)
              |> set()

            if live == expected and engine == expected do
              {fails, n + 1}
            else
              msg =
                "trump #{trump}, led #{O.show(lead)}, hand #{O.show(hand)}: rules page " <>
                  "#{O.show(Enum.sort(MapSet.to_list(expected)))}, live " <>
                  "#{O.show(Enum.sort(MapSet.to_list(live)))}, engine " <>
                  "#{O.show(Enum.sort(MapSet.to_list(engine)))}"

              {[msg | fails], n + 1}
            end
        end

      assert_none(failures, "top-trump", cases)
    end

    test "the rules page's own renege examples" do
      for trump <- O.suits() do
        five = %Card{suit: trump, value: 5}
        jack = %Card{suit: trump, value: 11}
        ah = %Card{suit: :hearts, value: 1}
        six = %Card{suit: trump, value: 6}
        off = Enum.find(O.deck(), &(not Card.trump?(&1, trump)))

        # Trump 6 led: a top trump with no lower trump may throw an off-suit card.
        for top <- [five, jack, ah], top != six do
          assert off in Rules.legal_moves([top, off], six, trump)
        end

        # Trump jack led: the 5 may renege, the ace of hearts may not.
        assert off in Rules.legal_moves([five, off], jack, trump)
        assert Rules.legal_moves([ah, off], jack, trump) == [ah]
      end
    end
  end

  defp category(hand, lead, trump) do
    legal = O.legal(hand, lead, trump)

    cond do
      O.trump?(lead, trump) and Enum.any?(hand, &O.trump?(&1, trump)) and legal == hand ->
        :trump_led_may_renege

      O.trump?(lead, trump) and legal != hand ->
        :trump_led_must_follow

      O.trump?(lead, trump) ->
        :trump_led_void

      legal != hand ->
        :off_led_must_follow

      true ->
        :off_led_void
    end
  end

  defp subsets([]), do: [[]]
  defp subsets([x | rest]), do: for(s <- subsets(rest), y <- [[x | s], s], do: y)

  describe "legal bids" do
    # The analysis engine keeps the dealer hold until its retrained nets
    # ship; the live game has dropped it.
    @tag skip: "analysis board still has the dealer hold"
    test "every high bid, dealer or not: live valid_bid?, engine legal_bids and rules page agree" do
      candidates =
        [{0, :pass}, {10, :hearts}, {35, :hearts}, {17, :clubs}, {15, :pass}] ++
          for v <- O.bid_values(), s <- O.suits(), do: {v, s}

      # Reach every (high bid, seat) the engine can be in by bidding
      # through seats 1, 2 and 3 with the dealer at seat 0.
      prefixes =
        for b1 <- [0, 15, 20, 25, 30], b2 <- [0, 15, 20, 25, 30], b3 <- [0, 15, 20, 25, 30] do
          [b1, b2, b3]
        end

      setup = %Setup{variant: Variant.get!("team4"), seed: 7, dealer: 0}

      results =
        for prefix <- prefixes, len <- 0..3, reduce: [] do
          fails ->
            case replay_bids(setup, Enum.take(prefix, len)) do
              :illegal ->
                fails

              {:ok, state} ->
                seat = hd(Engine.to_act(state))
                dealer? = seat == 0
                high = state.high
                bagged? = Engine.bagged?(state)

                expected = set(O.legal_bids(high, dealer?))

                engine =
                  state
                  |> Engine.legal_bids()
                  |> Enum.map(fn
                    {0, nil} -> {0, :pass}
                    {v, s} -> {v, O.suit_atom(s)}
                  end)
                  |> set()

                live =
                  candidates
                  |> Enum.filter(fn {v, s} -> Rules.valid_bid?(v, s, high, bagged?) end)
                  |> set()

                if engine == expected and live == expected do
                  fails
                else
                  [
                    "bids #{inspect(Enum.take(prefix, len))} from seat 1, seat #{seat} to bid, " <>
                      "high #{high}, bagged #{bagged?}:\n  rules page #{inspect(Enum.sort(expected))}\n" <>
                      "  live #{inspect(Enum.sort(live))}\n  engine #{inspect(Enum.sort(engine))}"
                    | fails
                  ]
                end
            end
        end

      assert_none(results, "bid", length(prefixes) * 4)
    end
  end

  defp replay_bids(setup, values) do
    actions =
      values
      |> Enum.with_index(1)
      |> Enum.map(fn {v, seat} -> {:bid, seat, {v, if(v == 0, do: nil, else: 0)}} end)

    case Engine.replay(setup, actions) do
      {:ok, state} -> {:ok, state}
      _ -> :illegal
    end
  end

  describe "hand scoring" do
    test "20,000 randomly played hands: live score_round and the rules page agree" do
      n = 20_000

      {failures, stats, _r} =
        Enum.reduce(1..n, {[], %{}, O.rng(303)}, fn i, {fails, stats, r} ->
          {trump, r} = O.pick(O.suits(), r)
          {deck, r} = O.shuffle(O.deck(), r)
          hands = for s <- 0..3, into: %{}, do: {s, Enum.slice(deck, s * 5, 5)}
          {bidder, r} = O.pick([0, 1, 2, 3], r)
          {bid, r} = O.pick(O.bid_values(), r)
          {s0, r} = O.uniform(260, r)
          {s1, r} = O.uniform(260, r)
          scores = {s0 - 141, s1 - 141}
          {tricks, r} = play_random_hand(hands, bidder, trump, r)

          expected = O.score_hand(tricks, trump, bid, bidder, scores)
          live = live_score(tricks, trump, bid, bidder, scores)

          stats =
            stats
            |> Map.update({:made, expected.made?}, 1, &(&1 + 1))
            |> Map.update({:win, expected.winner != nil}, 1, &(&1 + 1))
            |> Map.update(:both_crossed, 0, &(&1 + both_crossed(expected)))

          if live == Map.take(expected, [:change, :totals, :winner]) do
            {fails, stats, r}
          else
            msg =
              "case #{i}: trump #{trump}, bid #{bid} by seat #{bidder}, scores #{inspect(scores)}\n" <>
                "  tricks #{show_tricks(tricks)}\n  rules page #{inspect(expected)}\n  live #{inspect(live)}"

            {[msg | fails], stats, r}
          end
        end)

      assert stats[{:made, true}] > 1_000 and stats[{:made, false}] > 1_000
      assert stats[{:win, true}] > 500
      assert stats[:both_crossed] > 5
      assert_none(failures, "scoring", n)
    end

    test "fixed scoring cases: a 30 bid, a set back, the bonus and both teams crossing" do
      ids = @ids
      zero = %{team1: 0, team2: 0}

      # 30 bid made only with all 30 points.
      assert %{changes: %{team1: 30, team2: 0}} =
               Rules.score_round(%{team1: 30, team2: 0}, zero, {30, "p0", :hearts}, ids)

      assert %{changes: %{team1: -30, team2: 5}} =
               Rules.score_round(%{team1: 25, team2: 5}, zero, {30, "p2", :hearts}, ids)

      # Set back can go negative; the other side keeps its tricks.
      assert %{team_scores: %{team1: 5, team2: -20}} =
               Rules.score_round(
                 %{team1: 5, team2: 15},
                 %{team1: 0, team2: 5},
                 {25, "p1", :clubs},
                 ids
               )

      # Both cross 120 in one hand: the bidders win, even on the lower total.
      assert %{winning_team: :team2, team_scores: %{team1: 130, team2: 125}} =
               Rules.score_round(
                 %{team1: 20, team2: 15},
                 %{team1: 110, team2: 110},
                 {15, "p3", :spades},
                 ids
               )

      # The non-bidding team can go out on its tricks while the bidders are set.
      assert %{winning_team: :team1} =
               Rules.score_round(
                 %{team1: 20, team2: 10},
                 %{team1: 100, team2: 50},
                 {15, "p1", :spades},
                 ids
               )
    end
  end

  defp both_crossed(%{totals: {a, b}}) when a >= 120 and b >= 120, do: 1
  defp both_crossed(_), do: 0

  defp live_score(tricks, trump, bid, bidder, {s0, s1}) do
    winners =
      Enum.map(tricks, fn {plays, _} ->
        entries =
          for {seat, c} <- Enum.reverse(plays), do: %{player_id: Enum.at(@ids, seat), card: c}

        {_, lead} = hd(plays)
        Rules.trick_winner(entries, Rules.suit_led(lead, trump), trump)
      end)

    round =
      Enum.reduce(winners, %{team1: 0, team2: 0}, fn w, acc ->
        Map.update!(acc, Rules.team_for(@ids, w.player_id), &(&1 + 5))
      end)

    round =
      case Rules.best_trump(winners, trump) do
        nil -> round
        w -> Map.update!(round, Rules.team_for(@ids, w.player_id), &(&1 + 5))
      end

    result =
      Rules.score_round(round, %{team1: s0, team2: s1}, {bid, Enum.at(@ids, bidder), trump}, @ids)

    %{
      change: {result.changes.team1, result.changes.team2},
      totals: {result.team_scores.team1, result.team_scores.team2},
      winner: %{nil => nil, team1: 0, team2: 1}[result.winning_team]
    }
  end

  # Five tricks of random legal (per the rules page) plays. Returns
  # `[{[{seat, card}] in play order, winner_seat}]`.
  defp play_random_hand(hands, leader, trump, r) do
    Enum.reduce(1..5, {[], hands, leader, r}, fn _, {tricks, hands, leader, r} ->
      {plays, hands, r} = play_random_trick(hands, leader, trump, r)
      w = elem(Enum.at(plays, O.trick_winner(Enum.map(plays, &elem(&1, 1)), trump)), 0)
      {tricks ++ [{plays, w}], hands, w, r}
    end)
    |> then(fn {tricks, _hands, _leader, r} -> {tricks, r} end)
  end

  # One trick of random legal plays from `leader`, in play order.
  defp play_random_trick(hands, leader, trump, r) do
    {plays, hands, r} =
      Enum.reduce(0..3, {[], hands, r}, fn k, {plays, hands, r} ->
        seat = rem(leader + k, 4)
        lead = if plays == [], do: nil, else: elem(hd(Enum.reverse(plays)), 1)
        {card, r} = O.pick(O.legal(hands[seat], lead, trump), r)
        {[{seat, card} | plays], Map.update!(hands, seat, &List.delete(&1, card)), r}
      end)

    {Enum.reverse(plays), hands, r}
  end

  defp show_tricks(tricks) do
    Enum.map_join(tricks, " | ", fn {plays, w} ->
      Enum.map_join(plays, " ", fn {s, c} -> "#{s}:#{O.show(c)}" end) <> " -> #{w}"
    end)
  end

  describe "whole games through the analysis engine, in lockstep with the live rules" do
    # The analysis engine keeps the dealer hold until its retrained nets
    # ship; the live game has dropped it.
    @tag skip: "analysis board still has the dealer hold"
    test "400 seeded games: every bid, keep, play, trick, score and game end agree" do
      games = 400

      {failures, {hands, ended}} =
        Enum.reduce(1..games, {[], {0, 0}}, fn g, {fails, {hands, ended}} ->
          r = O.rng(4000 + g)
          {s0, r} = O.uniform(200, r)
          {s1, r} = O.uniform(200, r)
          {dealer, r} = O.uniform(4, r)

          setup = %Setup{
            variant: Variant.get!("team4"),
            seed: g,
            dealer: dealer - 1,
            scores: [s0 - 85, s1 - 85]
          }

          case lockstep(Engine.new(setup), r, [], 0) do
            {:ok, n} ->
              {fails, {hands + n, ended + 1}}

            {:unfinished, n} ->
              {fails, {hands + n, ended}}

            {:error, msg, actions, n} ->
              {[
                 "game #{g}, #{inspect(setup)}\n  #{msg}\n  actions #{inspect(actions, limit: :infinity)}"
                 | fails
               ], {hands + n, ended}}
          end
        end)

      assert hands > 1_500
      assert ended > 250
      assert_none(failures, "whole-game", games)
    end
  end

  describe "the analysis board's heuristic bot" do
    test "300 seeded partnership games: every bid, keep and card it picks is legal" do
      alias Website45sV3.Analysis.Heuristic

      failures =
        Enum.reduce(1..300, [], fn g, fails ->
          setup = %Setup{variant: Variant.get!("team4"), seed: 9000 + g, dealer: rem(g, 4)}

          case heuristic_game(Engine.new(setup), [], 0) do
            :ok -> fails
            {:error, msg} -> ["game #{g}, #{inspect(setup)}: #{msg}" | fails]
          end
        end)

      assert_none(failures, "heuristic", 300)
    end
  end

  defp heuristic_game(_s, _actions, n) when n > 3_000, do: :ok

  defp heuristic_game(s, actions, n) do
    case heuristic_action(s) do
      :done ->
        :ok

      action ->
        case Engine.apply_action(s, action) do
          {:ok, s2} ->
            heuristic_game(s2, [action | actions], n + 1)

          {:error, reason} ->
            {:error,
             "#{reason} for #{inspect(action)} after #{inspect(Enum.reverse(actions), limit: :infinity)}"}
        end
    end
  end

  defp heuristic_action(s) do
    alias Website45sV3.Analysis.Heuristic

    case s.phase do
      :bidding ->
        [seat] = Engine.to_act(s)
        {:bid, seat, Heuristic.bid(Engine.bid_view(s, seat))}

      :discard ->
        seat = hd(Engine.to_act(s))
        {:keep, seat, Heuristic.keep(Engine.keep_view(s, seat))}

      :playing ->
        [seat] = Engine.to_act(s)
        {:play, seat, Heuristic.play(Engine.play_view(s, seat))}

      :hand_over ->
        :next_hand

      :game_over ->
        :done
    end
  end

  # Random bidding sets teams back often, so a game can run long: stop at 40
  # hands (the game-end rules are still exercised by the hundreds that end).
  defp lockstep(_s, _r, _actions, hands) when hands >= 40, do: {:unfinished, hands}

  defp lockstep(%{phase: :bidding} = s, r, actions, hands) do
    [seat] = Engine.to_act(s)
    dealer? = seat == s.dealer
    bagged? = Engine.bagged?(s)
    expected = O.legal_bids(s.high, dealer?)

    engine =
      Enum.map(Engine.legal_bids(s), fn
        {0, nil} -> {0, :pass}
        {v, i} -> {v, O.suit_atom(i)}
      end)

    live = live_bids(s.high, bagged?)

    live_ok =
      if bagged?, do: MapSet.subset?(set(expected), set(live)), else: set(live) == set(expected)

    if set(engine) != set(expected) or not live_ok do
      {:error,
       "seat #{seat} bidding over #{s.high}: rules page #{inspect(expected)}, engine #{inspect(engine)}, live #{inspect(live)}",
       Enum.reverse(actions), hands}
    else
      {coin, r} = O.uniform(100, r)
      {{v, st}, r} = random_bid(expected, coin, r)
      action = {:bid, seat, {v, if(st == :pass, do: nil, else: O.suit_index(st))}}
      step(s, action, r, actions, hands)
    end
  end

  defp lockstep(%{phase: :discard} = s, r, actions, hands) do
    seat = hd(Engine.to_act(s))
    hand = s.hands[seat]
    {k, r} = O.uniform(min(5, length(hand)), r)
    {keep, r} = O.take_random(hand, k, r)
    keep_cards = Enum.map(keep, &O.from_id/1)

    live =
      Rules.validate_discard(Enum.map(keep_cards, &Card.encode/1), Enum.map(hand, &O.from_id/1))

    # Keeping none, or six of the bidder's eight, is refused by both.
    too_many = Enum.take(hand, 6)

    cond do
      not match?({:ok, _}, live) ->
        {:error, "live refused keep #{O.show(keep_cards)}", Enum.reverse(actions), hands}

      length(hand) > 5 and
          (match?({:ok, _}, Engine.apply_action(s, {:keep, seat, too_many})) or
             Rules.validate_discard(
               Enum.map(too_many, &Card.encode(O.from_id(&1))),
               Enum.map(hand, &O.from_id/1)
             ) !=
               :error) ->
        {:error, "a 6-card keep was accepted", Enum.reverse(actions), hands}

      match?({:ok, _}, Engine.apply_action(s, {:keep, seat, []})) or
          Rules.validate_discard([], Enum.map(hand, &O.from_id/1)) != :error ->
        {:error, "an empty keep was accepted", Enum.reverse(actions), hands}

      true ->
        step(s, {:keep, seat, keep}, r, actions, hands)
    end
  end

  defp lockstep(%{phase: :playing} = s, r, actions, hands) do
    [seat] = Engine.to_act(s)
    hand = Enum.map(s.hands[seat], &O.from_id/1)
    trump = O.suit_atom(s.trump)

    lead =
      case s.trick do
        [] -> nil
        [{_, c} | _] -> O.from_id(c)
      end

    expected = set(O.legal(hand, lead, trump))
    engine = s |> Engine.legal_cards(seat) |> Enum.map(&O.from_id/1) |> set()
    live = if lead, do: set(Rules.legal_moves(hand, lead, trump)), else: set(hand)

    cond do
      not play_start_ok?(s) ->
        {:error, "bad draw: hands #{inspect(s.hands)} kept #{inspect(s.kept)}",
         Enum.reverse(actions), hands}

      engine != expected or live != expected ->
        {:error,
         "seat #{seat}, trump #{trump}, led #{inspect(lead && O.show(lead))}, hand #{O.show(hand)}: rules page " <>
           "#{O.show(Enum.sort(MapSet.to_list(expected)))}, engine #{O.show(Enum.sort(MapSet.to_list(engine)))}, " <>
           "live #{O.show(Enum.sort(MapSet.to_list(live)))}", Enum.reverse(actions), hands}

      true ->
        {card, r} = O.pick(MapSet.to_list(expected) |> Enum.sort_by(&O.to_id/1), r)
        step(s, {:play, seat, O.to_id(card)}, r, actions, hands)
    end
  end

  defp lockstep(%{phase: phase} = s, r, actions, hands) when phase in [:hand_over, :game_over] do
    res = s.result
    trump = O.suit_atom(res.trump)

    [b0, b1] =
      case Enum.at(s.history, -2) do
        nil -> s.setup.scores
        prev -> prev.scores
      end

    tricks = hand_tricks(s)
    expected = O.score_hand(tricks, trump, res.bid, res.bidder, {b0, b1})
    live = live_score(tricks, trump, res.bid, res.bidder, {b0, b1})

    engine = %{
      change: List.to_tuple(res.change),
      totals: List.to_tuple(res.scores),
      winner: if(phase == :game_over, do: s.winner, else: nil)
    }

    want = Map.take(expected, [:change, :totals, :winner])

    cond do
      engine != want or live != want ->
        {:error,
         "hand #{res.hand}: trump #{trump}, bid #{res.bid} by #{res.bidder}, before #{inspect({b0, b1})}\n" <>
           "  tricks #{show_tricks(tricks)}\n  rules page #{inspect(want)}\n  engine #{inspect(engine)}\n  live #{inspect(live)}",
         Enum.reverse(actions), hands + 1}

      phase == :game_over ->
        {:ok, hands + 1}

      true ->
        step(s, :next_hand, r, actions, hands + 1)
    end
  end

  # The bids the live rules accept over `high`.
  defp live_bids(high, bagged?) do
    for v <- [0 | O.bid_values()],
        st <- [:pass | O.suits()],
        Rules.valid_bid?(v, st, high, bagged?),
        do: {v, st}
  end

  defp random_bid(expected, coin, r) do
    case expected -- [{0, :pass}] do
      [] -> {{0, :pass}, r}
      bids when coin > 55 or bids == expected -> O.pick(bids, r)
      _ -> {{0, :pass}, r}
    end
  end

  # Before the first card of a hand, the draw left four 5-card hands of 20
  # different cards that hold every kept card and no discarded one.
  defp play_start_ok?(s) do
    s.trick != [] or s.hist != [] or
      (Enum.all?(0..3, &(length(s.hands[&1]) == 5)) and
         length(Enum.uniq(Enum.flat_map(0..3, &s.hands[&1]))) == 20 and
         Enum.all?(0..3, fn p -> s.kept[p] -- s.hands[p] == [] end) and
         Enum.all?(0..3, fn p ->
           Enum.all?(s.discards[p], &(&1 not in Enum.flat_map(0..3, fn q -> s.hands[q] end)))
         end))
  end

  defp step(s, action, r, actions, hands) do
    case Engine.apply_action(s, action) do
      {:ok, s2} ->
        actions = [action | actions]

        case check_trick(s2) do
          :ok -> lockstep(s2, r, actions, hands)
          {:error, msg} -> {:error, msg, Enum.reverse(actions), hands}
        end

      {:error, reason} ->
        {:error, "engine refused #{inspect(action)}: #{reason}", Enum.reverse([action | actions]),
         hands}
    end
  end

  # After the fourth card, the engine's trick winner must match the live
  # rules and the rules page, and lead the next trick.
  defp check_trick(%{last_trick: {trick, winner}, trick: []} = s) do
    trump = O.suit_atom(s.trump)
    cards = Enum.map(trick, &O.from_id(elem(&1, 1)))
    expected = elem(Enum.at(trick, O.trick_winner(cards, trump)), 0)

    entries = for {seat, c} <- Enum.reverse(trick), do: %{player_id: seat, card: O.from_id(c)}
    live = Rules.trick_winner(entries, Rules.suit_led(hd(cards), trump), trump).player_id

    cond do
      winner != expected or live != expected ->
        {:error,
         "trick #{O.show(cards)} trump #{trump}: rules page #{expected}, engine #{winner}, live #{live}"}

      s.phase == :playing and s.leader != winner ->
        {:error, "trick winner #{winner} does not lead next (leader #{s.leader})"}

      true ->
        :ok
    end
  end

  defp check_trick(_s), do: :ok

  defp hand_tricks(s) do
    s.hist
    |> Enum.chunk_every(4)
    |> Enum.map(fn plays ->
      plays = Enum.map(plays, fn {seat, c} -> {seat, O.from_id(c)} end)

      w =
        elem(
          Enum.at(plays, O.trick_winner(Enum.map(plays, &elem(&1, 1)), O.suit_atom(s.trump))),
          0
        )

      {plays, w}
    end)
  end
end
