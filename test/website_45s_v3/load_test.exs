defmodule Website45sV3.LoadTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Load

  @stat """
  cpu  1000 0 500 8000 100 0 50 50 0 0
  cpu0 250 0 125 2000 25 0 12 12 0 0
  cpu1 250 0 125 2000 25 0 12 12 0 0
  cpu2 250 0 125 2000 25 0 13 13 0 0
  cpu3 250 0 125 2000 25 0 13 13 0 0
  intr 1 2 3
  """

  describe "parse_stat/1" do
    test "counts stolen time as busy, idle and disk waits as not" do
      assert Load.parse_stat(@stat) == %{busy: 1600, total: 9700, vcpus: 4}
    end

    test "is nil for anything else" do
      assert Load.parse_stat("") == nil
      assert Load.parse_stat("cpu a b c d e") == nil
      assert Load.parse_stat("intr 1 2 3") == nil
    end
  end

  describe "cpu_share/3" do
    test "is the vCPUs busy over the real cores" do
      before = %{busy: 0, total: 0, vcpus: 4}
      # A quarter of the vCPU time busy: one vCPU's worth.
      now = %{busy: 200, total: 800, vcpus: 4}

      assert Load.cpu_share(before, now, 4) == 0.25
      # On a box whose four vCPUs are two cores, that is half of it.
      assert Load.cpu_share(before, now, 2) == 0.5
    end

    test "is nil without two readings apart" do
      now = %{busy: 200, total: 800, vcpus: 4}
      assert Load.cpu_share(nil, now, 2) == nil
      assert Load.cpu_share(now, now, 2) == nil
    end
  end

  test "memory_share/1 is the share not available" do
    assert Load.memory_share("MemTotal: 8000 kB\nMemFree: 100 kB\nMemAvailable: 6000 kB\n") ==
             0.25

    assert Load.memory_share("nothing") == nil
  end

  describe "by the machine" do
    setup do
      dir = Path.join(System.tmp_dir!(), "load_test_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      stat = Path.join(dir, "stat")
      meminfo = Path.join(dir, "meminfo")

      on_exit(fn ->
        Load.configure(source: :seats, stat_path: "/proc/stat", meminfo_path: "/proc/meminfo")
        Application.delete_env(:website_45s_v3, Load)
        File.rm_rf!(dir)
      end)

      # Nobody is seated in a test, and under 50 seated nothing is limited.
      Application.put_env(:website_45s_v3, Load, quiet_seats: 0)

      machine = fn busy, total, memory_used ->
        File.write!(
          stat,
          "cpu  #{busy} 0 0 #{total - busy} 0 0 0 0 0 0\ncpu0 0\ncpu1 0\ncpu2 0\ncpu3 0\n"
        )

        File.write!(meminfo, "MemTotal: 1000 kB\nMemAvailable: #{1000 - memory_used} kB\n")
      end

      machine.(0, 0, 100)

      Load.configure(
        source: :machine,
        cores: 2,
        stat_path: stat,
        meminfo_path: meminfo,
        sample_ms: 3_600_000,
        calm_ms: 0
      )

      %{machine: machine}
    end

    test "full goes by the last few seconds, the share by the last minute", %{machine: machine} do
      # 1 of 4 vCPUs busy on two real cores: half the machine, and the
      # site fills to seven tenths of it.
      machine.(250, 1000, 100)
      Load.sample()

      assert %{source: :machine, cpu: 0.5, cpu_steady: 0.5, memory: memory} = Load.reading()
      assert_in_delta memory, 0.1, 0.001
      assert_in_delta Load.share(), 0.5 / 0.7, 0.001
      refute Load.full?()

      # 2 of 4 vCPUs busy from here on: all of it. Two readings later the
      # site is full, while the share has hardly moved.
      log =
        capture_log(fn ->
          for n <- 1..2 do
            machine.(250 + 500 * n, 1000 + 1000 * n, 100)
            Load.sample()
          end
        end)

      assert Load.full?()
      assert log =~ "Server full: no new games (CPU 74% of the machine"
      assert_in_delta Load.share(), 0.76, 0.01

      # After a minute and a half of it the share says so too.
      capture_log(fn ->
        for n <- 3..45 do
          machine.(250 + 500 * n, 1000 + 1000 * n, 100)
          Load.sample()
        end
      end)

      assert Load.share() == 1.0

      # Idle again: games start within seconds, the share takes its time.
      log =
        capture_log(fn ->
          for n <- 46..50 do
            machine.(22_750, 1000 + 1000 * n, 100)
            Load.sample()
          end
        end)

      refute Load.full?()
      assert log =~ "Server has room again"
      assert Load.share() == 1.0
    end

    test "going in and out of full is said once, until it has had room for a while", %{
      machine: machine
    } do
      Load.configure(calm_ms: 3_600_000)
      machine.(0, 1000, 100)
      Load.sample()

      # Two readings with every vCPU busy, two idle, over and over.
      log =
        capture_log(fn ->
          Enum.reduce(1..12, 0, fn n, busy ->
            busy = if rem(div(n - 1, 2), 2) == 0, do: busy + 1000, else: busy
            machine.(busy, 1000 + 1000 * n, 100)
            Load.sample()
            busy
          end)
        end)

      assert length(String.split(log, "Server full: no new games")) == 2
      refute log =~ "has room again"
    end

    test "memory counts when it is the fuller of the two", %{machine: machine} do
      machine.(10, 1000, 900)
      Load.sample()

      assert Load.full?()
      assert Load.share() == 1.0
    end

    test "nothing is limited while few are seated", %{machine: machine} do
      Application.put_env(:website_45s_v3, Load, quiet_seats: ActiveGames.seated_count() + 1)
      machine.(1000, 1000, 900)
      capture_log(fn -> Load.sample() end)

      assert Load.share() == 0.0
      refute Load.full?()
    end

    test "a machine that cannot be read goes by the seats", %{machine: machine} do
      machine.(1000, 1000, 100)
      Load.sample()
      assert Load.reading().source == :machine

      Load.configure(source: :machine, stat_path: "/nonexistent/stat")
      assert Load.reading().source == :seats
      refute Load.full?()
    end
  end

  # As in production, where it starts ahead of the games' processes: a
  # reader that could not count the seated people took the application
  # down at boot (caught by a load run, 2026-12-11).
  test "nobody counts as seated while the table of seated players is not there" do
    # The table's owner moves it aside and back; only it may.
    rename = fn from, to ->
      :sys.replace_state(ActiveGames, fn state ->
        :ets.rename(from, to)
        state
      end)
    end

    rename.(ActiveGames, :seated_moved_aside)

    try do
      assert ActiveGames.seated_count() == :undefined
      refute Load.full?(1)
      assert Load.share() == 0.0
      assert %{seated: 0} = Load.reading()
    after
      rename.(:seated_moved_aside, ActiveGames)
    end

    assert is_integer(ActiveGames.seated_count())
  end

  describe "by the seats" do
    setup do
      on_exit(fn -> Application.delete_env(:website_45s_v3, :max_seated_players) end)
    end

    test "full is the cap on seated people" do
      seated = ActiveGames.seated_count()
      Application.put_env(:website_45s_v3, :max_seated_players, seated + 4)

      refute Load.full?(4)
      assert Load.full?(5)
      assert Load.reading().source == :seats
    end

    test "a cap of nothing is a full server" do
      Application.put_env(:website_45s_v3, :max_seated_players, 0)
      assert Load.share() == 1.0
    end
  end
end
