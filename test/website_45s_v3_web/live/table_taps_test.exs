defmodule Website45sV3Web.TableTapsTest do
  @moduledoc """
  A table's page when its player is seated elsewhere, and its double taps.
  """
  # Drives real game processes registered globally.
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3Web.ActiveGame

  defp anon_conn(conn, user_id) do
    conn
    |> on_screen()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user_id)
  end

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  # `ids` in seats 0 and up, bots in the rest.
  defp start(ids) do
    name = unique("taps_")

    players =
      for seat <- 0..3 do
        case Enum.at(ids, seat) do
          nil -> {"Bot#{seat}", unique("bot_")}
          id -> {"P#{seat}", id}
        end
      end

    {:ok, pid} = GameSupervisor.start_game(name, players)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {name, pid}
  end

  defp finish(pid) do
    :sys.replace_state(pid, fn state ->
      %{
        state
        | phase: :final_scoring,
          current_player_id: nil,
          winning_team: :team1,
          winning_bid: {15, hd(state.player_ids), :hearts},
          team_scores: %{team1: 125, team2: 40},
          team_1_history: ["125 +25"],
          team_2_history: ["40 -20"]
      }
    end)
  end

  defp pid_of(name) do
    [{pid, _}] = Registry.lookup(Website45sV3.Registry, name)
    pid
  end

  defp open(conn, name, id) do
    {:ok, view, _html} = conn |> anon_conn(id) |> live(~p"/game/#{name}")
    wait_until(fn -> id in GameController.get_game_state(pid_of(name)).active_players end)
    view
  end

  # The game after `name` that `id` is seated in.
  defp next_game(id, name) do
    wait_until(fn -> ActiveGames.find_game(id) not in [nil, name] end)
    next = ActiveGames.find_game(id)
    pid = pid_of(next)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    next
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  test "a player left on the final scores stays there when the game after next starts", %{
    conn: conn
  } do
    {brian, jo} = {unique("brian_"), unique("jo_")}
    {first, pid} = start([brian, jo])
    send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{}})
    finish(pid)
    brians = open(conn, first, brian)
    jos = open(conn, first, jo)

    render_click(brians, "next_game")
    _ = GameController.get_game_state(pid)
    render_click(brians, "start_now")
    second = next_game(brian, first)
    wait_until(fn -> render(jos) =~ "Join game" end)

    brians = open(conn, second, brian)
    finish(pid_of(second))
    render_click(brians, "next_game")
    third = next_game(brian, second)

    wait_until(fn -> ActiveGames.find_game(jo) == third end)
    Process.sleep(50)
    refute_redirected(jos, "/game/#{third}")

    # Her own tap takes the seat back, in the game now in progress.
    render_click(jos, "join_game")
    assert_redirect(jos, "/game/#{third}")
    refute jo in GameController.get_game_state(pid_of(third)).auto_play_players
  end

  test "a page open on a game its player gave up elsewhere goes to the lobby", %{conn: conn} do
    {a, b} = {unique("a_"), unique("b_")}
    {game, _pid} = start([a, b])
    tab = open(conn, game, a)
    _other = open(conn, game, b)

    ActiveGame.abandon(a, %{id: game, rematch_id: nil})
    assert_redirect(tab, "/play", 1_000)
  end

  describe "a double tap" do
    setup do
      Application.put_env(:website_45s_v3, :double_tap_ms, 60_000)
      on_exit(fn -> Application.put_env(:website_45s_v3, :double_tap_ms, 0) end)
    end

    test "on Scores or Help leaves it open, and either can follow the other", %{conn: conn} do
      me = unique("me_")
      {game, _pid} = start([me])
      view = open(conn, game, me)

      shown = fn ->
        Map.take(:sys.get_state(view.pid).socket.assigns, ~w(overlay_visible rules_visible)a)
      end

      for _ <- 1..2, do: render_click(view, "toggle_score_overlay")
      assert shown.() == %{overlay_visible: true, rules_visible: false}

      # Where the second half lands once the dialog is up.
      view |> element("#game-dialog .dialog-backdrop") |> render_click()
      assert shown.() == %{overlay_visible: true, rules_visible: false}

      for _ <- 1..2, do: render_click(view, "toggle_rules_overlay")
      assert shown.() == %{overlay_visible: false, rules_visible: true}
    end

    test "on Next game does not take it back, nor on a seat change partners twice", %{conn: conn} do
      {a, b} = {unique("a_"), unique("b_")}
      {game, pid} = start([a, b])
      send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{}})
      finish(pid)
      view = open(conn, game, a)
      _other = open(conn, game, b)
      before = GameController.get_game_state(pid).next_order

      for _ <- 1..2, do: render_click(view, "swap_seat", %{"position" => "1"})
      changed = GameController.get_game_state(pid).next_order
      assert changed != before

      render_click(view, "next_game")
      render_click(view, "not_ready")
      assert a in GameController.get_game_state(pid).ready
    end
  end
end
