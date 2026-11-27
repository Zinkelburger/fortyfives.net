defmodule Website45sV3.Game.RulesOracle do
  @moduledoc """
  A third, deliberately naive statement of the 45s rules, written straight
  from the site's rules page (`learn.html.heex`) and sharing no code with
  `Website45sV3.Game.Card`/`Rules` or `Website45sV3.Analysis.Cards`/`Engine`.

  The rules tests compare both real implementations against it.

  Cards are `%Website45sV3.Game.Card{}`; seats are 0..3 and a seat's team is
  `rem(seat, 2)` (0 = team1, 1 = team2), as on the site.
  """

  alias Website45sV3.Game.Card

  @suits [:hearts, :diamonds, :clubs, :spades]
  @bids [15, 20, 25, 30]
  @goal 120

  # The rules page's lists, highest first. "AH" is the ace of hearts; every
  # other token is a card of the suit named.
  @trump_lists %{
    hearts: ~w(5 J A K Q 10 9 8 7 6 4 3 2),
    diamonds: ~w(5 J AH A K Q 10 9 8 7 6 4 3 2),
    clubs: ~w(5 J AH A K Q 2 3 4 6 7 8 9 10),
    spades: ~w(5 J AH A K Q 2 3 4 6 7 8 9 10)
  }
  @off_lists %{
    hearts: ~w(K Q J 10 9 8 7 6 5 4 3 2),
    diamonds: ~w(K Q J 10 9 8 7 6 5 4 3 2 A),
    clubs: ~w(K Q J A 2 3 4 5 6 7 8 9 10),
    spades: ~w(K Q J A 2 3 4 5 6 7 8 9 10)
  }

  def suits, do: @suits
  def bid_values, do: @bids
  def goal, do: @goal

  def deck, do: for(s <- @suits, v <- 1..13, do: %Card{suit: s, value: v})

  defp token(suit, "AH"), do: {suit, %Card{suit: :hearts, value: 1}}
  defp token(suit, "A"), do: {suit, %Card{suit: suit, value: 1}}
  defp token(suit, "J"), do: {suit, %Card{suit: suit, value: 11}}
  defp token(suit, "Q"), do: {suit, %Card{suit: suit, value: 12}}
  defp token(suit, "K"), do: {suit, %Card{suit: suit, value: 13}}
  defp token(suit, n), do: {suit, %Card{suit: suit, value: String.to_integer(n)}}

  @doc "The trumps of `trump`, highest first."
  def trumps(trump), do: Enum.map(@trump_lists[trump], &elem(token(trump, &1), 1))

  @doc "The off-suit cards of `suit`, highest first (no ace of hearts)."
  def offsuit(suit), do: Enum.map(@off_lists[suit], &elem(token(suit, &1), 1))

  def trump?(card, trump), do: card in trumps(trump)

  # Higher is better.
  def trump_strength(card, trump) do
    list = trumps(trump)
    length(list) - Enum.find_index(list, &(&1 == card))
  end

  def off_strength(card) do
    list = offsuit(card.suit)
    length(list) - Enum.find_index(list, &(&1 == card))
  end

  @doc "The top trumps, which may renege when a lower trump is led."
  def top_trumps(trump),
    do: [
      %Card{suit: trump, value: 5},
      %Card{suit: trump, value: 11},
      %Card{suit: :hearts, value: 1}
    ]

  @doc """
  Does `a` beat `b` in a trick? `led` is `:trump` or the off suit led.
  Only defined when at least one of the two can win the trick (a trump or
  a card of the led suit); otherwise returns `:neither`.
  """
  def beats(a, b, led, trump) do
    ca = class(a, led, trump)
    cb = class(b, led, trump)

    cond do
      ca == 0 and cb == 0 -> :neither
      ca != cb -> ca > cb
      ca == 2 -> trump_strength(a, trump) > trump_strength(b, trump)
      true -> off_strength(a) > off_strength(b)
    end
  end

  defp class(card, led, trump) do
    cond do
      trump?(card, trump) -> 2
      led != :trump and card.suit == led -> 1
      true -> 0
    end
  end

  @doc "`:trump` or the off suit a lead card calls for."
  def led_suit(lead, trump), do: if(trump?(lead, trump), do: :trump, else: lead.suit)

  @doc "Index (into play order) of the card that wins the trick."
  def trick_winner([lead | _] = cards, trump) do
    led = led_suit(lead, trump)
    indexed = Enum.with_index(cards)

    case Enum.filter(indexed, fn {c, _} -> trump?(c, trump) end) do
      [] ->
        indexed
        |> Enum.filter(fn {c, _} -> c.suit == led end)
        |> Enum.max_by(fn {c, _} -> off_strength(c) end)
        |> elem(1)

      trumps ->
        trumps |> Enum.max_by(fn {c, _} -> trump_strength(c, trump) end) |> elem(1)
    end
  end

  @doc """
  The legal plays from `hand` when `lead` (or nil when leading) was led.

  1. Follow suit if you can. 2. You can always play a trump. Reneging: when
  a trump is led, a player whose only trumps are top trumps (5, J, ace of
  hearts) that outrank the card led may throw anything; a top trump lower
  than the card led must still follow.
  """
  def legal(hand, nil, _trump), do: hand

  def legal(hand, lead, trump) do
    my_trumps = Enum.filter(hand, &trump?(&1, trump))

    if trump?(lead, trump) do
      lead_strength = trump_strength(lead, trump)

      reneg_all? =
        Enum.all?(my_trumps, fn c ->
          c in top_trumps(trump) and trump_strength(c, trump) > lead_strength
        end)

      if my_trumps == [] or reneg_all?, do: hand, else: my_trumps
    else
      following = Enum.filter(hand, &(&1.suit == lead.suit and not trump?(&1, trump)))
      if following == [], do: hand, else: following ++ my_trumps
    end
  end

  @doc """
  Legal bids, as `{value, suit}` with `{0, :pass}` for a pass, for the seat
  bidding when the high bid is `high` (0 if none). The dealer bids last, may
  hold at the high bid, and when everyone else passed is bagged at 15.
  """
  def legal_bids(high, dealer?) do
    if dealer? and high == 0 do
      for s <- @suits, do: {15, s}
    else
      [{0, :pass}] ++
        for v <- @bids, v > high or (dealer? and v == high), s <- @suits, do: {v, s}
    end
  end

  @doc """
  Scores a hand from its tricks, each `{plays, winner_seat}` with plays
  `[{seat, card}]`. Returns the round points per team (before any set
  back), the score changes, new totals and the winning team (0, 1 or nil).
  """
  def score_hand(tricks, trump, bid, bidder, {s0, s1}) do
    trumps_played =
      for {plays, _} <- tricks, {seat, c} <- plays, trump?(c, trump), do: {seat, c}

    points = round_points(tricks, trumps_played, trump)
    bt = rem(bidder, 2)
    made? = elem(points, bt) >= bid
    change = if made?, do: points, else: put_elem(points, bt, -bid)
    totals = {s0 + elem(change, 0), s1 + elem(change, 1)}

    %{
      points: points,
      made?: made?,
      change: change,
      totals: totals,
      winner: winner(totals, bt),
      trump_played?: trumps_played != []
    }
  end

  # 5 per trick, and 5 to the team that played the best trump.
  defp round_points(tricks, trumps_played, trump) do
    points =
      Enum.reduce(tricks, {0, 0}, fn {_plays, w}, acc ->
        add(acc, rem(w, 2), 5)
      end)

    case trumps_played do
      [] ->
        points

      list ->
        add(points, rem(elem(Enum.max_by(list, &trump_strength(elem(&1, 1), trump)), 0), 2), 5)
    end
  end

  # Both teams crossing in one hand: the bidding team wins.
  defp winner(totals, bidding_team) do
    case totals do
      {a, b} when a >= @goal and b >= @goal -> bidding_team
      {a, _} when a >= @goal -> 0
      {_, b} when b >= @goal -> 1
      _ -> nil
    end
  end

  defp add(t, i, n), do: put_elem(t, i, elem(t, i) + n)

  ## Mapping to the analysis engine's integer cards (suit * 13 + value - 1,
  ## suits hearts, diamonds, clubs, spades = 0..3), written independently.

  @sidx %{hearts: 0, diamonds: 1, clubs: 2, spades: 3}
  def to_id(%Card{suit: s, value: v}), do: @sidx[s] * 13 + v - 1
  def from_id(id), do: %Card{suit: Enum.at(@suits, div(id, 13)), value: rem(id, 13) + 1}
  def suit_index(s), do: @sidx[s]
  def suit_atom(i), do: Enum.at(@suits, i)

  @doc "Short name for failure messages, e.g. `10D`, `AH`."
  def show(%Card{suit: s, value: v}) do
    face = %{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}

    Map.get(face, v, Integer.to_string(v)) <>
      (s |> Atom.to_string() |> String.first() |> String.upcase())
  end

  def show(cards) when is_list(cards), do: Enum.map_join(cards, " ", &show/1)

  ## Seeded random helpers (explicit state, no process dictionary).

  def rng(seed), do: :rand.seed_s(:exsss, {seed, seed * 7 + 1, 4545})

  def pick(list, r) do
    {i, r} = :rand.uniform_s(length(list), r)
    {Enum.at(list, i - 1), r}
  end

  def uniform(n, r), do: :rand.uniform_s(n, r)

  def take_random(list, k, r) do
    Enum.reduce(1..k//1, {[], list, r}, fn _, {acc, rest, r} ->
      {c, r} = pick(rest, r)
      {[c | acc], List.delete(rest, c), r}
    end)
    |> then(fn {acc, _rest, r} -> {Enum.reverse(acc), r} end)
  end

  def shuffle(list, r), do: take_random(list, length(list), r)
end
