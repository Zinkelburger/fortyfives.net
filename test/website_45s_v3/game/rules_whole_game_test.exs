Code.require_file("rules_oracle_helper.exs", __DIR__)

defmodule Website45sV3.Game.RulesWholeGameTest do
  @moduledoc """
  Whole games through the real `GameController` process, checked against
  the rules page (`RulesOracle`).

  A driver plays random legal moves for four human seats (and tries an
  illegal one now and then, which must change nothing); bot games play
  themselves with `BotPlayer`. After each game the game's own event log is
  replayed hand by hand: the deal, every bid, the kitty, every keep, the
  draw, every card, every trick winner, every score and the game end.

  Each game is seeded: the driver's choices, the first deal and the game
  process's shuffles (seeded through `:sys.replace_state/2`). Later deals
  also depend on `Deck.new/0`'s suit order, which follows the VM's atom
  table, so a failure prints the failing hand's whole event log (deal,
  bids, kitty, keeps, draw, plays) to replay it from.
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Deck
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.RulesOracle, as: O

  @hand_cap 30

  # The everyday suite plays enough games to meet every rule many times
  # without crowding the tests that run beside it; `RULES_GAMES=4 mix test`
  # plays four times as many.
  @scale String.to_integer(System.get_env("RULES_GAMES", "1"))

  defp run_games(first, count, kind) do
    first..(first + count * @scale - 1)
    |> Task.async_stream(&play_game(&1, kind),
      max_concurrency: 8,
      timeout: 120_000,
      ordered: true
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp report(results, label) do
    failures = for {:fail, msg} <- results, do: msg
    oks = for {:ok, stats} <- results, do: stats
    totals = Enum.reduce(oks, %{}, &Map.merge(&2, &1, fn _k, a, b -> a + b end))

    if @scale > 1,
      do: IO.puts("\n[#{label}] #{inspect(Map.put(totals, :games, length(results)))}")

    assert failures == [],
           "#{length(failures)} of #{length(results)} #{label} games broke a rule. First ones:\n\n" <>
             Enum.map_join(Enum.take(failures, 4), "\n\n", & &1)

    totals
  end

  test "random legal play by four humans keeps every rule and invariant" do
    totals = run_games(1, 40, :human) |> report("human")

    assert totals.hands >= 300 * @scale
    assert totals.games_ended >= 25 * @scale
    assert totals.set_back >= 50 * @scale
    assert totals.thirty_bids >= 12 * @scale
    assert totals.bagged >= 12 * @scale
    assert totals.holds >= 12 * @scale
    assert totals.illegal_refused >= 500 * @scale
    # Both teams reaching 120 in one hand is about one game in eighty.
    if @scale >= 4, do: assert(totals.both_crossed >= 1)
  end

  test "bots alone finish every game without stalling and every bot move is legal" do
    totals = run_games(1001, 30, :bot) |> report("bot")

    assert totals.hands >= 110 * @scale
    assert totals.games_ended >= 25 * @scale
  end

  ## One game

  defp play_game(seed, kind) do
    r = O.rng(seed)
    {preset, r} = preset_scores(r)
    # Fixed ids: a game's ids are part of its seed (they key its maps).
    tag = "#{kind}#{seed}"
    players = players(kind, tag)
    ids = Enum.map(players, &elem(&1, 1))
    # Not linked: a failing driver must not make the game exit through
    # terminate/2 (which writes the game log to the database).
    {:ok, pid} = GenServer.start(GameController, {"rules_game_#{tag}", players})

    try do
      :sys.replace_state(pid, &seed_game(&1, seed, preset))
      # Any message makes the game re-arm the turn timer cancelled above.
      send(pid, :rearm_timers)

      with {:ok, state, stats} <- run_game(kind, pid, ids, r),
           {:ok, log_stats} <- verify_log(state, preset) do
        {:ok, Map.merge(stats, log_stats)}
      else
        {:fail, msg} ->
          {:fail, "seed #{seed} (#{kind}), start scores #{inspect(preset)}: #{msg}"}
      end
    after
      Process.exit(pid, :kill)
    end
  end

  defp players(:human, tag), do: for(i <- 0..3, do: {"H#{i}", "rules_h#{i}_#{tag}"})
  defp players(:bot, tag), do: for(i <- 0..3, do: {"Bot#{i}", "bot_#{i}_#{tag}"})

  defp run_game(:human, pid, ids, r), do: drive(pid, ids, r, %{illegal_refused: 0}, 0)
  defp run_game(:bot, pid, _ids, _r), do: watch(pid, -1, System.monotonic_time(:millisecond))

  # The game is over, or has reached the hand cap.
  defp finished?(state) do
    state.phase == :final_scoring or
      (length(state.team_1_history) >= @hand_cap and state.phase == :bidding)
  end

  # A third of games start near 120 so that games end (and both teams
  # cross together) often; the rest start anywhere, negatives included.
  defp preset_scores(r) do
    {coin, r} = O.uniform(3, r)
    {a, r} = O.uniform(40, r)
    {b, r} = O.uniform(40, r)

    case coin do
      1 -> {{80 + a - 1, 80 + b - 1}, r}
      2 -> {{0, 0}, r}
      3 -> {{a * 5 - 100, b * 5 - 100}, r}
    end
  end

  # Runs inside the game process: seed its shuffle, deal hand 1 again from
  # the seeded deck exactly as the game deals, and set the start scores.
  # Bidding starts over too, in case a bot's first timer beat this call.
  defp seed_game(%{phase: :bidding} = state, seed, {s1, s2}) do
    :rand.seed(:exsss, {seed, 45, 4545})
    if state.turn_timer, do: Process.cancel_timer(state.turn_timer.ref)

    # Not Deck.new/0: its suit order comes from Map.keys/1 on atom keys,
    # which follows the VM's atom table and so varies between test runs.
    deck = Deck.shuffle(%Deck{cards: O.deck()})

    {hands, rest} =
      Enum.reduce(state.player_ids, {%{}, deck.cards}, fn id, {hands, cards} ->
        {Map.put(hands, id, Enum.reverse(Enum.take(cards, 5))), Enum.drop(cards, 5)}
      end)

    dealer = rem(seed, 4)

    state = %{
      state
      | hands: hands,
        deck: %Deck{cards: rest},
        dealing_player_id: Enum.at(state.player_ids, dealer),
        current_player_id: Enum.at(state.player_ids, rem(dealer + 1, 4)),
        team_scores: %{team1: s1, team2: s2},
        turn_timer: nil,
        winning_bid: {0, nil, nil},
        bids: %{},
        bids_placed: 0,
        bagged: false,
        actions: [],
        events: Enum.reject(state.events, &(&1["e"] in ["deal", "bid"]))
    }

    GameEvents.log(state, "deal", %{hand: 1, dealer: dealer, hands: GameEvents.hands(state)})
  end

  ## Bot games: wait, failing on a stall.

  defp watch(pid, last_len, since) do
    state = GameController.get_game_state(pid)
    now = System.monotonic_time(:millisecond)

    cond do
      finished?(state) ->
        {:ok, state, %{}}

      length(state.events) != last_len ->
        Process.sleep(5)
        watch(pid, length(state.events), now)

      now - since > 3_000 ->
        {:fail,
         "stalled for 3s in #{state.phase}, current #{inspect(state.current_player_id)}, " <>
           "hands #{inspect(Map.new(state.hands, fn {k, v} -> {k, O.show(v)} end))}, " <>
           "legal #{inspect(Map.new(state.legal_moves, fn {k, v} -> {k, O.show(v)} end))}, " <>
           "last events #{inspect(Enum.take(state.events, 6))}"}

      true ->
        Process.sleep(5)
        watch(pid, last_len, since)
    end
  end

  ## Human games: the driver.

  defp drive(_pid, _ids, _r, _stats, steps) when steps > 40_000,
    do: {:fail, "driver ran out of steps"}

  defp drive(pid, ids, r, stats, steps) do
    state = GameController.get_game_state(pid)

    with :ok <- check_cards(state) do
      if finished?(state),
        do: {:ok, state, stats},
        else: drive_move(pid, ids, state, r, stats, steps)
    end
  end

  defp drive_move(pid, ids, state, r, stats, steps) do
    case move(pid, ids, state, r) do
      {:moved, r, refused} ->
        drive(pid, ids, r, Map.update!(stats, :illegal_refused, &(&1 + refused)), steps + 1)

      :wait ->
        Process.sleep(1)
        drive(pid, ids, r, stats, steps + 1)

      {:fail, msg} ->
        {:fail, msg}
    end
  end

  defp seat(ids, id), do: Enum.find_index(ids, &(&1 == id))

  defp fingerprint(s) do
    {s.phase, s.current_player_id, s.winning_bid, s.bids_placed, s.bagged, s.hands,
     s.played_cards, s.received_discards_from, s.team_scores, s.discard_pile, length(s.events)}
  end

  # Sends each illegal message in `bad` and checks the game ignored it.
  defp refuse_all(pid, state, bad) do
    Enum.reduce_while(bad, {:ok, 0}, fn msg, {:ok, n} ->
      send(pid, msg)
      after_state = GameController.get_game_state(pid)

      if fingerprint(after_state) == fingerprint(state),
        do: {:cont, {:ok, n + 1}},
        else: {:halt, {:fail, "the game accepted an illegal #{inspect(msg)} in #{state.phase}"}}
    end)
  end

  defp move(pid, ids, %{phase: :bidding, current_player_id: p} = state, r) when p != nil do
    {high, _, _} = state.winning_bid
    dealer? = p == state.dealing_player_id
    legal = O.legal_bids(high, dealer?)

    # Illegal bids, plus a legal bid out of turn.
    {bad, r} = O.take_random(illegal_bids(state, legal), 2, r)
    other = Enum.at(ids, rem(seat(ids, p) + 1, 4))

    bad =
      Enum.map(bad, fn {v, s} -> {:player_bid, p, v, s} end) ++
        [{:player_bid, other, "30", :hearts}]

    {coin, r} = O.uniform(100, r)
    {{v, s}, r} = random_bid(legal, coin, r)

    with {:ok, refused} <- refuse_all(pid, state, bad) do
      send(pid, {:player_bid, p, Integer.to_string(v), s})
      after_state = GameController.get_game_state(pid)

      if after_state.bids_placed == state.bids_placed + 1 or after_state.phase != :bidding,
        do: {:moved, r, refused},
        else: {:fail, "legal bid #{v} #{s} by seat #{seat(ids, p)} over #{high} was refused"}
    end
  end

  defp move(pid, ids, %{phase: :discard} = state, r) do
    case ids -- state.received_discards_from do
      [] -> :wait
      pending -> keep_move(pid, ids, state, pending, r)
    end
  end

  defp move(pid, ids, %{phase: :playing, current_player_id: p} = state, r) when p != nil do
    hand = state.hands[p]
    trump = state.trump

    lead =
      case Enum.reverse(state.played_cards) do
        [] -> nil
        [%{card: c} | _] -> c
      end

    expected = O.legal(hand, lead, trump)
    live = Map.get(state.legal_moves, p, hand)

    if MapSet.new(live) != MapSet.new(expected) do
      {:fail,
       "seat #{seat(ids, p)}, trump #{trump}, led #{lead && O.show(lead)}, hand #{O.show(hand)}: " <>
         "rules page allows #{O.show(expected)}, the game #{O.show(live)}"}
    else
      play_move(pid, ids, state, p, expected, r)
    end
  end

  defp move(_pid, _ids, _state, _r), do: :wait

  # The bids to try that the rules refuse (a bagged dealer bidding over 15
  # is in rules_page_test.exs).
  defp illegal_bids(state, legal) do
    candidates =
      for v <- ["0", "10", "15", "17", "20", "25", "30", "35"],
          s <- [:pass | O.suits()],
          do: {v, s}

    Enum.reject(candidates, fn {v, s} ->
      {String.to_integer(v), s} in legal or
        (state.bagged and s != :pass and v in ["20", "25", "30"])
    end)
  end

  defp random_bid(legal, coin, r) do
    case legal -- [{0, :pass}] do
      [] -> {{0, :pass}, r}
      bids when coin > 60 or bids == legal -> O.pick(bids, r)
      _ -> {{0, :pass}, r}
    end
  end

  # A random keep by a player still to keep, after illegal keeps.
  defp keep_move(pid, ids, state, pending, r) do
    {p, r} = O.pick(pending, r)
    hand = state.hands[p]
    {k, r} = O.uniform(min(5, length(hand)), r)
    {keep, r} = O.take_random(hand, k, r)
    not_mine = Enum.find(O.deck(), &(&1 not in hand))

    bad =
      [
        {:confirm_discard, p, []},
        {:confirm_discard, p, [Card.encode(not_mine)]},
        {:confirm_discard, p, ["99_hearts"]}
      ] ++
        if(length(hand) > 5,
          do: [{:confirm_discard, p, Enum.map(Enum.take(hand, 6), &Card.encode/1)}],
          else: []
        )

    # A second keep from a player who already kept is in
    # rules_page_test.exs.

    with {:ok, refused} <- refuse_all(pid, state, bad) do
      send(pid, {:confirm_discard, p, Enum.map(keep, &Card.encode/1)})
      after_state = GameController.get_game_state(pid)

      if p in after_state.received_discards_from or after_state.phase != :discard,
        do: {:moved, r, refused},
        else: {:fail, "keep #{O.show(keep)} by #{seat(ids, p)} from #{O.show(hand)} was refused"}
    end
  end

  # A random legal card by the player to play, after illegal plays.
  defp play_move(pid, ids, state, p, expected, r) do
    hand = state.hands[p]
    not_mine = Enum.find(O.deck(), &(&1 not in hand))
    other = Enum.at(ids, rem(seat(ids, p) + 1, 4))

    bad =
      Enum.map(Enum.take(hand -- expected, 1), &{:play_card, p, &1}) ++
        [{:play_card, p, not_mine}] ++
        Enum.map(Enum.take(state.hands[other], 1), &{:play_card, other, &1})

    {card, r} = O.pick(Enum.sort_by(expected, &O.to_id/1), r)

    with {:ok, refused} <- refuse_all(pid, state, bad) do
      send(pid, {:play_card, p, card})
      after_state = GameController.get_game_state(pid)

      if card in Map.get(after_state.hands, p, []),
        do: {:fail, "legal play #{O.show(card)} by seat #{seat(ids, p)} was refused"},
        else: {:moved, r, refused}
    end
  end

  # Every card is in exactly one place: a hand, the undealt deck, the
  # discards, or played this hand.
  defp check_cards(%{phase: phase} = state) when phase in [:bidding, :discard, :playing] do
    played =
      state.events
      |> Enum.take_while(&(&1["e"] not in ["play_start", "deal"]))
      |> Enum.filter(&(&1["e"] == "play"))
      |> Enum.map(&parse(&1["c"]))

    played = if phase == :playing, do: played, else: []

    all =
      Enum.concat([
        Enum.flat_map(Map.values(state.hands), & &1),
        state.deck.cards,
        state.discard_pile,
        played
      ])

    if length(all) == 52 and MapSet.new(all) == MapSet.new(O.deck()) do
      :ok
    else
      dupes =
        all |> Enum.frequencies() |> Enum.filter(fn {_, n} -> n > 1 end) |> Enum.map(&elem(&1, 0))

      missing = O.deck() -- all

      {:fail,
       "card accounting broken in #{phase}: #{length(all)} cards, duplicated #{O.show(dupes)}, " <>
         "missing #{O.show(missing)}"}
    end
  end

  defp check_cards(_state), do: :ok

  defp parse(string) do
    {:ok, card} = Card.parse(string)
    card
  end

  ## Replaying the game's event log against the rules page.

  defp verify_log(state, preset) do
    with {:ok, totals, _dealer, win, stats} <- replay_hands(scored_hands(state), preset) do
      check_game_end(state, totals, win, stats)
    end
  end

  # The game's events in order, split into hands at each deal, keeping the
  # hands that were scored.
  defp scored_hands(state) do
    state.events
    |> Enum.reverse()
    |> Enum.chunk_while(
      [],
      fn
        %{"e" => "deal"} = e, [] -> {:cont, [e]}
        %{"e" => "deal"} = e, acc -> {:cont, Enum.reverse(acc), [e]}
        e, acc -> {:cont, [e | acc]}
      end,
      fn acc -> {:cont, Enum.reverse(acc), []} end
    )
    |> Enum.filter(fn hand -> Enum.any?(hand, &(&1["e"] == "score")) end)
  end

  defp replay_hands(hands, preset) do
    stats = %{
      hands: 0,
      games_ended: 0,
      both_crossed: 0,
      set_back: 0,
      thirty_bids: 0,
      bagged: 0,
      holds: 0,
      no_trump_played: 0
    }

    Enum.reduce_while(hands, {:ok, preset, nil, nil, stats}, &replay_hand/2)
  end

  defp replay_hand(events, {:ok, totals, prev_dealer, prev_win, stats}) do
    if prev_win != nil do
      {:halt, {:fail, "a hand was dealt after the game was won"}}
    else
      case verify_hand(events, totals, prev_dealer) do
        {:ok, totals, dealer, win, hand_stats} ->
          {:cont,
           {:ok, totals, dealer, win, Map.merge(stats, hand_stats, fn _, a, b -> a + b end)}}

        {:fail, msg} ->
          hand_no = hd(events)["hand"]

          {:halt,
           {:fail, "hand #{hand_no}: #{msg}\n  events #{inspect(events, limit: :infinity)}"}}
      end
    end
  end

  # The game's own scores, winner and phase match the replayed log.
  defp check_game_end(state, {t1, t2}, win, stats) do
    team = %{nil => nil, 0 => :team1, 1 => :team2}[win]

    cond do
      state.team_scores != %{team1: t1, team2: t2} ->
        {:fail,
         "final scores #{inspect(state.team_scores)} but the log adds up to #{inspect({t1, t2})}"}

      win != nil and (state.phase != :final_scoring or state.winning_team != team) ->
        {:fail,
         "team #{team} reached 120 but the game is in #{state.phase}, winner #{inspect(state.winning_team)}"}

      win == nil and state.phase == :final_scoring ->
        {:fail, "game ended at #{inspect({t1, t2})} with no team at 120"}

      true ->
        {:ok, %{stats | games_ended: if(win, do: 1, else: 0)}}
    end
  end

  defp verify_hand([%{"e" => "deal"} = deal | rest], totals, prev_dealer) do
    dealt =
      deal["hands"]
      |> Enum.map(fn h -> Enum.map(h, &parse/1) end)
      |> Enum.with_index()
      |> Map.new(fn {h, i} -> {i, h} end)

    dealer = deal["dealer"]
    by = fn type -> Enum.filter(rest, &(&1["e"] == type)) end

    with :ok <-
           check(
             Enum.all?(dealt, fn {_, h} -> length(h) == 5 end),
             "a hand was not dealt 5 cards"
           ),
         :ok <-
           check(
             length(Enum.uniq(Enum.concat(Map.values(dealt)))) == 20,
             "duplicate cards in the deal"
           ),
         :ok <-
           check(
             prev_dealer == nil or dealer == rem(prev_dealer + 1, 4),
             "dealer #{dealer} after #{prev_dealer}"
           ),
         {:ok, bid, bidder, trump, bstats} <- verify_bids(by.("bid"), dealer),
         {:ok, hands} <- verify_kitty(by.("kitty"), dealt, bid, bidder, trump),
         {:ok, kept} <- verify_keeps(by.("discard"), hands),
         {:ok, play_hands} <- verify_draw(by.("play_start"), kept, hands),
         {:ok, tricks} <-
           verify_tricks(
             Enum.filter(rest, &(&1["e"] in ["play", "trick"])),
             play_hands,
             bidder,
             trump
           ),
         {:ok, totals, win, sstats} <-
           verify_score(by.("score"), tricks, trump, bid, bidder, totals) do
      {:ok, totals, dealer, win, Map.merge(bstats, sstats) |> Map.put(:hands, 1)}
    end
  end

  defp check(true, _msg), do: :ok
  defp check(false, msg), do: {:fail, msg}

  defp verify_bids(bids, dealer) do
    seats = Enum.map(bids, & &1["p"])
    order = for k <- 1..4, do: rem(dealer + k, 4)

    if seats != order do
      {:fail, "bids came from seats #{inspect(seats)}, expected #{inspect(order)}"}
    else
      Enum.reduce_while(
        bids,
        {:ok, 0, nil, nil, %{bagged: 0, holds: 0, thirty_bids: 0}},
        &verify_bid(&1, &2, dealer)
      )
    end
  end

  defp verify_bid(b, {:ok, high, who, suit, st}, dealer) do
    dealer? = b["p"] == dealer
    bid = {b["v"], b["s"]}

    cond do
      bid not in O.legal_bids(high, dealer?) ->
        {:halt,
         {:fail,
          "seat #{b["p"]} bid #{inspect(bid)} over #{high} (dealer #{dealer?}); allowed #{inspect(O.legal_bids(high, dealer?))}"}}

      b["v"] == 0 ->
        {:cont, {:ok, high, who, suit, st}}

      true ->
        {:cont, {:ok, b["v"], b["p"], b["s"], count_bid(st, b["v"], dealer?, high)}}
    end
  end

  defp count_bid(st, v, dealer?, high) do
    %{
      st
      | bagged: st.bagged + if(dealer? and high == 0, do: 1, else: 0),
        holds: st.holds + if(dealer? and v == high, do: 1, else: 0),
        thirty_bids: st.thirty_bids + if(v == 30, do: 1, else: 0)
    }
  end

  defp verify_kitty([k], dealt, bid, bidder, trump) do
    kitty = Enum.map(k["c"], &parse/1)

    cond do
      {k["p"], k["v"], k["s"]} != {bidder, bid, trump} ->
        {:fail,
         "kitty went to #{inspect({k["p"], k["v"], k["s"]})}, bid won by #{inspect({bidder, bid, trump})}"}

      length(Enum.uniq(kitty)) != 3 or Enum.any?(kitty, &(&1 in Enum.concat(Map.values(dealt)))) ->
        {:fail, "bad kitty #{O.show(kitty)}"}

      true ->
        {:ok, Map.update!(dealt, bidder, &(&1 ++ kitty))}
    end
  end

  defp verify_kitty(ks, _, _, _, _), do: {:fail, "#{length(ks)} kitty events"}

  defp verify_keeps(discards, hands) do
    kept = Map.new(discards, fn d -> {d["p"], Enum.map(d["keep"], &parse/1)} end)

    cond do
      Enum.sort(Map.keys(kept)) != [0, 1, 2, 3] or length(discards) != 4 ->
        {:fail, "keeps from #{inspect(Enum.map(discards, & &1["p"]))}"}

      Enum.any?(kept, fn {p, k} ->
        k -- hands[p] != [] or length(k) not in 1..5 or length(Enum.uniq(k)) != length(k)
      end) ->
        {:fail, "an illegal keep #{inspect(Map.new(kept, fn {p, k} -> {p, O.show(k)} end))}"}

      true ->
        {:ok, kept}
    end
  end

  defp verify_draw([ps], kept, hands) do
    play_hands =
      ps["hands"]
      |> Enum.map(fn h -> Enum.map(h, &parse/1) end)
      |> Enum.with_index()
      |> Map.new(fn {h, i} -> {i, h} end)

    seen = Enum.concat(Map.values(hands))
    drawn = Enum.flat_map(0..3, fn p -> play_hands[p] -- kept[p] end)

    cond do
      Enum.any?(0..3, &(length(play_hands[&1]) != 5)) ->
        {:fail, "a hand is not 5 cards after the draw"}

      Enum.any?(0..3, &(kept[&1] -- play_hands[&1] != [])) ->
        {:fail, "a kept card vanished in the draw"}

      Enum.any?(drawn, &(&1 in seen)) ->
        {:fail, "a dealt, kitty or discarded card was drawn again"}

      length(Enum.uniq(drawn)) != length(drawn) ->
        {:fail, "a card was drawn twice"}

      true ->
        {:ok, play_hands}
    end
  end

  defp verify_draw(ps, _, _), do: {:fail, "#{length(ps)} play_start events"}

  defp verify_tricks(events, hands, bidder, trump) do
    plays = Enum.filter(events, &(&1["e"] == "play"))
    tricks = Enum.filter(events, &(&1["e"] == "trick"))

    if length(plays) != 20 or length(tricks) != 5 or
         Enum.map(Enum.chunk_every(events, 5), fn ch -> Enum.map(ch, & &1["e"]) end) !=
           List.duplicate(~w(play play play play trick), 5) do
      {:fail,
       "#{length(plays)} plays and #{length(tricks)} tricks, out of order: #{inspect(Enum.map(events, & &1["e"]))}"}
    else
      events
      |> Enum.chunk_every(5)
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, hands, bidder, []}, fn {chunk, n}, {:ok, hands, leader, acc} ->
        [t | ps] = Enum.reverse(chunk)
        ps = Enum.reverse(ps)
        verify_trick(ps, t, n, hands, leader, trump, acc)
      end)
      |> case do
        {:ok, _hands, _leader, acc} -> {:ok, Enum.reverse(acc)}
        other -> other
      end
    end
  end

  defp verify_trick(ps, t, n, hands, leader, trump, acc) do
    result =
      ps
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, hands, nil, []}, fn {p, k}, {:ok, hands, lead, plays} ->
        seat = p["p"]
        card = parse(p["c"])

        cond do
          seat != rem(leader + k, 4) ->
            {:halt, {:fail, "trick #{n}: seat #{seat} played out of turn (leader #{leader})"}}

          card not in hands[seat] ->
            {:halt,
             {:fail,
              "trick #{n}: seat #{seat} played #{O.show(card)}, not in #{O.show(hands[seat])}"}}

          card not in O.legal(hands[seat], lead, trump) ->
            {:halt,
             {:fail,
              "trick #{n}: seat #{seat} played #{O.show(card)} from #{O.show(hands[seat])} on #{lead && O.show(lead)}, trump #{trump}; " <>
                "rules page allows #{O.show(O.legal(hands[seat], lead, trump))}"}}

          true ->
            {:cont,
             {:ok, Map.update!(hands, seat, &List.delete(&1, card)), lead || card,
              plays ++ [{seat, card}]}}
        end
      end)

    with {:ok, hands, _lead, plays} <- result do
      w = elem(Enum.at(plays, O.trick_winner(Enum.map(plays, &elem(&1, 1)), trump)), 0)
      wcard = plays |> Enum.find(&(elem(&1, 0) == w)) |> elem(1)

      if {t["n"], t["w"], t["c"]} == {n, w, Card.encode(wcard)} do
        {:cont, {:ok, hands, w, [{plays, w} | acc]}}
      else
        {:halt,
         {:fail,
          "trick #{n} #{Enum.map_join(plays, " ", fn {s, c} -> "#{s}:#{O.show(c)}" end)} trump #{trump}: " <>
            "game says #{inspect({t["n"], t["w"], t["c"]})}, rules page #{inspect({n, w, Card.encode(wcard)})}"}}
      end
    end
  end

  defp verify_score([sc], tricks, trump, bid, bidder, totals) do
    e = O.score_hand(tricks, trump, bid, bidder, totals)
    win = %{nil => nil, 0 => :team1, 1 => :team2}[e.winner]
    {p0, p1} = e.points
    want = {elem(e.change, 0), elem(e.change, 1), elem(e.totals, 0), elem(e.totals, 1), win}
    got = {sc["d1"], sc["d2"], sc["t1"], sc["t2"], sc["win"]}

    cond do
      p0 + p1 != if(e.trump_played?, do: 30, else: 25) ->
        {:fail, "round points #{inspect(e.points)} do not add up"}

      got != want ->
        {:fail,
         "score: bid #{bid} by seat #{bidder}, trump #{trump}, before #{inspect(totals)}, round points #{inspect(e.points)}: " <>
           "game #{inspect(got)}, rules page #{inspect(want)}"}

      true ->
        {a, b} = e.totals

        {:ok, e.totals, e.winner,
         %{
           set_back: if(e.made?, do: 0, else: 1),
           both_crossed: if(a >= 120 and b >= 120, do: 1, else: 0),
           no_trump_played: if(e.trump_played?, do: 0, else: 1)
         }}
    end
  end

  defp verify_score(s, _, _, _, _, _), do: {:fail, "#{length(s)} score events"}
end
