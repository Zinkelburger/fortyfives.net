defmodule Website45sV3.Game.Partners do
  @moduledoc """
  Who sits across from whom in a lobby whose game has partners
  (`Website45sV3.Game.Variant`): seats 0 and 2 against 1 and 3, or with six
  players 0 and 3, 1 and 4, 2 and 5. `next/3` is what a swap button does:
  one stands between every two teams, so there is one with four players and
  there are three with six.
  """
  alias Website45sV3.Game.Variant

  @doc """
  The next way to split the players of two teams (`{side, side}`) between
  them, of those who are seated (`%{player_id => seat}`). The first team's
  first seat stays and the other three go round, as many times as it takes
  for the teams to change; everyone else stays put. Open seats do not
  count, so with two players it puts the other player on your side and then
  against you; with one there is nothing to change and the seats come back
  as they were, as they do without partners or for a team the game has not.
  """
  def next(seats, variant \\ Variant.default(), teams \\ {0, 1}) do
    if teams in swaps(variant), do: next_split(seats, variant, teams), else: seats
  end

  @doc "The two teams of each swap button, none in a game without partners."
  def swaps(variant) do
    if Variant.partners?(variant),
      do: for(a <- 0..(variant.sides - 1), b <- 0..(variant.sides - 1), a < b, do: {a, b}),
      else: []
  end

  @doc "Whether the button between `teams` has anyone to swap: two of `taken` are theirs."
  def swap?(taken, variant, {a, b}),
    do: Enum.count(taken, &(Variant.side(variant, &1) in [a, b])) >= 2

  defp next_split(seats, variant, {a, b}) do
    round = [b, Variant.across(variant, a), Variant.across(variant, b)]
    teams = teams(seats, variant)

    seats
    |> Stream.iterate(&turn(&1, round))
    |> Stream.drop(1)
    |> Stream.take(length(round) - 1)
    |> Enum.find(seats, &(teams(&1, variant) != teams))
  end

  defp turn(seats, round), do: Map.new(seats, fn {id, seat} -> {id, next_seat(seat, round)} end)

  defp next_seat(seat, round) do
    case Enum.find_index(round, &(&1 == seat)) do
      nil -> seat
      at -> Enum.at(round, rem(at + 1, length(round)))
    end
  end

  defp teams(seats, variant) do
    seats
    |> Enum.group_by(fn {_id, seat} -> Variant.side(variant, seat) end, fn {id, _} -> id end)
    |> Map.values()
    |> MapSet.new(&MapSet.new/1)
  end
end
