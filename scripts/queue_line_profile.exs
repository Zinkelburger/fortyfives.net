defmodule Website45sV3.QueueLineProfile do
  @moduledoc """
  What a long line behind a full public queue costs the queue's process
  and the pages waiting in it. It is an ExUnit file kept outside `test/`,
  so the suite does not run it; run it on its own:

      mix test scripts/queue_line_profile.exs

  (Mix warns that the file's name is not a test's. That is why the suite
  leaves it alone.)

  With the server at its game cap, `PROFILE_N` people (default 1,500) join
  the queue twenty at a time, as fast as it answers; then every other one
  in the line leaves. Each is a process subscribed as a lobby page is (the
  queue's topic and its player's own) that counts what it is sent. For
  each of the two phases it prints how long the queue took to be done, how
  long a join or a leave waited for its answer, the reductions of the
  queue's process, and the messages the pages received with their size.

  It calls only `add_player/1`, `remove_player/1` and `topic/0`, so it runs
  on a build from before the line change too (v2.0.1.64 and earlier, where
  every change sent the whole line to every page), for comparing the two.
  Test mode is not production and the pages here draw nothing, so the
  figures are for that comparison; the load test (docs/capacity.md) is the
  measure of the site.
  """
  use ExUnit.Case, async: false

  alias Website45sV3.Game.QueueStarter

  @moduletag timeout: 600_000
  @moduletag capture_log: true

  # The tick of the line on the site, which the suite shortens.
  @tick_ms 2_000

  test "a long line behind a full queue" do
    n = String.to_integer(System.get_env("PROFILE_N", "1500"))
    Application.put_env(:website_45s_v3, :max_concurrent_games, 0)
    Application.put_env(:website_45s_v3, :queue_line_tick_ms, @tick_ms)
    queue = Process.whereis(QueueStarter)

    pages = for i <- 1..n, do: page(self(), i)
    for _page <- pages, do: assert_receive({:ready, _pid}, 5_000)

    phase("join #{n}", queue, pages, fn -> in_bursts(pages, :join) end)
    assert QueueStarter.player_count() == n

    leavers = pages |> Enum.drop(4) |> Enum.take_every(2)
    phase("leave #{length(leavers)}", queue, pages, fn -> in_bursts(leavers, :leave) end)

    for pid <- pages, do: Process.exit(pid, :kill)
    quiet(queue)
    Application.delete_env(:website_45s_v3, :max_concurrent_games)
  end

  defp page(parent, n) do
    spawn(fn ->
      id = "profile_#{n}_#{System.unique_integer([:positive])}"
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, QueueStarter.topic())
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{id}")
      send(parent, {:ready, self()})
      serve(parent, {"P#{n}", id}, 0, 0)
    end)
  end

  defp serve(parent, player, count, words) do
    receive do
      :join ->
        send(parent, {:answered, timed(fn -> :ok = QueueStarter.add_player(player) end)})
        serve(parent, player, count, words)

      :leave ->
        send(parent, {:answered, timed(fn -> QueueStarter.remove_player(player) end)})
        serve(parent, player, count, words)

      {:report, ref} ->
        send(parent, {ref, count, words})
        serve(parent, player, 0, 0)

      message ->
        serve(parent, player, count + 1, words + :erts_debug.flat_size(message))
    end
  end

  defp timed(fun) do
    started = System.monotonic_time(:microsecond)
    fun.()
    System.monotonic_time(:microsecond) - started
  end

  # Twenty at once, the next twenty when those are answered.
  defp in_bursts(pages, what) do
    pages
    |> Enum.chunk_every(20)
    |> Enum.flat_map(fn burst ->
      for pid <- burst, do: send(pid, what)

      for _pid <- burst do
        receive do
          {:answered, us} -> us
        after
          60_000 -> flunk("#{what} not answered in 60 s")
        end
      end
    end)
  end

  defp phase(name, queue, pages, fun) do
    reductions = reductions(queue)
    started = System.monotonic_time(:millisecond)
    times = fun.()
    quiet(queue)
    ms = System.monotonic_time(:millisecond) - started
    # Past the line's tick, so the places sent after the last change count.
    Process.sleep(@tick_ms + 500)
    {count, words} = report(pages)

    IO.puts(
      "#{name}: done in #{ms} ms; " <>
        "answer p50 #{percentile(times, 0.5)} ms, p95 #{percentile(times, 0.95)} ms, " <>
        "max #{Float.round(Enum.max(times) / 1000, 1)} ms; " <>
        "queue #{div(reductions(queue) - reductions, 1_000_000)}M reductions; " <>
        "pages sent #{count} messages, #{Float.round(words * 8 / 1_000_000, 1)} MB"
    )
  end

  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  defp report(pages) do
    ref = make_ref()
    for pid <- pages, do: send(pid, {:report, ref})

    Enum.reduce(pages, {0, 0}, fn _pid, {count, words} ->
      receive do
        {^ref, page_count, page_words} -> {count + page_count, words + page_words}
      end
    end)
  end

  # The queue has nothing left to do.
  defp quiet(queue) do
    Process.sleep(100)
    if Process.info(queue, :message_queue_len) == {:message_queue_len, 0}, do: :ok, else: quiet(queue)
  end

  defp percentile(times, p) do
    us = times |> Enum.sort() |> Enum.at(min(length(times) - 1, trunc(length(times) * p)))
    Float.round(us / 1000, 1)
  end
end
