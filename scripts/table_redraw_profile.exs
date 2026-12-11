defmodule Website45sV3Web.TableRedrawProfile do
  @moduledoc """
  What one seat's table page costs the server over a whole game: the bytes
  of every update sent to the browser and the CPU the page's process spends
  making them. It is an ExUnit file kept outside `test/`, so the suite does
  not run it; run it on its own:

      mix test scripts/table_redraw_profile.exs

  (Mix warns that the file's name is not a test's. That is why the suite
  leaves it alone.)

  It plays one game (a person and three bots, the person's moves made by a
  fixed rule) and keeps every view the game sent that seat. Then it opens
  the table page and feeds it those views again, in order, three ways:

    1. with the page's outgoing messages traced, for the size of each
       update as JSON;
    2. `PROFILE_ROUNDS` times (default 5) untraced, for reductions and
       wall time per update;
    3. once under `:eprof`, for which functions the time goes to.

  The same views give the same updates, so two builds can be compared:
  `PROFILE_SAVE=path` writes the captured views, `PROFILE_LOAD=path` plays
  a saved capture instead of a new game (only while `player_view/2` keeps
  its shape). `PROFILE_OUT=dir` is where the eprof listing goes.

  Test mode is not production (no JSON on the wire, a test serializer), so
  the figures are for comparing one build with another and for seeing
  where the bytes and the time go. The load test (docs/capacity.md) is
  what says how many players a box holds. Findings: docs/table-redraw.md.
  """
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.Rules

  @moduletag timeout: :infinity
  # eprof is in OTP's tools application, which is loaded when it is used.
  @compile {:no_warn_undefined, :eprof}
  @me "profile_me"

  setup do
    before = Application.get_env(:website_45s_v3, :game_timings)

    # Fast enough to finish a game in seconds; nothing times a player out.
    Application.put_env(:website_45s_v3, :game_timings,
      bot_move_delay: 2,
      bid_display: 2,
      trick_transition: 2,
      scoring_display: 2,
      deal_display: 30,
      idle_timeout: 3_600_000,
      discard_timeout: 3_600_000,
      solo_turn_timeout: 3_600_000,
      final_scoring_timeout: 3_600_000
    )

    on_exit(fn -> Application.put_env(:website_45s_v3, :game_timings, before) end)
    :ok
  end

  test "profile the table page", %{conn: conn} do
    views =
      case System.get_env("PROFILE_LOAD") do
        nil -> capture()
        path -> path |> File.read!() |> :erlang.binary_to_term()
      end

    with path when is_binary(path) <- System.get_env("PROFILE_SAVE"),
         do: File.write!(path, :erlang.term_to_binary(views))

    {game, pid} = host_game()
    conn = conn |> Phoenix.ConnTest.init_test_session(%{}) |> put_session(:user_id, @me)
    {:ok, view, _html} = live(conn, ~p"/game/#{game}")
    views = Enum.map(views, &rehome(&1, game))

    replay(view, views, fn _view, _stats -> :ok end)
    sizes = sizes(view, views)
    cpu = cpu(view, views, rounds())
    profile(view, views)
    report(views, sizes, cpu)
    Process.exit(pid, :kill)
  end

  defp rounds, do: "PROFILE_ROUNDS" |> System.get_env("5") |> String.to_integer()

  ## Capture

  defp capture do
    name = "profile_game_#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{@me}")

    players = [{"Me", @me}, {"Bot1", "bot_p1"}, {"Bot2", "bot_p2"}, {"Bot3", "bot_p3"}]
    {:ok, pid} = GameSupervisor.start_game(name, players)
    # A game sends its views to the seats with a page open on it.
    {:ok, _ref} = Website45sV3Web.Presence.track(self(), name, @me, %{})
    wait_until(fn -> @me in :sys.get_state(pid).active_players end)
    {:ok, first} = GameController.get_player_view(pid, @me)
    act(pid, first)
    views = collect(pid, first, [stamp({:update_state, first})])
    Phoenix.PubSub.unsubscribe(Website45sV3.PubSub, "user:#{@me}")
    Website45sV3Web.Presence.untrack(self(), name, @me)
    stop_game(pid)
    views
  end

  defp stamp(message), do: {System.system_time(:millisecond), message}

  defp collect(_pid, %{phase: :final_scoring}, seen), do: Enum.reverse(seen)

  defp collect(pid, last, seen) do
    receive do
      {:update_state, view} = message ->
        act(pid, view)
        collect(pid, view, [stamp(message) | seen])

      message when is_atom(message) ->
        collect(pid, last, [stamp(message) | seen])

      _other ->
        collect(pid, last, seen)
    after
      # A move made while the table held it (the deal, a pause) is made again.
      500 ->
        act(pid, last)
        collect(pid, last, seen)
    end
  end

  # The person's moves: bid 15 on three of a suit, keep the first five,
  # play the first card allowed.
  defp act(pid, %{phase: :bidding, current_player_id: @me} = view) do
    {high, _, _} = view.winning_bid
    {suit, count} = view.hand |> Enum.frequencies_by(& &1.suit) |> Enum.max_by(&elem(&1, 1))

    if view.bagged or (count >= 3 and Rules.bid_allowed?(15, high)),
      do: send(pid, {:player_bid, @me, "15", suit}),
      else: send(pid, {:player_bid, @me, "0", :pass})
  end

  defp act(pid, %{phase: :discard} = view) do
    if @me not in view.received_discards_from do
      keep = view.hand |> Enum.take(5) |> Enum.map(&Card.encode/1)
      send(pid, {:confirm_discard, @me, keep})
    end
  end

  defp act(pid, %{phase: :playing, current_player_id: @me, deal: nil} = view) do
    case view.legal_moves ++ view.hand do
      [card | _] -> send(pid, {:play_card, @me, card})
      [] -> :ok
    end
  end

  defp act(_pid, _view), do: :ok

  defp stop_game(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    wait_until(fn -> ActiveGames.find_game(@me) == nil end)
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  ## Replay

  # A game for the page to be mounted on: four people, none of whom moves.
  defp host_game do
    name = "profile_host_#{System.unique_integer([:positive])}"
    players = [{"Me", @me}, {"Bot1", "host_1"}, {"Bot2", "host_2"}, {"Bot3", "host_3"}]
    {:ok, pid} = GameSupervisor.start_game(name, players)
    {name, pid}
  end

  defp rehome({at, {:update_state, view}}, game),
    do: {at, {:update_state, %{view | game_name: game}}}

  defp rehome(other, _game), do: other

  # Clocks are sent as times of day: moved to now, they read as they did.
  defp fresh({at, {:update_state, view}}) do
    shift = System.system_time(:millisecond) - at

    {:update_state,
     view
     |> Map.update!(:deadline, &(&1 && &1 + shift))
     |> Map.update!(:pause_deadline, &(&1 && &1 + shift))}
  end

  defp fresh({_at, message}), do: message

  defp label({_at, {:update_state, view}}), do: view.phase
  defp label({_at, message}), do: message

  defp replay(view, views, each) do
    for stamped <- views do
      before = stats(view.pid)
      send(view.pid, fresh(stamped))
      # Answered once the page has handled everything sent before it.
      :sys.get_state(view.pid)
      each.(stamped, diff(stats(view.pid), before))
    end
  end

  defp stats(pid) do
    {:reductions, reductions} = Process.info(pid, :reductions)
    %{reductions: reductions, us: System.monotonic_time(:microsecond)}
  end

  defp diff(now, before),
    do: %{reductions: now.reductions - before.reductions, us: now.us - before.us}

  # The size of each update as the JSON the browser is sent.
  defp sizes(view, views) do
    :erlang.trace(view.pid, true, [:send])

    sizes =
      replay(view, views, fn stamped, _stats ->
        payloads = sent()
        json = Enum.map(payloads, &Jason.encode!/1)
        {label(stamped), Enum.sum(Enum.map(json, &byte_size/1)), payloads}
      end)

    :erlang.trace(view.pid, false, [:send])
    sizes
  end

  defp sent(payloads \\ []) do
    receive do
      {:trace, _pid, :send, %Phoenix.Socket.Message{event: "diff", payload: payload}, _to} ->
        sent([payload | payloads])

      {:trace, _pid, :send, _message, _to} ->
        sent(payloads)
    after
      0 -> Enum.reverse(payloads)
    end
  end

  defp cpu(view, views, rounds) do
    for _round <- 1..rounds do
      replay(view, views, fn stamped, stats -> {label(stamped), stats} end)
    end
  end

  defp profile(view, views) do
    out = System.get_env("PROFILE_OUT") || System.tmp_dir!()
    file = Path.join(out, "table_redraw.eprof")
    Mix.ensure_application!(:tools)

    # It prints its listing as well as writing it.
    ExUnit.CaptureIO.capture_io(fn ->
      :eprof.start()
      :eprof.start_profiling([view.pid])
      for _round <- 1..3, do: replay(view, views, fn _view, _stats -> :ok end)
      :eprof.stop_profiling()
      :eprof.log(String.to_charlist(file))
      :eprof.analyze(:total, sort: :time)
      :eprof.stop()
    end)

    IO.puts("eprof listing: #{file}")
  end

  ## Report

  defp report(views, sizes, cpu) do
    updates = length(views)
    bytes = sizes |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    rounds = length(cpu)
    flat = List.flatten(cpu)
    reductions = flat |> Enum.map(fn {_label, stats} -> stats.reductions end) |> Enum.sum()
    us = flat |> Enum.map(fn {_label, stats} -> stats.us end) |> Enum.sum()

    encode_us =
      sizes
      |> Enum.flat_map(&elem(&1, 2))
      |> then(fn payloads ->
        {us, _} =
          :timer.tc(fn -> for _ <- 1..20, p <- payloads, do: Jason.encode_to_iodata!(p) end)

        us / 20
      end)

    IO.puts("""

    TABLE REDRAW, one seat, one game
    updates received      #{updates}
    bytes sent            #{bytes}  (#{round(bytes / updates)} an update)
    reductions            #{round(reductions / rounds)}  (#{round(reductions / rounds / updates)} an update)
    wall time             #{round(us / rounds / 1000)} ms  (#{round(us / rounds / updates)} µs an update)
    JSON encoding         #{round(encode_us / 1000)} ms  (#{round(encode_us / updates)} µs an update, not in the wall time)

    by phase              updates    bytes/update   reductions/update   µs/update
    """)

    by_size = Enum.group_by(sizes, &elem(&1, 0), &elem(&1, 1))
    by_cpu = Enum.group_by(flat, &elem(&1, 0), &elem(&1, 1))

    for {phase, list} <- Enum.sort_by(by_size, fn {_phase, list} -> -Enum.sum(list) end) do
      stats = by_cpu[phase]
      n = length(stats)

      IO.puts(
        "#{String.pad_trailing(inspect(phase), 22)}" <>
          "#{String.pad_leading(Integer.to_string(length(list)), 7)}" <>
          "#{String.pad_leading(Integer.to_string(round(Enum.sum(list) / length(list))), 16)}" <>
          "#{String.pad_leading(Integer.to_string(round(Enum.sum(Enum.map(stats, & &1.reductions)) / n)), 20)}" <>
          "#{String.pad_leading(Integer.to_string(round(Enum.sum(Enum.map(stats, & &1.us)) / n)), 12)}"
      )
    end

    IO.puts("\nlargest updates:")

    for {phase, size, _payloads} <- sizes |> Enum.sort_by(&(-elem(&1, 1))) |> Enum.take(5),
        do: IO.puts("  #{size} bytes  #{inspect(phase)}")

    with dir when is_binary(dir) <- System.get_env("PROFILE_OUT") do
      dump =
        for {phase, size, payloads} <- sizes,
            do: %{phase: inspect(phase), bytes: size, diffs: payloads}

      File.write!(Path.join(dir, "table_redraw_diffs.json"), Jason.encode!(dump))
    end
  end
end
