Code.require_file("rules_oracle_helper.exs", __DIR__)

defmodule Website45sV3.Game.RulesPageTest do
  @moduledoc """
  Rules the page (`learn.html.heex`) states that the game process once did
  not follow. Each test states the rule as the page gives it.
  """
  use ExUnit.Case, async: true

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.RulesOracle, as: O

  defp start_game(dealer_seat) do
    tag = System.unique_integer([:positive])
    ids = for i <- 0..3, do: "defect_h#{i}_#{tag}"
    {:ok, pid} = GenServer.start(GameController, {"defect_game_#{tag}", Enum.map(ids, &{&1, &1})})
    on_exit(fn -> Process.exit(pid, :kill) end)

    :sys.replace_state(pid, fn s ->
      %{
        s
        | dealing_player_id: Enum.at(ids, dealer_seat),
          current_player_id: Enum.at(ids, rem(dealer_seat + 1, 4))
      }
    end)

    {pid, ids}
  end

  defp act(pid, msg) do
    send(pid, msg)
    GameController.get_game_state(pid)
  end

  describe "a bagged dealer must bid 15 (rules page: Bidding)" do
    test "Rules.valid_bid?/5 refuses a bagged dealer's 20, 25 or 30" do
      for v <- [20, 25, 30], suit <- O.suits() do
        refute Rules.valid_bid?(v, suit, 0, true, true),
               "a bagged dealer was allowed to bid #{v} #{suit}"
      end
    end

    test "the game process refuses a bagged dealer's bid of 30" do
      {pid, ids} = start_game(0)
      for seat <- [1, 2, 3], do: act(pid, {:player_bid, Enum.at(ids, seat), "0", :pass})
      state = GameController.get_game_state(pid)
      assert state.bagged and state.current_player_id == Enum.at(ids, 0)

      state = act(pid, {:player_bid, Enum.at(ids, 0), "30", :clubs})

      assert state.phase == :bidding,
             "bagged dealer's 30 was accepted: winning bid #{inspect(state.winning_bid)}"
    end
  end

  describe "each player discards once (rules page: Discarding)" do
    test "a second keep from a player who already kept is refused" do
      {pid, ids} = start_game(0)
      act(pid, {:player_bid, Enum.at(ids, 1), "15", :hearts})
      for seat <- [2, 3, 0], do: act(pid, {:player_bid, Enum.at(ids, seat), "0", :pass})

      p = Enum.at(ids, 2)
      state = GameController.get_game_state(pid)
      assert state.phase == :discard
      hand = state.hands[p]

      state = act(pid, {:confirm_discard, p, Enum.map(hand, &Card.encode/1)})
      assert p in state.received_discards_from and length(state.hands[p]) == 5

      # Changing the keep after confirming it, before the draw.
      state = act(pid, {:confirm_discard, p, [Card.encode(hd(hand))]})

      assert length(state.hands[p]) == 5,
             "a confirmed keep was changed: #{O.show(hand)} -> #{O.show(state.hands[p])}, " <>
               "discard pile #{O.show(state.discard_pile)}"
    end
  end

  describe "the dealer replenishes hands starting with the player to their left (rules page: Discarding)" do
    test "with seat 1 dealing, seat 2 draws first" do
      {pid, ids} = start_game(1)
      act(pid, {:player_bid, Enum.at(ids, 2), "15", :hearts})
      for seat <- [3, 0, 1], do: act(pid, {:player_bid, Enum.at(ids, seat), "0", :pass})

      state = GameController.get_game_state(pid)
      assert state.phase == :discard
      next_cards = Enum.take(state.deck.cards, 4)
      kept = Map.new(ids, fn id -> {id, hd(state.hands[id])} end)

      state =
        Enum.reduce(ids, state, fn id, _ ->
          act(pid, {:confirm_discard, id, [Card.encode(kept[id])]})
        end)

      assert state.phase == :playing
      left = Enum.at(ids, 2)
      drew = state.hands[left] -- [kept[left]]

      assert MapSet.new(drew) == MapSet.new(next_cards),
             "seat 2 (dealer's left) drew #{O.show(drew)}; the next four cards #{O.show(next_cards)} " <>
               "went to seat #{Enum.find_index(ids, fn id -> MapSet.subset?(MapSet.new(next_cards), MapSet.new(state.hands[id])) end)}"
    end
  end
end
