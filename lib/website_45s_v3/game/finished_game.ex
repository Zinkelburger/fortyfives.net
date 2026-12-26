defmodule Website45sV3.Game.FinishedGame do
  @moduledoc """
  The final scores of a game whose process is gone, read back from its
  saved log (`GameLog`, `GameEvents`) for the players who were in it.
  """

  alias Website45sV3.Analytics
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.Variant

  require Logger

  # `GameController.player_view/2` of a table where nothing is left to do.
  @view %{
    phase: :final_scoring,
    current_player_id: nil,
    dealing_player_id: nil,
    hand: [],
    hand_counts: %{},
    legal_moves: [],
    actions: [],
    bids: %{},
    bagged: false,
    suit_led: nil,
    trump: nil,
    played_cards: [],
    received_discards_from: [],
    tricks_won: %{},
    trick_winner_id: nil,
    deadline: nil,
    rematch_id: nil,
    table_open: false,
    seats_open: false,
    table_id: nil,
    next_seats: nil,
    auto_playing: false,
    abandoned: false,
    kept: %{},
    deal: nil,
    hand_points: nil,
    high_trump: nil,
    ready: false,
    can_start: false,
    partners_changed: nil,
    can_pause: false,
    can_redeal: false,
    can_watch: false,
    turn_total: nil,
    turn_ends: :bot,
    paused: false,
    idle_paused: false,
    away: [],
    pause_deadline: nil
  }

  @doc """
  The final scores as `player_id` saw them, in the shape of
  `GameController.player_view/2`. `:error` unless the game was played to the
  end, its log is still kept and the player had a seat in it.
  """
  @spec view(String.t(), String.t()) :: {:ok, map()} | :error
  def view(game_name, player_id) do
    with %{ended: "finished", events: log} <- saved(game_name),
         {:ok, %{"players" => players, "events" => events} = document} <- GameEvents.decode(log),
         true <- Enum.any?(players, &(&1["id"] == player_id and not &1["bot"])),
         [_ | _] = scores <- Enum.filter(events, &(&1["e"] == "score")) do
      variant = GameEvents.variant(document)
      {:ok, build(game_name, variant, Enum.sort_by(players, & &1["seat"]), events, scores)}
    else
      _ -> :error
    end
  end

  # A database too busy to answer costs the player these scores, not the
  # page: they get the lobby.
  defp saved(game_name) do
    Analytics.get_game_log_by_name(game_name)
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Exqlite.Error] ->
      Logger.warning("Finished game #{game_name} not read: #{Exception.message(error)}")
      nil
  end

  defp build(game_name, variant, players, events, scores) do
    ids = Enum.map(players, & &1["id"])
    last = List.last(scores)
    teams = Enum.with_index(Variant.teams(variant), 1)

    Map.merge(@view, %{
      game_name: game_name,
      variant: variant,
      tally: Variant.for_teams(variant, 0),
      player_ids: ids,
      player_map: Map.new(players, &{&1["id"], &1["name"]}),
      bot_ids: for(%{"bot" => true, "id" => id} <- players, do: id),
      winning_bid: winning_bid(events, ids),
      team_scores: Map.new(teams, fn {team, n} -> {team, last["t#{n}"]} end),
      history:
        Map.new(teams, fn {team, n} ->
          {team, Enum.map(scores, &history_entry(&1["t#{n}"], &1["d#{n}"]))}
        end)
    })
  end

  # Each bid beats the one before it, so the last that is not a pass won the
  # last hand. It decides the game when both teams are past the line.
  defp winning_bid(events, ids) do
    events
    |> Enum.reverse()
    |> Enum.find(&(&1["e"] == "bid" and is_integer(&1["v"]) and &1["v"] > 0))
    |> case do
      %{"v" => bid, "p" => seat} -> {bid, Enum.at(ids, seat), nil}
      nil -> {0, nil, nil}
    end
  end

  @doc """
  A hand on the score sheet: the team's total after it and what it changed,
  `"35 +15"`, `"-20 -20"` or `"35 0"`.
  """
  def history_entry(total, change) when change > 0, do: "#{total} +#{change}"
  def history_entry(total, change), do: "#{total} #{change}"
end
