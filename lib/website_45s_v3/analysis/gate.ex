defmodule Website45sV3.Analysis.Gate do
  @moduledoc """
  Lets only a few network evaluations run at once, on the whole server.

  The analysis board values positions with the trained networks on the
  server's own CPUs (`Website45sV3.Analysis.Advisor.options/2`): a card to
  play takes a millisecond or two, a bid about 10 ms, a keep up to about
  150 ms. Anyone can open the board, so without a limit enough pages asking
  at once would take every core from the games being played. `run/1` runs
  one evaluation when a place is free and makes the caller wait its turn,
  first come first served, when none is.

  The limit is `:analysis_max_evaluations` (application env, default
  2): the work is pure CPU on a 4-core box whose player cap is sized
  for half of it (docs/capacity.md).

  A caller that dies while it waits or runs (a page that was closed, a hint
  that was replaced) gives its place up. Whenever callers have had to wait,
  a warning says how many, at most once a minute.
  """
  use GenServer

  require Logger

  @default_max 2
  @log_every_ms 60_000

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Runs `fun` once a place is free and returns its result. Waits as long as
  it takes. When the gate is not running (a script without the application)
  `fun` runs at once.
  """
  def run(fun, gate \\ __MODULE__) when is_function(fun, 0) do
    case enter(gate) do
      :ok ->
        try do
          fun.()
        after
          GenServer.cast(gate, {:leave, self()})
        end

      :no_gate ->
        fun.()
    end
  end

  defp enter(gate) do
    GenServer.call(gate, :enter, :infinity)
  catch
    :exit, {:noproc, _} -> :no_gate
  end

  @doc "How many evaluations are running and how many callers are waiting."
  def counts(gate \\ __MODULE__), do: GenServer.call(gate, :counts)

  @impl true
  def init(opts) do
    {:ok,
     %{
       max: Keyword.get(opts, :max),
       log_every_ms: Keyword.get(opts, :log_every_ms, @log_every_ms),
       # pid => monitor ref, for the callers that hold a place.
       running: %{},
       # {pid, monitor ref, from}, oldest first.
       waiting: :queue.new(),
       waited: 0,
       logged_at: nil
     }}
  end

  @impl true
  def handle_call(:enter, {pid, _tag} = from, state) do
    ref = Process.monitor(pid)

    if map_size(state.running) < limit(state) do
      {:reply, :ok, put_in(state.running[pid], ref)}
    else
      waiting = :queue.in({pid, ref, from}, state.waiting)
      {:noreply, report(%{state | waiting: waiting, waited: state.waited + 1})}
    end
  end

  def handle_call(:counts, _from, state) do
    {:reply, %{running: map_size(state.running), waiting: :queue.len(state.waiting)}, state}
  end

  @impl true
  def handle_cast({:leave, pid}, state), do: {:noreply, leave(state, pid)}

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    waiting = :queue.filter(fn {waiter, _ref, _from} -> waiter != pid end, state.waiting)
    {:noreply, leave(%{state | waiting: waiting}, pid)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp leave(state, pid) do
    case Map.pop(state.running, pid) do
      {nil, _running} ->
        state

      {ref, running} ->
        Process.demonitor(ref, [:flush])
        admit(%{state | running: running})
    end
  end

  # Fills the free places from the front of the line.
  defp admit(state) do
    with true <- map_size(state.running) < limit(state),
         {{:value, {pid, ref, from}}, waiting} <- :queue.out(state.waiting) do
      GenServer.reply(from, :ok)
      admit(%{state | running: Map.put(state.running, pid, ref), waiting: waiting})
    else
      _ -> state
    end
  end

  # The `:max` option is for tests; the server reads the application env on
  # every call, so the limit can be changed while it runs.
  defp limit(%{max: max}) when is_integer(max), do: max

  defp limit(_state),
    do: Application.get_env(:website_45s_v3, :analysis_max_evaluations, @default_max)

  defp report(state) do
    now = System.monotonic_time(:millisecond)

    if state.logged_at == nil or now - state.logged_at >= state.log_every_ms do
      Logger.warning(
        "Analysis evaluations at the limit of #{limit(state)} at once: " <>
          "#{state.waited} waited, #{:queue.len(state.waiting)} waiting now"
      )

      %{state | waited: 0, logged_at: now}
    else
      state
    end
  end
end
