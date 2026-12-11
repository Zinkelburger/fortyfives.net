defmodule Website45sV3.Analytics.Writer do
  @moduledoc """
  The one process that writes analytics rows: recording batches and site
  events.

  SQLite takes one write at a time, and every commit is synced to disk.
  When each game page wrote its own recording batch, a busy site had every
  database connection either writing or waiting its turn to write, and the
  queries that only read (a page's first load, a sign-in) found none left
  (load test of 2026-12-11, docs/capacity-report-2026-12-11.md). Here the
  writes wait in this process's mailbox instead, use one connection between
  them, and whatever has arrived while the last commit was running goes into
  the next one: one synced commit for the group, not one each.

  A quiet site sees no difference: a write that arrives alone is committed
  at once.

  `run/2` waits for the commit and returns what the function returned.
  `cast/1` does not wait. The function runs inside the group's transaction,
  in this process. It must return an error rather than call `Repo.rollback/1`,
  which would undo the whole group, and must have written nothing when it
  does. A function that raises is run again on its own, with the rest of its
  group, each in its own transaction.

  A write that cannot be taken is refused, not queued without end: past
  `@max_waiting` waiting writes `run/2` returns `{:error, :busy}` at once and
  a cast is dropped, and a `run/2` nobody is waiting for any more (its
  caller gave up after `timeout`) is skipped.

  With `inline: true` in this module's application env (the tests), and in a
  script running without the application, the function runs in the caller's
  own transaction instead.
  """

  use GenServer

  require Logger

  alias Website45sV3.Repo

  # Writes in one commit. A recording batch is about 5 ms of work in the
  # database, so a full group holds the write lock for about half a second.
  @group 100
  @max_waiting 1_000
  @default_timeout 2_000

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Runs `fun` in a write transaction and returns what it returned, or
  `{:error, :busy}` when the writer has too much waiting, did not get to it
  within `timeout` ms or could not reach the database.
  """
  def run(fun, timeout \\ @default_timeout) when is_function(fun, 0) do
    case target() do
      :inline ->
        inline(fun)

      writer ->
        deadline = System.monotonic_time(:millisecond) + timeout

        try do
          GenServer.call(writer, {:run, fun, deadline}, timeout)
        catch
          :exit, _reason -> {:error, :busy}
        end
    end
  end

  @doc "Runs `fun` in a write transaction, later. Its result is not kept."
  def cast(fun) when is_function(fun, 0) do
    case target() do
      :inline ->
        inline(fun)
        :ok

      writer ->
        GenServer.cast(writer, {:run, fun})
    end
  end

  defp target do
    cond do
      Application.get_env(:website_45s_v3, __MODULE__, [])[:inline] -> :inline
      pid = Process.whereis(__MODULE__) -> pid
      true -> :inline
    end
  end

  defp inline(fun) do
    {:ok, result} = Repo.transaction(fun)
    result
  end

  ## Server

  @impl true
  def init(_opts), do: {:ok, %{waiting: :queue.new(), count: 0, dropped: 0}}

  # A timeout of 0 fires once the mailbox is empty, so everything that
  # arrived during the last commit is in `waiting` before the next starts.
  @impl true
  def handle_call({:run, fun, deadline}, from, state) do
    if state.count >= @max_waiting do
      {:reply, {:error, :busy}, dropped(state, 1), 0}
    else
      {:noreply, push(state, {from, fun, deadline}), 0}
    end
  end

  @impl true
  def handle_cast({:run, fun}, state) do
    if state.count >= @max_waiting do
      {:noreply, dropped(state, 1), 0}
    else
      {:noreply, push(state, {nil, fun, nil}), 0}
    end
  end

  @impl true
  def handle_info(:timeout, %{count: 0} = state), do: {:noreply, report(state)}

  def handle_info(:timeout, state) do
    {jobs, state} = take(state, @group)
    now = System.monotonic_time(:millisecond)

    {live, late} =
      Enum.split_with(jobs, fn {_from, _fun, deadline} -> deadline == nil or deadline > now end)

    failed = commit(live)

    {:noreply, state |> dropped(length(late) + failed) |> report(), 0}
  end

  def handle_info(_message, state), do: {:noreply, state, 0}

  defp push(state, job),
    do: %{state | waiting: :queue.in(job, state.waiting), count: state.count + 1}

  defp take(state, n) do
    n = min(n, state.count)
    {jobs, rest} = :queue.split(n, state.waiting)
    {:queue.to_list(jobs), %{state | waiting: rest, count: state.count - n}}
  end

  defp dropped(state, n), do: %{state | dropped: state.dropped + n}

  # Said once the queue is empty again, so a bad minute is one line and not
  # one per write.
  defp report(%{dropped: 0} = state), do: state

  defp report(%{count: 0} = state) do
    Logger.warning("Analytics writer: #{state.dropped} write(s) not saved")
    %{state | dropped: 0}
  end

  defp report(state), do: state

  # Returns how many of the jobs were not saved.
  defp commit([]), do: 0

  defp commit(jobs) do
    {:ok, results} = Repo.transaction(fn -> Enum.map(jobs, fn {_from, fun, _d} -> fun.() end) end)

    jobs |> Enum.zip(results) |> Enum.each(fn {job, result} -> reply(job, result) end)
    0
  rescue
    _error -> one_by_one(jobs)
  catch
    _kind, _reason -> one_by_one(jobs)
  end

  # The group was rolled back: by one function raising, or by the database
  # not answering. Each is tried alone, until the database refuses one.
  defp one_by_one(jobs) do
    {failed, _database} =
      Enum.reduce(jobs, {0, :up}, fn
        job, {failed, :down} ->
          reply(job, {:error, :busy})
          {failed + 1, :down}

        {_from, fun, _deadline} = job, {failed, :up} ->
          case alone(fun) do
            {:ok, result} ->
              reply(job, result)
              {failed, :up}

            {:error, database} ->
              reply(job, {:error, :busy})
              {failed + 1, database}
          end
      end)

    failed
  end

  defp alone(fun) do
    Repo.transaction(fun)
  rescue
    error in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.debug("Analytics writer: #{Exception.message(error)}")
      {:error, :down}

    error ->
      Logger.warning("Analytics writer: a write raised: #{Exception.message(error)}")
      {:error, :up}
  catch
    kind, reason ->
      Logger.warning("Analytics writer: a write failed: #{inspect({kind, reason})}")
      {:error, :up}
  end

  defp reply({nil, _fun, _deadline}, _result), do: :ok
  defp reply({from, _fun, _deadline}, result), do: GenServer.reply(from, result)
end
