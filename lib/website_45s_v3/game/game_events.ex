defmodule Website45sV3.Game.GameEvents do
  @moduledoc """
  The per-game event log kept by `Website45sV3.Game.GameController` and
  persisted on `Website45sV3.Game.GameLog` when the game ends.

  The log is for analytics: every deal, bid, discard, card, trick and score,
  plus the things that hint at confusion (idle timeouts, players leaving and
  coming back, abandonment), each stamped with milliseconds since the game
  started and with whether a bot or a human acted.

  Events are flat maps with short keys so the JSON compresses well and stays
  easy to read for a person or a model:

      %{"t" => 4210, "e" => "bid", "p" => 2, "v" => 20, "s" => "hearts", "b" => false}

  Players are referred to by seat index (0 up, queue join order) and cards by
  `Card.encode/1` strings such as `"10_hearts"`. The whole log is gzipped
  JSON; `decode/1` reverses `finalize/2`.

  `"variant"` names the game played (`Website45sV3.Game.Variant`; absent
  before v2.0.1.76, when every game was four players in two teams). A `score`
  event has each team's change and total: `d1` and `t1`, `d2` and `t2`, and
  so on, a team being the seats whose number modulo the variant's sides is
  the same.
  """

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.Variant

  @format_version 1

  @doc """
  The state keys the log needs: an empty event list and the start clock.
  """
  def init do
    %{
      events: [],
      started_at: System.monotonic_time(:millisecond),
      started_at_utc: DateTime.utc_now()
    }
  end

  @doc """
  Prepends an event to the game state's log. `attrs` must be JSON-safe.
  """
  def log(state, type, attrs \\ %{}) do
    event =
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.merge(%{"t" => elapsed_ms(state), "e" => type})

    %{state | events: [event | state.events]}
  end

  @doc """
  The seat index of a player id, the way players are named in the log.
  """
  def seat(state, player_id), do: Enum.find_index(state.player_ids, &(&1 == player_id))

  @doc """
  Every seat's hand as encoded card lists, in seat order.
  """
  def hands(state) do
    Enum.map(state.player_ids, fn id -> cards(Map.get(state.hands, id, [])) end)
  end

  def cards(cards), do: Enum.map(cards, &Card.encode/1)

  @doc """
  The `GameLog` attributes for a game that has ended: the summary columns and
  the gzipped JSON log. `reason` is `:normal` or `{:error, reason}`.
  """
  def finalize(state, reason) do
    events = Enum.reverse(state.events)
    winner = winner(state)

    document = %{
      "v" => @format_version,
      "game" => state.game_name,
      "variant" => state.variant.id,
      "started_at" => DateTime.to_iso8601(state.started_at_utc),
      "players" =>
        Enum.with_index(state.player_ids, fn id, seat ->
          %{
            "seat" => seat,
            # The anonymous seat id, which joins a seat to the visitor's
            # site events and replays.
            "id" => id,
            "name" => Map.get(state.player_map, id, "Anonymous"),
            "bot" => MapSet.member?(state.seat_bots, id)
          }
        end),
      "queue" => queue(state),
      "lobby" => Map.get(state, :lobby),
      # The lobby offered for another game; the next game's "lobby" when
      # they take it, which chains a private table's games together. It is
      # the table's own lobby when the table has a link.
      "rematch_lobby" => lobby_tag(Map.get(state, :table_id) || Map.get(state, :rematch_id)),
      "ended" => ended(state, reason),
      "winner" => winner,
      "events" => events
    }

    %{
      game_name: state.game_name,
      ended: ended(state, reason),
      duration_ms: elapsed_ms(state),
      hands: length(state.history.team1),
      human_count: length(state.player_ids) - MapSet.size(state.seat_bots),
      queue: queue(state),
      variant: state.variant.id,
      lobby: Map.get(state, :lobby),
      winner: winner,
      team1_score: state.team_scores.team1,
      team2_score: state.team_scores.team2,
      event_count: length(events),
      events: :zlib.gzip(Jason.encode!(document))
    }
  end

  @doc """
  Decodes a log produced by `finalize/2`.
  """
  def decode(nil), do: {:error, :no_events}

  def decode(binary) when is_binary(binary) do
    Jason.decode(:zlib.gunzip(binary))
  rescue
    ErlangError -> {:error, :corrupt}
  end

  @doc """
  The game a decoded log is of (`Website45sV3.Game.Variant`).
  """
  def variant(document), do: Variant.get(document["variant"]) || Variant.default()

  @doc """
  How the game ended, as stored in `game_logs.ended`: "finished", "abandoned"
  or "crash".
  """
  def ended(_state, {:error, _}), do: "crash"
  def ended(%{phase: :final_scoring}, _reason), do: "finished"
  # Won, and everyone left before the final scores came up.
  def ended(%{winning_team: team}, _reason) when team != nil, do: "finished"
  def ended(_state, _reason), do: "abandoned"

  @doc """
  The queue that started the game: "public" or "private".
  """
  def queue(state), do: Map.get(state, :queue, "public")

  defp lobby_tag(nil), do: nil
  defp lobby_tag(id), do: PrivateQueueManager.lobby_tag(id)

  @doc """
  Milliseconds since the game started.
  """
  def elapsed_ms(state), do: System.monotonic_time(:millisecond) - state.started_at

  # The game decides the winner (`Rules.score_round/4`: when both teams
  # cross the line in one hand the bidders win, whatever the scores say),
  # so the log reports what it decided rather than re-deriving it.
  defp winner(state) do
    case Map.get(state, :winning_team) do
      nil -> nil
      team -> Atom.to_string(team)
    end
  end
end
