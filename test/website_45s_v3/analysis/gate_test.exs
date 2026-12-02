defmodule Website45sV3.Analysis.GateTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Website45sV3.Analysis.Gate

  defp start_gate(opts) do
    name = :"gate_#{System.unique_integer([:positive])}"
    start_supervised!({Gate, Keyword.put(opts, :name, name)})
    name
  end

  # A caller that holds its place until told to finish.
  defp hold(gate) do
    test = self()

    pid =
      spawn(fn ->
        Gate.run(
          fn ->
            send(test, {:running, self()})

            receive do
              :finish -> :ok
            end
          end,
          gate
        )

        send(test, {:done, self()})
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp wait_for(gate, counts) do
    Enum.reduce_while(1..200, nil, fn _, _ ->
      if Gate.counts(gate) == counts do
        {:halt, :ok}
      else
        Process.sleep(5)
        {:cont, nil}
      end
    end)

    assert Gate.counts(gate) == counts
  end

  test "returns what the function returns" do
    gate = start_gate(max: 2)
    assert Gate.run(fn -> :value end, gate) == :value
    assert Gate.counts(gate) == %{running: 0, waiting: 0}
  end

  test "runs without a gate" do
    assert Gate.run(fn -> :value end, :no_such_gate) == :value
  end

  test "a caller over the limit waits for a place, oldest first" do
    gate = start_gate(max: 2)

    capture_log(fn ->
      a = hold(gate)
      b = hold(gate)
      assert_receive {:running, ^a}
      assert_receive {:running, ^b}

      c = hold(gate)
      wait_for(gate, %{running: 2, waiting: 1})
      d = hold(gate)
      wait_for(gate, %{running: 2, waiting: 2})
      refute_received {:running, ^c}

      send(a, :finish)
      assert_receive {:done, ^a}
      assert_receive {:running, ^c}
      refute_received {:running, ^d}

      send(b, :finish)
      assert_receive {:running, ^d}

      send(c, :finish)
      send(d, :finish)
      assert_receive {:done, ^d}
      wait_for(gate, %{running: 0, waiting: 0})
    end)
  end

  test "a function that raises gives its place back" do
    gate = start_gate(max: 1)
    assert_raise RuntimeError, fn -> Gate.run(fn -> raise "boom" end, gate) end
    wait_for(gate, %{running: 0, waiting: 0})
    assert Gate.run(fn -> :next end, gate) == :next
  end

  test "a caller killed while running or waiting gives its place up" do
    gate = start_gate(max: 1)

    capture_log(fn ->
      a = hold(gate)
      assert_receive {:running, ^a}
      b = hold(gate)
      c = hold(gate)
      wait_for(gate, %{running: 1, waiting: 2})

      Process.exit(b, :kill)
      wait_for(gate, %{running: 1, waiting: 1})

      Process.exit(a, :kill)
      assert_receive {:running, ^c}
      wait_for(gate, %{running: 1, waiting: 0})
      send(c, :finish)
    end)
  end

  test "warns when callers have to wait, not more often than the interval" do
    gate = start_gate(max: 1, log_every_ms: 60_000)
    a = hold(gate)
    assert_receive {:running, ^a}

    log =
      capture_log(fn ->
        hold(gate)
        wait_for(gate, %{running: 1, waiting: 1})
        hold(gate)
        wait_for(gate, %{running: 1, waiting: 2})
      end)

    assert log =~ "Analysis evaluations at the limit of 1 at once: 1 waited, 1 waiting now"
    assert length(String.split(log, "Analysis evaluations at the limit")) == 2
  end
end
