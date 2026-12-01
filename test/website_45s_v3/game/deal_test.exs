defmodule Website45sV3.Game.DealTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Game.Deal

  test "one card at a time to each player in turn, a beat between players" do
    plan =
      Deal.plan([:left, :partner, :right, :dealer], %{left: 2, partner: 5, right: 4, dealer: 1})

    assert plan.throws == [
             %{to: :left, at: 900},
             %{to: :left, at: 1150},
             %{to: :left, at: 1400},
             # Partner kept five: nothing, and no beat.
             %{to: :right, at: 2000},
             %{to: :dealer, at: 2600},
             %{to: :dealer, at: 2850},
             %{to: :dealer, at: 3100},
             %{to: :dealer, at: 3350}
           ]

    # The lead waits for the last card to land, and three seconds more.
    assert plan.total == 3350 + Deal.flight() + 3000
  end

  test "the longest deal, everyone keeping one, stays under ten seconds" do
    plan = Deal.plan([1, 2, 3, 4], %{1 => 1, 2 => 1, 3 => 1, 4 => 1})
    assert length(plan.throws) == 16
    assert plan.total < 10_000
  end

  test "nothing to deal when everyone keeps five" do
    assert Deal.plan([1, 2, 3, 4], %{1 => 5, 2 => 5, 3 => 5, 4 => 5}) == %{
             throws: [],
             total: 3900
           }
  end
end
