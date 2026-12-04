defmodule Website45sV3.Analysis.Equivalent do
  @moduledoc """
  Cards a seat may play that are worth exactly the same.

  Two cards in one hand are equivalent when they are both trump or both of
  one plain suit, and no card that someone else might still hold ranks
  between them. Whichever is played, every trick goes the same way, so the
  hand is worth the same. With the 5, jack and ace of hearts of trump in one
  hand, leading any of them is the same lead.

  Trumps must also agree on reneging: the 5, jack and ace of hearts may be
  withheld when a lower trump is led and the others may not, so the ace of
  hearts and the ace of trump are never equivalent even with nothing
  between them.

  "Might still hold" is from the seat's own view: every card not yet
  played, not in its hand and not among its own discards. That way the
  board never tells a seat anything it couldn't know.

  The networks value each card alone and don't know this, so their values
  for equivalent cards can differ by several points (a card the bot rarely
  plays from such a hand is valued from few examples). `Advisor` gives each
  card in a group the group's best value.
  """
  alias Website45sV3.Analysis.Cards
  alias Website45sV3.Game.Card

  @doc """
  Groups of equivalent cards among `cards`, each with more than one card.
  `out` is every card the seat knows nobody else holds (played, its own
  hand, its own discards).
  """
  @spec groups([0..51], [0..51], 0..3) :: [[0..51]]
  def groups(cards, out, trump) do
    unseen = MapSet.difference(MapSet.new(0..51), MapSet.new(out))

    cards
    |> Enum.group_by(&kind(&1, trump))
    |> Enum.flat_map(fn {kind, same_kind} ->
      between = Enum.filter(unseen, &(kind(&1, trump) |> same_order?(kind)))

      same_kind
      |> Enum.sort_by(&strength(&1, trump), :desc)
      |> Enum.chunk_while([], &chunk(&1, &2, between, trump), fn acc ->
        {:cont, Enum.reverse(acc), []}
      end)
    end)
    |> Enum.filter(&match?([_, _ | _], &1))
  end

  # A run of cards breaks where an unseen card ranks between two of them.
  defp chunk(c, [], _between, _trump), do: {:cont, [c]}

  defp chunk(c, [prev | _] = acc, between, trump) do
    if Enum.any?(between, &strictly_between?(&1, c, prev, trump)),
      do: {:cont, Enum.reverse(acc), [c]},
      else: {:cont, [c | acc]}
  end

  # A trump with or without the right to renege, or a plain suit.
  defp kind(id, trump) do
    if Cards.trump?(id, trump),
      do: {:trump, reneg?(id, trump)},
      else: {:plain, Cards.suit(id)}
  end

  # The cards that rank among a kind: all trumps for a trump, the suit for a plain card.
  defp same_order?({:trump, _}, {:trump, _}), do: true
  defp same_order?(a, b), do: a == b

  defp reneg?(id, trump),
    do: id == Cards.ace_hearts() or (Cards.suit(id) == trump and Cards.value(id) in [5, 11])

  defp strength(id, trump) do
    if Cards.trump?(id, trump),
      do: Cards.trump_rank(id, trump),
      else: Card.eval_offsuite({Cards.suit_atom(Cards.suit(id)), Cards.value(id)})
  end

  defp strictly_between?(x, low, high, trump) do
    s = strength(x, trump)
    s > strength(low, trump) and s < strength(high, trump)
  end
end
