defmodule Website45sV3.Game.NetworkSeats do
  @moduledoc """
  Limits how many seats one network holds at once, by how full the server
  is.

  The server stops starting games at `GameSupervisor.max_players/0` seated
  people, and the hourly budgets (`Website45sV3.Security.RateLimiter`) only
  bound how fast one network can ask: without this, two or three addresses
  could hold every seat and everyone else would wait. While the server is
  quiet a network may hold `:max` seats (100); the limit drops as the
  server fills, so what is left goes round:

  | Seated, of the cap | One network may hold |
  | --- | --- |
  | under 1/2 | 100 |
  | under 3/4 | 40 |
  | under 9/10 | 12 |
  | 9/10 and over | 4 |

  Nobody is put out of a game: a network over the limit keeps the seats it
  has and is refused new ones until it is under again.

  `claim/2` is asked by the lobby before a person takes a place (the public
  queue, a private lobby, an open seat at a table that is playing). A place
  counts for its network while its player is seated in a running game
  (`ActiveGames`), and for `:waiting_ms` (10 minutes) after it was claimed,
  which covers the wait in a queue or lobby. A network is what the rate
  limiter calls one: an IPv4 address or an IPv6 /64.

  The lobby page is the only way into a game, so the lobby asking is
  enough; a private table's next game seats the players it already has
  and asks nothing.

  Application env `:network_seats`: `enabled` (default true), `max`
  (default 100), `waiting_ms`.
  """
  use GenServer

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Security.RateLimiter

  @table __MODULE__
  @default_max 100
  @default_waiting_ms 10 * 60 * 1000
  @sweep_ms 60 * 1000
  # A place nobody sat in stops counting after the wait, but is kept this
  # long: a lobby may wait longer than that for its fourth player, and its
  # players count again once their game starts.
  @keep_ms 3 * 60 * 60 * 1000

  # {seated below this share of the cap, seats one network may hold}; the
  # last figure is for a server fuller than every share.
  @steps [{1 / 2, :max}, {3 / 4, 40}, {9 / 10, 12}]
  @floor 4

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Takes a place for `user_id` on the network of `client_ip`, or refuses with
  `{:error, {:network_limit, limit}}` when the network already holds `limit`
  places. A player who has a place keeps it: asking again is not a second
  place.
  """
  def claim(user_id, client_ip) do
    with true <- enabled?(),
         network when network != nil <- RateLimiter.network(client_ip) do
      GenServer.call(__MODULE__, {:claim, user_id, network})
    else
      _ -> :ok
    end
  catch
    # The limit is not worth refusing a player over when it cannot be asked.
    :exit, _ -> :ok
  end

  @doc "Gives up the player's place: they left the queue or lobby, and are in no game."
  def release(user_id) do
    if ActiveGames.find_game(user_id) == nil, do: :ets.delete(@table, user_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Undoes the last `claim/2` after the join or create it was for was refused:
  the place the player held before it (waiting in a queue or a lobby) is put
  back as it was, and a place that claim made is given up.
  """
  def refused(user_id) do
    case :ets.lookup(@table, user_id) do
      [{^user_id, _network, _at, {network, at}}] ->
        :ets.insert(@table, {user_id, network, at, nil})

      _ ->
        release(user_id)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The most seats one network may hold, on a quiet server."
  def max_seats, do: config(:max, @default_max)

  @doc "How many seats one network may hold now."
  def limit, do: limit(ActiveGames.seated_count(), GameSupervisor.max_players(), max_seats())

  @doc "The limit with `seated` people in games on a server capped at `cap`."
  def limit(seated, cap, max) do
    @steps
    |> Enum.find_value(@floor, fn {share, seats} -> if seated < cap * share, do: seats end)
    |> case do
      :max -> max
      seats -> min(seats, max)
    end
  end

  @doc "How many places the network of `client_ip` holds."
  def held(client_ip) do
    case RateLimiter.network(client_ip) do
      nil -> 0
      network -> length(holders(network, now()))
    end
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  # Counting and taking the place in one step, so joins sent together from
  # one network cannot all be counted before any is recorded.
  @impl true
  def handle_call({:claim, user_id, network}, _from, state) do
    now = now()
    others = Enum.reject(holders(network, now), &(&1 == user_id))
    limit = limit()

    if length(others) >= limit do
      {:reply, {:error, {:network_limit, limit}}, state}
    else
      # The place held before, for `refused/1` to put back.
      before =
        case :ets.lookup(@table, user_id) do
          [{^user_id, network, at, _}] -> {network, at}
          [] -> nil
        end

      :ets.insert(@table, {user_id, network, now, before})
      {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info(:sweep, state) do
    now = now()

    for {user_id, _network, at, _before} <- :ets.tab2list(@table),
        now - at >= @keep_ms and ActiveGames.find_game(user_id) == nil,
        do: :ets.delete(@table, user_id)

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp holders(network, now) do
    for {user_id, _network, at, _before} <- :ets.match_object(@table, {:_, network, :_, :_}),
        holds?(user_id, at, now),
        do: user_id
  end

  defp holds?(user_id, at, now),
    do: now - at < waiting_ms() or ActiveGames.find_game(user_id) != nil

  defp now, do: System.monotonic_time(:millisecond)

  defp enabled?, do: config(:enabled, true)
  defp waiting_ms, do: config(:waiting_ms, @default_waiting_ms)

  defp config(key, default) do
    :website_45s_v3 |> Application.get_env(:network_seats, []) |> Keyword.get(key, default)
  end
end
