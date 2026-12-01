defmodule Website45sV3.Game.QueueStarter do
  @moduledoc """
  The public matchmaking queue. The first four have seats, 0 to 3, taken
  in join order and dealt in seat order: seats 0 and 2 are partners against
  1 and 3. `swap_partners/1` changes the pairing (`Partners.next/1`), as in
  a private lobby. Once all four seats are taken the game starts after
  `@start_countdown_ms`, or as soon as every seated player has tapped Ready
  (`ready/2`); bots are always ready.

  The process that adds a player (their lobby LiveView, or a bot) holds the
  place; once every such process has released it or exited, the player is
  out (see `QueueHolders`). So closing or navigating away from the lobby
  leaves the queue, even when the LiveView is killed without running
  `terminate/2`, unless another lobby page of the player is open: every
  such page holds the place (`hold_if_queued/2`) and shows it. `remove_player/1`
  (a tap on Leave) takes the player out whoever holds it. The bots a player
  added leave with them.

  Every change to who is waiting is broadcast on `topic/0` as
  `{:queue_players, version, players, seats}`: `players` in join order,
  `seats` the four seats in order, each a player or `nil`. `version` rises
  with each change, so a page can tell a broadcast it has already read past
  from a new one. It starts from the clock, so it also rises across a
  restart of this process. Each is followed by `{:queue_start, version,
  start}` (see `start/0`).
  """
  use GenServer
  require Logger

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.Partners
  alias Website45sV3.Game.QueueHolders
  alias Website45sV3.Security.RateLimiter

  # How soon a full queue whose game could not start (the server is at its
  # game cap) tries again.
  @retry_start_ms 1_000

  # How long a full table waits for the players to pick partners
  # (`config :queue_start_countdown_ms`; 0 starts it at once).
  @start_countdown_ms 5_000

  # API
  def start_link(_args) do
    GenServer.start_link(
      __MODULE__,
      %{
        players: [],
        seats: %{},
        # The seated players who have tapped Ready, and the full table's
        # countdown: `{ref, ends_at}` in monotonic ms.
        ready: MapSet.new(),
        countdown: nil,
        version: System.system_time(:millisecond),
        holders: QueueHolders.new(),
        requesters: %{},
        retry: nil
      },
      name: __MODULE__
    )
  end

  @doc """
  Adds a player to the queue, held by the calling process. Returns `:ok`, or
  `{:error, :already_in_game}` when the player is still seated in a running
  game — one game per session.

  Options: `on_drop:` — run if the player is dropped because every process
  holding them exited (see `QueueHolders`); `requester:` — for a bot, the
  player who added it, whom it leaves the queue with.
  """
  def add_player({player_name, player_id}, remote_ip \\ nil, opts \\ []) do
    GenServer.call(__MODULE__, {:add_player, {player_name, player_id}, remote_ip, opts})
  end

  @doc "The PubSub topic the queue's line-up is broadcast on."
  def topic, do: "queue_players"

  @doc """
  Who is waiting, in join order, as `{version, [{name, player_id}]}`. Holds
  nothing, so a page that is only being drawn can read it.
  """
  def players, do: GenServer.call(__MODULE__, :players)

  @doc "Like `players/0`, with the seats: `{version, players, seats}`."
  def lineup, do: GenServer.call(__MODULE__, :lineup)

  @doc """
  Changes the pairing of the seated players (`Partners.next/1`). Only a
  seated player can. Every Ready is taken back.
  """
  def swap_partners(player_id), do: GenServer.call(__MODULE__, {:swap_partners, player_id})

  @doc """
  A seated player at a full table taps Ready (`true`) or takes it back.
  The game starts once every seated player is ready.
  """
  def ready(player_id, ready?) when is_boolean(ready?),
    do: GenServer.call(__MODULE__, {:ready, player_id, ready?})

  @doc """
  The full table's start as `{version, %{ready: [player_id], ends_at: ms}}`:
  who has tapped Ready, and when the countdown ends (monotonic ms, or nil
  while the table is not full).
  """
  def start, do: GenServer.call(__MODULE__, :start)

  @doc """
  If the player is waiting, the calling process holds their place too and
  `{:queued, version, players, seats}` is returned; otherwise
  `{:not_queued, version, players, seats}` and nothing changes. Never adds anyone,
  so a page catching up with the queue cannot put back a player who has
  just left. Takes `on_drop:` like `add_player/3`.
  """
  def hold_if_queued(player_id, opts \\ []) do
    GenServer.call(__MODULE__, {:hold_if_queued, player_id, opts})
  end

  @doc """
  Removes a player outright, whoever holds them: every page and process
  holding the place lets go of it, and the player's other pages hear it
  from `topic/0`. Returns `:not_queued` after a match or an earlier
  removal.
  """
  def remove_player({_player_name, player_id}) do
    GenServer.call(__MODULE__, {:remove_player, player_id})
  end

  @doc """
  A waiting player goes by `name` from now on (see
  `Matchmaking.assign_display_name/2`). Does nothing for anyone not waiting.
  """
  def rename_player(player_id, name), do: GenServer.call(__MODULE__, {:rename, player_id, name})

  @doc """
  The calling process stops holding the player's place. The player leaves
  the queue (`:ok`) unless another of their tabs still holds it
  (`:held_elsewhere`); `:not_queued` after a match or an earlier removal.
  """
  def release_player(player_id) do
    GenServer.call(__MODULE__, {:release_player, player_id})
  end

  def player_count do
    GenServer.call(__MODULE__, :player_count)
  end

  @impl true
  def init(state) do
    # After a restart the queue is empty: pages still showing a place in
    # the old one hear so at once.
    Phoenix.PubSub.broadcast(
      Website45sV3.PubSub,
      topic(),
      {:queue_players, state.version, [], seat_list(state)}
    )

    {:ok, state}
  end

  @impl true
  def handle_call(
        {:add_player, {incoming_player_name, player_id}, remote_ip, opts},
        {caller, _tag},
        %{players: players} = state
      ) do
    cond do
      queued?(players, player_id) ->
        # Already queued (e.g. the same session joined from a second tab).
        # Adding them twice would start a broken game with a duplicate seat;
        # the new tab holds the place too.
        holders = QueueHolders.hold(state.holders, caller, player_id, opts[:on_drop])
        {:reply, :ok, %{state | holders: holders}}

      ActiveGames.find_game(player_id) != nil ->
        # One game per session: they should rejoin (or abandon) that game
        # instead of accumulating a second one.
        {:reply, {:error, :already_in_game}, state}

      not queue_admission_allowed?(remote_ip) ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        assigned_player_name = Matchmaking.assign_display_name(incoming_player_name, players)
        updated_players = players ++ [{assigned_player_name, player_id}]

        Logger.info(
          "Queue: #{QueueHolders.short_id(player_id)} joined (#{length(updated_players)} waiting)"
        )

        holders = QueueHolders.hold(state.holders, caller, player_id, opts[:on_drop])
        requesters = put_requester(state.requesters, player_id, opts[:requester])
        state = %{state | holders: holders, requesters: requesters}
        {:reply, :ok, state |> settle(updated_players) |> maybe_start_game()}
    end
  end

  def handle_call({:rename, player_id, name}, _from, %{players: players} = state) do
    {:reply, :ok, settle(state, Matchmaking.rename(players, player_id, name))}
  end

  def handle_call(:player_count, _from, %{players: players} = state) do
    {:reply, length(players), state}
  end

  def handle_call(:players, _from, state), do: {:reply, {state.version, state.players}, state}

  def handle_call(:lineup, _from, state),
    do: {:reply, {state.version, state.players, seat_list(state)}, state}

  def handle_call(:start, _from, state), do: {:reply, {state.version, start_info(state)}, state}

  def handle_call({:swap_partners, player_id}, _from, state) do
    seats = Partners.next(state.seats)

    if Map.has_key?(state.seats, player_id) and seats != state.seats,
      do: {:reply, :ok, announce(%{state | seats: seats, ready: MapSet.new()})},
      else: {:reply, {:error, :not_swapped}, state}
  end

  def handle_call({:ready, player_id, ready?}, _from, state) do
    if full?(state) and Map.has_key?(state.seats, player_id) do
      ready =
        if ready?,
          do: MapSet.put(state.ready, player_id),
          else: MapSet.delete(state.ready, player_id)

      {:reply, :ok, %{state | ready: ready} |> announce() |> maybe_start_game()}
    else
      {:reply, {:error, :not_seated}, state}
    end
  end

  def handle_call({:hold_if_queued, player_id, opts}, {caller, _tag}, state) do
    if queued?(state.players, player_id) do
      holders = QueueHolders.hold(state.holders, caller, player_id, opts[:on_drop])
      reply = {:queued, state.version, state.players, seat_list(state)}
      {:reply, reply, %{state | holders: holders}}
    else
      {:reply, {:not_queued, state.version, state.players, seat_list(state)}, state}
    end
  end

  def handle_call({:remove_player, player_id}, _from, state) do
    {result, state} = remove(state, player_id, "left")
    {:reply, result, state}
  end

  def handle_call({:release_player, player_id}, {caller, _tag}, state) do
    holders = QueueHolders.release(state.holders, caller, player_id)
    state = %{state | holders: holders}

    cond do
      not queued?(state.players, player_id) ->
        {:reply, :not_queued, state}

      QueueHolders.held?(holders, player_id) ->
        {:reply, :held_elsewhere, state}

      true ->
        {result, state} = remove(state, player_id, "left")
        {:reply, result, state}
    end
  end

  # A process holding a place exited. If it was the last one holding that
  # player, they are gone: drop them before a game seats them.
  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {entry, holders} = QueueHolders.down(state.holders, pid, ref)
    state = %{state | holders: holders}

    if entry && queued?(state.players, entry.key) && not QueueHolders.held?(holders, entry.key) do
      {_result, state} = remove(state, entry.key, "dropped: its page closed without leaving")
      QueueHolders.notify_drop(entry)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:retry_start, ref}, %{retry: ref} = state),
    do: {:noreply, maybe_start_game(%{state | retry: nil}, retry: true)}

  def handle_info({:countdown_over, ref}, %{countdown: {ref, _ends_at}} = state),
    do: {:noreply, maybe_start_game(%{state | countdown: nil}, now: true)}

  def handle_info(_msg, state), do: {:noreply, state}

  defp remove(state, player_id, how) do
    updated_players = Enum.reject(state.players, fn {_name, id} -> id == player_id end)

    if updated_players == state.players do
      {:not_queued, state}
    else
      Logger.info(
        "Queue: #{QueueHolders.short_id(player_id)} #{how} (#{length(updated_players)} waiting)"
      )

      {:ok, state |> settle(updated_players) |> remove_bots_of(player_id) |> maybe_start_game()}
    end
  end

  # A player's bots were added to fill that player's game and count against
  # their bot cap, so they go when the player does. The bot hears it as the
  # queue closing and stops.
  defp remove_bots_of(state, player_id) do
    for({bot_id, ^player_id} <- state.requesters, do: bot_id)
    |> Enum.reduce(state, fn bot_id, state ->
      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{bot_id}", :queue_closed)
      {_result, state} = remove(state, bot_id, "left with its player")
      state
    end)
  end

  defp put_requester(requesters, _player_id, nil), do: requesters

  defp put_requester(requesters, player_id, requester),
    do: Map.put(requesters, player_id, requester)

  # Stores the queue, forgets the holders and bot requesters of anyone no
  # longer in it, and tells the lobby pages. Everyone seated keeps their
  # seat; the earliest joined without one take the open seats. A change of
  # who is seated takes back every Ready, and a table no longer full stops
  # its countdown.
  defp settle(%{players: players} = state, players), do: state

  defp settle(state, players) do
    ids = MapSet.new(players, fn {_name, id} -> id end)

    kept = Map.filter(state.seats, fn {id, _seat} -> id in ids end)
    seats = Enum.reduce(players, kept, &take_open_seat/2)
    ready = if Map.keys(seats) == Map.keys(state.seats), do: state.ready, else: MapSet.new()

    announce(
      stop_countdown(%{
        state
        | players: players,
          seats: seats,
          ready: ready,
          holders: QueueHolders.prune(state.holders, &(&1 in ids)),
          requesters: Map.filter(state.requesters, fn {bot_id, _} -> bot_id in ids end)
      })
    )
  end

  defp stop_countdown(%{countdown: {ref, _ends_at}} = state) do
    if full?(state) do
      state
    else
      Process.cancel_timer(ref)
      %{state | countdown: nil}
    end
  end

  defp stop_countdown(state), do: state

  defp full?(state), do: map_size(state.seats) == 4

  defp take_open_seat({_name, id}, seats) do
    case [0, 1, 2, 3] -- Map.values(seats) do
      [open | _] -> Map.put_new(seats, id, open)
      [] -> seats
    end
  end

  defp announce(state) do
    version = state.version + 1
    message = {:queue_players, version, state.players, seat_list(state)}
    Phoenix.PubSub.broadcast(Website45sV3.PubSub, topic(), message)

    Phoenix.PubSub.broadcast(
      Website45sV3.PubSub,
      topic(),
      {:queue_start, version, start_info(state)}
    )

    %{state | version: version}
  end

  defp start_info(state) do
    ends_at = with {_ref, ends_at} <- state.countdown, do: ends_at
    %{ready: MapSet.to_list(state.ready), ends_at: ends_at}
  end

  defp seat_list(%{players: players, seats: seats}) do
    by_seat = Map.new(players, fn {_name, id} = player -> {seats[id], player} end)
    Enum.map(0..3, &by_seat[&1])
  end

  defp queued?(players, player_id), do: Enum.any?(players, fn {_name, id} -> id == player_id end)

  # Starts the full table's game once its countdown is over or everyone at
  # it is ready, and starts the countdown otherwise. If the game could not
  # start everyone stays queued and the start is retried shortly; a timer
  # whose ref is no longer the state's is ignored.
  defp maybe_start_game(state, opts \\ [])

  defp maybe_start_game(state, opts) do
    cond do
      not full?(state) -> state
      opts[:now] || opts[:retry] || everyone_ready?(state) -> start_game(state, opts)
      countdown_ms() == 0 -> start_game(state, opts)
      state.countdown == nil -> announce(start_countdown(state))
      true -> state
    end
  end

  defp start_countdown(state) do
    ref = make_ref()
    Process.send_after(self(), {:countdown_over, ref}, countdown_ms())
    %{state | countdown: {ref, System.monotonic_time(:millisecond) + countdown_ms()}}
  end

  defp countdown_ms,
    do: Application.get_env(:website_45s_v3, :queue_start_countdown_ms, @start_countdown_ms)

  # Bots are always ready.
  defp everyone_ready?(state) do
    Enum.all?(Map.keys(state.seats), &(bot?(&1) or MapSet.member?(state.ready, &1)))
  end

  defp bot?("bot_" <> _), do: true
  defp bot?(_id), do: false

  defp start_game(state, opts) do
    {game_players, remaining} =
      Enum.split_with(state.players, fn {_name, id} -> Map.has_key?(state.seats, id) end)

    game_players = Enum.sort_by(game_players, fn {_name, id} -> state.seats[id] end)
    opts = Keyword.drop(opts, [:now])

    with {ref, _ends_at} <- state.countdown, do: Process.cancel_timer(ref)

    case Matchmaking.start_game(game_players, [queue: "public"] ++ opts) do
      :ok ->
        # More than one table's worth can be waiting once the server has
        # been full.
        %{state | countdown: nil, ready: MapSet.new()}
        |> settle(remaining)
        |> maybe_start_game(Keyword.drop(opts, [:retry]))

      {:error, _reason} ->
        ref = make_ref()
        Process.send_after(self(), {:retry_start, ref}, @retry_start_ms)
        %{state | retry: ref}
    end
  end

  defp queue_admission_allowed?(nil), do: true
  defp queue_admission_allowed?(remote_ip), do: RateLimiter.check_queue_join(remote_ip) == :ok
end
