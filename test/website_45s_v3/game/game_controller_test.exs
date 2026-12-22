defmodule Website45sV3.Game.GameControllerTest do
  defmodule Labels do
    @moduledoc false
    # A log handler that sends each "Game X starting" line and its game= label.
    def log(%{msg: {:string, text}, meta: meta}, %{config: %{test: test}}) do
      text = IO.chardata_to_string(text)
      if text =~ "starting from the", do: send(test, {:starting, text, meta[:game]})
    end

    def log(_event, _config), do: :ok
  end

  use ExUnit.Case

  alias Ecto.Adapters.SQL.Sandbox
  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.FinishedGame
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.Rules

  @humans [
    {"Alice", "human_1"},
    {"Bob", "human_2"},
    {"Carol", "human_3"},
    {"Dave", "human_4"}
  ]

  setup_all do
    Application.ensure_all_started(:phoenix_pubsub)

    maybe_start_supervised(
      {Registry, keys: :unique, name: Website45sV3.Registry},
      Website45sV3.Registry
    )

    maybe_start_supervised({Phoenix.PubSub, name: Website45sV3.PubSub}, Website45sV3.PubSub)
    :ok
  end

  defp maybe_start_supervised(spec, name) do
    if Process.whereis(name) do
      :ok
    else
      start_supervised!(spec)
    end
  end

  defp unique_game_name do
    "test_game_" <> Integer.to_string(System.unique_integer([:positive]))
  end

  defp stop_game(pid) do
    if Process.alive?(pid) do
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end
  end

  defp start_test_game(players) do
    game_name = unique_game_name()
    {:ok, pid} = GameController.start_link({game_name, players})
    on_exit(fn -> stop_game(pid) end)
    pid
  end

  defp unique_players do
    unique = System.unique_integer([:positive])
    for n <- 1..4, do: {"Player#{n}", "abandon_h#{n}_#{unique}"}
  end

  test "a deleted account's seat is renamed in a game still being played" do
    players = unique_players()
    pid = start_test_game(players)
    [{_, first} | _] = players

    send(pid, {:rename, "Player1", "Deleted player"})
    send(pid, {:rename, "Nobody", "Deleted player"})

    map = GameController.get_game_state(pid).player_map
    assert map[first] == "Deleted player"

    assert map |> Map.values() |> Enum.sort() == [
             "Deleted player",
             "Player2",
             "Player3",
             "Player4"
           ]
  end

  test "start_game tracks permanent bots separately from autoplay players" do
    pid =
      start_test_game([
        {"Bot1", "bot_1"},
        {"Alice", "human_1"},
        {"Bob", "human_2"},
        {"Carol", "human_3"}
      ])

    state = GameController.get_game_state(pid)

    assert state.seat_bots == MapSet.new(["bot_1"])
    assert state.auto_play_players == MapSet.new()
    assert state.all_bot_controlled_timer_ref == nil
  end

  test "all-bot games arm the all-bot-controlled timeout immediately" do
    pid =
      start_test_game([
        {"Bot1", "bot_1"},
        {"Bot2", "bot_2"},
        {"Bot3", "bot_3"},
        {"Bot4", "bot_4"}
      ])

    state = GameController.get_game_state(pid)

    assert state.seat_bots == MapSet.new(["bot_1", "bot_2", "bot_3", "bot_4"])
    assert state.auto_play_players == MapSet.new()
    assert state.all_bot_controlled_timer_ref != nil
  end

  test "teams follow the queue join order" do
    pid = start_test_game(@humans)
    state = GameController.get_game_state(pid)

    # 1st & 3rd joined vs 2nd & 4th joined
    assert state.player_ids == ["human_1", "human_2", "human_3", "human_4"]
  end

  test "refuses to start with duplicated players" do
    players = [
      {"Alice", "human_1"},
      {"Alice again", "human_1"},
      {"Bob", "human_2"},
      {"Carol", "human_3"}
    ]

    Process.flag(:trap_exit, true)

    assert {:error, {:invalid_players, _}} =
             GameController.start_link({unique_game_name(), players})
  end

  test "malformed discard payloads are ignored instead of crashing the game" do
    pid = start_test_game(@humans)
    drive_bidding!(pid)

    state = GameController.get_game_state(pid)
    assert state.phase == :discard
    [player | _] = state.player_ids

    send(pid, {:confirm_discard, player, ["garbage"]})
    send(pid, {:confirm_discard, player, ["5_hearts_oops", 123]})
    send(pid, {:confirm_discard, player, "not-a-list"})
    send(pid, {:confirm_discard, player, [nil]})
    send(pid, {:confirm_discard, player, [String.duplicate("9", 1_600_000) <> "_hearts"]})

    # a synchronous call proves the process handled the messages and survived
    state = GameController.get_game_state(pid)
    assert Process.alive?(pid)
    assert state.phase == :discard
    assert state.received_discards_from == []
  end

  test "a seat discards once per hand" do
    pid = start_test_game(@humans)
    drive_bidding!(pid)

    [player | _] = GameController.get_game_state(pid).player_ids
    hand = Enum.map(GameController.get_game_state(pid).hands[player], &Card.encode/1)

    # The bot discards for the seat as the clock runs out; the player's own
    # Confirm crosses it.
    send(pid, {:confirm_discard, player, Enum.take(hand, 3), :bot})
    send(pid, {:confirm_discard, player, Enum.take(hand, 2)})

    assert length(GameController.get_game_state(pid).hands[player]) == 3
  end

  test "a card the player does not hold is rejected" do
    pid = start_test_game(@humans)
    drive_bidding!(pid)
    drive_discards!(pid)

    state = GameController.get_game_state(pid)
    assert state.phase == :playing
    current = state.current_player_id

    not_in_hand =
      all_cards()
      |> Enum.find(fn card -> card not in state.hands[current] end)

    send(pid, {:play_card, current, not_in_hand})
    send(pid, {:play_card, current, "10_hearts"})

    state = GameController.get_game_state(pid)
    assert state.played_cards == []
    assert state.current_player_id == current
  end

  test "a full game can be played to completion" do
    pid = start_test_game(@humans)

    final_state = drive_until_final_scoring!(pid)

    assert final_state.phase == :final_scoring

    assert final_state.team_scores.team1 >= 120 or
             final_state.team_scores.team2 >= 120

    rounds = length(final_state.team_1_history)
    assert rounds >= 1
    assert length(final_state.team_2_history) == rounds

    assert Enum.any?(final_state.actions, &String.contains?(&1, "won the game!"))
    assert Process.alive?(pid)

    # The event log followed the whole game and persists as readable JSON.
    kinds = final_state.events |> Enum.map(& &1["e"]) |> Enum.uniq()

    for kind <- ~w(deal bid kitty discard play_start play trick score) do
      assert kind in kinds, "no #{kind} event logged"
    end

    attrs = GameEvents.finalize(final_state, :normal)
    assert attrs.ended == "finished"
    assert final_state.winning_team in [:team1, :team2]
    assert attrs.winner == Atom.to_string(final_state.winning_team)
    assert Enum.any?(final_state.actions, &String.contains?(&1, "won the game!"))
    assert attrs.hands == rounds
    assert attrs.human_count == 4
    assert {:ok, %{"events" => events}} = GameEvents.decode(attrs.events)
    assert length(events) == attrs.event_count
    assert Enum.all?(events, &is_integer(&1["t"]))
  end

  describe "bidding" do
    test "the dealer cannot match the high bid, and takes it by raising" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      dealer = state.dealing_player_id
      [first, second, third] = bidders_before_dealer(state)

      bid!(pid, first, "20", :hearts)
      bid!(pid, second, "0", :pass)
      bid!(pid, third, "0", :pass)

      send(pid, {:player_bid, dealer, "20", :clubs})

      state = GameController.get_game_state(pid)
      assert state.phase == :bidding
      assert state.current_player_id == dealer
      assert state.winning_bid == {20, first, :hearts}

      bid!(pid, dealer, "25", :clubs)

      state = GameController.get_game_state(pid)
      assert state.phase == :discard
      assert state.winning_bid == {25, dealer, :clubs}
      assert state.trump == :clubs
      # the dealer received the kitty
      assert length(state.hands[dealer]) == 8
    end

    test "the four bids stay on the table, nobody's turn, before the keep" do
      override_timings(bid_display: 60_000)
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      dealer = state.dealing_player_id
      [first, second, third] = bidders_before_dealer(state)

      bid!(pid, first, "15", :hearts)
      bid!(pid, second, "0", :pass)
      bid!(pid, third, "20", :spades)
      bid!(pid, dealer, "0", :pass)

      state = GameController.get_game_state(pid)
      assert state.phase == :bidding
      assert state.current_player_id == nil
      assert state.bids[dealer] == {0, :pass}
      assert state.winning_bid == {20, third, :spades}

      # A late move does nothing while the bids are shown.
      send(pid, {:player_bid, first, "25", :hearts})
      assert GameController.get_game_state(pid).winning_bid == {20, third, :spades}

      send(pid, :end_bidding)
      state = GameController.get_game_state(pid)
      assert state.phase == :discard
      assert state.trump == :spades
      assert length(state.hands[third]) == 8
    end

    test "a player who is not the dealer cannot match the high bid either" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      [first, second, _third] = bidders_before_dealer(state)

      bid!(pid, first, "20", :hearts)
      send(pid, {:player_bid, second, "20", :clubs})

      state = GameController.get_game_state(pid)
      assert state.current_player_id == second
      assert state.winning_bid == {20, first, :hearts}
      assert state.bids_placed == 1
    end

    test "the phase turns on the number of bids, not the log" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      [first, second, third] = bidders_before_dealer(state)

      bid!(pid, first, "0", :pass)
      bid!(pid, second, "0", :pass)
      bid!(pid, third, "0", :pass)

      state = GameController.get_game_state(pid)
      assert state.bids_placed == 3
      assert state.bagged
      assert state.phase == :bidding

      # A bagged dealer cannot pass.
      send(pid, {:player_bid, state.dealing_player_id, "0", :pass})
      state = GameController.get_game_state(pid)
      assert state.phase == :bidding

      bid!(pid, state.dealing_player_id, "15", :spades)
      state = GameController.get_game_state(pid)
      assert state.phase == :discard
      assert state.bids_placed == 4
    end
  end

  describe "per-seat views" do
    test "a player's view holds only their own hand" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)

      assert {:ok, view} = GameController.get_player_view(pid, "human_2")

      assert view.hand == state.hands["human_2"]
      assert view.hand_counts == %{"human_1" => 5, "human_2" => 5, "human_3" => 5, "human_4" => 5}
      assert view.phase == :bidding
      assert view.dealing_player_id == state.dealing_player_id
      refute view.auto_playing

      for secret <- [:hands, :deck, :discard_pile, :turn_timer, :discard_timers, :pause] do
        refute Map.has_key?(view, secret), "#{secret} leaked into the player view"
      end
    end

    test "a page is sent the current view when the game first sees it" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      watcher = Enum.find(state.player_ids, &(&1 != state.current_player_id))
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{watcher}")

      # The page fetched its first view before this bid, and the game hears
      # of the page only after it.
      bid!(pid, state.current_player_id, "15", :hearts)
      refute_received {:update_state, _}
      join_presence(pid, [watcher])

      # Only the number is said: the suit stays the bidder's until they win.
      assert_receive {:update_state, %{winning_bid: {15, _, nil}}}
    end

    test "a bid's suit is the bidder's alone until the bidding is won" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      dealer = state.dealing_player_id
      [first, second, third] = bidders_before_dealer(state)

      bid!(pid, first, "15", :hearts)
      bid!(pid, second, "20", :spades)

      {:ok, mine} = GameController.get_player_view(pid, second)
      assert mine.bids[second] == {20, :spades}
      assert mine.bids[first] == {15, nil}
      assert mine.winning_bid == {20, second, :spades}

      {:ok, theirs} = GameController.get_player_view(pid, third)
      assert theirs.bids[first] == {15, nil}
      assert theirs.bids[second] == {20, nil}
      assert theirs.winning_bid == {20, second, nil}

      bid!(pid, third, "0", :pass)
      bid!(pid, dealer, "0", :pass)

      # Won: the winner's suit is trump and shown; the outbid suit never is.
      {:ok, after_bids} = GameController.get_player_view(pid, third)
      assert after_bids.winning_bid == {20, second, :spades}
      assert after_bids.bids[second] == {20, :spades}
      assert after_bids.bids[first] == {15, nil}
      assert after_bids.bids[third] == {0, :pass}
    end

    test "strangers and abandoned players get no view" do
      pid = start_test_game(@humans)

      assert {:error, :not_seated} = GameController.get_player_view(pid, "someone_else")

      send(pid, {:abandon_game, "human_3"})
      assert {:error, :not_seated} = GameController.get_player_view(pid, "human_3")
    end

    test "broadcasts carry each player's own redacted view" do
      pid = start_test_game(@humans)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:human_1")
      join_presence(pid, ["human_1"])
      # The view a page is sent when the game first sees it.
      assert_receive {:update_state, %{winning_bid: {0, nil, nil}}}

      state = GameController.get_game_state(pid)
      bid!(pid, state.current_player_id, "15", :hearts)

      assert_receive {:update_state, view}
      assert view.hand == GameController.get_game_state(pid).hands["human_1"]
      refute Map.has_key?(view, :hands)
      refute Map.has_key?(view, :deck)
      # The suit is the bidder's alone while the bidding goes on.
      bidder = state.current_player_id
      suit = if bidder == "human_1", do: :hearts
      assert view.winning_bid == {15, bidder, suit}
    end
  end

  describe "timers" do
    test "presence changes and resume requests do not reset a running turn clock" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      current = state.current_player_id
      other = Enum.find(state.player_ids, &(&1 != current))

      assert %{player_id: ^current, phase: :bidding, kind: :idle, ref: ref} = state.turn_timer
      assert is_integer(Process.read_timer(ref))

      join_presence(pid, [other, current])
      send(pid, {:resume_control, current})
      leave_presence(pid, [other])

      assert %{ref: ^ref} = GameController.get_game_state(pid).turn_timer
      assert is_integer(Process.read_timer(ref))
    end

    test "idling out hands the seat to a bot; coming back hands it to the player" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      current = state.current_player_id
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{current}")

      send(pid, {:idle_timeout, current, :bidding})
      assert_receive :auto_playing

      state = GameController.get_game_state(pid)
      assert MapSet.member?(state.auto_play_players, current)

      # The bot moves (bot_move_delay is 10ms in tests) so the turn passes.
      wait_until(fn -> GameController.get_game_state(pid).current_player_id != current end)
      state = GameController.get_game_state(pid)
      assert state.turn_timer.player_id == state.current_player_id
      assert state.turn_timer.kind == :idle

      join_presence(pid, [current])
      assert_receive :auto_play_disabled
      refute MapSet.member?(GameController.get_game_state(pid).auto_play_players, current)
    end

    test "taking the seat back does not start a clock that ran out over" do
      override_timings(bot_move_delay: 60_000)
      pid = start_test_game(@humans)
      %{current_player_id: current} = GameController.get_game_state(pid)

      send(pid, {:idle_timeout, current, :bidding})
      assert %{kind: :expired, ref: ref} = GameController.get_game_state(pid).turn_timer

      send(pid, {:resume_control, current})
      join_presence(pid, [current])

      state = GameController.get_game_state(pid)
      refute MapSet.member?(state.auto_play_players, current)
      assert %{kind: :expired, ref: ^ref} = state.turn_timer
      assert {:ok, %{deadline: deadline}} = GameController.get_player_view(pid, current)
      assert deadline == state.turn_timer.deadline

      # The bot makes the move whose clock ran out; the player has the next.
      send(pid, {:bot_execute, current, :bidding})
      state = GameController.get_game_state(pid)
      assert state.bids_placed == 1
      refute MapSet.member?(state.auto_play_players, current)
      assert %{kind: :idle} = state.turn_timer
    end

    test "taking the seat back does not start a discard clock that ran out over" do
      pid = start_test_game(@humans)
      drive_bidding!(pid)
      override_timings(bot_move_delay: 60_000)
      [player | _] = GameController.get_game_state(pid).player_ids

      send(pid, {:discard_idle_timeout, player})

      assert %{kind: :expired, ref: ref} =
               GameController.get_game_state(pid).discard_timers[player]

      send(pid, {:resume_control, player})
      state = GameController.get_game_state(pid)
      refute MapSet.member?(state.auto_play_players, player)
      assert %{kind: :expired, ref: ^ref} = state.discard_timers[player]

      send(pid, {:bot_execute, player, :discard})
      assert player in GameController.get_game_state(pid).received_discards_from
    end

    test "a bagged dealer who runs out of time gets a bot that bids 15" do
      pid = start_test_game(@humans)
      state = GameController.get_game_state(pid)
      Enum.each(bidders_before_dealer(state), &bid!(pid, &1, "0", :pass))

      dealer = state.dealing_player_id
      assert %{bagged: true, current_player_id: ^dealer} = GameController.get_game_state(pid)

      send(pid, {:idle_timeout, dealer, :bidding})
      wait_until(fn -> GameController.get_game_state(pid).phase == :discard end)

      state = GameController.get_game_state(pid)
      assert MapSet.member?(state.auto_play_players, dealer)
      assert {15, ^dealer, suit} = state.winning_bid
      assert suit in [:hearts, :diamonds, :clubs, :spades]
    end

    test "discard clocks run once per player and stop as players discard" do
      pid = start_test_game(@humans)
      drive_bidding!(pid)

      state = GameController.get_game_state(pid)
      assert state.phase == :discard
      assert state.turn_timer == nil
      assert Map.keys(state.discard_timers) |> Enum.sort() == Enum.sort(state.player_ids)
      refs = Map.new(state.discard_timers, fn {player, timer} -> {player, timer.ref} end)

      join_presence(pid, ["human_2"])

      assert Map.new(GameController.get_game_state(pid).discard_timers, fn {p, t} ->
               {p, t.ref}
             end) ==
               refs

      [player | _] = state.player_ids
      keep = state.hands[player] |> Enum.take(5) |> Enum.map(&Card.encode/1)
      send(pid, {:confirm_discard, player, keep})

      state = GameController.get_game_state(pid)
      refute Map.has_key?(state.discard_timers, player)
      assert map_size(state.discard_timers) == 3
    end

    test "the fifth trick ends the hand without scheduling a lead or a clock" do
      # Long enough for the assertions below to observe the Scoring phase.
      override_timings(scoring_display: 500)

      pid = start_test_game(@humans)
      :erlang.trace(pid, true, [:receive])

      state = drive!(pid, fn state -> state.phase == :scoring end)

      assert state.current_player_id == nil
      assert state.turn_timer == nil
      assert state.discard_timers == %{}
      assert state.trick_winning_cards == []

      # Exactly four "winner leads next" transitions: tricks 1-4, never 5.
      leads =
        collect_traced(pid, fn
          {:transition_to_end_bid, _} -> true
          _ -> false
        end)

      assert leads == 4

      # ...and the next hand starts on the clock again.
      state = drive!(pid, fn state -> state.phase == :bidding end)
      assert state.turn_timer.player_id == state.current_player_id
    end
  end

  describe "scoring" do
    # With the 10 ms of config/test.exs a busy machine misses the scores, and
    # reads those of the next hand.
    setup do: override_timings(scoring_display: 500)

    test "the best trump bonus goes to the highest trump, not the last trick's led suit" do
      pid = start_test_game(@humans)

      # human_4 (team 2) wins the last trick with the ace of hearts, the best
      # trump of the hand. Team 1 bid 15 and only took 10 (2 tricks): -15.
      final_trick(pid,
        trump: :clubs,
        winners: [
          {"human_2", 13, :spades},
          {"human_1", 2, :clubs},
          {"human_3", 13, :diamonds},
          {"human_4", 12, :diamonds}
        ],
        table: [{"human_1", 4, :diamonds}, {"human_2", 3, :diamonds}, {"human_3", 5, :diamonds}],
        to_play: {"human_4", 1, :hearts}
      )

      state = drive!(pid, fn state -> state.phase == :scoring end)
      assert state.team_scores == %{team1: -15, team2: 20}
    end

    test "no bonus is paid when no trump was played" do
      pid = start_test_game(@humans)

      # Diamonds led in the last trick; K♦ won an earlier trick. Under the
      # old "compare with the last suit led" rule that king would have been
      # paid the bonus. human_3 (team 1) wins the last trick with the 5♦.
      final_trick(pid,
        trump: :clubs,
        winners: [
          {"human_2", 13, :spades},
          {"human_1", 10, :spades},
          {"human_3", 13, :diamonds},
          {"human_4", 12, :diamonds}
        ],
        table: [{"human_1", 4, :diamonds}, {"human_2", 3, :diamonds}, {"human_3", 5, :diamonds}],
        to_play: {"human_4", 13, :hearts}
      )

      state = drive!(pid, fn state -> state.phase == :scoring end)
      assert state.team_scores == %{team1: 15, team2: 10}
    end
  end

  describe "kept counts" do
    test "every seat sees how many cards each seat kept, from its discard to the next deal" do
      override_timings(scoring_display: 500)
      pid = start_test_game(@humans)
      drive_bidding!(pid)

      view = fn player ->
        GameController.player_view(GameController.get_game_state(pid), player)
      end

      assert view.("human_1").kept == %{}

      state = GameController.get_game_state(pid)
      [first, second | _] = Enum.filter(state.player_ids, &(length(state.hands[&1]) == 5))
      keep = fn player, n -> state.hands[player] |> Enum.take(n) |> Enum.map(&Card.encode/1) end

      send(pid, {:confirm_discard, first, keep.(first, 2)})
      # A bot's discard counts the same.
      send(pid, {:confirm_discard, second, keep.(second, 4), :bot})
      _sync = GameController.get_game_state(pid)

      for {_name, player} <- @humans do
        assert view.(player).kept == %{first => 2, second => 4}
      end

      state = drive_discards!(pid)
      assert state.phase == :playing
      kept = view.("human_1").kept
      assert map_size(kept) == 4
      assert %{^first => 2, ^second => 4} = kept

      state = drive!(pid, &(&1.phase == :scoring))
      assert GameController.player_view(state, "human_2").kept == kept

      state = drive!(pid, &(&1.phase == :bidding))
      assert GameController.player_view(state, "human_2").kept == %{}
    end
  end

  describe "hand points and the high trump" do
    # A hand being played with clubs trump: team 2 has won a trick with the
    # 2 of clubs, team 1 one with the king of spades; human_1 (team 1) has
    # just led the jack of clubs and human_2 holds the 5 of clubs.
    defp mid_hand(pid) do
      card = fn {player, value, suit} -> %{player_id: player, card: Card.new(value, suit)} end

      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: :playing,
            trump: :clubs,
            current_player_id: "human_2",
            hands: %{
              "human_1" => [Card.new(3, :hearts), Card.new(4, :hearts)],
              "human_2" => [Card.new(5, :clubs), Card.new(6, :hearts), Card.new(7, :hearts)],
              "human_3" => [Card.new(8, :hearts), Card.new(9, :hearts), Card.new(10, :hearts)],
              "human_4" => [Card.new(11, :hearts), Card.new(12, :hearts), Card.new(13, :hearts)]
            },
            trick_winning_cards:
              Enum.map([{"human_2", 2, :clubs}, {"human_3", 13, :spades}], card),
            played_cards: [card.({"human_1", 11, :clubs})],
            suit_led: :clubs,
            legal_moves: %{},
            winning_bid: {15, "human_1", :clubs}
        }
      end)
    end

    test "are this hand's tricks plus 5 for the team with the highest trump so far" do
      pid = start_test_game(@humans)

      view = GameController.player_view(GameController.get_game_state(pid), "human_3")
      assert {view.hand_points, view.high_trump} == {%{team1: 0, team2: 0}, nil}

      mid_hand(pid)
      view = GameController.player_view(GameController.get_game_state(pid), "human_3")
      # The jack on the table beats the 2 that won a trick.
      assert view.high_trump == %{card: Card.new(11, :clubs), player_id: "human_1"}
      assert view.high_trump in view.played_cards
      assert view.hand_points == %{team1: 10, team2: 5}

      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:human_3")
      join_presence(pid, ["human_3"])
      assert_receive {:update_state, _first_view}

      send(pid, {:play_card, "human_2", Card.new(5, :clubs)})
      assert_receive {:update_state, view}
      assert view.high_trump == %{card: Card.new(5, :clubs), player_id: "human_2"}
      assert view.hand_points == %{team1: 5, team2: 10}
    end

    test "show the hand's final points after its last trick, until the scores" do
      override_timings(trick_transition: 300, scoring_display: 500)
      pid = start_test_game(@humans)

      # human_4 (team 2) wins the last trick with the ace of hearts.
      final_trick(pid,
        trump: :clubs,
        winners: [
          {"human_2", 13, :spades},
          {"human_1", 2, :clubs},
          {"human_3", 13, :diamonds},
          {"human_4", 12, :diamonds}
        ],
        table: [{"human_1", 4, :diamonds}, {"human_2", 3, :diamonds}, {"human_3", 5, :diamonds}],
        to_play: {"human_4", 1, :hearts}
      )

      state = GameController.get_game_state(pid)
      assert {state.phase, state.current_player_id} == {:playing, nil}
      # The hand has been scored already; its points stay for the results.
      assert state.round_scores == %{team1: 10, team2: 20}
      assert state.team_scores == %{team1: -15, team2: 20}

      view = GameController.player_view(state, "human_1")
      assert view.hand_points == %{team1: 10, team2: 20}
      assert view.high_trump == %{card: Card.new(1, :hearts), player_id: "human_4"}

      state = drive!(pid, &(&1.phase == :scoring))
      view = GameController.player_view(state, "human_1")
      assert {view.hand_points, view.high_trump} == {%{team1: 10, team2: 20}, nil}
    end

    test "pay no bonus when no trump has been played, as the scoring does" do
      override_timings(trick_transition: 300)
      pid = start_test_game(@humans)

      final_trick(pid,
        trump: :clubs,
        winners: [
          {"human_2", 13, :spades},
          {"human_1", 10, :spades},
          {"human_3", 13, :diamonds},
          {"human_4", 12, :diamonds}
        ],
        table: [{"human_1", 4, :diamonds}, {"human_2", 3, :diamonds}, {"human_3", 5, :diamonds}],
        to_play: {"human_4", 13, :hearts}
      )

      state = GameController.get_game_state(pid)
      view = GameController.player_view(state, "human_1")
      assert view.high_trump == nil
      assert view.hand_points == %{team1: 15, team2: 10}
      assert state.team_scores == view.hand_points
    end
  end

  describe "redealing" do
    setup do
      owner = Sandbox.start_owner!(Website45sV3.Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
    end

    test "the lone human at a table of bots gets a new deal until they bid, once a second" do
      hold_bots()
      {pid, game, human} = start_solo_game()
      before = GameController.get_game_state(pid)
      assert solo_view(pid, human).can_redeal

      GameController.redeal(game, human)
      state = GameController.get_game_state(pid)

      # The same dealer deals again from a new shuffle; the bidding starts over.
      assert state.dealing_player_id == before.dealing_player_id
      assert state.current_player_id == before.current_player_id
      assert {state.phase, state.bids, state.bids_placed} == {:bidding, %{}, 0}
      assert Enum.all?(Map.values(state.hands), &(length(&1) == 5))
      assert state.hands |> Map.values() |> List.flatten() |> Enum.uniq() |> length() == 20
      assert state.hands != before.hands
      assert state.turn_timer != nil
      assert state.termination_timer_ref == before.termination_timer_ref
      assert [%{"e" => "redeal", "p" => 0, "hand" => 1} | _] = state.events

      # A second tap within the second does nothing; after it, it deals again.
      GameController.redeal(game, human)
      assert GameController.get_game_state(pid).hands == state.hands
      :sys.replace_state(pid, &%{&1 | redealt_at: &1.redealt_at - 1_000})
      GameController.redeal(game, human)
      refute GameController.get_game_state(pid).hands == state.hands
    end

    test "no redeal once the player has bid, from a bot, while paused, or with other humans" do
      hold_bots()
      {pid, game, human} = start_solo_game()
      [_, bot | _] = GameController.get_game_state(pid).player_ids

      GameController.redeal(game, bot)
      refute GameController.get_game_state(pid).redealt_at

      :ok = GameController.pause(game, human)
      refute solo_view(pid, human).can_redeal
      GameController.redeal(game, human)
      refute GameController.get_game_state(pid).redealt_at
      :ok = GameController.unpause(game, human)

      :sys.replace_state(pid, &%{&1 | bids: Map.put(&1.bids, human, {0, :pass})})
      refute solo_view(pid, human).can_redeal
      GameController.redeal(game, human)
      refute GameController.get_game_state(pid).redealt_at

      humans = start_test_game(@humans)
      [{_, first} | _] = @humans
      {:ok, view} = GameController.get_player_view(humans, first)
      refute view.can_redeal
      send(humans, {:redeal, first})
      refute GameController.get_game_state(humans).redealt_at
    end
  end

  describe "pausing" do
    # Ending a game writes its log.
    setup do
      owner = Sandbox.start_owner!(Website45sV3.Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
    end

    # One human at seat 0 and three bots.
    defp start_solo_game do
      n = System.unique_integer([:positive])
      human = "solo_#{n}"

      players = [
        {"Me", human},
        {"Ann", "bot_#{n}_a"},
        {"Ben", "bot_#{n}_b"},
        {"Cat", "bot_#{n}_c"}
      ]

      pid = start_test_game(players)
      {pid, GameController.get_game_state(pid).game_name, human}
    end

    defp solo_view(pid, human) do
      {:ok, view} = GameController.get_player_view(pid, human)
      view
    end

    # The bots wait for the test to move them.
    defp hold_bots, do: override_timings(bot_move_delay: 60_000)

    test "only the lone human at a table of bots may pause, while a hand is on" do
      {pid, game, human} = start_solo_game()
      bot = Enum.at(GameController.get_game_state(pid).player_ids, 1)

      assert %{can_pause: true, paused: false, pause_deadline: nil} = solo_view(pid, human)
      assert GameController.pause(game, bot) == {:error, :not_allowed}
      assert GameController.unpause(game, human) == {:error, :not_paused}
      assert GameController.pause("no_such_game", human) == {:error, :game_not_found}

      # Not at a table of humans.
      humans = start_test_game(@humans)
      humans_game = GameController.get_game_state(humans).game_name

      for {_name, id} <- @humans do
        {:ok, view} = GameController.get_player_view(humans, id)
        refute view.can_pause
        assert GameController.pause(humans_game, id) == {:error, :not_allowed}
      end

      refute GameController.get_game_state(humans).pause

      # Nor once the game is over.
      :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
      refute solo_view(pid, human).can_pause
      assert GameController.pause(game, human) == {:error, :not_allowed}

      # A stray message is no more than a no-op.
      send(pid, {:pause, bot})
      send(pid, {:unpause, human})
      assert Process.alive?(pid)
      refute GameController.get_game_state(pid).pause
    end

    test "the lone human may hand the seat to a bot to watch, and take it back" do
      {pid, game, human} = start_solo_game()
      hold_bots()
      :sys.replace_state(pid, &%{&1 | active_players: [human]})
      assert solo_view(pid, human).can_watch

      # A paused game goes on, with a bot in the seat.
      assert GameController.pause(game, human) == :ok
      assert GameController.watch(game, human) == :ok
      state = GameController.get_game_state(pid)
      refute state.pause
      assert MapSet.member?(state.auto_play_players, human)
      # Nobody is left out of a game they are watching.
      assert state.all_bot_controlled_timer_ref == nil
      assert %{auto_playing: true, can_watch: false, turn_ends: :pause} = solo_view(pid, human)

      # A reload or reconnect leaves the bot playing.
      :sys.replace_state(pid, &%{&1 | active_players: []})
      join_presence(pid, [human])
      assert MapSet.member?(GameController.get_game_state(pid).auto_play_players, human)

      send(pid, {:resume_control, human})
      refute MapSet.member?(GameController.get_game_state(pid).auto_play_players, human)
      assert solo_view(pid, human).can_watch

      # A bot that took the seat some other way (the player idled out while
      # others were still at the table) gives it back when they return.
      leave_presence(pid, [human])
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.put(&1.auto_play_players, human)})
      join_presence(pid, [human])
      refute MapSet.member?(GameController.get_game_state(pid).auto_play_players, human)

      # Not at a table of humans, nor once the game is over.
      humans = start_test_game(@humans)
      {_name, id} = hd(@humans)
      {:ok, view} = GameController.get_player_view(humans, id)
      refute view.can_watch
      GameController.watch(GameController.get_game_state(humans).game_name, id)
      assert GameController.get_game_state(humans).auto_play_players == MapSet.new()

      :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
      refute solo_view(pid, human).can_watch
    end

    test "the last human still playing may pause once the other has left" do
      n = System.unique_integer([:positive])
      {stayer, leaver} = {"stay_#{n}", "gone_#{n}"}
      hold_bots()

      pid =
        start_test_game([
          {"Me", stayer},
          {"Ann", "bot_#{n}_a"},
          {"You", leaver},
          {"Ben", "bot_#{n}_b"}
        ])

      game = GameController.get_game_state(pid).game_name
      refute solo_view(pid, stayer).can_pause
      assert GameController.pause(game, stayer) == {:error, :not_allowed}

      # The seat is a bot's from here on: one human is left at the table.
      assert GameController.leave(game, leaver) == :ok
      assert solo_view(pid, stayer).can_pause
      assert GameController.pause(game, leaver) == {:error, :not_allowed}
      assert GameController.pause(game, stayer) == :ok
      assert %{paused: true, can_pause: true} = solo_view(pid, stayer)
      assert GameController.unpause(game, stayer) == :ok
    end

    test "nothing moves while paused; moves are refused and unpausing goes on" do
      hold_bots()
      {pid, game, human} = start_solo_game()
      state = drive!(pid, &(&1.current_player_id == human))
      bot = Enum.at(state.player_ids, 1)
      started = System.system_time(:millisecond)

      assert GameController.pause(game, human) == :ok
      assert GameController.pause(game, human) == {:error, :already_paused}

      state = GameController.get_game_state(pid)
      assert {state.turn_timer, state.discard_timers} == {nil, %{}}

      view = solo_view(pid, human)
      assert %{paused: true, can_pause: true, deadline: nil} = view

      timeout = GameController.timing(:pause_timeout)
      now = System.system_time(:millisecond)
      assert view.pause_deadline in (started + timeout)..(now + timeout)

      # The player's own move, a bot's, and the clocks that fired just
      # before the pause.
      move = next_move(state)
      send(pid, move)
      send(pid, Tuple.insert_at(move, tuple_size(move), :bot))
      send(pid, {:bot_execute, human, :bidding})
      send(pid, {:idle_timeout, human, :bidding})
      send(pid, {:bot_execute, bot, :bidding})

      paused = GameController.get_game_state(pid)
      assert paused.bids_placed == state.bids_placed
      assert paused.current_player_id == human
      assert paused.auto_play_players == MapSet.new()
      assert {paused.turn_timer, paused.discard_timers} == {nil, %{}}

      assert [%{"e" => "pause", "p" => 0, "phase" => "Bidding"} | _] = paused.events

      assert GameController.unpause(game, human) == :ok
      assert GameController.unpause(game, human) == {:error, :not_paused}
      assert %{paused: false, pause_deadline: nil, deadline: deadline} = solo_view(pid, human)
      assert is_integer(deadline)
      assert [%{"e" => "unpause", "p" => 0} | _] = GameController.get_game_state(pid).events

      send(pid, move)
      assert GameController.get_game_state(pid).bids_placed == state.bids_placed + 1
    end

    test "the player's turn clock goes on with the time it had left" do
      override_timings(solo_turn_timeout: 5_000)
      {pid, game, human} = start_solo_game()
      state = drive!(pid, &(&1.current_player_id == human))
      %{deadline: deadline} = state.turn_timer

      Process.sleep(300)
      left = deadline - System.system_time(:millisecond)
      :ok = GameController.pause(game, human)
      Process.sleep(300)
      :ok = GameController.unpause(game, human)

      state = GameController.get_game_state(pid)

      assert %{player_id: ^human, kind: :idle, ref: ref, deadline: new_deadline} =
               state.turn_timer

      assert Process.read_timer(ref) in (left - 500)..left
      assert new_deadline >= deadline + 250
      assert solo_view(pid, human).deadline == new_deadline
    end

    test "a discard clock keeps its time; bots that had not discarded wait" do
      hold_bots()
      override_timings(solo_turn_timeout: 5_000)
      {pid, game, human} = start_solo_game()
      state = drive_bidding!(pid)
      [_ | bots] = state.player_ids
      keep = fn state, id -> state.hands[id] |> Enum.take(3) |> Enum.map(&Card.encode/1) end

      # The bots have discarded and the player has not.
      for bot <- bots, do: send(pid, {:confirm_discard, bot, keep.(state, bot), :bot})
      %{discard_timers: %{^human => %{deadline: deadline}}} = GameController.get_game_state(pid)
      left = deadline - System.system_time(:millisecond)
      :ok = GameController.pause(game, human)
      assert GameController.get_game_state(pid).discard_timers == %{}
      assert solo_view(pid, human).deadline == nil
      Process.sleep(200)
      :ok = GameController.unpause(game, human)

      %{discard_timers: %{^human => %{kind: :idle, ref: ref}}} =
        GameController.get_game_state(pid)

      assert Process.read_timer(ref) in (left - 500)..left

      # The player has discarded and the bots have not: they would move at
      # once, but not while the game is paused.
      {pid, game, human} = start_solo_game()
      state = drive_bidding!(pid)
      send(pid, {:confirm_discard, human, keep.(state, human)})
      override_timings(bot_move_delay: 10)
      :ok = GameController.pause(game, human)
      Process.sleep(100)
      assert GameController.get_game_state(pid).received_discards_from == [human]

      :ok = GameController.unpause(game, human)
      wait_until(fn -> GameController.get_game_state(pid).phase == :playing end)
    end

    test "a finished trick stays on the table, also its full delay after unpausing" do
      # Long enough that a busy machine cannot run it out between two lines
      # of this test.
      override_timings(trick_transition: 1_500)
      hold_bots()
      {pid, game, human} = start_solo_game()
      state = drive!(pid, &(&1.phase == :playing and length(&1.played_cards) == 3))
      :erlang.trace(pid, true, [:receive])
      [message] = drive_last_card!(pid, state)

      :ok = GameController.pause(game, human)
      Process.sleep(1_600)
      state = GameController.get_game_state(pid)
      assert {length(state.played_cards), state.current_player_id} == {4, nil}
      assert state.pause.held == [message]
      assert state.transitions == []
      assert solo_view(pid, human).trick_winner_id != nil

      # Its full time again, not cleared at once.
      :ok = GameController.unpause(game, human)
      assert length(GameController.get_game_state(pid).played_cards) == 4

      {:transition_to_end_bid, seat} = message
      winner = Enum.at(state.player_ids, seat)
      wait_until(fn -> GameController.get_game_state(pid).current_player_id == winner end, 600)
      assert GameController.get_game_state(pid).played_cards == []
      Process.sleep(400)
      assert collect_traced(pid, &(&1 == message)) == 1
    end

    test "a trick's message already on its way when the pause arrives is held, once" do
      override_timings(trick_transition: 400)
      hold_bots()
      {pid, game, human} = start_solo_game()
      state = drive!(pid, &(&1.phase == :playing and length(&1.played_cards) == 3))
      [message] = drive_last_card!(pid, state)

      # The pause is waiting when the trick's timer fires behind it.
      :sys.suspend(pid)
      pause = Task.async(fn -> GameController.pause(game, human) end)
      wait_until(fn -> call_queued?(pid, {:pause, human}) end)
      wait_until(fn -> message in elem(Process.info(pid, :messages), 1) end)

      {:messages, [{:"$gen_call", _from, {:pause, ^human}}, ^message]} =
        Process.info(pid, :messages)

      :sys.resume(pid)
      assert Task.await(pause) == :ok

      state = GameController.get_game_state(pid)
      assert state.pause.held == [message]
      assert length(state.played_cards) == 4

      :erlang.trace(pid, true, [:receive])
      :ok = GameController.unpause(game, human)
      {:transition_to_end_bid, seat} = message
      winner = Enum.at(state.player_ids, seat)
      wait_until(fn -> GameController.get_game_state(pid).current_player_id == winner end)
      Process.sleep(200)
      assert collect_traced(pid, &(&1 == message)) == 1
    end

    test "the scores stay up while paused" do
      # Long enough that a loaded machine cannot run it out between two
      # lines of this test.
      override_timings(scoring_display: 1_500)
      hold_bots()
      {pid, game, human} = start_solo_game()
      drive!(pid, &(&1.phase == :scoring))

      :ok = GameController.pause(game, human)
      Process.sleep(1_600)
      assert GameController.get_game_state(pid).phase == :scoring

      # Their full time again, not the next deal at once.
      :ok = GameController.unpause(game, human)
      assert GameController.get_game_state(pid).phase == :scoring
      wait_until(fn -> GameController.get_game_state(pid).phase == :bidding end, 600)
    end

    test "pausing takes the seat back from the bot playing it" do
      hold_bots()
      {pid, game, human} = start_solo_game()
      drive!(pid, &(&1.current_player_id == human))
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{human}")
      # A bot had the seat (the player was away when the table started).
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([human])})
      assert solo_view(pid, human).auto_playing

      :ok = GameController.pause(game, human)
      assert_receive :auto_play_disabled
      state = GameController.get_game_state(pid)
      refute MapSet.member?(state.auto_play_players, human)
      assert [%{"e" => "pause"}, %{"e" => "resume"} | _] = state.events

      # Unpausing gives the player a whole turn.
      :ok = GameController.unpause(game, human)

      assert Process.read_timer(GameController.get_game_state(pid).turn_timer.ref) >
               GameController.timing(:solo_turn_timeout) - 1_000
    end

    test "alone with bots a turn is longer, and running out of it pauses the game" do
      hold_bots()
      {pid, _game, human} = start_solo_game()
      drive!(pid, &(&1.current_player_id == human))
      solo = GameController.timing(:solo_turn_timeout)
      assert solo > GameController.timing(:idle_timeout)

      state = GameController.get_game_state(pid)
      assert Process.read_timer(state.turn_timer.ref) in (solo - 1_000)..solo
      assert %{turn_total: ^solo, turn_ends: :pause, idle_paused: false} = solo_view(pid, human)

      send(pid, {:idle_timeout, human, :bidding})

      # No bot bids for them: the game waits where it was.
      paused = GameController.get_game_state(pid)
      assert paused.auto_play_players == MapSet.new()
      assert paused.bids_placed == state.bids_placed
      assert paused.current_player_id == human
      assert {paused.turn_timer, paused.discard_timers} == {nil, %{}}

      assert [%{"e" => "pause", "p" => 0, "phase" => "Bidding", "idle" => true} | _] =
               paused.events

      assert %{paused: true, idle_paused: true, auto_playing: false, deadline: nil} =
               solo_view(pid, human)

      # Their first tap starts it again, with a whole turn.
      send(pid, {:resume_control, human})
      assert %{paused: false, idle_paused: false} = solo_view(pid, human)
      state = GameController.get_game_state(pid)
      assert [%{"e" => "unpause"} | _] = state.events
      assert %{kind: :idle, player_id: ^human} = state.turn_timer
      assert Process.read_timer(state.turn_timer.ref) > solo - 1_000
    end

    test "alone with bots, running out of time on the keep pauses the game" do
      hold_bots()
      {pid, game, human} = start_solo_game()
      drive_bidding!(pid)
      solo = GameController.timing(:solo_turn_timeout)
      %{discard_timers: %{^human => %{ref: ref}}} = GameController.get_game_state(pid)
      assert Process.read_timer(ref) in (solo - 1_000)..solo
      assert %{turn_total: ^solo} = solo_view(pid, human)

      send(pid, {:discard_idle_timeout, human})

      state = GameController.get_game_state(pid)
      assert %{phase: :discard, pause: %{by: :idle}, discard_timers: %{}} = state
      refute human in state.received_discards_from
      assert state.auto_play_players == MapSet.new()

      # A pause of the player's own is not undone by a tap on the table.
      assert GameController.unpause(game, human) == :ok
      assert GameController.pause(game, human) == :ok
      send(pid, {:resume_control, human})
      assert %{paused: true, idle_paused: false} = solo_view(pid, human)
    end

    test "with someone else at the table the turn is the usual one, and a bot takes it" do
      pid = start_test_game(@humans)
      %{current_player_id: current} = GameController.get_game_state(pid)
      usual = GameController.timing(:idle_timeout)

      assert {:ok, %{turn_total: ^usual, turn_ends: :bot}} =
               GameController.get_player_view(pid, current)
    end

    test "a game against bots waits when its player's page is gone, and goes on when they are back" do
      override_timings(unattended_timeout: 50, pause_timeout: 60_000, idle_timeout: 60_000)
      hold_bots()
      {pid, game, human} = start_solo_game()
      Process.unlink(pid)
      ref = Process.monitor(pid)
      join_presence(pid, [human])
      :sys.replace_state(pid, &%{&1 | current_player_id: human})

      # The phone is locked.
      state = leave_presence(pid, [human])
      assert %{pause: %{by: :empty}, unattended_timer: nil, turn_timer: nil} = state

      # Their clock's message, sent just before, changes nothing.
      send(pid, {:idle_timeout, human, :bidding})
      refute_receive {:DOWN, ^ref, _, _, _}, 150
      assert %{pause: %{by: :empty}, hands: hands} = GameController.get_game_state(pid)

      state = join_presence(pid, [human])
      assert %{pause: nil, current_player_id: ^human, hands: ^hands} = state
      assert %{kind: :idle, player_id: ^human} = state.turn_timer
      assert state.auto_play_players == MapSet.new()

      # Nobody comes back this time.
      %{pause: %{timer: {_timer, token}}} = leave_presence(pid, [human])
      send(pid, {:pause_timeout, token})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert %GameLog{ended: "abandoned"} =
               Website45sV3.Repo.get_by(GameLog, game_name: game)
    end

    test "a paused game against bots waits with its player's page gone, still paused when they are back" do
      override_timings(unattended_timeout: 50, pause_timeout: 60_000)
      {pid, game, human} = start_solo_game()
      Process.unlink(pid)
      ref = Process.monitor(pid)
      join_presence(pid, [human])
      :ok = GameController.pause(game, human)

      assert %{unattended_timer: nil, waiting_place: true} = leave_presence(pid, [human])
      refute_receive {:DOWN, ^ref, _, _, _}, 150

      assert %{pause: %{by: :player}, waiting_place: false} = join_presence(pid, [human])
    end

    test "a game of several people from the public queue waits once the last page is gone" do
      override_timings(unattended_timeout: 50, pause_timeout: 60_000)
      hold_bots()
      pid = start_test_game(@humans)
      %{player_ids: [first | others] = players} = GameController.get_game_state(pid)
      join_presence(pid, players)

      refute leave_presence(pid, others).pause
      assert %{pause: %{by: :empty}} = leave_presence(pid, [first])
      refute join_presence(pid, [first]).pause
    end

    test "friend tables and games from the public queue do not take each other's waiting places" do
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_waiting_tables) end)
      override_timings(pause_timeout: 60_000)
      hold_bots()
      count = &Registry.count_match(Website45sV3.WaitingTables, &1, :_)
      assert {count.("public"), count.("private")} == {0, 0}
      Application.put_env(:website_45s_v3, :max_waiting_tables, 1)

      n = System.unique_integer([:positive])
      host = "host_#{n}"
      bots = for seat <- ~w(a b c), do: {"Bot", "bot_#{n}_#{seat}"}
      {friends, _rematch_id} = start_private_table([{"Me", host} | bots])
      {solo, _game, human} = start_solo_game()
      {late, _game, latecomer} = start_solo_game()
      join_presence(friends, [host])
      join_presence(solo, [human])
      join_presence(late, [latecomer])

      assert %{waiting_place: true} = leave_presence(friends, [host])
      assert %{waiting_place: true} = leave_presence(solo, [human])

      ExUnit.CaptureLog.capture_log(fn ->
        assert %{waiting_place: false, pause: nil} = leave_presence(late, [latecomer])
      end)
    end

    test "a hand at a private table waits when everyone's page is gone, and goes on when one is back" do
      override_timings(unattended_timeout: 50, pause_timeout: 60_000, idle_timeout: 60_000)
      hold_bots()
      n = System.unique_integer([:positive])
      [gabi, brian] = for name <- ~w(gabi brian), do: "#{name}_#{n}"

      {pid, _rematch_id} =
        start_private_table([
          {"Gabi", gabi},
          {"Bot1", "bot_#{n}_a"},
          {"Brian", brian},
          {"Bot2", "bot_#{n}_b"}
        ])

      Process.unlink(pid)
      ref = Process.monitor(pid)

      # A table nobody has come to yet does not wait.
      refute GameController.get_game_state(pid).pause

      join_presence(pid, [gabi, brian])
      :sys.replace_state(pid, &%{&1 | current_player_id: brian})

      # One of them still here: no pause.
      refute leave_presence(pid, [brian]).pause

      state = leave_presence(pid, [gabi])
      assert %{pause: %{by: :empty}, unattended_timer: nil, turn_timer: nil} = state
      assert [%{"e" => "pause", "empty" => true} | _] = state.events
      refute_receive {:DOWN, ^ref, _, _, _}, 150

      # The page that comes back never shows a paused table.
      assert {:ok, %{paused: false}} = GameController.get_player_view(pid, brian)

      state = join_presence(pid, [brian])
      assert state.pause == nil
      assert [%{"e" => "unpause", "empty" => true} | _] = state.events
      assert %{kind: :idle, player_id: ^brian} = state.turn_timer
      assert state.hands |> Map.keys() |> Enum.sort() == Enum.sort(state.player_ids)

      # Nobody comes back this time.
      %{pause: %{timer: {_timer, token}}} = leave_presence(pid, [brian])
      send(pid, {:pause_timeout, token})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end

    test "only so many tables wait empty; with no place left the game ends after the minute" do
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_waiting_tables) end)
      override_timings(unattended_timeout: 100, pause_timeout: 60_000)
      hold_bots()

      table = fn ->
        n = System.unique_integer([:positive])
        human = "host_#{n}"
        bots = for seat <- ~w(a b c), do: {"Bot", "bot_#{n}_#{seat}"}
        {pid, _rematch_id} = start_private_table([{"Me", human} | bots])
        Process.unlink(pid)
        join_presence(pid, [human])
        {pid, human, Process.monitor(pid)}
      end

      {waiting, waiter, waiting_ref} = table.()
      {late, latecomer, late_ref} = table.()
      {paused, pauser, paused_ref} = table.()
      taken = Registry.count(Website45sV3.WaitingTables)
      Application.put_env(:website_45s_v3, :max_waiting_tables, taken + 1)

      assert %{waiting_place: true, pause: %{by: :empty}} = leave_presence(waiting, [waiter])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{waiting_place: false, pause: nil} = leave_presence(late, [latecomer])
          assert_receive {:DOWN, ^late_ref, :process, ^late, :normal}, 2_000
        end)

      assert length(String.split(log, "no place to wait")) == 2

      # Pausing first is no way round it.
      :ok = GameController.pause(GameController.get_game_state(paused).game_name, pauser)
      leave_presence(paused, [pauser])
      assert_receive {:DOWN, ^paused_ref, :process, ^paused, :normal}, 2_000

      # The place is free again once the player is back, or the game over.
      assert %{waiting_place: false, pause: nil} = join_presence(waiting, [waiter])
      assert Registry.count(Website45sV3.WaitingTables) == taken
      assert %{waiting_place: true} = leave_presence(waiting, [waiter])
      Process.exit(waiting, :kill)
      assert_receive {:DOWN, ^waiting_ref, _, _, _}, 2_000
      wait_until(fn -> Registry.count(Website45sV3.WaitingTables) == taken end)
    end

    test "a private table waits for a player whose page is gone when the other leaves for good" do
      override_timings(pause_timeout: 60_000)
      hold_bots()
      n = System.unique_integer([:positive])
      [gabi, brian] = for name <- ~w(gabi brian), do: "#{name}_#{n}"
      bots = for seat <- ~w(a b), do: {"Bot", "bot_#{n}_#{seat}"}
      {pid, _rematch_id} = start_private_table([{"Gabi", gabi}, {"Brian", brian} | bots])
      Process.unlink(pid)
      ref = Process.monitor(pid)
      join_presence(pid, [gabi, brian])
      leave_presence(pid, [brian])

      send(pid, {:abandon_game, gabi})
      assert %{pause: %{by: :empty}} = GameController.get_game_state(pid)

      # Both for good: over at once.
      send(pid, {:abandon_game, brian})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end

    test "a paused private table nobody is at waits for the pause timeout, not the minute" do
      # Longer than the test, so a busy machine cannot run the pause out
      # under it; its own timer's message ends it below.
      override_timings(unattended_timeout: 50, pause_timeout: 60_000)
      n = System.unique_integer([:positive])
      human = "host_#{n}"

      bots =
        for {name, seat} <- [{"Ann", "a"}, {"Ben", "b"}, {"Cat", "c"}],
            do: {name, "bot_#{n}_#{seat}"}

      {pid, _rematch_id} = start_private_table([{"Me", human} | bots])
      game = GameController.get_game_state(pid).game_name
      Process.unlink(pid)
      ref = Process.monitor(pid)
      join_presence(pid, [human])
      :ok = GameController.pause(game, human)

      # The phone is locked.
      leave_presence(pid, [human])
      assert GameController.get_game_state(pid).unattended_timer == nil
      refute_receive {:DOWN, ^ref, _, _, _}, 150

      # Coming back to the table does not unpause it.
      join_presence(pid, [human])
      leave_presence(pid, [human])
      state = GameController.get_game_state(pid)
      assert state.pause
      assert state.auto_play_players == MapSet.new()

      # Nor does the slot draining end it sooner.
      send(pid, :slot_draining)
      %{pause: %{timer: {_timer, token}}} = GameController.get_game_state(pid)

      send(pid, {:pause_timeout, token})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert %GameLog{ended: "abandoned"} =
               Website45sV3.Repo.get_by(GameLog, game_name: game)
    end

    test "a pause lasts thirty minutes, however full the server, then the game ends" do
      assert GameController.timing(:pause_timeout) == 1_800_000
      override_timings(pause_timeout: 150)
      {pid, game, human} = start_solo_game()
      Process.unlink(pid)
      ref = Process.monitor(pid)

      # Its own seat is every seat there is.
      Application.put_env(:website_45s_v3, :max_seated_players, ActiveGames.seated_count())
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_seated_players) end)

      started = System.system_time(:millisecond)
      :ok = GameController.pause(game, human)
      now = System.system_time(:millisecond)
      assert solo_view(pid, human).pause_deadline in (started + 150)..(now + 150)

      refute_receive {:DOWN, ^ref, _, _, _}, 50
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end

    test "the all-bot timer does not end a paused game" do
      {pid, game, human} = start_solo_game()
      :ok = GameController.pause(game, human)
      token = make_ref()

      :sys.replace_state(pid, fn state ->
        %{
          state
          | auto_play_players: MapSet.new([human]),
            all_bot_controlled_timer_ref: {make_ref(), token}
        }
      end)

      send(pid, {:all_bot_controlled_timeout, token})
      assert GameController.get_game_state(pid).pause
    end

    test "unpausing stops the pause timeout" do
      override_timings(pause_timeout: 100)
      {pid, game, human} = start_solo_game()
      join_presence(pid, [human])
      :ok = GameController.pause(game, human)
      %{pause: %{timer: {_ref, token}}} = GameController.get_game_state(pid)
      :ok = GameController.unpause(game, human)

      send(pid, {:pause_timeout, token})
      Process.sleep(200)
      assert Process.alive?(pid)
    end

    test "leaving a paused game ends it" do
      {pid, game, human} = start_solo_game()
      Process.unlink(pid)
      ref = Process.monitor(pid)
      :ok = GameController.pause(game, human)

      assert GameController.leave(game, human) == :ok
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
      assert %GameLog{ended: "abandoned"} = Website45sV3.Repo.get_by(GameLog, game_name: game)
    end
  end

  describe "no-show seats" do
    import ExUnit.CaptureLog

    # Ending a game writes its log.
    setup do
      owner = Sandbox.start_owner!(Website45sV3.Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
    end

    test "warns about human seats that never connect, and names them at the end" do
      override_timings(no_show_check: 20)
      players = [{"Alice", "show_h1"}, {"Bob", "noshow_h2"}, {"Bot1", "bot_a"}, {"Bot2", "bot_b"}]
      # The end-of-game line is info level, below the test default.
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          pid = start_test_game(players)
          join_presence(pid, ["show_h1"])
          Process.sleep(60)
          GenServer.stop(pid, :normal)
        end)

      assert log =~ ~r/human seat\(s\) 1 not connected/

      assert log =~
               ~r/ended: abandoned after 0 hand\(s\), \d+s, 2 human\(s\), seat\(s\) 1 never connected/
    end

    test "a database that does not answer loses the log, not the game's last step" do
      pid = start_test_game(@humans)
      ref = Process.monitor(pid)
      # Nobody may check out a connection: the insert raises in the game
      # process, as it would with the pool exhausted.
      Sandbox.mode(Website45sV3.Repo, :manual)

      log = capture_log(fn -> GenServer.stop(pid, :normal) end)

      # It tried three times before giving up, and stopped as asked.
      assert_received {:DOWN, ^ref, :process, ^pid, :normal}
      assert log =~ ~r/Game \S+: log not saved/
    end

    test "says nothing once every human has connected" do
      override_timings(no_show_check: 20)

      log =
        capture_log(fn ->
          pid = start_test_game(@humans)
          join_presence(pid, Enum.map(@humans, &elem(&1, 1)))
          Process.sleep(60)
          GenServer.stop(pid, :normal)
        end)

      refute log =~ "not connected"
      refute log =~ "never connected"
    end
  end

  describe "the log says what happened" do
    import ExUnit.CaptureLog

    setup do
      owner = Sandbox.start_owner!(Website45sV3.Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)

      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    defp logged_events(game) do
      %GameLog{events: events} = Website45sV3.Repo.get_by(GameLog, game_name: game)
      {:ok, %{"events" => events}} = GameEvents.decode(events)
      events
    end

    defp stop_and_read(pid, stop) do
      %{game_name: game} = GameController.get_game_state(pid)
      Process.unlink(pid)
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          stop.()
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
        end)

      {logged_events(game), log}
    end

    test "a server that stops the game is not players leaving it" do
      pid = start_test_game(@humans)
      {events, log} = stop_and_read(pid, fn -> GenServer.stop(pid, :shutdown) end)
      assert %{"e" => "end", "r" => "shutdown"} = List.last(events)
      assert log =~ ~r/ended: abandoned after 0 hand\(s\).* reason=shutdown/
    end

    test "a game that reached its longest says so" do
      pid = start_test_game(@humans)
      {events, log} = stop_and_read(pid, fn -> send(pid, :terminate_game) end)
      assert %{"e" => "end", "r" => "lifetime"} = List.last(events)
      assert log =~ "reason=lifetime"
    end

    test "a wait that ran out says so" do
      override_timings(unattended_timeout: 50, pause_timeout: 60_000, idle_timeout: 60_000)
      hold_bots()
      {pid, _game, human} = start_solo_game()
      join_presence(pid, [human])
      %{pause: %{timer: {_timer, token}}} = leave_presence(pid, [human])
      {events, log} = stop_and_read(pid, fn -> send(pid, {:pause_timeout, token}) end)
      assert %{"e" => "end", "r" => "pause_ran_out"} = List.last(events)
      assert log =~ "reason=pause_ran_out"
    end

    test "a crash names its game in the line itself" do
      pid = start_test_game(@humans)
      %{game_name: game} = GameController.get_game_state(pid)
      {events, log} = stop_and_read(pid, fn -> GenServer.stop(pid, :boom) end)
      assert log =~ "Game #{game}: GameController crashed with reason: :boom"
      assert %{"e" => "end", "r" => "crash: :boom"} = List.last(events)
    end

    test "a seat taken over names both players" do
      n = System.unique_integer([:positive])
      late = "late_#{n}"
      players = [{"Gabi", "gabi_#{n}"} | for(s <- ~w(a b c), do: {"Bot", "bot_#{n}_#{s}"})]
      {pid, _rematch_id} = start_private_table(players)
      join_presence(pid, ["gabi_#{n}"])
      assert {:ok, _game} = GameController.take_seat(pid, 3, {"Brian", late})

      assert %{
               "p" => 3,
               "id" => ^late,
               "name" => "Brian",
               "old_bot" => true,
               "old_id" => "bot_" <> _
             } =
               pid
               |> GameController.get_game_state()
               |> Map.fetch!(:events)
               |> Enum.find(&(&1["e"] == "sit"))
    end

    test "the starting line is labelled with the game it names, not the caller's" do
      n = System.unique_integer([:positive])
      players = for s <- 1..4, do: {"Player#{s}", "label_#{n}_#{s}"}
      test = self()

      :logger.add_handler(:labels, __MODULE__.Labels, %{config: %{test: test}})
      on_exit(fn -> :logger.remove_handler(:labels) end)
      Logger.metadata(game: "0123456789AB")
      assert :ok = Matchmaking.start_game(players)

      assert_receive {:starting, text, label}, 1_000
      assert text =~ "Game #{label} starting"
    end

    test "a seat dealt in without its player did not run out of time" do
      pid = start_test_game(@humans)
      GameController.bots_play(pid, [], ["human_2"])

      assert %{"e" => "idle", "why" => "held", "p" => 1} =
               pid
               |> GameController.get_game_state()
               |> Map.fetch!(:events)
               |> Enum.find(&(&1["e"] == "idle"))
    end
  end

  describe "bot seats" do
    test "an all-bot game plays itself from the game process" do
      pid =
        start_test_game([
          {"Bot1", "bot_1"},
          {"Bot2", "bot_2"},
          {"Bot3", "bot_3"},
          {"Bot4", "bot_4"}
        ])

      wait_until(fn -> GameController.get_game_state(pid).trick_winning_cards != [] end, 500)
    end
  end

  describe "a private table" do
    # Ending a game writes its log.
    setup do
      owner = Sandbox.start_owner!(Website45sV3.Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
    end

    defp start_private_table(players) do
      pid = start_test_game(players)
      rematch_id = Ecto.UUID.generate()
      send(pid, {:private_table, rematch_id, "abcd1234"})
      {pid, rematch_id}
    end

    defp finish_game(pid, tally) do
      :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1, tally: tally})
    end

    defp next_game_of(player_id) do
      assert_receive {:redirect, "/game/" <> name}
      [{pid, _}] = Registry.lookup(Website45sV3.Registry, name)
      on_exit(fn -> stop_game(pid) end)
      assert ActiveGames.find_game(player_id) == name
      {name, GameController.get_game_state(pid)}
    end

    test "anyone playing may pause it, and anyone playing may resume it" do
      [{_, first}, {_, second}, {_, third} | _] = players = unique_players()
      {pid, _rematch_id} = start_private_table(players)
      game = GameController.get_game_state(pid).game_name

      for {_name, id} <- players do
        {:ok, view} = GameController.get_player_view(pid, id)
        assert %{can_pause: true, can_redeal: false, turn_ends: :bot} = view
      end

      assert GameController.pause(game, first) == :ok
      assert GameController.pause(game, third) == {:error, :already_paused}
      {:ok, view} = GameController.get_player_view(pid, third)
      assert %{paused: true, can_pause: true} = view
      assert GameController.unpause(game, second) == :ok
      refute GameController.get_game_state(pid).pause

      # Not once they have left the table.
      assert GameController.leave(game, third) == :ok
      assert GameController.pause(game, third) == {:error, :not_allowed}
      assert GameController.pause(game, second) == :ok
      assert GameController.unpause(game, third) == {:error, :not_allowed}
      assert GameController.unpause(game, first) == :ok
    end

    # Gabi and Brian, partners, with a bot beside each. Brian's page goes
    # in the middle of a hand, on their turn.
    defp brian_leaves_on_their_turn(opts \\ []) do
      override_timings(idle_timeout: 60_000, pause_timeout: 60_000)
      hold_bots()
      n = System.unique_integer([:positive])
      [gabi, brian] = for name <- ~w(gabi brian), do: "#{name}_#{n}"

      {pid, _rematch_id} =
        start_private_table([
          {"Gabi", gabi},
          {"Bot1", "bot_#{n}_a"},
          {"Brian", brian},
          {"Bot2", "bot_#{n}_b"}
        ])

      join_presence(pid, [gabi, brian])
      :sys.replace_state(pid, &%{&1 | current_player_id: opts[:turn] || brian})
      refute leave_presence(pid, [brian]).pause
      {pid, gabi, brian}
    end

    defp view_of(pid, id) do
      {:ok, view} = GameController.get_player_view(pid, id)
      view
    end

    test "pauses when the turn of a friend who left runs out, and goes on when they are back" do
      {pid, gabi, brian} = brian_leaves_on_their_turn()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{gabi}")
      send(pid, {:idle_timeout, brian, :bidding})

      state = GameController.get_game_state(pid)
      assert %{pause: %{by: :away}, turn_timer: nil, bids_placed: 0} = state
      assert state.auto_play_players == MapSet.new()
      assert [%{"e" => "pause", "away" => true, "p" => 2} | _] = state.events
      assert %{paused: true, away: ["Brian"], can_pause: true} = view_of(pid, gabi)
      # The page that comes back never shows a paused table.
      assert %{paused: false} = view_of(pid, brian)

      state = join_presence(pid, [brian])
      assert state.pause == nil
      assert [%{"e" => "unpause", "away" => true} | _] = state.events
      assert %{kind: :idle, player_id: ^brian} = state.turn_timer
      assert Process.read_timer(state.turn_timer.ref) > 55_000
      assert %{paused: false, away: []} = view_of(pid, gabi)
      # The friend who waited is shown it too.
      assert_receive {:update_state, %{paused: false}}
    end

    test "resumed without the friend, a bot plays for them until they are back" do
      {pid, gabi, brian} = brian_leaves_on_their_turn()
      game = GameController.get_game_state(pid).game_name
      send(pid, {:idle_timeout, brian, :bidding})
      assert GameController.unpause(game, gabi) == :ok

      state = GameController.get_game_state(pid)
      assert %{pause: nil, turn_timer: %{kind: :bot, player_id: ^brian}} = state
      assert MapSet.to_list(state.auto_play_players) == [brian]

      # Their turns no longer hold the game up.
      send(pid, {:bot_execute, brian, :bidding})
      assert %{pause: nil, bids_placed: 1} = GameController.get_game_state(pid)

      # Back, they have their seat; gone again, the table waits again.
      assert join_presence(pid, [brian]).auto_play_players == MapSet.new()
      :sys.replace_state(pid, &%{&1 | current_player_id: brian})
      leave_presence(pid, [brian])
      send(pid, {:idle_timeout, brian, :bidding})
      assert %{pause: %{by: :away}} = GameController.get_game_state(pid)
    end

    test "waits for a friend a bot had taken over from before they left" do
      {pid, _gabi, brian} = brian_leaves_on_their_turn()
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([brian])})
      send(pid, {:bot_execute, brian, :bidding})
      assert %{pause: %{by: :away}, bids_placed: 0} = GameController.get_game_state(pid)
    end

    test "one tap resumes and takes the seat back from a bot" do
      {pid, gabi, brian} = brian_leaves_on_their_turn()
      game = GameController.get_game_state(pid).game_name
      :sys.replace_state(pid, &%{&1 | auto_play_players: MapSet.new([gabi])})
      send(pid, {:idle_timeout, brian, :bidding})
      assert GameController.unpause(game, gabi) == :ok
      state = GameController.get_game_state(pid)
      assert {state.pause, MapSet.to_list(state.auto_play_players)} == {nil, [brian]}
    end

    test "a friend at the table who lets their turn run out has a bot play, with no pause" do
      {pid, gabi, _brian} = brian_leaves_on_their_turn()
      :sys.replace_state(pid, &%{&1 | current_player_id: gabi})
      send(pid, {:idle_timeout, gabi, :bidding})
      state = GameController.get_game_state(pid)
      assert {state.pause, MapSet.to_list(state.auto_play_players)} == {nil, [gabi]}
    end

    test "waits for a friend who left during the keep" do
      {pid, gabi, brian} = brian_leaves_on_their_turn()
      game = GameController.get_game_state(pid).game_name
      drive_bidding!(pid)
      send(pid, {:discard_idle_timeout, brian})
      state = GameController.get_game_state(pid)
      assert %{phase: :discard, pause: %{by: :away}, discard_timers: timers} = state
      assert timers == %{}

      # Everyone who still has cards to keep has their whole time again.
      assert GameController.unpause(game, gabi) == :ok
      %{discard_timers: timers} = GameController.get_game_state(pid)
      assert %{^gabi => %{kind: :idle, ref: ref}, ^brian => %{kind: :bot}} = timers
      assert Process.read_timer(ref) > GameController.timing(:discard_timeout) - 1_000
    end

    test "a friend who leaves for good while the table waits for them does not hold it up" do
      {pid, gabi, brian} = brian_leaves_on_their_turn()
      send(pid, {:idle_timeout, brian, :bidding})
      send(pid, {:abandon_game, brian})
      state = GameController.get_game_state(pid)
      assert %{pause: nil, turn_timer: %{kind: :bot, player_id: ^brian}} = state
      assert %{paused: false, away: []} = view_of(pid, gabi)
    end

    test "still waits for the friend once the one who waited has left too" do
      {pid, gabi, brian} = brian_leaves_on_their_turn()
      send(pid, {:idle_timeout, brian, :bidding})
      assert %{pause: %{by: :away}, waiting_place: true} = leave_presence(pid, [gabi])

      # The same table for the one who comes back first.
      assert %{pause: %{by: :away}, waiting_place: false} = join_presence(pid, [gabi])
      leave_presence(pid, [gabi])
      assert join_presence(pid, [brian]).pause == nil
    end

    test "a game from the public queue does not wait for one of several people" do
      hold_bots()
      pid = start_test_game(@humans)
      %{player_ids: [first | _] = players} = GameController.get_game_state(pid)
      :sys.replace_state(pid, &%{&1 | current_player_id: first})
      join_presence(pid, players)
      leave_presence(pid, [first])
      send(pid, {:idle_timeout, first, :bidding})
      state = GameController.get_game_state(pid)
      assert {state.pause, MapSet.to_list(state.auto_play_players)} == {nil, [first]}
    end

    test "the next game does not wait for a player who was away when it started" do
      hold_bots()
      n = System.unique_integer([:positive])
      [gabi, brian] = for name <- ~w(gabi brian), do: "#{name}_#{n}"
      bots = for seat <- ~w(a b), do: {"Bot", "bot_#{n}_#{seat}"}
      pid = start_test_game([{"Gabi", gabi}, {"Brian", brian} | bots])
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{away: [brian]}})
      join_presence(pid, [gabi])
      :sys.replace_state(pid, &%{&1 | current_player_id: brian})
      send(pid, {:bot_execute, brian, :bidding})
      assert %{pause: nil, bids_placed: 1} = GameController.get_game_state(pid)
    end

    test "counts the game it finished and waits for its players" do
      [{_, first} | _] = players = unique_players()
      {pid, _rematch_id} = start_private_table(players)

      state = drive_until_final_scoring!(pid)

      assert state.tally == Map.put(%{team1: 0, team2: 0}, state.winning_team, 1)
      assert GameController.player_view(state, first).table_open
      assert GameController.player_view(state, first).tally == state.tally

      # The wait is the hour, not the minutes a public game gives its final
      # scores; with nobody connected, the minute an empty table gets.
      assert state.unattended_timer != nil

      assert Process.read_timer(state.termination_timer_ref) >
               GameController.timing(:play_again_timeout)

      public = start_test_game(unique_players())
      state = drive_until_final_scoring!(public)
      assert state.tally == Map.put(%{team1: 0, team2: 0}, state.winning_team, 1)
      refute GameController.player_view(state, hd(state.player_ids)).table_open
      assert state.unattended_timer != nil

      wait = Process.read_timer(state.termination_timer_ref)
      assert wait > GameController.timing(:final_scoring_timeout)
      assert wait <= GameController.timing(:play_again_timeout)

      # A person alone with bots has nobody to wait for.
      [me | _] = unique_players()

      alone =
        start_test_game([me | for(n <- 1..3, do: {"Bot#{n}", "bot_#{Ecto.UUID.generate()}"})])

      send(alone, :transition_to_final_scoring)
      state = GameController.get_game_state(alone)

      assert Process.read_timer(state.termination_timer_ref) <=
               GameController.timing(:final_scoring_timeout)
    end

    test "the next game keeps the seats, with a bot for a player who left" do
      [{_, starter}, {_, away_1}, {_, away_2}, {_, quitter}] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{quitter}")
      {pid, rematch_id} = start_private_table(players)
      old_name = GameController.get_game_state(pid).game_name
      finish_game(pid, %{team1: 2, team2: 1})
      join_presence(pid, [starter])
      send(pid, {:abandon_game, quitter})

      ref = Process.monitor(pid)
      send(pid, {:next_game, starter})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      {_name, state} = next_game_of(starter)
      # The table moved its players on; it did not send them to the lobby.
      # The player who left hears the game is over.
      assert_received {:game_end, ^old_name}
      refute_received {:game_end, _}

      assert [^starter, ^away_1, ^away_2, "bot_" <> _ = bot] = state.player_ids
      assert state.player_map[bot] == "Bot1"
      assert state.player_map[starter] == "Player1"
      # A new bot partners one of them: the Games tally starts over.
      assert state.tally == %{team1: 0, team2: 0}
      assert {state.queue, state.lobby, state.rematch_id} == {"private", "abcd1234", rematch_id}
      assert state.phase == :bidding
      assert state.team_scores == %{team1: 0, team2: 0}

      # Bots hold the seats of the players whose pages were not at the table.
      assert state.auto_play_players == MapSet.new([away_1, away_2])
      assert ActiveGames.find_game(away_1) == state.game_name
      assert ActiveGames.find_game(quitter) == nil
    end

    test "the next game waits for everyone at the table, not for a page that has gone" do
      [{_, first}, {_, second}, {_, third}, {_, gone}] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [first, second, third])

      send(pid, {:next_game, first})
      send(pid, {:next_game, second})
      view = GameController.player_view(GameController.get_game_state(pid), first)
      assert view.ready

      assert Enum.map(view.next_seats, &{&1.ready, &1.away}) ==
               [{true, false}, {true, false}, {false, false}, {false, true}]

      # A second tap takes it back; changing partners takes no tap back.
      send(pid, {:not_ready, second})
      refute GameController.player_view(GameController.get_game_state(pid), second).ready
      send(pid, {:next_game, second})
      send(pid, {:swap_seat, first, 1})
      state = GameController.get_game_state(pid)
      assert state.phase == :final_scoring
      assert state.ready == MapSet.new([first, second])
      assert %{by: ^first, name: "Player1", n: 1} = state.partners_changed
      refute_received {:redirect, _}

      # Third's page goes: nobody left at the table has yet to tap.
      game = GameController.get_game_state(pid).game_name
      Website45sV3Web.Presence.untrack(self(), game, third)
      {_name, state} = next_game_of(first)
      assert state.player_ids == [second, first, third, gone]
      assert state.auto_play_players == MapSet.new([third, gone])
    end

    test "a table everyone has left starts no next game, whoever tapped before going" do
      [{_, first}, {_, second} | _] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [first, second])

      send(pid, {:next_game, first})
      leave_presence(pid, [first])
      state = leave_presence(pid, [second])

      assert state.phase == :final_scoring
      assert ActiveGames.find_game(first) == state.game_name

      # Back at the table, the tap from before still stands.
      join_presence(pid, [second])
      assert GameController.get_game_state(pid).phase == :final_scoring
      join_presence(pid, [first])
      send(pid, {:next_game, second})
      {_name, next} = next_game_of(first)
      assert next.phase == :bidding
    end

    test "a player who tapped and comes back to a table the rest have left gets the next game" do
      [{_, first}, {_, second} | _] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [first, second])

      send(pid, {:next_game, first})
      leave_presence(pid, [first])
      assert leave_presence(pid, [second]).phase == :final_scoring
      refute_received {:redirect, _}

      # Nobody at the table has yet to tap: a bot plays for the others.
      game = GameController.get_game_state(pid).game_name
      Website45sV3Web.Presence.track(self(), game, first, %{})
      send(pid, %Phoenix.Socket.Broadcast{event: "presence_diff"})
      {_name, next} = next_game_of(first)
      assert next.phase == :bidding
      assert MapSet.member?(next.auto_play_players, second)
      refute MapSet.member?(next.auto_play_players, first)
    end

    test "a ready player starts without the others, whose seats bots hold until they join" do
      [{_, first}, {_, second}, {_, third}, {_, gone}] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [first, second, third])

      # Not before a tap of their own: the offer goes to ready players alone.
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{second}")
      send(pid, {:start_now, first})
      assert GameController.get_game_state(pid).phase == :final_scoring
      send(pid, {:next_game, first})
      state = GameController.get_game_state(pid)
      assert GameController.player_view(state, first).can_start
      refute GameController.player_view(state, second).can_start
      send(pid, {:start_now, second})
      assert GameController.get_game_state(pid).phase == :final_scoring
      refute_received {:redirect, _}

      send(pid, {:start_now, first})
      {name, next} = next_game_of(first)
      # The others' pages are not moved: they are offered the game.
      assert_received {:started_without, "/game/" <> ^name}
      refute_received {:redirect, _}
      assert next.player_ids == [first, second, third, gone]
      assert next.auto_play_players == MapSet.new([second, third, gone])
      assert next.held == MapSet.new([second, third, gone])

      # A page at the new table does not take its seat back; a tap does.
      [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, name)
      state = join_presence(next_pid, [first, second])
      assert MapSet.member?(state.auto_play_players, second)
      send(next_pid, {:resume_control, second})
      state = GameController.get_game_state(next_pid)
      refute MapSet.member?(state.auto_play_players, second)
      assert state.held == MapSet.new([third, gone])
    end

    test "a bot is ready from the table's first tap; nobody ready, nobody may start" do
      unique = System.unique_integer([:positive])
      humans = for n <- 1..3, do: {"Player#{n}", "offer_h#{n}_#{unique}"}
      [{_, first}, {_, second} | _] = humans
      {pid, _rematch_id} = start_private_table(humans ++ [{"Bot1", "bot_offer_#{unique}"}])
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [first, second])
      view = fn -> GameController.player_view(GameController.get_game_state(pid), first) end

      assert Enum.map(view.().next_seats, & &1.ready) == [false, false, false, false]
      send(pid, {:next_game, first})
      assert Enum.map(view.().next_seats, & &1.ready) == [true, false, false, true]
      assert view.().can_start

      send(pid, {:not_ready, first})
      assert Enum.map(view.().next_seats, & &1.ready) == [false, false, false, false]
      refute view.().can_start
      send(pid, {:start_now, first})
      assert GameController.get_game_state(pid).phase == :final_scoring
    end

    test "only a player seated at a finished private table starts the next game" do
      [{_, first}, _, _, {_, quitter}] = players = unique_players()
      {pid, _rematch_id} = start_private_table(players)

      # Not while a game is being played.
      send(pid, {:next_game, first})
      assert GameController.get_game_state(pid).phase == :bidding

      finish_game(pid, %{team1: 1, team2: 0})
      send(pid, {:abandon_game, quitter})
      send(pid, {:next_game, quitter})
      send(pid, {:next_game, "somebody_else"})
      assert GameController.get_game_state(pid).phase == :final_scoring

      # Not from a public game.
      [{_, public_player} | _] = public_players = unique_players()
      public = start_test_game(public_players)
      finish_game(public, %{team1: 1, team2: 0})
      send(public, {:next_game, public_player})
      assert GameController.get_game_state(public).phase == :final_scoring
    end

    # A table whose link (the lobby it started from) is `table_id`, with a
    # bot in its last seat.
    defp start_linked_table do
      unique = System.unique_integer([:positive])
      players = Enum.take(unique_players(), 3) ++ [{"Bot1", "bot_#{unique}"}]
      pid = start_test_game(players)
      table_id = Ecto.UUID.generate()
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{id: table_id}})
      # Handled before the call is answered.
      GameController.get_game_state(pid)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, GameController.table_topic(table_id))
      {pid, table_id, players}
    end

    defp latecomer(name), do: {name, "late_#{System.unique_integer([:positive])}"}

    test "a newcomer from the table's link takes a bot's seat at once, mid-hand" do
      {pid, table_id, [{_, first} | _]} = start_linked_table()

      assert GameController.table_game(table_id) == pid
      assert GameController.table_game(Ecto.UUID.generate()) == nil
      assert GameController.table_id(pid) == table_id

      assert %{playing: true, seats: seats} = GameController.table(pid)

      assert Enum.map(seats, &{&1.name, &1.open}) ==
               [{"Player1", false}, {"Player2", false}, {"Player3", false}, {"Bot1", true}]

      {_, late_id} = late = latecomer("Late")
      assert {:error, :seat_not_open} = GameController.take_seat(pid, 0, late)
      assert {:error, :seat_not_open} = GameController.take_seat(pid, 7, late)
      assert {:error, :already_in_game} = GameController.take_seat(pid, 3, {"Player1", first})

      # It is the bot's turn: the newcomer has it, with the bot's cards.
      state = GameController.get_game_state(pid)
      bot = List.last(state.player_ids)
      :sys.replace_state(pid, &%{&1 | current_player_id: bot})
      cards = state.hands[bot]

      assert {:ok, name} = GameController.take_seat(pid, 3, late)
      assert_receive :table_changed
      state = GameController.get_game_state(pid)
      assert name == state.game_name
      assert List.last(state.player_ids) == late_id
      assert state.player_map[late_id] == "Late"
      assert state.hands[late_id] == cards
      refute Map.has_key?(state.hands, bot)
      assert state.current_player_id == late_id
      assert state.seat_bots == MapSet.new()
      assert ActiveGames.find_game(late_id) == name

      # Their seat is not open while their page is on its way, nor after.
      assert %{open: false, name: "Late"} = List.last(GameController.table(pid).seats)
      send(pid, :no_show_check)
      assert %{open: false} = List.last(GameController.table(pid).seats)

      # A bot plays for them until their page has connected.
      assert MapSet.member?(state.auto_play_players, late_id)
      join_presence(pid, [late_id])
      refute MapSet.member?(GameController.get_game_state(pid).auto_play_players, late_id)
      assert %{open: false, name: "Late"} = List.last(GameController.table(pid).seats)

      Process.unlink(pid)
      send(pid, :terminate_game)
      assert_receive :table_closed
    end

    test "a newcomer is refused a bot's seat when the server is full of people" do
      {pid, _table_id, [{_, first}, {_, second} | _]} = start_linked_table()
      Application.put_env(:website_45s_v3, :max_seated_players, ActiveGames.seated_count())
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_seated_players) end)

      {_, late_id} = late = latecomer("Late")
      assert {:error, :server_full} = GameController.take_seat(pid, 3, late)
      assert ActiveGames.find_game(late_id) == nil
      assert List.last(GameController.table(pid).seats).open

      # The seat of a player whose page is gone is one already counted.
      join_presence(pid, [first])
      leave_presence(pid, [first])
      assert {:ok, name} = GameController.take_seat(pid, 0, late)
      assert ActiveGames.find_game(late_id) == name
      assert ActiveGames.find_game(first) == nil

      # A player who left for good gave their place up: no room to come back.
      assert GameController.leave(name, second) == :ok
      assert ActiveGames.find_game(second) == nil
      seated = ActiveGames.seated_count()
      Application.put_env(:website_45s_v3, :max_seated_players, seated)
      assert {:error, :server_full} = GameController.take_seat(pid, 1, {"Player2", second})

      Application.put_env(:website_45s_v3, :max_seated_players, seated + 1)
      assert {:ok, ^name} = GameController.take_seat(pid, 1, {"Player2", second})
    end

    test "a newcomer can start a table again that paused on its only player's clock" do
      {pid, _table_id, [{_, first}, {_, second}, {_, third} | _]} = start_linked_table()
      game = GameController.get_game_state(pid).game_name

      # The others left; the one still playing ran out of time on their turn.
      assert GameController.leave(game, second) == :ok
      assert GameController.leave(game, third) == :ok
      :sys.replace_state(pid, &%{&1 | current_player_id: first, phase: :bidding})
      send(pid, {:idle_timeout, first, :bidding})
      assert %{pause: %{by: :idle}} = GameController.get_game_state(pid)

      # Someone sits: neither is alone now, and either may start it again.
      {_, late_id} = late = latecomer("Late")
      assert {:ok, _name} = GameController.take_seat(pid, 3, late)
      {:ok, view} = GameController.get_player_view(pid, late_id)
      assert %{paused: true, idle_paused: true, can_pause: true} = view

      send(pid, {:resume_control, late_id})
      refute GameController.get_game_state(pid).pause
      assert [%{"e" => "unpause", "p" => 3} | _] = GameController.get_game_state(pid).events
    end

    test "a newcomer whose page never comes opens their seat again" do
      {pid, _table_id, _players} = start_linked_table()
      {_, late} = latecomer("Late")
      assert {:ok, _name} = GameController.take_seat(pid, 3, {"Late", late})
      send(pid, :no_show_check)
      refute List.last(GameController.table(pid).seats).open

      send(pid, {:arrival_check, late})
      assert_receive :table_changed
      assert List.last(GameController.table(pid).seats).open
    end

    test "a seated player whose page dropped loses the seat to a newcomer" do
      {pid, _table_id, [{_, first} | _]} = start_linked_table()
      join_presence(pid, [first])
      assert %{open: false} = hd(GameController.table(pid).seats)

      leave_presence(pid, [first])
      assert_receive :table_changed
      assert %{open: true} = hd(GameController.table(pid).seats)

      {_, late} = latecomer("Late")
      assert {:ok, name} = GameController.take_seat(pid, 0, {"Late", late})

      state = GameController.get_game_state(pid)
      assert hd(state.player_ids) == late
      refute first in state.player_ids
      assert ActiveGames.find_game(first) == nil
      assert ActiveGames.find_game(late) == name
    end

    @tag :capture_log
    test "a newcomer in the trick winner's seat leads the next trick" do
      override_timings(trick_transition: 1_000, bot_move_delay: 60_000)
      {pid, _table_id, _players} = start_linked_table()
      state = drive!(pid, &(&1.phase == :playing and length(&1.played_cards) == 3))
      [{:transition_to_end_bid, _}] = drive_last_card!(pid, state)

      # The trick is on the table; its winner's page never came.
      state = GameController.get_game_state(pid)
      [%{player_id: winner} | _] = state.trick_winning_cards
      seat = GameEvents.seat(state, winner)
      send(pid, :no_show_check)
      {_, late} = latecomer("Late")
      assert {:ok, _name} = GameController.take_seat(pid, seat, {"Late", late})

      wait_until(fn -> GameController.get_game_state(pid).current_player_id != nil end, 300)
      assert GameController.get_game_state(pid).current_player_id == late
    end

    @tag :capture_log
    test "a discard clock of the player a newcomer replaced does nothing when it arrives" do
      override_timings(bot_move_delay: 60_000)
      {pid, _table_id, _players} = start_linked_table()
      state = drive!(pid, &(&1.phase == :discard))
      old = hd(state.player_ids -- state.received_discards_from)
      send(pid, :no_show_check)
      {_, late} = latecomer("Late")

      assert {:ok, _name} =
               GameController.take_seat(pid, GameEvents.seat(state, old), {"Late", late})

      # Fired just before the seat was taken, read just after.
      send(pid, {:discard_idle_timeout, old})
      state = GameController.get_game_state(pid)
      refute MapSet.member?(state.auto_play_players, old)
      refute Map.has_key?(state.discard_timers, old)
    end

    @tag :capture_log
    test "a newcomer in the bidder's seat during the deal leads" do
      override_timings(deal_display: 1_000, bot_move_delay: 60_000)
      {pid, _table_id, _players} = start_linked_table()
      state = drive!(pid, &(&1.phase == :playing and &1.deal != nil))
      {_bid, bidder, _suit} = state.winning_bid
      send(pid, :no_show_check)
      {_, late} = latecomer("Late")

      assert {:ok, _name} =
               GameController.take_seat(pid, GameEvents.seat(state, bidder), {"Late", late})

      wait_until(fn -> GameController.get_game_state(pid).deal == nil end, 300)
      assert GameController.get_game_state(pid).current_player_id == late
    end

    @tag :capture_log
    test "a next game that cannot start leaves the table as it was and tells its players" do
      {pid, table_id, [{_, starter}, {_, partner}, {_, quitter}, _bot]} = start_linked_table()

      for id <- [starter, partner, quitter],
          do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{id}")

      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [starter])
      send(pid, {:abandon_game, quitter})
      name = GameController.get_game_state(pid).game_name

      # One player in two seats: no game starts with that.
      :sys.replace_state(pid, &%{&1 | next_order: [0, 0, 1, 3]})
      send(pid, {:next_game, starter})

      assert_receive {:next_game_failed, ^name}
      assert_receive {:next_game_failed, ^name}
      refute_received {:next_game_failed, _}
      refute_received {:redirect, _}
      refute_received :table_closed

      # The link still opens this game, and its players are still seated.
      assert %{phase: :final_scoring, continued: false} = GameController.get_game_state(pid)
      assert GameController.table_game(table_id) == pid
      refute GameController.table_moving?(table_id)
      assert ActiveGames.find_game(starter) == name
      assert ActiveGames.find_game(partner) == name

      # The next tap works.
      :sys.replace_state(pid, &%{&1 | next_order: [0, 1, 2, 3]})
      ref = Process.monitor(pid)
      send(pid, {:next_game, starter})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      {_name, state} = next_game_of(starter)
      assert state.table_id == table_id
      wait_until(fn -> not GameController.table_moving?(table_id) end)
    end

    test "a draining slot starts no next game and gives the usual minute" do
      [{_, first} | _] = players = unique_players()
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})

      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(pid, :slot_draining)
      send(pid, {:next_game, first})

      state = GameController.get_game_state(pid)
      assert state.phase == :final_scoring
      refute GameController.player_view(state, first).table_open

      assert Process.read_timer(state.termination_timer_ref) <=
               GameController.timing(:final_scoring_timeout)
    end

    test "a table waiting for its next game is not closed by the all-bot timer" do
      players = unique_players()
      {pid, _rematch_id} = start_private_table(players)
      token = make_ref()

      # Bots finished the last hand for all four players, and nobody has
      # been back since; the all-bot timer was running.
      :sys.replace_state(pid, fn state ->
        %{
          state
          | phase: :final_scoring,
            winning_team: :team1,
            auto_play_players: MapSet.new(players, &elem(&1, 1)),
            all_bot_controlled_timer_ref: {make_ref(), token}
        }
      end)

      send(pid, {:all_bot_controlled_timeout, token})

      assert %{phase: :final_scoring, all_bot_controlled_timer_ref: nil} =
               GameController.get_game_state(pid)
    end

    test "the next game starts with every game slot on the server taken" do
      [{_, starter} | _] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
      # Under GameSupervisor, as in production, so the table counts.
      {:ok, pid} = GameController.start_game(unique_game_name(), players)
      on_exit(fn -> stop_game(pid) end)
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234"})
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [starter])

      put_max_games(GameSupervisor.game_count())
      send(pid, {:next_game, starter})

      {_name, state} = next_game_of(starter)
      assert state.phase == :bidding
    end

    test "the next game gives a bot the seat of a player now seated at another table" do
      [{_, starter}, {_, moved} | _] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [starter])

      # They sat down at another table without this one hearing them leave
      # (their page here, on a slot being replaced, gave up their record).
      ActiveGames.remove_player(moved, GameController.get_game_state(pid).game_name)
      [_ | others] = unique_players()
      other = start_test_game([{"Moved", moved} | others])
      other_name = GameController.get_game_state(other).game_name

      send(pid, {:next_game, starter})
      {_name, state} = next_game_of(starter)

      assert "bot_" <> _ = Enum.at(state.player_ids, 1)
      assert ActiveGames.find_game(moved) == other_name
    end

    test "a player seated at the table cannot take a second seat through its link" do
      {pid, _table_id, [{_, first} | _]} = start_linked_table()

      # Not even with their seat record gone.
      ActiveGames.remove_player(first, GameController.get_game_state(pid).game_name)

      assert {:error, :already_in_game} = GameController.take_seat(pid, 3, {"Player1", first})
    end

    test "a player who left the table takes their own seat back, whichever they tap" do
      {pid, _table_id, [{_, starter}, {_, leaver} | _]} = start_linked_table()
      join_presence(pid, [starter])
      name = GameController.get_game_state(pid).game_name

      :ok = GameController.leave(name, leaver)
      assert %{open: true} = Enum.at(GameController.table(pid).seats, 1)
      assert {:ok, ^name} = GameController.take_seat(pid, 3, {"Player2", leaver})

      state = GameController.get_game_state(pid)
      assert Enum.at(state.player_ids, 1) == leaver
      assert Enum.count(state.player_ids, &(&1 == leaver)) == 1
      assert "bot_" <> _ = Enum.at(state.player_ids, 3)
      refute MapSet.member?(state.abandoned_players, leaver)
      assert ActiveGames.find_game(leaver) == name

      join_presence(pid, [leaver])
      refute MapSet.member?(GameController.get_game_state(pid).auto_play_players, leaver)
    end

    test "leaving as the table starts its next game gives up the seat in the next game" do
      [{_, starter}, {_, leaver} | _] = players = unique_players()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
      {pid, rematch_id} = start_private_table(players)
      old_name = GameController.get_game_state(pid).game_name
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [starter, leaver])

      # The starter's Next game, the last one the table waits for, and the
      # leave reach the old game together and Next game is handled first,
      # so the game stops with the leave unanswered.
      send(pid, {:next_game, leaver})
      ref = Process.monitor(pid)
      :sys.suspend(pid)
      send(pid, {:next_game, starter})
      leave = Task.async(fn -> GameController.leave(old_name, leaver, rematch_id) end)
      wait_until(fn -> leave_queued?(pid, leaver) end)
      :sys.resume(pid)

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert Task.await(leave) == :ok

      assert_receive {:redirect, "/game/" <> name}
      [{new_pid, _}] = Registry.lookup(Website45sV3.Registry, name)
      on_exit(fn -> stop_game(new_pid) end)
      assert MapSet.member?(GameController.get_game_state(new_pid).abandoned_players, leaver)
      assert ActiveGames.find_game(leaver) == nil
    end

    test "leaving a table that has gone leaves the player's game at another table alone" do
      [{_, player} | _] = players = unique_players()
      {pid, rematch_id} = start_private_table(players)
      old_name = GameController.get_game_state(pid).game_name
      stop_game(pid)

      [_ | others] = unique_players()
      {other, _other_rematch_id} = start_private_table([{"Player1", player} | others])
      other_name = GameController.get_game_state(other).game_name

      assert :ok = GameController.leave(old_name, player, rematch_id)

      refute MapSet.member?(GameController.get_game_state(other).abandoned_players, player)
      assert ActiveGames.find_game(player) == other_name
    end

    defp start_solo_table do
      n = System.unique_integer([:positive])
      human = "solo_#{n}"
      bots = for seat <- 1..3, do: {"Bot#{seat}", "bot_#{n}_#{seat}"}
      pid = start_test_game([{"Me", human} | bots])
      table_id = Ecto.UUID.generate()
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{id: table_id}})
      game = GameController.get_game_state(pid).game_name
      Process.unlink(pid)
      {pid, game, human}
    end

    test "the last player leaving for another table can take the seat back" do
      override_timings(move_grace: 100)
      {pid, game, human} = start_solo_table()
      ref = Process.monitor(pid)

      assert :ok = GameController.leave(game, human, nil, moving: true)
      assert MapSet.member?(GameController.get_game_state(pid).abandoned_players, human)
      assert ActiveGames.find_game(human) == nil

      # The table they went to refused them.
      assert {:ok, ^game} = GameController.take_seat(pid, 1, {"Me", human})
      state = GameController.get_game_state(pid)
      assert Enum.at(state.player_ids, 0) == human
      refute MapSet.member?(state.abandoned_players, human)
      assert state.moving == %{}
      assert ActiveGames.find_game(human) == game

      # The wait running out ends nothing now.
      refute_receive {:DOWN, ^ref, _, _, _}, 250
    end

    test "a game its last player left for another table ends when they do not come back" do
      override_timings(move_grace: 100)
      {pid, game, human} = start_solo_table()
      ref = Process.monitor(pid)

      assert :ok = GameController.leave(game, human, nil, moving: true)
      assert Process.alive?(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
    end

    test "the last player leaving for good ends the game at once" do
      {pid, game, human} = start_solo_table()
      ref = Process.monitor(pid)

      assert :ok = GameController.leave(game, human)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
    end

    test "a seat whose player never came opens once they have had their time" do
      {pid, _table_id, [{_, first} | _]} = start_linked_table()
      join_presence(pid, [first])

      assert {:error, :seat_not_open} = GameController.take_seat(pid, 1, latecomer("Late"))
      assert [false, false, false, true] = Enum.map(GameController.table(pid).seats, & &1.open)

      send(pid, :no_show_check)

      assert [false, true, true, true] = Enum.map(GameController.table(pid).seats, & &1.open)
      assert {:ok, _name} = GameController.take_seat(pid, 1, latecomer("Late"))
    end

    test "a no-show who comes after all closes their seat on the link's page" do
      {pid, _table_id, [{_, first}, {_, no_show} | _]} = start_linked_table()
      join_presence(pid, [first])
      send(pid, :no_show_check)
      assert %{open: true} = Enum.at(GameController.table(pid).seats, 1)
      assert_receive :table_changed
      assert_receive :table_changed
      refute_received :table_changed

      join_presence(pid, [no_show])

      assert_receive :table_changed
      assert %{open: false} = Enum.at(GameController.table(pid).seats, 1)
    end

    test "a newcomer in a no-show's seat plays the next game; other no-shows keep theirs" do
      {pid, _table_id, [{_, starter}, {_, no_show}, {_, unclaimed} | _]} = start_linked_table()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
      join_presence(pid, [starter])
      send(pid, :no_show_check)
      {_, late} = latecomer("Late")
      assert {:ok, _name} = GameController.take_seat(pid, 1, {"Late", late})
      assert ActiveGames.find_game(no_show) == nil

      finish_game(pid, %{team1: 1, team2: 0})
      send(pid, {:next_game, starter})
      {_name, state} = next_game_of(starter)

      assert [^starter, ^late, ^unclaimed, _bot] = state.player_ids
    end

    test "a waiting table nobody is at ends after the minute; anyone there keeps it" do
      {pid, _table_id, [{_, first} | _]} = start_linked_table()
      finish_game(pid, %{team1: 1, team2: 0})
      join_presence(pid, [first])
      assert GameController.get_game_state(pid).unattended_timer == nil

      leave_presence(pid, [first])
      assert {_ref, _token} = GameController.get_game_state(pid).unattended_timer

      ref = Process.monitor(pid)
      {_ref, token} = GameController.get_game_state(pid).unattended_timer
      send(pid, {:unattended_timeout, token})
      # Ending writes the game's log.
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
      assert_receive :table_closed, 2_000
    end

    test "a newcomer at the table starts the Games tally over" do
      {pid, _table_id, _players} = start_linked_table()
      :sys.replace_state(pid, &%{&1 | tally: %{team1: 2, team2: 1}})

      assert {:ok, _name} = GameController.take_seat(pid, 3, latecomer("Late"))

      assert GameController.get_game_state(pid).tally == %{team1: 0, team2: 0}
    end

    test "the players at a waiting table see a bot in the seat of a player who leaves" do
      [{_, first}, _, _, {_, quitter}] = players = unique_players()
      {pid, _rematch_id} = start_private_table(players)
      finish_game(pid, %{team1: 1, team2: 0})
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")
      join_presence(pid, [first, quitter])

      send(pid, {:abandon_game, quitter})

      assert_receive {:update_state, %{next_seats: [_, _, _, %{name: "Bot1", bot: true}]}}
    end

    defp next_order(pid), do: GameController.get_game_state(pid).next_order

    test "a player still at a finished table trades places in the next game's seats" do
      [{_, first}, {_, second}, _, {_, quitter}] = players = unique_players()
      {pid, _rematch_id} = start_private_table(players)

      # Not while a game is being played.
      send(pid, {:swap_seat, first, 1})
      assert next_order(pid) == [0, 1, 2, 3]

      finish_game(pid, %{team1: 1, team2: 0})
      send(pid, {:abandon_game, quitter})
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{first}")
      join_presence(pid, [first])
      assert_receive {:update_state, %{next_seats: [_, _, _, _]}}

      # Not from a player who left, a stranger, or for a place that is not
      # one of the four, or their own.
      for message <- [
            {:swap_seat, quitter, 0},
            {:swap_seat, "somebody_else", 0},
            {:swap_seat, first, 4},
            {:swap_seat, first, -1},
            {:swap_seat, first, "1"},
            {:swap_seat, first, nil},
            {:swap_seat, first, 0}
          ],
          do: send(pid, message)

      assert next_order(pid) == [0, 1, 2, 3]
      refute_received {:update_state, _}

      send(pid, {:swap_seat, first, 1})
      assert next_order(pid) == [1, 0, 2, 3]
      assert_receive {:update_state, %{next_seats: [%{seat: 1}, %{seat: 0, you: true} | _]}}

      # The second player, now first, takes the place of the seat a bot
      # will play for the player who left.
      send(pid, {:swap_seat, second, 3})
      assert next_order(pid) == [3, 0, 2, 1]

      view = GameController.player_view(GameController.get_game_state(pid), first)

      assert Enum.map(view.next_seats, &{&1.seat, &1.name, &1.you, &1.bot}) == [
               {3, "Bot1", false, true},
               {0, "Player1", true, false},
               {2, "Player3", false, false},
               {1, "Player2", false, false}
             ]

      # Not at a public game, nor while the slot drains.
      [{_, public_player} | _] = public_players = unique_players()
      public = start_test_game(public_players)
      finish_game(public, %{team1: 1, team2: 0})
      send(public, {:swap_seat, public_player, 1})
      assert next_order(public) == [0, 1, 2, 3]

      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(pid, {:swap_seat, first, 0})
      assert next_order(pid) == [3, 0, 2, 1]

      assert GameController.player_view(GameController.get_game_state(pid), first).next_seats ==
               nil
    end

    test "the next game seats the order chosen; a newcomer and a new bot go with their seats" do
      {pid, table_id, [{_, starter}, {_, second}, {_, quitter}, _bot]} = start_linked_table()
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
      {_, late} = latecomer("Late")

      # Late takes the bot's seat, which is the place the starter then
      # moves to: Late follows that seat to the starter's old place.
      assert {:ok, _name} = GameController.take_seat(pid, 3, {"Late", late})
      finish_game(pid, %{team1: 2, team2: 1})
      join_presence(pid, [starter, late])
      send(pid, {:abandon_game, quitter})
      send(pid, {:swap_seat, starter, 3})
      send(pid, {:swap_seat, starter, 1})
      assert next_order(pid) == [3, 0, 2, 1]

      # The view names who will sit where.
      view = GameController.player_view(GameController.get_game_state(pid), starter)

      assert Enum.map(view.next_seats, &{&1.name, &1.bot}) == [
               {"Late", false},
               {"Player1", false},
               {"Bot1", true},
               {"Player2", false}
             ]

      send(pid, {:next_game, starter})
      send(pid, {:next_game, late})
      {_name, state} = next_game_of(starter)

      assert [^late, ^starter, "bot_" <> _ = new_bot, ^second] = state.player_ids
      assert state.player_map[new_bot] == "Bot1"
      assert state.table_id == table_id
      assert state.tally == %{team1: 0, team2: 0}
    end

    test "the Games tally goes with its partners: kept, moved across, or started over" do
      for {swaps, tally} <- [
            # Partners trade places within their pair.
            {[{0, 2}], %{team1: 2, team2: 1}},
            # The two pairs trade sides.
            {[{0, 1}, {2, 3}], %{team1: 1, team2: 2}},
            # Back where they were.
            {[{0, 1}, {0, 0}], %{team1: 2, team2: 1}},
            # New partners.
            {[{0, 1}], %{team1: 0, team2: 0}}
          ] do
        [{_, starter} | _] = players = unique_players()
        ids = Enum.map(players, &elem(&1, 1))
        Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{starter}")
        {pid, _rematch_id} = start_private_table(players)
        finish_game(pid, %{team1: 2, team2: 1})
        join_presence(pid, [starter])

        # `{seat, position}`: the player in this game's `seat` moves.
        for {seat, position} <- swaps, do: send(pid, {:swap_seat, Enum.at(ids, seat), position})
        order = next_order(pid)

        send(pid, {:next_game, starter})
        {_name, state} = next_game_of(starter)
        Phoenix.PubSub.unsubscribe(Website45sV3.PubSub, "user:#{starter}")

        assert state.player_ids == Enum.map(order, &Enum.at(ids, &1)), inspect(swaps)
        assert state.tally == tally, inspect(swaps)
      end
    end
  end

  describe "active-game tracking and abandonment" do
    test "starting a game registers its human players" do
      players = unique_players()
      game_name = unique_game_name()
      {:ok, pid} = GameController.start_link({game_name, players})
      on_exit(fn -> stop_game(pid) end)

      for {_name, id} <- players do
        assert ActiveGames.find_game(id) == game_name
      end
    end

    test "abandoning hands the seat to a bot and frees the session" do
      [{_, quitter_id} | _] = players = unique_players()
      game_name = unique_game_name()
      {:ok, pid} = GameController.start_link({game_name, players})
      on_exit(fn -> stop_game(pid) end)

      send(pid, {:abandon_game, quitter_id})
      state = GameController.get_game_state(pid)

      assert MapSet.member?(state.abandoned_players, quitter_id)
      assert MapSet.member?(state.auto_play_players, quitter_id)
      assert ActiveGames.find_game(quitter_id) == nil

      # The other seats are untouched.
      for {_name, id} <- tl(players) do
        assert ActiveGames.find_game(id) == game_name
        refute MapSet.member?(state.abandoned_players, id)
      end
    end

    test "the other players see a bot in the seat as soon as its player leaves" do
      pid = start_test_game(@humans)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:human_1")
      join_presence(pid, ["human_1", "human_3"])
      assert_receive {:update_state, %{bot_ids: []}}

      send(pid, {:abandon_game, "human_3"})

      assert_receive {:update_state, %{bot_ids: ["human_3"], phase: :bidding}}
    end

    test "an abandoned player cannot resume control of their seat" do
      [{_, quitter_id} | _] = players = unique_players()
      {:ok, pid} = GameController.start_link({unique_game_name(), players})
      on_exit(fn -> stop_game(pid) end)

      send(pid, {:abandon_game, quitter_id})
      send(pid, {:resume_control, quitter_id})
      state = GameController.get_game_state(pid)

      assert MapSet.member?(state.auto_play_players, quitter_id)
      assert MapSet.member?(state.abandoned_players, quitter_id)
    end

    test "a move from a player who has abandoned is ignored" do
      # Their bot waits, so only the player's own bid could move the game.
      override_timings(bot_move_delay: 60_000)
      pid = start_test_game(unique_players())
      leaver = GameController.get_game_state(pid).current_player_id
      send(pid, {:abandon_game, leaver})

      # A tab they still have open on the table sends a bid.
      send(pid, {:player_bid, leaver, "15", :hearts})

      state = GameController.get_game_state(pid)
      assert state.bids_placed == 0
      assert MapSet.member?(state.auto_play_players, leaver)
    end

    test "leave/3 gives up the seat for good before it returns" do
      [{_, quitter} | _] = players = unique_players()
      game_name = unique_game_name()
      {:ok, pid} = GameController.start_link({game_name, players})
      on_exit(fn -> stop_game(pid) end)

      assert :ok = GameController.leave(game_name, quitter)

      assert ActiveGames.find_game(quitter) == nil
      assert MapSet.member?(:sys.get_state(pid).abandoned_players, quitter)
    end

    test "leave/3 of a game that has ended, with no game after it, returns" do
      [{_, player} | _] = players = unique_players()
      game_name = unique_game_name()
      {:ok, pid} = GameController.start_link({game_name, players})
      stop_game(pid)

      assert :ok = GameController.leave(game_name, player, Ecto.UUID.generate())
      assert :ok = GameController.leave(unique_game_name(), player)
    end

    test "abandonment survives the end of a round" do
      [{_, quitter_id} | _] = players = unique_players()
      {:ok, pid} = GameController.start_link({unique_game_name(), players})
      on_exit(fn -> stop_game(pid) end)

      send(pid, {:abandon_game, quitter_id})
      # :end_scoring rebuilds most of the state for the next round.
      send(pid, :end_scoring)
      state = GameController.get_game_state(pid)

      assert MapSet.member?(state.abandoned_players, quitter_id)
    end
  end

  describe "a finished game's saved scores" do
    setup do
      owner = Sandbox.start_owner!(Website45sV3.Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
    end

    test "are the final scores each player saw, for the players only" do
      pid = start_test_game(@humans)
      Process.unlink(pid)
      ref = Process.monitor(pid)
      %{game_name: game, player_ids: ids} = drive_until_final_scoring!(pid)
      live = for id <- ids, do: elem(GameController.get_player_view(pid, id), 1)

      assert FinishedGame.view(game, hd(ids)) == :error
      send(pid, :terminate_game)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      for {id, live} <- Enum.zip(ids, live) do
        assert {:ok, saved} = FinishedGame.view(game, id)
        # Every field a live view has, so the page can show either.
        assert Enum.sort(Map.keys(saved)) == Enum.sort(Map.keys(live))

        same = [:game_name, :phase, :player_ids, :player_map, :team_scores]
        same = same ++ [:team_1_history, :team_2_history, :table_open, :rematch_id]
        assert Map.take(saved, same) == Map.take(live, same)
        assert Tuple.delete_at(saved.winning_bid, 2) == Tuple.delete_at(live.winning_bid, 2)
      end

      assert FinishedGame.view(game, "someone_else") == :error
      assert FinishedGame.view("no_such_game", hd(ids)) == :error

      Website45sV3.Repo.update_all(GameLog, set: [events: nil])
      assert FinishedGame.view(game, hd(ids)) == :error
    end

    test "are not kept for a game left before its end" do
      {pid, game, human} = start_solo_game()
      Process.unlink(pid)
      ref = Process.monitor(pid)
      send(pid, {:abandon_game, human})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

      assert FinishedGame.view(game, human) == :error
    end
  end

  ## Game-driving helpers

  # The three players who bid before the dealer, in bidding order.
  defp bidders_before_dealer(state) do
    dealer_index = Enum.find_index(state.player_ids, &(&1 == state.dealing_player_id))
    for offset <- 1..3, do: Enum.at(state.player_ids, rem(dealer_index + offset, 4))
  end

  defp bid!(pid, player, bid, suit) do
    state = GameController.get_game_state(pid)
    assert state.current_player_id == player
    send(pid, {:player_bid, player, bid, suit})
    wait_for_change(pid, state)
  end

  defp join_presence(pid, players) do
    game = GameController.get_game_state(pid).game_name
    for player <- players, do: Website45sV3Web.Presence.track(self(), game, player, %{})
    sync_presence(pid)
  end

  defp leave_presence(pid, players) do
    game = GameController.get_game_state(pid).game_name
    for player <- players, do: Website45sV3Web.Presence.untrack(self(), game, player)
    sync_presence(pid)
  end

  defp sync_presence(pid) do
    send(pid, %Phoenix.Socket.Broadcast{event: "presence_diff"})
    GameController.get_game_state(pid)
  end

  defp put_max_games(max) do
    previous = Application.get_env(:website_45s_v3, :max_concurrent_games)
    Application.put_env(:website_45s_v3, :max_concurrent_games, max)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:website_45s_v3, :max_concurrent_games, previous),
        else: Application.delete_env(:website_45s_v3, :max_concurrent_games)
    end)
  end

  # Plays the fourth card of the trick in `state`; returns the transitions
  # the game then has waiting.
  defp drive_last_card!(pid, state) do
    send(pid, next_move(state))
    wait_for_change(pid, state)
    Enum.map(GameController.get_game_state(pid).transitions, &elem(&1, 1))
  end

  # Whether a call of `request` waits in the game's mailbox.
  defp call_queued?(pid, request) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, ^request}, &1))
  end

  # Whether `player_id`'s leave/3 call waits in the game's mailbox.
  defp leave_queued?(pid, player_id) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _from, {:leave, ^player_id, _, _}}, &1))
  end

  defp override_timings(overrides) do
    previous = Application.get_env(:website_45s_v3, :game_timings, [])
    Application.put_env(:website_45s_v3, :game_timings, Keyword.merge(previous, overrides))
    on_exit(fn -> Application.put_env(:website_45s_v3, :game_timings, previous) end)
  end

  # Counts the messages received by the traced `pid` matching `match?`.
  defp collect_traced(pid, match?, count \\ 0) do
    receive do
      {:trace, ^pid, :receive, message} ->
        collect_traced(pid, match?, if(match?.(message), do: count + 1, else: count))
    after
      0 -> count
    end
  end

  # Injects a hand that is one card away from its fifth trick: `winners`
  # are the four tricks already won, `table` the cards already played to
  # the fifth, and `to_play` the current player's last card.
  defp final_trick(pid, opts) do
    card = fn {player, value, suit} -> %{player_id: player, card: Card.new(value, suit)} end
    {to_play_player, to_play_value, to_play_suit} = opts[:to_play]
    to_play_card = Card.new(to_play_value, to_play_suit)
    winners = Enum.map(opts[:winners], card)

    round_scores =
      Enum.reduce(winners, %{team1: 0, team2: 0}, fn %{player_id: player}, scores ->
        team = Rules.team_for(Enum.map(@humans, &elem(&1, 1)), player)
        Map.update!(scores, team, &(&1 + 5))
      end)

    :sys.replace_state(pid, fn state ->
      %{
        state
        | phase: :playing,
          current_player_id: to_play_player,
          hands: Map.new(state.player_ids, &{&1, []}) |> Map.put(to_play_player, [to_play_card]),
          played_cards: opts[:table] |> Enum.map(card) |> Enum.reverse(),
          suit_led: opts[:table] |> List.first() |> elem(2),
          trump: opts[:trump],
          trick_winning_cards: Enum.reverse(winners),
          round_scores: round_scores,
          legal_moves: %{},
          winning_bid: {15, "human_1", opts[:trump]},
          actions: []
      }
    end)

    send(pid, {:play_card, to_play_player, to_play_card})
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never became true")

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  # Bids 15 hearts with the first player to act, then passes the rest.
  defp drive_bidding!(pid) do
    drive!(pid, fn state -> state.phase != :bidding end)
  end

  defp drive_discards!(pid) do
    drive!(pid, fn state -> state.phase not in [:bidding, :discard] end)
  end

  defp drive_until_final_scoring!(pid) do
    drive!(pid, fn state -> state.phase == :final_scoring end)
  end

  # Steps the game forward (bid, discard, play) until `done?.(state)`.
  defp drive!(pid, done?, steps \\ 0)

  defp drive!(_pid, _done?, steps) when steps > 20_000 do
    flunk("game did not reach the expected state within #{steps} steps")
  end

  defp drive!(pid, done?, steps) do
    state = GameController.get_game_state(pid)

    if done?.(state) do
      state
    else
      case next_move(state) do
        nil ->
          # waiting on a game-internal transition timer
          Process.sleep(2)

        message ->
          send(pid, message)
          wait_for_change(pid, state)
      end

      drive!(pid, done?, steps + 1)
    end
  end

  # The scripted move for the current state: the first bidder bids 15
  # hearts and everyone else passes, players keep their first five cards,
  # and the first legal card is played.
  defp next_move(%{phase: :bidding, current_player_id: player} = state) when player != nil do
    {highest, _, _} = state.winning_bid

    cond do
      state.bagged -> {:player_bid, player, "15", :hearts}
      highest == 0 -> {:player_bid, player, "15", :hearts}
      true -> {:player_bid, player, "0", :pass}
    end
  end

  defp next_move(%{phase: :discard} = state) do
    case state.player_ids -- state.received_discards_from do
      [] ->
        nil

      [player | _] ->
        keep = state.hands[player] |> Enum.take(5) |> Enum.map(&Card.encode/1)
        {:confirm_discard, player, keep}
    end
  end

  defp next_move(%{phase: :playing, current_player_id: player} = state) when player != nil do
    hand = state.hands[player]
    legal = Map.get(state.legal_moves, player, hand)
    {:play_card, player, List.first(legal) || List.first(hand)}
  end

  defp next_move(_state), do: nil

  defp wait_for_change(pid, previous_state, waited \\ 0) do
    if waited > 2_000 do
      flunk("game state did not change after an action")
    end

    state = GameController.get_game_state(pid)

    if fingerprint(state) == fingerprint(previous_state) do
      Process.sleep(2)
      wait_for_change(pid, previous_state, waited + 2)
    else
      :ok
    end
  end

  defp fingerprint(state) do
    {
      state.phase,
      state.current_player_id,
      state.winning_bid,
      length(state.actions),
      length(state.played_cards),
      length(state.received_discards_from),
      length(state.trick_winning_cards),
      state.team_scores
    }
  end

  defp all_cards do
    for suit <- [:hearts, :diamonds, :clubs, :spades], value <- 1..13 do
      %Card{value: value, suit: suit}
    end
  end
end
