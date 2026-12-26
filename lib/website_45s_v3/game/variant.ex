defmodule Website45sV3.Game.Variant do
  @moduledoc """
  The games a private table can play: how many players, and who plays with
  whom. The public queue always plays `default/0`, four players in two teams.

  A game has `sides`, and a seat's side is its number modulo that count
  (`side/2`). In a partners game the players of a side sit across from each
  other (seats 0 and 2 against 1 and 3; 0 and 3, 1 and 4, 2 and 5). In
  cutthroat there are as many sides as players: everyone for themselves.

  Everything else is the same game: five cards each, one bid each, the
  3-card kitty to the bidder, 5 a trick and 5 for the highest trump, first
  to 120. With six players everyone keeps at least two cards: after 6 x 5 + 3
  only 19 are left to draw from. (The analysis board has its own list,
  `Website45sV3.Analysis.Variant`, of the games it has a trained bot for.)
  """

  @enforce_keys [:id, :players, :sides]
  defstruct [:id, :players, :sides, min_keep: 1]

  @type id :: String.t()
  @type team :: :team1 | :team2 | :team3 | :team4 | :team5 | :team6
  @type t :: %__MODULE__{id: id(), players: 2..6, sides: 2..6, min_keep: 1..2}

  @teams [:team1, :team2, :team3, :team4, :team5, :team6]
  @default "team4"

  @doc "Every game, fewest players first."
  def all do
    [
      %__MODULE__{id: "ct2", players: 2, sides: 2},
      %__MODULE__{id: "ct3", players: 3, sides: 3},
      %__MODULE__{id: "team4", players: 4, sides: 2},
      %__MODULE__{id: "ct4", players: 4, sides: 4},
      %__MODULE__{id: "ct5", players: 5, sides: 5},
      %__MODULE__{id: "team6", players: 6, sides: 3, min_keep: 2},
      %__MODULE__{id: "ct6", players: 6, sides: 6, min_keep: 2}
    ]
  end

  def ids, do: Enum.map(all(), & &1.id)

  @doc "Four players, two teams of two."
  def default, do: get(@default)

  @doc "The game called `id`, or `nil`."
  def get(id), do: Enum.find(all(), &(&1.id == id))

  @doc "Whether players have partners."
  def partners?(%__MODULE__{players: players, sides: sides}), do: sides < players

  @doc "The game's seats, 0 up."
  def seats(%__MODULE__{players: players}), do: Enum.to_list(0..(players - 1))

  def side(%__MODULE__{sides: sides}, seat), do: rem(seat, sides)

  @doc "The seat of `seat`'s partner."
  def across(%__MODULE__{players: players, sides: sides}, seat), do: rem(seat + sides, players)

  @doc "The seats as they are drawn: each pair of partners, or everyone in one group."
  def groups(%__MODULE__{} = variant) do
    if partners?(variant),
      do: variant |> seats() |> Enum.group_by(&side(variant, &1)) |> Map.values(),
      else: [seats(variant)]
  end

  @doc "The sides' names in scores and logs."
  def teams(%__MODULE__{sides: sides}), do: Enum.take(@teams, sides)

  @doc "The team a seat plays for in a game of `sides` sides."
  def team(sides, seat) when is_integer(sides), do: Enum.at(@teams, rem(seat, sides))

  @doc "`value` for every side."
  def for_teams(%__MODULE__{} = variant, value), do: Map.new(teams(variant), &{&1, value})

  @doc "The game in a few words, for the private table's menu."
  def label(%__MODULE__{players: 4, sides: 4}), do: "4 players, cutthroat"
  def label(%__MODULE__{players: 6, sides: 6}), do: "6 players, cutthroat"

  def label(%__MODULE__{players: players, sides: sides}) when sides < players,
    do: "#{players} players, #{sides} teams"

  def label(%__MODULE__{players: players}), do: "#{players} players"
end
