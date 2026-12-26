defmodule Website45sV3.Game.Partners do
  @moduledoc """
  Who sits across from whom in a lobby whose game has partners
  (`Website45sV3.Game.Variant`): seats 0 and 2 against 1 and 3, or with six
  players 0 and 3, 1 and 4, 2 and 5. `next/2` is what the lobbies' swap
  button does.
  """
  alias Website45sV3.Game.Variant

  # Seat 0 stays and the others go round, in an order that gives every
  # player each of the others as a partner once before it starts over.
  @rounds %{2 => [1, 2, 3], 3 => [3, 1, 2, 5, 4]}

  @doc """
  The next pairing of the players who are seated (`%{player_id => seat}`):
  every seat but 0 goes round, as many times as it takes for the teams to
  change. Open seats do not count, so with two players it puts the other
  player on your side and then against you; with one there is nothing to
  change and the seats come back as they were, as they do without partners.
  """
  def next(seats, variant \\ Variant.default()) do
    if Variant.partners?(variant), do: next_pairing(seats, variant.sides), else: seats
  end

  defp next_pairing(seats, sides) do
    round = @rounds[sides]
    teams = teams(seats, sides)

    seats
    |> Stream.iterate(&turn(&1, round))
    |> Stream.drop(1)
    |> Stream.take(length(round) - 1)
    |> Enum.find(seats, &(teams(&1, sides) != teams))
  end

  defp turn(seats, round), do: Map.new(seats, fn {id, seat} -> {id, next_seat(seat, round)} end)

  defp next_seat(0, _round), do: 0

  defp next_seat(seat, round) do
    at = Enum.find_index(round, &(&1 == seat))
    Enum.at(round, rem(at + 1, length(round)))
  end

  defp teams(seats, sides) do
    seats
    |> Enum.group_by(fn {_id, seat} -> rem(seat, sides) end, fn {id, _seat} -> id end)
    |> Map.values()
    |> MapSet.new(&MapSet.new/1)
  end
end
