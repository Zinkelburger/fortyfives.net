defmodule Website45sV3.Load do
  @moduledoc """
  How full the machine is, which is what the site's limits go by: whether a
  new game may start, how many seats one network may hold, how far the join
  budgets stretch, whether a game page records.

  `share/0` is a number from 0.0 (quiet) to 1.0 (full). With the `:machine`
  source it comes from the machine itself, read every `@sample_ms` from
  `/proc/stat` and `/proc/meminfo`:

    * CPU: the vCPUs busy, over the cores the machine really has (`:cores`).
      A rented box's vCPUs are not all cores: the production box shows 4 and
      does the work of 2 (`measure_cores/0` measures it; docs/capacity.md),
      so 2 busy vCPUs there is all of it. Time stolen by the host counts as
      busy.
    * Memory: the share not available (`MemAvailable`).

  The fuller of the two is divided by `:full_at` (0.7), so the site calls
  itself full with three tenths of the machine left: a reading is a few
  seconds old, the people already seated stay, the ones waiting for a
  table cost CPU too, and past its real cores the same work takes twice
  the CPU time.

  The CPU figure is kept twice. `full?/1` goes by the one smoothed over
  about six seconds, so a rush of arrivals is held back while it lasts: a
  table that is refused tries again every second. `share/0`, which the
  limits that tighten by degrees read, goes by the one smoothed over about
  a minute: a rush that is over in half a minute must not stop every
  recording or tell a household its wifi is limited (load test of
  2026-12-11, where 400 people arriving in 30 s did the first).

  The machine's figure covers everything on it, not only this app: the
  other copy of the app during a deploy, a backup, the other services on
  the box. That is the point, but a backup at night must not tell the two
  people playing that the server is full, so with fewer than `:quiet_seats`
  (50) people seated the share is 0.0 whatever the machine reads.

  With the `:seats` source (development, the tests, a machine with no
  `/proc`), the share is the seated people over `:max_seated_players`, as
  it was before 2026-12-11.

  Application env, under this module:

    * `:source` - `:machine` or `:seats` (default)
    * `:cores` - the real cores; default, the vCPUs `/proc/stat` lists
    * `:full_at` - the share of the machine at which the site is full
    * `:quiet_seats` - seated people below which nothing is limited
  """

  use GenServer

  require Logger

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameSupervisor

  @table __MODULE__
  @sample_ms 2_000
  # 1 - exp(-2 s / 6 s), and the same for a minute.
  @smoothing 0.28
  @slow_smoothing 0.033
  # The log says the server has room again once it has for this long.
  @calm_ms 30_000
  @default_full_at 0.7
  @default_quiet_seats 50

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  ## Reading

  @doc "How full the server is, 0.0 to 1.0, over the last minute or so."
  def share do
    case machine() do
      nil -> seats_share()
      {_now, steady} -> if quiet?(), do: 0.0, else: min(steady / full_at(), 1.0)
    end
  end

  @doc """
  Whether a game that seats `adding` more people must be refused. By seats,
  that is the cap itself; by the machine, its last few seconds at
  `:full_at` or over.
  """
  def full?(adding \\ 0) do
    case machine() do
      nil -> seated() + adding > GameSupervisor.max_players()
      {now, _steady} -> not quiet?() and now >= full_at()
    end
  end

  @doc """
  The figures behind `share/0` and `full?/1`, for the log and the capacity
  checks: `cpu` over the last few seconds and `cpu_steady` over the last
  minute, both as shares of the machine's real cores, and `memory`.
  """
  def reading do
    case :ets.lookup(@table, :machine) do
      [{:machine, cpu, steady, memory}] ->
        %{
          source: :machine,
          cpu: cpu,
          cpu_steady: steady,
          memory: memory,
          share: share(),
          seated: seated()
        }

      [] ->
        %{source: :seats, share: share(), seated: seated()}
    end
  rescue
    ArgumentError -> %{source: :seats, share: share(), seated: seated()}
  end

  # The fuller of CPU and memory as a share of the machine, now and over
  # the last minute, or nil when the machine is not being read.
  defp machine do
    case :ets.lookup(@table, :machine) do
      [{:machine, cpu, steady, memory}] -> {max(cpu, memory), max(steady, memory)}
      [] -> nil
    end
  rescue
    # No table: a script running without the application.
    ArgumentError -> nil
  end

  # A cap of nothing is a full server.
  defp seats_share do
    case GameSupervisor.max_players() do
      cap when cap > 0 -> min(seated() / cap, 1.0)
      _ -> 1.0
    end
  end

  # Nobody, while the table of seated players is not there yet: this
  # process reads the machine before the games' own processes have started.
  defp seated do
    case ActiveGames.seated_count() do
      count when is_integer(count) -> count
      _no_table -> 0
    end
  rescue
    ArgumentError -> 0
  end

  defp quiet?, do: seated() < config(:quiet_seats, @default_quiet_seats)
  defp full_at, do: config(:full_at, @default_full_at)

  defp config(key, default) do
    :website_45s_v3 |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end

  ## Arithmetic

  @doc """
  The counters on the first line of `/proc/stat` and the vCPUs it lists:
  `%{busy: jiffies, total: jiffies, vcpus: n}`, or nil for anything else.
  Idle and waiting on the disk are not busy; time stolen by the host is.
  """
  def parse_stat(text) when is_binary(text) do
    with ["cpu" | fields] <- text |> String.split("\n") |> hd() |> String.split(),
         [user, nice, system, idle, iowait | rest] <- Enum.map(fields, &String.to_integer/1) do
      [irq, softirq, steal] = Enum.take(rest ++ [0, 0, 0], 3)
      busy = user + nice + system + irq + softirq + steal
      vcpus = length(Regex.scan(~r/^cpu\d+ /m, text))
      %{busy: busy, total: busy + idle + iowait, vcpus: max(vcpus, 1)}
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "The vCPUs busy between two `parse_stat/1` readings, over `cores`."
  def cpu_share(%{total: t0} = before, %{total: t1} = now, cores) when t1 > t0 and cores > 0 do
    (now.busy - before.busy) / (t1 - t0) * now.vcpus / cores
  end

  def cpu_share(_before, _now, _cores), do: nil

  @doc "The share of memory in use, from the text of `/proc/meminfo`, or nil."
  def memory_share(text) when is_binary(text) do
    with [_, total] <- Regex.run(~r/^MemTotal:\s+(\d+)/m, text),
         [_, available] <- Regex.run(~r/^MemAvailable:\s+(\d+)/m, text),
         total when total > 0 <- String.to_integer(total) do
      1.0 - String.to_integer(available) / total
    else
      _ -> nil
    end
  end

  @doc """
  How many cores' worth of work the machine does with every vCPU busy: the
  figure for `:cores`. Runs the same arithmetic on one process, then on one
  per vCPU, for `ms` each, and returns the ratio of work done. It takes
  every vCPU for that long, so run it on a quiet machine.
  """
  def measure_cores(ms \\ 2_000) do
    vcpus = System.schedulers_online()
    one = work_done(1, ms)
    all = work_done(vcpus, ms)
    Float.round(all / max(one, 1), 2)
  end

  defp work_done(processes, ms) do
    stop_at = System.monotonic_time(:millisecond) + ms

    1..processes
    |> Enum.map(fn _ -> Task.async(fn -> spin(stop_at, 0) end) end)
    |> Task.await_many(ms + 5_000)
    |> Enum.sum()
  end

  defp spin(stop_at, rounds) do
    _sum = Enum.reduce(1..20_000, 0, fn i, acc -> rem(acc * 31 + i, 1_000_003) end)

    if System.monotonic_time(:millisecond) < stop_at,
      do: spin(stop_at, rounds + 1),
      else: rounds
  end

  @doc """
  Changes what a running server goes by, and reads the machine once before
  returning: `source:`, `cores:`, and for the tests `stat_path:`,
  `meminfo_path:`, `sample_ms:` and `calm_ms:`. `configure(source: :seats)` on a live
  node puts the limits back on the seat count at once.
  """
  def configure(opts, server \\ __MODULE__), do: GenServer.call(server, {:configure, opts})

  @doc "Reads the machine now instead of at the next tick. For the tests."
  def sample(server \\ __MODULE__), do: GenServer.call(server, :sample)

  ## Server

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])

    state = %{
      stat_path: Keyword.get(opts, :stat_path, "/proc/stat"),
      meminfo_path: Keyword.get(opts, :meminfo_path, "/proc/meminfo"),
      sample_ms: Keyword.get(opts, :sample_ms, @sample_ms),
      source: Keyword.get(opts, :source, config(:source, :seats)),
      cores: Keyword.get(opts, :cores, config(:cores, nil)),
      timer: nil,
      last: nil,
      cpu: nil,
      steady: nil,
      # For the log: whether it has said "full", and since when it has not been.
      calm_ms: Keyword.get(opts, :calm_ms, @calm_ms),
      full: false,
      room_since: nil
    }

    {:ok, tick(state)}
  end

  @impl true
  def handle_call({:configure, opts}, _from, state) do
    state =
      state
      |> Map.merge(
        Map.new(Keyword.take(opts, ~w(source cores stat_path meminfo_path sample_ms calm_ms)a))
      )
      |> Map.merge(%{last: nil, cpu: nil, steady: nil})

    {:reply, :ok, tick(state)}
  end

  def handle_call(:sample, _from, state), do: {:reply, :ok, tick(state)}

  @impl true
  def handle_info(:sample, state), do: {:noreply, tick(state)}
  def handle_info(_message, state), do: {:noreply, state}

  # One reading, and the next one booked. By seats there is nothing to
  # read, and no figure of the machine's is left behind.
  defp tick(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    case state.source do
      :machine ->
        timer = Process.send_after(self(), :sample, state.sample_ms)
        %{state | timer: timer} |> sample_machine() |> say_full()

      _seats ->
        :ets.delete(@table, :machine)
        %{state | timer: nil, last: nil, cpu: nil, steady: nil, full: false, room_since: nil}
    end
  end

  # A reading that fails (no /proc, a file that does not parse) takes the
  # machine's figure away, and the limits go by seats until one succeeds.
  defp sample_machine(state) do
    now = read(state.stat_path, &parse_stat/1)
    memory = read(state.meminfo_path, &memory_share/1)
    raw = now && cpu_share(state.last, now, state.cores || now.vcpus)
    cpu = now && smoothed(state.cpu, raw, @smoothing)
    steady = now && smoothed(state.steady, raw, @slow_smoothing)

    cond do
      now == nil or memory == nil -> :ets.delete(@table, :machine)
      cpu == nil -> :ok
      true -> :ets.insert(@table, {:machine, cpu, steady, memory})
    end

    %{state | last: now, cpu: cpu, steady: steady}
  end

  # The first figure as it is, the rest eased towards.
  defp smoothed(figure, nil, _by), do: figure
  defp smoothed(nil, raw, _by), do: raw
  defp smoothed(figure, raw, by), do: figure + by * (raw - figure)

  defp read(path, parse) do
    case File.read(path) do
      {:ok, text} -> parse.(text)
      {:error, _reason} -> nil
    end
  end

  # One line when the site starts refusing games and one when it has
  # stopped for `calm_ms`: at the limit it goes in and out of full every
  # few seconds, which is the limit working and not worth a line each time.
  defp say_full(state) do
    now = System.monotonic_time(:millisecond)

    cond do
      full?() and not state.full ->
        say("full: no new games")
        %{state | full: true, room_since: nil}

      full?() ->
        %{state | room_since: nil}

      state.full and state.room_since == nil ->
        %{state | room_since: now}

      state.full and now - state.room_since >= state.calm_ms ->
        say("has room again")
        %{state | full: false, room_since: nil}

      true ->
        state
    end
  end

  defp say(what) do
    %{cpu: cpu, memory: memory, seated: seated} = Map.merge(%{cpu: 0.0, memory: 0.0}, reading())

    Logger.warning(
      "Server #{what} (CPU #{percent(cpu)} of the machine, memory #{percent(memory)}, " <>
        "#{seated} seated)"
    )
  end

  defp percent(share), do: "#{round(share * 100)}%"
end
