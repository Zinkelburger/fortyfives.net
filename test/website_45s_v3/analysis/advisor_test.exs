defmodule Website45sV3.Analysis.AdvisorTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Engine.Setup
  alias Website45sV3.Analysis.Net
  alias Website45sV3.Analysis.Variant

  # The browser's answer, made here the way analysis_net.mjs makes it.
  defp browser_values(plan) do
    policy = Net.policy(plan.variant <> "_values") || Net.policy(plan.variant)

    for %{net: net, base: base, cands: cands} <- Advisor.query(plan) do
      net = Map.fetch!(policy.nets, String.to_existing_atom(net))
      shared = Net.base(net, base)
      Enum.map(cands, &Net.tail(net, Net.add_rows(shared, net, &1)))
    end
  end

  # Positions through a hand: bids, the keep, cards.
  defp positions(variant_id) do
    variant = Variant.get!(variant_id)
    {:ok, state} = Engine.replay(%Setup{variant: variant, seed: 7, dealer: 0}, [])

    Stream.unfold(state, fn
      %{phase: :hand_over} ->
        nil

      state ->
        seat = hd(Engine.to_act(state))
        {:ok, next} = Engine.apply_action(state, Advisor.move(state, seat, []))
        {{state, seat}, next}
    end)
    |> Enum.to_list()
  end

  for variant <- ~w(team4 ct3) do
    @tag weights: variant
    test "#{variant}: the browser's values give the same options as the server's" do
      positions = positions(unquote(variant))
      kinds = for {s, seat} <- positions, do: elem(Engine.decision(s, seat), 0)
      assert :bid in kinds and :keep in kinds and :play in kinds

      for {state, seat} <- positions do
        plan = Advisor.plan(state, seat)
        assert {:ok, options} = Advisor.options_from(plan, browser_values(plan))
        assert options == Advisor.options(state, seat)
        assert Enum.all?(options, &is_float(&1.points))
      end
    end
  end

  @tag weights: "team4"
  test "an answer that does not fit the plan is refused" do
    {:ok, state} = Engine.replay(%Setup{variant: Variant.get!("team4"), seed: 7, dealer: 3}, [])
    plan = Advisor.plan(state, 0)
    good = browser_values(plan)

    assert {:ok, _} = Advisor.options_from(plan, good)
    # Integers are numbers too (a browser may send 0 for 0.0).
    assert {:ok, [%{points: p} | _]} =
             Advisor.options_from(plan, Enum.map(good, &Enum.map(&1, fn _ -> 0 end)))

    assert p === 0.0

    for bad <- [
          nil,
          [],
          tl(good),
          good ++ [[1.0]],
          [hd(good) ++ [1.0] | tl(good)],
          [["x"] | tl(good)],
          "1"
        ] do
      assert Advisor.options_from(plan, bad) == :error
    end
  end

  @tag weights: "team4"
  test "equivalent cards share the best value, and playing any of them is best" do
    # 25 clubs made with 5C JC AH 10C 10S in hand, to lead.
    alias Website45sV3.Analysis.Codec
    {:ok, setup, _, actions} = Codec.decode("AgABBggTKbwCAAAAAAACCAsAAQECBAMNADY")
    {:ok, state} = Engine.replay(setup, actions)
    options = Advisor.options(state, 0)
    top = for %{action: {:play, 0, c}, points: p} <- options, c in [30, 36, 0], do: p

    assert length(top) == 3 and length(Enum.uniq(top)) == 1
    assert hd(options).points == hd(top)
    # The bot still plays the card its network picked, whichever of the three that is.
    plan = Advisor.plan(state, 0)

    raw =
      for {%{cands: cands}, values} <- Enum.zip(plan.groups, browser_values(plan)),
          {{action, _}, q} <- Enum.zip(cands, values),
          do: {action, q}

    {picked, _} = Enum.max_by(raw, &elem(&1, 1))
    assert picked in [{:play, 0, 30}, {:play, 0, 36}, {:play, 0, 0}]
    assert hd(options).action == picked
    assert %{class: :best, loss: +0.0} = Advisor.judge(options, {:play, 0, 36})
    assert %{class: c} = Advisor.judge(options, {:play, 0, 48})
    assert c != :best
  end

  test "no plan without a decision or a network" do
    {:ok, state} = Engine.replay(%Setup{variant: Variant.get!("team4"), seed: 7, dealer: 3}, [])
    # Seat 1 is not to bid yet.
    assert Advisor.plan(state, 1) == nil
  end
end
