defmodule Website45sV3.Analysis.EquivalentTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Analysis.Cards
  alias Website45sV3.Analysis.Equivalent

  @values %{"A" => 1, "J" => 11, "Q" => 12, "K" => 13}
  @suits %{"H" => 0, "D" => 1, "C" => 2, "S" => 3}

  # "5C" is the five of clubs.
  defp ids(names) do
    for name <- names do
      {value, suit} = String.split_at(name, -1)
      Cards.id(@suits[suit], @values[value] || String.to_integer(value))
    end
  end

  defp groups(hand, played, trump), do: groups(hand, hand, played, trump)

  defp groups(legal, hand, played, trump) do
    legal
    |> ids()
    |> Equivalent.groups(ids(hand) ++ ids(played), Cards.suit_index(trump))
    |> Enum.map(&Enum.sort/1)
    |> Enum.sort()
  end

  test "the top three trumps in one hand are one lead" do
    assert groups(~w(5C JC AH 10C 10S), [], :clubs) == [Enum.sort(ids(~w(5C JC AH)))]
  end

  test "an unseen card between two cards splits them" do
    assert groups(~w(5C AH), [], :clubs) == []
    assert groups(~w(5C AH), ~w(JC), :clubs) == [Enum.sort(ids(~w(5C AH)))]
  end

  test "the ace of hearts and the ace of trump differ: only one may renege" do
    assert groups(~w(AH AC), ~w(5C JC), :clubs) == []
    assert groups(~w(AC KC), [], :clubs) == [Enum.sort(ids(~w(AC KC)))]
  end

  test "plain cards group within a suit, in that suit's order" do
    assert groups(~w(KS QS), [], :clubs) == [Enum.sort(ids(~w(KS QS)))]
    assert groups(~w(KS JS), [], :clubs) == []
    assert groups(~w(KS JS), ~w(QS), :clubs) == [Enum.sort(ids(~w(KS JS)))]
    # Low black cards run the other way: the 2 beats the 3.
    assert groups(~w(2S 3S), [], :clubs) == [Enum.sort(ids(~w(2S 3S)))]
    # The ace of hearts is trump, so it never sits between two hearts.
    assert groups(~w(2H AD), [], :clubs) == []
    assert groups(~w(KD QD), ~w(), :hearts) == [Enum.sort(ids(~w(KD QD)))]
  end

  test "different suits, or trump and plain, never group" do
    assert groups(~w(KS KD), [], :clubs) == []
    assert groups(~w(2C KS), [], :clubs) == []
  end

  test "a card the seat holds but may not play still fills the gap" do
    assert groups(~w(5C AH), ~w(5C JC AH), [], :clubs) == [Enum.sort(ids(~w(5C AH)))]
  end
end
