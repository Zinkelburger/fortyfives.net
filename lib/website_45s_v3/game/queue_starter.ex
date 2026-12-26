defmodule Website45sV3.Game.QueueStarter do
  @moduledoc """
  The public matchmaking queue. The first four have seats, 0 to 3, taken
  in join order and dealt in seat order: seats 0 and 2 are partners against
  1 and 3. `swap_partners/1` changes the pairing (`Partners.next/2`), as in
  a private lobby. The game starts as soon as all four seats are taken.

  The process that adds a player (their lobby LiveView, or a bot) holds the
  place; once every such process has released it or exited, the player is
  out (see `QueueHolders`). So closing or navigating away from the lobby
  leaves the queue, even when the LiveView is killed without running
  `terminate/2`, unless another lobby page of the player is open: every
  such page holds the place (`hold_if_queued/2`) and shows it. `remove_player/1`
  (a tap on Leave) takes the player out whoever holds it. The bots a player
  added leave with them.

  While the server has no room for another table, the game cannot start
  and those who join behind the four seats stand in a line, in join order.
  A seat that opens, or a table that starts, seats the front of the line.

  The pages are told only what they show. A change to the seats is
  broadcast on `topic/0` as `{:queue_seats, version, seats}`: the four
  seats in order, each a player or `nil`. A player in the line is told
  their own place on their `user:<id>` topic as `{:queue_place, version,
  place}`, 1 for the next to be seated: at most once every two seconds
  (`@line_tick_ms`) however fast the line moves, and with `nil` for the
  place, at once, when they leave the queue from the line. Sending the
  whole line to every page waiting in it at every change stopped the queue
  answering with a thousand in it (see `docs/capacity.md`).

  A page that lost its connection drops its player's place like one that was
  closed: the queue cannot tell them apart, and a game must not start with
  nobody there. It remembers the place for five minutes, and the page takes it
  back when it reconnects (`take_back/1`).

  `version` rises with each change, so a page can tell a message it has
  already read past from a new one. It starts from the clock, so it also
  rises across a restart of this process.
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

  # How long a dropped player's place is remembered (`take_back/1`).
  @dropped_ms :timer.minutes(5)

  # The places in the line are sent no more often than this
  # (`:queue_line_tick_ms` in the app's environment, for the tests).
  @line_tick_ms 2_000

  # API
  def start_link(_args) do
    GenServer.start_link(
      __MODULE__,
      %{
        players: [],
        seats: %{},
        version: System.system_time(:millisecond),
        holders: QueueHolders.new(),
        requesters: %{},
        dropped: %{},
        retry: nil,
        refused: nil,
        told: %{},
        tick: nil,
        dirty: false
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
  player who added it, whom it leaves the queue with; `seat:` — the open
  seat (0-3) they tapped, theirs if it is still open, and where a player
  already in the queue moves to.
  """
  def add_player({player_name, player_id}, remote_ip \\ nil, opts \\ []) do
    GenServer.call(__MODULE__, {:add_player, {player_name, player_id}, remote_ip, opts})
  end

  @doc "The PubSub topic the queue's seats are broadcast on."
  def topic, do: "queue_seats"

  @doc """
  Everyone waiting, in join order, as `{version, [{name, player_id}]}`: the
  whole line, so not for a page to read.
  """
  def players, do: GenServer.call(__MODULE__, :players)

  @doc """
  What a page shows of the queue, as `{version, seats, place}`: the four
  seats, and where the player stands: `:seated`, their place in the line
  (1 is next), or `nil` when they are not waiting. Holds nothing, so a page
  that is only being drawn can read it.
  """
  def lineup(player_id \\ nil), do: GenServer.call(__MODULE__, {:lineup, player_id})

  @doc """
  Changes the pairing of the seated players (`Partners.next/2`). Only a
  seated player can.
  """
  def swap_partners(player_id), do: GenServer.call(__MODULE__, {:swap_partners, player_id})

  @doc "Moves a seated player to an open seat (0-3)."
  def move_player(player_id, seat),
    do: GenServer.call(__MODULE__, {:move_player, player_id, seat})

  @doc """
  If the player is waiting, the calling process holds their place too and
  `{:queued, version, seats, place}` is returned, `place` as in `lineup/1`;
  otherwise `{:not_queued, version, seats}` and nothing changes. Never adds
  anyone, so a page catching up with the queue cannot put back a player who
  has just left. Takes `on_drop:` like `add_player/3`.
  """
  def hold_if_queued(player_id, opts \\ []) do
    GenServer.call(__MODULE__, {:hold_if_queued, player_id, opts})
  end

  @doc """
  Removes a player outright, whoever holds them: every page and process
  holding the place lets go of it, and the player's other pages hear it
  (from `topic/0` if they had a seat, on their own topic if they stood in
  the line). Returns `:not_queued` after a match or an earlier removal.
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

  @doc """
  What a player whose pages all went away without a tap on Leave had, if that
  was in the last five minutes: `%{seat: 0..3 | nil, bots: count}`, or nil.
  Asked once, by a page that has reconnected; the caller then joins again.
  """
  def take_back(player_id), do: GenServer.call(__MODULE__, {:take_back, player_id})

  def player_count do
    GenServer.call(__MODULE__, :player_count)
  end

  @impl true
  def init(state) do
    # After a restart the queue is empty: pages still showing a place in
    # the old one hear so at once.
    broadcast(topic(), {:queue_seats, state.version, seat_list(state)})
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
        {_result, state} = move(%{state | holders: holders}, player_id, opts[:seat])
        {:reply, :ok, state}

      opts[:requester] != nil and not queued?(players, opts[:requester]) ->
        # The tap that asked for this bot was still on its way when the last
        # seat was taken, or the player left: it would wait here alone.
        {:reply, {:error, :requester_gone}, state}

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
        seats = ask_seat(state.seats, player_id, opts[:seat])
        dropped = Map.delete(state.dropped, player_id)

        state = %{
          state
          | holders: holders,
            requesters: requesters,
            seats: seats,
            dropped: dropped
        }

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

  def handle_call({:lineup, player_id}, _from, state),
    do: {:reply, {state.version, seat_list(state), place(state, player_id)}, state}

  def handle_call({:swap_partners, player_id}, _from, state) do
    seats = Partners.next(state.seats)

    if Map.has_key?(state.seats, player_id) and seats != state.seats,
      do: {:reply, :ok, announce(state, %{state | seats: seats})},
      else: {:reply, {:error, :not_swapped}, state}
  end

  def handle_call({:move_player, player_id, seat}, _from, state) do
    {result, state} = move(state, player_id, seat)
    {:reply, result, state}
  end

  def handle_call({:hold_if_queued, player_id, opts}, {caller, _tag}, state) do
    if queued?(state.players, player_id) do
      holders = QueueHolders.hold(state.holders, caller, player_id, opts[:on_drop])
      reply = {:queued, state.version, seat_list(state), place(state, player_id)}
      {:reply, reply, %{state | holders: holders}}
    else
      {:reply, {:not_queued, state.version, seat_list(state)}, state}
    end
  end

  def handle_call({:take_back, player_id}, _from, state) do
    {place, dropped} = state.dropped |> recent() |> Map.pop(player_id)
    {:reply, place && Map.take(place, [:seat, :bots]), %{state | dropped: dropped}}
  end

  def handle_call({:remove_player, player_id}, _from, state) do
    state = %{state | dropped: Map.delete(state.dropped, player_id)}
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
        {result, state} = state |> remember_place(player_id) |> remove(player_id, "left")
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
      {_result, state} =
        state
        |> remember_place(entry.key)
        |> remove(entry.key, "dropped: its page closed without leaving")

      QueueHolders.notify_drop(entry)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:retry_start, ref}, %{retry: ref} = state),
    do: {:noreply, maybe_start_game(%{state | retry: nil}, retry: true)}

  # The line moved since the places were last sent.
  def handle_info({:line_tick, ref}, %{tick: ref} = state) do
    state = %{state | tick: nil}
    {:noreply, if(state.dirty, do: line_moved(state), else: state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp remember_place(state, player_id) do
    place = %{
      seat: state.seats[player_id],
      bots: Enum.count(state.requesters, fn {_bot, requester} -> requester == player_id end),
      at: now_ms()
    }

    %{state | dropped: state.dropped |> recent() |> Map.put(player_id, place)}
  end

  defp recent(dropped) do
    since = now_ms() - @dropped_ms
    Map.filter(dropped, fn {_id, %{at: at}} -> at >= since end)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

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
  # seat; the earliest joined without one take the open seats, so nobody
  # stands in the line while a seat is open.
  defp settle(%{players: players} = state, players), do: state

  defp settle(state, players) do
    ids = MapSet.new(players, fn {_name, id} -> id end)

    kept = Map.filter(state.seats, fn {id, _seat} -> id in ids end)

    announce(state, %{
      state
      | players: players,
        seats: fill_seats(kept, players),
        holders: QueueHolders.prune(state.holders, &(&1 in ids)),
        requesters: Map.filter(state.requesters, fn {bot_id, _} -> bot_id in ids end)
    })
  end

  defp full?(state), do: map_size(state.seats) == 4

  defp fill_seats(seats, _players) when map_size(seats) == 4, do: seats
  defp fill_seats(seats, players), do: Enum.reduce(players, seats, &take_open_seat/2)

  defp take_open_seat({_name, id}, seats) do
    case [0, 1, 2, 3] -- Map.values(seats) do
      [open | _] -> Map.put_new(seats, id, open)
      [] -> seats
    end
  end

  # The seat a joining player tapped is theirs while it is open; `settle/2`
  # gives them the first open one otherwise.
  defp ask_seat(seats, player_id, seat) do
    if open_seat?(seats, seat), do: Map.put(seats, player_id, seat), else: seats
  end

  defp move(state, player_id, seat) do
    if Map.has_key?(state.seats, player_id) and open_seat?(state.seats, seat),
      do: {:ok, announce(state, %{state | seats: Map.put(state.seats, player_id, seat)})},
      else: {{:error, :not_moved}, state}
  end

  defp open_seat?(seats, seat), do: seat in [0, 1, 2, 3] and seat not in Map.values(seats)

  # The queue went from `old` to `new`: the seats are sent to every page if
  # they changed, and those who left the line are told at once (their other
  # pages show them out). The places of those still in it follow, at the
  # line's own pace.
  defp announce(old, new) do
    new = %{new | version: old.version + 1}
    seats = seat_list(new)
    if seats != seat_list(old), do: broadcast(topic(), {:queue_seats, new.version, seats})

    case {line(old), line(new)} do
      {line, line} -> new
      {was, _now} -> new |> tell_gone(was) |> line_moved()
    end
  end

  defp tell_gone(state, was) do
    gone = was -- Enum.map(state.players, fn {_name, id} -> id end)
    for id <- gone, do: broadcast("user:#{id}", {:queue_place, state.version, nil})
    %{state | told: Map.drop(state.told, gone)}
  end

  # Places are sent at once when the line has been still, and otherwise
  # when the tick comes round: a line of a thousand that moves ten times a
  # second is sent every `@line_tick_ms`, not ten times a second.
  defp line_moved(%{tick: nil} = state) do
    places = state |> line() |> Enum.with_index(1) |> Map.new()

    for {id, place} <- places,
        state.told[id] != place,
        do: broadcast("user:#{id}", {:queue_place, state.version, place})

    ref = make_ref()
    Process.send_after(self(), {:line_tick, ref}, line_tick_ms())
    %{state | told: places, tick: ref, dirty: false}
  end

  defp line_moved(state), do: %{state | dirty: true}

  defp line_tick_ms, do: Application.get_env(:website_45s_v3, :queue_line_tick_ms, @line_tick_ms)

  # Those waiting behind the four seats, in join order.
  defp line(%{players: players, seats: seats}),
    do: for({_name, id} <- players, not is_map_key(seats, id), do: id)

  defp place(_state, nil), do: nil

  defp place(state, player_id) do
    cond do
      is_map_key(state.seats, player_id) -> :seated
      index = Enum.find_index(line(state), &(&1 == player_id)) -> index + 1
      true -> nil
    end
  end

  defp broadcast(topic, message),
    do: Phoenix.PubSub.broadcast(Website45sV3.PubSub, topic, message)

  defp seat_list(%{players: players, seats: seats}) do
    by_seat = for {_name, id} = player <- players, seat = seats[id], into: %{}, do: {seat, player}
    Enum.map(0..3, &by_seat[&1])
  end

  defp queued?(players, player_id), do: Enum.any?(players, fn {_name, id} -> id == player_id end)

  # Starts the game as soon as all four seats are taken. If the game could
  # not start everyone stays queued and the start is retried shortly; a
  # timer whose ref is no longer the state's is ignored. Until that retry,
  # the same four in the same seats are not tried again: someone joining or
  # leaving the line behind them changes nothing for their game.
  defp maybe_start_game(state, opts \\ [])

  defp maybe_start_game(state, opts) do
    cond do
      not full?(state) -> state
      state.retry != nil and state.refused == state.seats -> state
      true -> start_game(state, opts)
    end
  end

  # A waiting player can sit down in another game meanwhile (a friend's
  # table, from its link): they lose their place here rather than be dealt
  # into two games at once, as in a private lobby.
  defp start_game(state, opts) do
    {game_players, remaining} =
      Enum.split_with(state.players, fn {_name, id} -> Map.has_key?(state.seats, id) end)

    case Enum.filter(game_players, fn {_name, id} -> ActiveGames.find_game(id) end) do
      [] -> deal(state, game_players, remaining, opts)
      busy -> Enum.reduce(busy, state, &drop_busy/2)
    end
  end

  defp drop_busy({_name, id}, state) do
    {_result, state} = remove(state, id, "dropped: seated in another game")
    state
  end

  defp deal(state, game_players, remaining, opts) do
    game_players = Enum.sort_by(game_players, fn {_name, id} -> state.seats[id] end)

    case Matchmaking.start_game(game_players, [queue: "public"] ++ opts) do
      :ok ->
        # More than one table's worth can be waiting once the server has
        # been full.
        state
        |> settle(remaining)
        |> maybe_start_game(Keyword.drop(opts, [:retry]))

      {:error, _reason} ->
        ref = make_ref()
        Process.send_after(self(), {:retry_start, ref}, @retry_start_ms)
        %{state | retry: ref, refused: state.seats}
    end
  end

  defp queue_admission_allowed?(nil), do: true
  defp queue_admission_allowed?(remote_ip), do: RateLimiter.check_queue_join(remote_ip) == :ok
end
