defmodule Website45sV3.Game.Deal do
  @moduledoc """
  The deal after the keep, as the table shows it: the dealer gives each
  player in turn, from the dealer's left round to the dealer, the cards
  they need to have five again, one card at a time, with a beat between
  players. Nobody leads until the last card has landed.

  The server and the page share this one schedule. The server holds the
  bidder's lead for `total` milliseconds; the page throws each card at its
  `at`, so the two stay in step.
  """

  # Before the first card: the hands kept settle on the table.
  @lead 900
  # Between two cards to the same player.
  @card 250
  # From one player's last card to the next player's first.
  @switch 600
  # A card's flight from the dealer to its player.
  @flight 700
  # After the last card lands, before the lead: time to see who kept what.
  @hold 3000

  @type throw :: %{to: term(), at: non_neg_integer()}
  @type t :: %{throws: [throw()], total: non_neg_integer()}

  @doc """
  The schedule for players in deal order, given how many cards each kept.
  A player who kept five gets nothing and adds no beat.
  """
  @spec plan([term()], %{term() => non_neg_integer()}) :: t()
  def plan(order, kept) do
    {throws, last} =
      order
      |> Enum.map(&{&1, max(5 - Map.get(kept, &1, 5), 0)})
      |> Enum.reject(fn {_player, count} -> count == 0 end)
      |> Enum.reduce({[], nil}, fn {player, count}, {throws, last} ->
        start = if last, do: last + @switch, else: @lead
        mine = for n <- 0..(count - 1), do: %{to: player, at: start + n * @card}
        {throws ++ mine, start + (count - 1) * @card}
      end)

    total = if last, do: last + @flight + @hold, else: @lead + @hold
    %{throws: throws, total: total}
  end

  @doc "A card's flight time, the same on the page."
  @spec flight() :: pos_integer()
  def flight, do: @flight
end
