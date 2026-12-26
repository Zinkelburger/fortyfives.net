defmodule Website45sV3.Game.Matchmaking do
  @moduledoc """
  Helpers shared by the public queue and private lobby managers: display-name
  assignment for anonymous players, game-name generation, and starting games.
  """
  require Logger

  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.QueueHolders

  @doc """
  Assigns a display name to a joining player. Anonymous players get a unique
  `AnonymousN` name based on the players already in the queue; a name
  someone there already goes by, whatever its case, gets a number ("Mom 2").
  """
  def assign_display_name(incoming_name, players) do
    if String.trim(incoming_name) in ["", "Anonymous"] do
      assign_anonymous_name(players)
    else
      taken = MapSet.new(players, fn {name, _id} -> String.downcase(name) end)

      Stream.iterate(2, &(&1 + 1))
      |> Stream.map(&"#{incoming_name} #{&1}")
      |> then(&Stream.concat([incoming_name], &1))
      |> Enum.find(&(not MapSet.member?(taken, String.downcase(&1))))
    end
  end

  @doc """
  `players` with `player_id` going by `name` (`assign_display_name/2`
  against everyone else), in the same place.
  """
  def rename(players, player_id, name) do
    others = Enum.reject(players, fn {_name, id} -> id == player_id end)
    assigned = assign_display_name(name, others)
    Enum.map(players, fn {old, id} -> if id == player_id, do: {assigned, id}, else: {old, id} end)
  end

  defp assign_anonymous_name(players) do
    anonymous_numbers =
      players
      |> Enum.flat_map(fn {name, _id} ->
        case Regex.run(~r/^Anonymous(\d+)$/, name) do
          [_, num] -> [String.to_integer(num)]
          _ -> []
        end
      end)

    next_anonymous_number =
      case anonymous_numbers do
        [] -> 1
        _ -> Enum.max(anonymous_numbers) + 1
      end

    "Anonymous#{next_anonymous_number}"
  end

  @doc """
  Starts a game for the given `{name, user_id}` players and redirects them to
  it. Returns `:ok`, or `{:error, reason}` if the game could not be started
  (in which case no players were redirected).

  A private table passes `rematch_id:`, the lobby its players can gather in
  again once the game is over, and `lobby:`, the tag of the lobby it started
  from. `variant:` is the id of the game played (`Website45sV3.Game.Variant`).
  `queue:` names the queue in the log line. `table:` is what the game
  is told about its table: the `id` its link opens and, for a table's next
  game, what the game before it hands over (see `GameController`).
  `replacing:` names the game that a next game takes over from (a public
  game's too, which has no `rematch_id:`): the game cap
  lets it through (see `GameSupervisor`), and its players' seat records may
  point there (see `ActiveGames.claim/4`). `retry: true` marks a start tried again after the
  game cap refused it, so the refusal is not logged as a warning again. The
  first refusal sends each player's `user:<id>` topic `:server_full`.
  """
  def start_game(players, opts \\ []) do
    game_name = create_unique_game_name()

    with {:ok, game_pid} <-
           GameController.start_game(
             game_name,
             players,
             Keyword.take(opts, [:replacing, :variant])
           ),
         :ok <- set_table(game_pid, opts) do
      {bots, humans} = Enum.split_with(players, fn {_name, id} -> bot_id?(id) end)
      human_ids = Enum.map_join(humans, ", ", fn {_name, id} -> QueueHolders.short_id(id) end)
      lobby = if opts[:lobby], do: " #{opts[:lobby]}", else: ""

      Logger.info(
        "Game #{game_name} starting from the #{opts[:queue] || "public"} queue#{lobby}: " <>
          "#{length(humans)} human(s) [#{human_ids}], #{length(bots)} bot(s)",
        # The caller may be the game before this one, whose name is in its
        # Logger metadata.
        game: game_name
      )

      send_to_game(players, game_name, get_in(opts, [:table, :held]) || [])

      :ok
    else
      # A full queue or lobby tries again every second while the server is
      # at its game cap: warned about, and its players told, once, not every
      # second.
      {:error, :too_many_games} ->
        level = if opts[:retry], do: :debug, else: :warning
        Logger.log(level, "Game #{game_name} not started: the server is full")
        unless opts[:retry], do: tell_server_full(players)
        {:error, :too_many_games}

      # Retried every second until the slot is taken back or empty.
      {:error, :draining} ->
        Logger.debug("Game #{game_name} not started: the slot is draining")
        {:error, :draining}

      # Retried like a full server; the retry drops the busy players.
      {:error, {:already_in_game, ids}} ->
        Logger.info(
          "Game #{game_name} not started: seated in another game: " <>
            Enum.map_join(ids, ", ", &QueueHolders.short_id/1)
        )

        {:error, :already_in_game}

      {:error, reason} ->
        Logger.error("Failed to start game #{game_name}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Every player's page goes to the game, except those of the players a
  # table's next game was started without (`held`): they stay on its final
  # scores, which offer them the game.
  defp send_to_game(players, game_name, held) do
    for {_name, user_id} <- players do
      kind = if user_id in held, do: :started_without, else: :redirect

      Phoenix.PubSub.broadcast(
        Website45sV3.PubSub,
        "user:#{user_id}",
        {kind, "/game/#{game_name}"}
      )
    end
  end

  # The lobby pages of a table that is full and still waiting say why.
  defp tell_server_full(players) do
    for {_name, user_id} <- players,
        do: Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{user_id}", :server_full)
  end

  # Before anyone is redirected, so every seat's first view has it and the
  # table's link opens the game from the moment its lobby is gone. The caller
  # is a lobby or the table's previous game, so a new game that crashes or
  # hangs on it must not take the caller down: it is stopped instead, which
  # frees the seats it registered (ActiveGames' monitor), and the start fails
  # like any other.
  defp set_table(game_pid, opts) do
    table = opts[:table] || %{}

    cond do
      rematch_id = opts[:rematch_id] ->
        GameController.private_table(game_pid, rematch_id, opts[:lobby], table)

      table != %{} ->
        GameController.bots_play(game_pid, table.away, table.held)

      true ->
        :ok
    end
  catch
    :exit, reason ->
      stop_game(game_pid)
      {:error, {:set_table, reason}}
  end

  defp stop_game(game_pid) do
    ref = Process.monitor(game_pid)
    Process.exit(game_pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    end
  end

  defp bot_id?("bot_" <> _), do: true
  defp bot_id?(_id), do: false

  @doc """
  Generates a random 12-character game name that is not currently registered.
  """
  def create_unique_game_name do
    game_name = generate_game_name()

    case Registry.lookup(Website45sV3.Registry, game_name) do
      [] -> game_name
      _other -> create_unique_game_name()
    end
  end

  defp generate_game_name do
    :crypto.strong_rand_bytes(8)
    |> Base.encode16()
    |> String.slice(0, 12)
  end
end
