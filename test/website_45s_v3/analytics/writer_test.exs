defmodule Website45sV3.Analytics.WriterTest do
  use Website45sV3.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.Writer

  # The tests elsewhere write inline (config/test.exs); these go through the
  # writer process, which shares this test's sandbox connection.
  setup do
    before = Application.get_env(:website_45s_v3, Writer)
    Application.put_env(:website_45s_v3, Writer, inline: false)
    on_exit(fn -> Application.put_env(:website_45s_v3, Writer, before) end)
  end

  defp event(name), do: Ecto.Changeset.change(%SiteEvent{visitor_id: "wt", name: name})
  defp names, do: Repo.all(from(e in SiteEvent, where: e.visitor_id == "wt", select: e.name))

  # Holds the writer inside a write until `release.()`, so that whatever is
  # sent meanwhile waits in its mailbox, as it does during a commit.
  defp hold_writer do
    test = self()

    held =
      Task.async(fn ->
        Writer.run(fn ->
          send(test, :held)

          receive do
            :release -> :released
          end
        end)
      end)

    assert_receive :held

    fn ->
      send(Process.whereis(Writer), :release)
      Task.await(held)
    end
  end

  test "run/2 returns what the function returned, written" do
    assert {:ok, %SiteEvent{}} = Writer.run(fn -> Repo.insert(event("one")) end)
    assert names() == ["one"]
  end

  test "writes that arrive during a commit are saved together, in one transaction" do
    release = hold_writer()

    tasks =
      for n <- 1..20 do
        Task.async(fn ->
          Writer.run(fn ->
            {:ok, _} = Repo.insert(event("e#{n}"))
            # Every write of the group sees the same open transaction.
            {n, Repo.in_transaction?(), Process.get(:group) || Process.put(:group, n) || n}
          end)
        end)
      end

    Writer.cast(fn -> Repo.insert(event("cast")) end)
    # All 21 are in the mailbox before the writer is let go.
    wait_until(fn ->
      {:message_queue_len, n} = Process.info(Process.whereis(Writer), :message_queue_len)
      n >= 21
    end)

    assert release.() == :released
    results = Task.await_many(tasks)
    Process.delete(:group)

    assert Enum.all?(results, fn {_n, in_transaction?, _first} -> in_transaction? end)
    # The process dictionary entry is set by the group's first write and
    # seen by the rest: they ran in one pass of the writer.
    assert results |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> length() == 1
    wait_until(fn -> length(names()) == 21 end)
  end

  test "a write that raises does not lose the others in its group" do
    release = hold_writer()

    good = Task.async(fn -> Writer.run(fn -> Repo.insert(event("good")) end) end)
    bad = Task.async(fn -> Writer.run(fn -> raise "boom" end) end)

    wait_until(fn ->
      {:message_queue_len, n} = Process.info(Process.whereis(Writer), :message_queue_len)
      n >= 2
    end)

    log =
      capture_log(fn ->
        release.()
        assert {:ok, %SiteEvent{}} = Task.await(good)
        assert Task.await(bad) == {:error, :busy}
      end)

    assert log =~ "a write raised: boom"
    assert names() == ["good"]
  end

  test "a database that does not answer refuses the write instead of raising" do
    # Nobody may check out a connection: every query in the writer raises,
    # as it would with the pool exhausted.
    Sandbox.mode(Repo, :manual)

    log =
      capture_log(fn ->
        assert Writer.run(fn -> Repo.insert(event("lost")) end) == {:error, :busy}
        assert Writer.cast(fn -> Repo.insert(event("lost too")) end) == :ok
        # The writer is still there for the next write.
        assert Writer.run(fn -> :never end) == {:error, :busy}
      end)

    assert log =~ "write(s) not saved"
    assert Process.alive?(Process.whereis(Writer))
  end

  test "a caller that has stopped waiting is skipped" do
    release = hold_writer()

    assert Writer.run(fn -> Repo.insert(event("late")) end, 50) == {:error, :busy}

    capture_log(fn ->
      release.()
      # Through the writer again, so the skipped write has had its turn.
      assert Writer.run(fn -> :next end) == :next
    end)

    assert names() == []
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
