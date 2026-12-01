defmodule Website45sV3.Game.Partners do
  @moduledoc """
  A lobby's four seats, 0 to 3: seats 0 and 2 are partners against 1 and 3.
  `next/1` is what the lobbies' swap button does.
  """

  @doc """
  The next pairing of the players who are seated (`%{player_id => seat}`):
  seats 1-3 go round, as many times as it takes for the teams to change.
  Open seats do not count, so with two players it puts the other player on
  your side and then against you; with one there is nothing to change and
  the seats come back as they were.
  """
  def next(seats) do
    teams = teams(seats)

    seats
    |> Stream.iterate(&turn/1)
    |> Stream.drop(1)
    |> Stream.take(2)
    |> Enum.find(seats, &(teams(&1) != teams))
  end

  # Seat 0 stays; 1, 2 and 3 go round.
  defp turn(seats), do: Map.new(seats, fn {id, seat} -> {id, next_seat(seat)} end)

  defp next_seat(0), do: 0
  defp next_seat(seat), do: rem(seat, 3) + 1

  defp teams(seats) do
    seats
    |> Enum.group_by(fn {_id, seat} -> rem(seat, 2) end, fn {id, _seat} -> id end)
    |> Map.values()
    |> MapSet.new(&MapSet.new/1)
  end
end
