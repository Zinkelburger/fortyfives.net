defmodule Website45sV3.Game.PrivateQueueManager do
  @moduledoc """
  Private lobbies: invite-only queues identified by a four-letter code
  (`TableCode`) in a share link, `/play/KWPX`. Lobbies made before codes
  were named by a UUID, which is still accepted.
  A lobby starts its game when its seats are full and is swept when it
  expires or sits empty for too long. Its code is remembered (`TableCodes`),
  and opening the link again opens a new lobby under it.

  A lobby plays one game (`Website45sV3.Game.Variant`): four players in two
  teams, until anyone seated chooses another (`set_variant/3`). It has that
  game's seats, 0 up, dealt into the game in that order, which says who is
  whose partner. Two friends are put on the same team: a player takes the
  seat across from someone who has nobody there, and a bot leaves that seat
  to the last (`seat_for/3`). Anyone can ask for another seat, or move to an
  open one while the table fills (`move_player/3`), which is how a group
  picks its partners.
  `swap_partners/2` changes the pairing of whoever is seated
  (`Partners.next/3`), so pressing it again and again goes through them all.

  As in the public queue, the process that adds a player holds their seat
  (see `QueueHolders`): once every tab holding it has released it, the player
  leaves the lobby.

  A seat is only ever a page's: a phone that goes to another app to send
  the link drops the page's socket within seconds, and the seat opens. The
  lobby page seats its player again when it is back (`QueueLive`), as it
  would a newcomer. So everyone seated when a table fills is there.

  What is kept for a player is only which table they are at (`table_of/1`),
  so that `/play` leads back to it: the last one they made or sat down at,
  until they leave it (`forget_table/1`) or it closes. It holds no seat.
  """
  use GenServer
  require Logger

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.Partners
  alias Website45sV3.Game.QueueHolders
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.Variant
  alias Website45sV3.Security.RateLimiter

  # How long an unfilled private lobby lives before it is cleaned up.
  @queue_ttl_ms 2 * 60 * 60 * 1000
  # A lobby nobody is sitting in is reaped much sooner, so abandoned links do
  # not hold seats against `max_queues`. Long enough to survive a refresh, a
  # reconnect, or a player leaving and rejoining.
  @empty_queue_ttl_ms 15 * 60 * 1000
  @sweep_interval_ms 5 * 60 * 1000
  # Minimum seconds between two lobby creations by the same user. Only there
  # to absorb a double tap, which the page ignores without a word: a group
  # whose game fell apart makes a new table straight away, and the network
  # limit bounds everything else.
  @create_cooldown_s 2
  # Lobbies still filling. A lobby is only an entry in this process's
  # state, so this is sized with the game caps (see `GameSupervisor`), not
  # by what it costs.
  @default_max_queues 500
  # How soon a full lobby whose game could not start (the server is at its
  # game cap) tries again.
  @retry_start_ms 1_000

  @lobbies_topic "private_lobbies"
  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  # Client API
  def start_link(_args) do
    GenServer.start_link(
      __MODULE__,
      %{queues: %{}, last_created: %{}, holders: QueueHolders.new(), tables: %{}},
      name: __MODULE__
    )
  end

  @doc """
  Creates a lobby, with nobody seated: its owner's page takes a seat when it
  opens, as everyone's does. `seat:` is the seat the owner sits in then, when
  they made the table by tapping one; `variant:` the game it plays.
  """
  def create_queue(id, owner_id, remote_ip \\ nil, opts \\ []) do
    GenServer.call(__MODULE__, {:create_queue, id, owner_id, remote_ip, opts})
  end

  @doc """
  Opens a lobby that existed before, for the game it played, unless it is
  open already: the one a finished private game offers its players for
  another game, or a closed table's, by its remembered code (`TableCodes`).
  The creation cooldown
  does not apply; a page that opens a closed table is held to the network's
  budget for new tables by `QueueLive`.
  """
  def reopen_queue(id, owner_id, variant \\ Variant.default()) do
    GenServer.call(__MODULE__, {:reopen_queue, id, owner_id, variant})
  end

  @doc """
  Seats a player in a lobby, held by the calling process. Options:
  `on_drop:` — run if the player is dropped because every process holding
  them exited (see `QueueHolders`); `seat:` — the seat they asked for,
  taken if it is open, by a player already seated too. A full lobby
  refuses anyone else (`{:error, :table_full}`).
  """
  def add_player(id, {name, user_id}, remote_ip \\ nil, opts \\ []) do
    GenServer.call(__MODULE__, {:add_player, id, {name, user_id}, remote_ip, opts})
  end

  @doc """
  A seated player goes by `name` from now on (see
  `Matchmaking.assign_display_name/2`). Does nothing for anyone not seated.
  """
  def rename_player(id, user_id, name),
    do: GenServer.call(__MODULE__, {:rename_player, id, user_id, name})

  # Removes the player outright, whoever holds them. Returns :not_queued
  # after a match, expiry or an earlier removal.
  def remove_player(id, user_id) do
    GenServer.call(__MODULE__, {:remove_player, id, user_id})
  end

  @doc """
  The calling process stops holding the player's seat. The player leaves the
  lobby (`:ok`) unless another of their tabs still holds it
  (`:held_elsewhere`); `:not_queued` after a match, expiry or a removal.
  """
  def release_player(id, user_id) do
    GenServer.call(__MODULE__, {:release_player, id, user_id})
  end

  @doc """
  Moves a seated player to an open seat.
  """
  def move_player(id, user_id, seat) do
    GenServer.call(__MODULE__, {:move_player, id, user_id, seat})
  end

  @doc """
  Changes the pairing of the seated players on `teams` (`Partners.next/3`).
  Only a seated player can, on any two teams.
  """
  def swap_partners(id, user_id, teams \\ {0, 1}) do
    GenServer.call(__MODULE__, {:swap_partners, id, user_id, teams})
  end

  @doc """
  The lobby plays `variant` from now on. Only a seated player can choose, and
  only a game with a seat for everyone who is seated (`{:error,
  :not_changed}`). In cutthroat players keep their seats while the game has
  them; in a game with partners they are seated anew, a pair together and
  friends on the same team first. A game that is full with those seated
  starts.
  """
  def set_variant(id, user_id, %Variant{} = variant) do
    GenServer.call(__MODULE__, {:set_variant, id, user_id, variant})
  end

  def queue_players(id) do
    GenServer.call(__MODULE__, {:queue_players, id})
  end

  @doc """
  A code no lobby and no playing table has. `TableCodes.fresh/0` draws from
  here until it has one that no closed table is remembered by either.
  """
  def new_code do
    GenServer.call(__MODULE__, :new_code)
  end

  @doc """
  What a lobby's page shows: `%{variant:, seating:}`, its game and its seats
  in order, each `nil` or `%{id:, name:}`; `nil` when there is no such lobby.
  Lobby pages are told to read it again by `:lobby_changed` on the lobby's
  topic.
  """
  def lobby(id) do
    GenServer.call(__MODULE__, {:lobby, id})
  end

  @doc "The lobby's seats (`lobby/1`), none taken when there is no such lobby."
  def seating(id) do
    case lobby(id) do
      %{seating: seating} -> seating
      nil -> Enum.map(Variant.seats(Variant.default()), fn _seat -> nil end)
    end
  end

  def queue_exists?(id) do
    GenServer.call(__MODULE__, {:queue_exists, id})
  end

  @doc """
  Whether the player has a seat in the lobby.
  """
  def seated?(id, user_id) do
    GenServer.call(__MODULE__, {:seated, id, user_id})
  end

  @doc """
  The friend table the player is at, while it is open (a lobby still
  filling, or a table playing or between games): the last one they made or
  sat down at. `/play` and the "Play a Friend" tab lead back to it.
  `nil` if there is none.
  """
  def table_of(user_id) do
    GenServer.call(__MODULE__, {:table_of, user_id})
  end

  @doc """
  The player sat down at table `id` while it was playing (a lobby notes its
  own players).
  """
  def at_table(id, user_id) do
    GenServer.call(__MODULE__, {:at_table, id, user_id})
  end

  @doc """
  The player is no longer at a friend table: they left it, or went to play
  somewhere else.
  """
  def forget_table(user_id) do
    GenServer.call(__MODULE__, {:forget_table, user_id})
  end

  @doc """
  The short tag a lobby is recorded under in logs, site events and game
  logs: its code, or the first 8 characters of an older lobby's UUID.
  """
  def lobby_tag(id) when is_binary(id), do: String.slice(id, 0, 8)

  # The ids a lobby's log line is about, as its metadata (`config/prod.exs`):
  # this one process serves every lobby, so they go on each line.
  defp log_ids(id, user_id \\ nil) do
    [
      lobby: lobby_tag(id),
      code: if(TableCode.valid?(id), do: id),
      player: user_id && QueueHolders.short_id(user_id)
    ]
  end

  @doc "The PubSub topic lobby pages hear `:lobbies_gone` on, when every lobby is."
  def lobbies_topic, do: @lobbies_topic

  # Server callbacks
  @impl true
  def init(state) do
    schedule_sweep()
    # After a restart no lobby is left: pages still showing one open it again.
    Phoenix.PubSub.broadcast(Website45sV3.PubSub, @lobbies_topic, :lobbies_gone)
    {:ok, state}
  end

  @impl true
  def handle_call({:create_queue, id, owner_id, remote_ip, opts}, _from, state) do
    handle_create_queue(id, owner_id, remote_ip, opts, state)
  end

  def handle_call({:reopen_queue, id, owner_id, variant}, _from, state) do
    cond do
      not valid_queue_id?(id) ->
        {:reply, {:error, :invalid_id}, state}

      Map.has_key?(state.queues, id) ->
        {:reply, :ok, state}

      map_size(state.queues) >= max_queues() ->
        {:reply, {:error, :too_many_lobbies}, state}

      true ->
        Logger.info(
          "Private lobby #{lobby_tag(id)}: reopened for another game by " <>
            QueueHolders.short_id(owner_id),
          log_ids(id, owner_id)
        )

        {:reply, :ok, put_in(state.queues[id], new_queue(owner_id, variant))}
    end
  end

  def handle_call({:add_player, id, {incoming_name, user_id}, remote_ip, opts}, from, state) do
    handle_add_player(id, incoming_name, user_id, remote_ip, {from, opts}, state)
  end

  def handle_call({:remove_player, id, user_id}, _from, state) do
    {result, state} = remove(state, id, user_id, "left")
    {:reply, result, state}
  end

  def handle_call({:release_player, id, user_id}, {caller, _tag}, state) do
    holders = QueueHolders.release(state.holders, caller, {id, user_id})
    state = %{state | holders: holders}

    cond do
      not seated?(state, id, user_id) ->
        {:reply, :not_queued, state}

      QueueHolders.held?(holders, {id, user_id}) ->
        {:reply, :held_elsewhere, state}

      true ->
        {result, state} = remove(state, id, user_id, "left")
        {:reply, result, state}
    end
  end

  def handle_call({:rename_player, id, user_id, name}, _from, state) do
    with %{players: players} = queue <- state.queues[id],
         true <- Enum.any?(players, fn {_name, seated} -> seated == user_id end) do
      queue = %{queue | players: Matchmaking.rename(players, user_id, name)}
      announce(id)
      {:reply, :ok, put_in(state.queues[id], shown_as(queue, user_id, name))}
    else
      _ -> {:reply, :ok, state}
    end
  end

  def handle_call({:move_player, id, user_id, seat}, _from, state) do
    {result, state} = move(state, id, user_id, seat)
    {:reply, result, state}
  end

  def handle_call({:swap_partners, id, user_id, teams}, _from, state) do
    with %{seats: seats, variant: variant} = queue <- state.queues[id],
         true <- Map.has_key?(seats, user_id),
         new_seats when new_seats != seats <- Partners.next(seats, variant, teams) do
      announce(id)
      {:reply, :ok, put_in(state.queues[id], %{queue | seats: new_seats})}
    else
      _ -> {:reply, {:error, :not_swapped}, state}
    end
  end

  def handle_call({:set_variant, id, user_id, variant}, _from, state) do
    with %{seats: seats, players: players} = queue <- state.queues[id],
         true <- Map.has_key?(seats, user_id),
         true <- variant != queue.variant and length(players) <= variant.players do
      Logger.info("Private lobby #{lobby_tag(id)}: plays #{variant.id}", log_ids(id, user_id))

      queue = Map.drop(%{queue | variant: variant, seats: reseat(queue, variant)}, [:owner_seat])
      state = seat_players(id, queue, players, state)
      announce(id)
      {:reply, :ok, prune_holders(state)}
    else
      _ -> {:reply, {:error, :not_changed}, state}
    end
  end

  def handle_call({:queue_players, id}, _from, state) do
    players = get_in(state.queues, [id, :players]) || []
    {:reply, players, state}
  end

  def handle_call({:lobby, id}, _from, state) do
    {:reply, view(state.queues[id]), state}
  end

  def handle_call(:new_code, _from, state), do: {:reply, unused_code(state), state}

  def handle_call({:queue_exists, id}, _from, state) do
    {:reply, valid_queue_id?(id) and Map.has_key?(state.queues, id), state}
  end

  def handle_call({:seated, id, user_id}, _from, state) do
    {:reply, seated?(state, id, user_id), state}
  end

  def handle_call({:table_of, user_id}, _from, state) do
    id = state.tables[user_id]
    {:reply, if(id && table_open?(state, id), do: id), state}
  end

  def handle_call({:at_table, id, user_id}, _from, state) do
    if valid_queue_id?(id),
      do: {:reply, :ok, at_table(state, id, user_id)},
      else: {:reply, :ok, state}
  end

  def handle_call({:forget_table, user_id}, _from, state) do
    {:reply, :ok, %{state | tables: Map.delete(state.tables, user_id)}}
  end

  defp handle_create_queue(id, owner_id, remote_ip, opts, state) do
    now = System.system_time(:second)
    last = Map.get(state.last_created, owner_id, 0)

    cond do
      not valid_queue_id?(id) ->
        {:reply, {:error, :invalid_id}, state}

      Map.has_key?(state.queues, id) ->
        {:reply, {:error, :already_exists}, state}

      map_size(state.queues) >= max_queues() ->
        {:reply, {:error, :too_many_lobbies}, state}

      now - last < @create_cooldown_s ->
        {:reply, {:error, :too_soon}, state}

      not private_creation_allowed?(remote_ip) ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        Logger.info(
          "Private lobby #{lobby_tag(id)}: created by #{QueueHolders.short_id(owner_id)}",
          log_ids(id, owner_id)
        )

        variant = opts[:variant] || Variant.default()
        queue = Map.put(new_queue(owner_id, variant), :owner_seat, opts[:seat])
        queues = Map.put(state.queues, id, queue)
        last_created = Map.put(state.last_created, owner_id, now)
        state = %{state | queues: queues, last_created: last_created}
        {:reply, :ok, at_table(state, id, owner_id)}
    end
  end

  defp handle_add_player(id, incoming_name, user_id, remote_ip, holder, state) do
    case Map.fetch(state.queues, id) do
      {:ok, queue} -> admit_player(id, queue, incoming_name, user_id, remote_ip, holder, state)
      :error -> {:reply, {:error, :queue_not_found}, state}
    end
  end

  defp admit_player(id, queue, incoming_name, user_id, remote_ip, holder, state) do
    players = queue.players
    {{caller, _tag}, opts} = holder

    cond do
      Enum.any?(players, fn {_n, id2} -> id2 == user_id end) ->
        holders = QueueHolders.hold(state.holders, caller, {id, user_id}, opts[:on_drop])
        state = at_table(%{state | holders: holders}, id, user_id)

        # A tab that did not do the join can still move the player.
        {_result, state} =
          if opts[:seat], do: move(state, id, user_id, opts[:seat]), else: {:ok, state}

        {:reply, :ok, state}

      full?(queue, players) ->
        # Full, and its game could not start yet: a retry is pending.
        {:reply, {:error, :table_full}, state}

      ActiveGames.find_game(user_id) != nil ->
        # One game per session: rejoin (or abandon) the running game first.
        {:reply, {:error, :already_in_game}, state}

      # Coming back to the table they are at (a phone back from another
      # app: the seat went with the page) is not another join.
      state.tables[user_id] != id and not queue_admission_allowed?(remote_ip) ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        assigned_name = Matchmaking.assign_display_name(incoming_name, players)
        updated_players = players ++ [{assigned_name, user_id}]

        Logger.info(
          "Private lobby #{lobby_tag(id)}: #{QueueHolders.short_id(user_id)} joined " <>
            "(#{length(updated_players)} seated)",
          log_ids(id, user_id)
        )

        holders = QueueHolders.hold(state.holders, caller, {id, user_id}, opts[:on_drop])

        {seat, queue} = asked_seat(queue, user_id, opts[:seat])
        queue = queue |> shown_as(user_id, incoming_name) |> ask_seat(user_id, seat)
        state = at_table(%{state | holders: holders}, id, user_id)
        state = seat_players(id, queue, updated_players, state)
        announce(id)
        {:reply, :ok, prune_holders(state)}
    end
  end

  # Stores the updated seating, starting (and removing) the lobby once it is
  # full. If the game could not start everyone stays seated and the start is
  # retried shortly (`:retry_start`).
  #
  # A seated player can have sat down at another table since, from another
  # tab (the public queue, another lobby); they lose this seat rather than
  # be dealt into two games at once.
  #
  # `retry: true` is the start tried again (see `Matchmaking.start_game/2`).
  defp seat_players(id, queue, players, state, opts \\ []) do
    if full?(queue, players),
      do: start_or_drop(id, queue, players, state, opts),
      else: put_in(state.queues[id], mark_empty(queue, players))
  end

  defp full?(queue, players), do: length(players) >= queue.variant.players

  defp start_or_drop(id, queue, players, state, opts) do
    case Enum.filter(players, fn {_name, user_id} -> ActiveGames.find_game(user_id) end) do
      [] ->
        start_lobby_game(id, queue, players, state, opts)

      busy ->
        for {_name, user_id} <- busy do
          Logger.info(
            "Private lobby #{lobby_tag(id)}: #{QueueHolders.short_id(user_id)} dropped: " <>
              "seated in another game",
            log_ids(id, user_id)
          )
        end

        put_in(state.queues[id], mark_empty(queue, players -- busy))
    end
  end

  # The seats are dealt in order, so who sat where decides the partners.
  defp start_lobby_game(id, queue, players, state, opts) do
    %{seats: seats} = queue = mark_empty(queue, players)
    in_seat_order = Enum.sort_by(queue.players, fn {_name, user_id} -> seats[user_id] end)

    case Matchmaking.start_game(
           in_seat_order,
           [
             variant: queue.variant.id,
             rematch_id: Ecto.UUID.generate(),
             queue: "private",
             lobby: lobby_tag(id),
             table: %{id: id}
           ] ++ opts
         ) do
      :ok -> %{state | queues: Map.delete(state.queues, id)}
      {:error, _reason} -> put_in(state.queues[id], schedule_retry(queue, id))
    end
  end

  # One retry at a time per lobby: a timer whose ref is no longer the
  # lobby's is ignored.
  defp schedule_retry(queue, id) do
    ref = make_ref()
    Process.send_after(self(), {:retry_start, id, ref}, @retry_start_ms)
    Map.put(queue, :retry, ref)
  end

  # Moves a seated player to `seat` if it is open.
  defp move(state, id, user_id, seat) do
    with %{seats: seats} = queue <- state.queues[id],
         true <- seat in Variant.seats(queue.variant) and Map.has_key?(seats, user_id),
         false <- seat in Map.values(seats) do
      announce(id)
      {:ok, put_in(state.queues[id], %{queue | seats: Map.put(seats, user_id, seat)})}
    else
      _ -> {{:error, :seat_not_open}, state}
    end
  end

  # A process holding a seat exited: its page closed, lost its connection or
  # went to another page. If it was the last one holding that player, they
  # are gone, so free the seat before a game starts with it.
  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {entry, holders} = QueueHolders.down(state.holders, pid, ref)
    state = %{state | holders: holders}

    with %{key: {id, user_id} = key} <- entry,
         true <- seated?(state, id, user_id),
         false <- QueueHolders.held?(holders, key) do
      {_result, state} = remove(state, id, user_id, "dropped: its page is gone")
      QueueHolders.notify_drop(entry)
      {:noreply, state}
    else
      _ -> {:noreply, state}
    end
  end

  # A full lobby tries its game again until it starts or someone leaves.
  def handle_info({:retry_start, id, ref}, state) do
    case state.queues[id] do
      %{retry: ^ref, players: players} = queue ->
        queue = Map.put(queue, :retry, nil)
        retry_start(id, queue, full?(queue, players), state)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)

    {expired, live} =
      Map.split_with(state.queues, fn {_id, queue} ->
        empty_since = Map.get(queue, :empty_since)

        now - queue.created_at > @queue_ttl_ms or
          (is_integer(empty_since) and now - empty_since > @empty_queue_ttl_ms)
      end)

    for {id, queue} <- expired do
      Logger.info(
        "Expiring private lobby #{lobby_tag(id)} (#{length(queue.players)} seated)",
        log_ids(id)
      )

      for {_name, user_id} <- queue.players do
        Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{user_id}", :queue_closed)
      end
    end

    cutoff = System.system_time(:second) - @create_cooldown_s

    last_created =
      state.last_created
      |> Enum.filter(fn {_owner, at} -> at > cutoff end)
      |> Map.new()

    schedule_sweep()
    state = %{state | queues: live, last_created: last_created}
    tables = Map.filter(state.tables, fn {_user_id, id} -> table_open?(state, id) end)

    {:noreply, prune_holders(%{state | tables: tables})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp retry_start(id, queue, true = _full, state) do
    state = seat_players(id, queue, queue.players, state, retry: true)
    announce(id)
    {:noreply, prune_holders(state)}
  end

  defp retry_start(id, queue, false, state), do: {:noreply, put_in(state.queues[id], queue)}

  # An empty lobby is *not* destroyed here. Every unmount of the lobby
  # LiveView ends up here, including a plain page refresh by the owner, who
  # has not joined yet, so deleting on empty would make the share link die
  # the moment anyone reloaded it or the last player left to rejoin. Empty
  # lobbies are reaped by the sweeper instead, after a grace period.
  defp remove(state, id, user_id, how) do
    case Map.fetch(state.queues, id) do
      {:ok, queue} ->
        updated_players = Enum.reject(queue.players, fn {_n, id2} -> id2 == user_id end)
        state = put_in(state.queues[id], mark_empty(queue, updated_players))

        if updated_players == queue.players do
          {:not_queued, state}
        else
          Logger.info(
            "Private lobby #{lobby_tag(id)}: #{QueueHolders.short_id(user_id)} #{how} " <>
              "(#{length(updated_players)} seated)",
            log_ids(id, user_id)
          )

          announce(id)
          {:ok, prune_holders(state)}
        end

      :error ->
        {:not_queued, state}
    end
  end

  defp at_table(state, id, user_id), do: put_in(state.tables[user_id], id)

  # A table between two games has let go of its link for a moment
  # (`GameController.table_moving?/1`).
  defp table_open?(state, id) do
    Map.has_key?(state.queues, id) or GameController.table_game(id) != nil or
      GameController.table_moving?(id)
  end

  defp seated?(state, id, user_id) do
    case Map.fetch(state.queues, id) do
      {:ok, queue} -> Enum.any?(queue.players, fn {_n, id2} -> id2 == user_id end)
      :error -> false
    end
  end

  defp view(nil), do: nil

  defp view(%{players: players, seats: seats, variant: variant} = queue) do
    # Two players who would show the same name (signed out, both are
    # "Anonymous") show the names the game deals them in as.
    shown =
      Map.new(players, fn {seated_as, user_id} ->
        {user_id, shown_name(queue, user_id, seated_as)}
      end)

    repeated = shown |> Map.values() |> Enum.frequencies()

    by_seat =
      Map.new(players, fn {seated_as, user_id} ->
        name = shown[user_id]

        {seats[user_id], %{id: user_id, name: if(repeated[name] > 1, do: seated_as, else: name)}}
      end)

    %{variant: variant, seating: Enum.map(Variant.seats(variant), &by_seat[&1])}
  end

  # Tells the lobby's pages its seating changed. They read it back with a
  # call, which is answered after the callback announcing it has returned.
  defp announce(id), do: Phoenix.PubSub.broadcast(Website45sV3.PubSub, topic(id), :lobby_changed)

  # Forgets the holders of players no longer seated in a live lobby.
  defp prune_holders(state) do
    holders =
      QueueHolders.prune(state.holders, fn {id, user_id} -> seated?(state, id, user_id) end)

    %{state | holders: holders}
  end

  # The name a player's own page shows on their card (the seated name may
  # carry a number to tell players apart).
  defp shown_as(queue, user_id, name) do
    Map.put(queue, :shown, Map.put(queue[:shown] || %{}, user_id, name))
  end

  defp shown_name(queue, user_id, seated_as),
    do: Map.get(queue[:shown] || %{}, user_id, seated_as)

  defp topic(id), do: "private_queue:#{id}"

  defp new_queue(owner_id, variant) do
    now = System.monotonic_time(:millisecond)

    %{
      players: [],
      seats: %{},
      variant: variant,
      owner: owner_id,
      created_at: now,
      empty_since: now
    }
  end

  # Stores who is seated, and stamps when a lobby became empty so the sweeper
  # can reap abandoned lobbies well before the full TTL, without punishing a
  # refresh or a leave/rejoin.
  defp mark_empty(queue, []) do
    empty_since = Map.get(queue, :empty_since) || System.monotonic_time(:millisecond)
    %{Map.put(queue, :empty_since, empty_since) | players: [], seats: %{}}
  end

  defp mark_empty(queue, players) do
    %{
      Map.put(queue, :empty_since, nil)
      | players: players,
        seats: seats_for(queue, players)
    }
  end

  # Everyone still seated keeps their seat; anyone new takes an open one
  # (`seat_for/3`).
  defp seats_for(%{seats: seats, variant: variant}, players) do
    ids = Enum.map(players, fn {_name, user_id} -> user_id end)

    Enum.reduce(ids, Map.take(seats, ids), fn user_id, seats ->
      case not is_map_key(seats, user_id) and seat_for(user_id, seats, variant) do
        seat when is_integer(seat) -> Map.put(seats, user_id, seat)
        _ -> seats
      end
    end)
  end

  # The seat someone new takes, nil when there is none: a player one across
  # from another player, a bot any other, so that a friend who comes after
  # the bots is still a partner. Failing that, or without partners, the first
  # open one.
  defp seat_for(user_id, seats, variant) do
    open = Variant.seats(variant) -- Map.values(seats)
    players = for {id, seat} <- seats, not bot?(id), do: seat
    partners = Variant.partners?(variant)

    {across, beside} =
      Enum.split_with(open, &(partners and Variant.across(variant, &1) in players))

    List.first(if bot?(user_id), do: beside ++ across, else: across ++ beside)
  end

  # Where those seated sit when the lobby changes to `variant`.
  defp reseat(%{players: players, seats: seats, variant: before}, variant) do
    if Variant.partners?(variant) do
      {bots, people} = players |> Enum.map(&elem(&1, 1)) |> Enum.split_with(&bot?/1)
      together = if Variant.partners?(before), do: before.sides, else: before.players

      # Whole pairs before those sitting alone, who fill in beside them.
      people
      |> Enum.sort_by(&seats[&1])
      |> Enum.group_by(&rem(seats[&1], together))
      |> Enum.sort_by(fn {_side, ids} -> -length(ids) end)
      |> Enum.flat_map(&elem(&1, 1))
      |> Kernel.++(bots)
      |> Enum.reduce(%{}, &Map.put(&2, &1, seat_for(&1, &2, variant)))
    else
      Map.filter(seats, fn {_id, seat} -> seat < variant.players end)
    end
  end

  defp bot?(user_id), do: String.starts_with?(user_id, "bot_")

  # A joining player's choice of seat, if it is open.
  # The seat a joining player gets if it is open: the one they tap now, or
  # for the owner sitting down the first time, the one they made the table
  # by tapping (`create_queue/4`).
  defp asked_seat(%{owner: user_id} = queue, user_id, seat),
    do: {seat || queue[:owner_seat], Map.delete(queue, :owner_seat)}

  defp asked_seat(queue, _user_id, seat), do: {seat, queue}

  defp ask_seat(%{seats: seats, variant: variant} = queue, user_id, seat) do
    if seat in Variant.seats(variant) and seat not in Map.values(seats),
      do: %{queue | seats: Map.put(seats, user_id, seat)},
      else: queue
  end

  # A code that names no lobby and no table. With a few hundred codes in use
  # at most, out of 160,000, a draw rarely misses.
  defp unused_code(state) do
    code = TableCode.generate()

    if Map.has_key?(state.queues, code) or
         Registry.lookup(Website45sV3.Registry, {:table, code}) != [],
       do: unused_code(state),
       else: code
  end

  defp valid_queue_id?(id) when is_binary(id),
    do: TableCode.valid?(id) or Regex.match?(@uuid_regex, id)

  defp valid_queue_id?(_), do: false

  defp max_queues do
    Application.get_env(:website_45s_v3, :max_private_queues, @default_max_queues)
  end

  defp queue_admission_allowed?(nil), do: true
  defp queue_admission_allowed?(remote_ip), do: RateLimiter.check_queue_join(remote_ip) == :ok

  defp private_creation_allowed?(nil), do: true

  defp private_creation_allowed?(remote_ip),
    do: RateLimiter.check_private_queue_create(remote_ip) == :ok

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
