defmodule Website45sV3Web.VariantLiveTest do
  # The games a private table can play, chosen in its menu: the Play a
  # Friend tab, the lobby and the table. Exercises globally named processes.
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.FinishedGame
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Game.Variant
  alias Website45sV3.Repo
  alias Website45sV3.Security.RateLimiter

  setup do
    :ok = RateLimiter.reset()

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(BotSupervisor),
          is_pid(pid),
          do: Process.exit(pid, :kill)
    end)
  end

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  defp anon_conn(conn, user_id) do
    conn
    |> on_screen()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_id, user_id)
  end

  # A lobby of `variant` with its owner's page open and seated.
  defp lobby(conn, variant_id) do
    code = TableCodes.fresh()
    user = unique("vlt_")
    variant = Variant.get(variant_id)
    :ok = PrivateQueueManager.create_queue(code, user, nil, variant: variant)
    {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play/#{code}")
    {code, user, view}
  end

  defp choose(view, variant_id),
    do: view |> element("#variant-form") |> render_change(%{variant: variant_id})

  defp chosen(view),
    do: view |> element("#variant-select option[selected]") |> render() |> text()

  defp text(html), do: html |> String.replace(~r/<[^>]*>/, "") |> String.trim()

  defp ids(code), do: Enum.map(PrivateQueueManager.seating(code), &(&1 && &1.id))

  defp game_of(user_id) do
    game = wait_for(fn -> ActiveGames.find_game(user_id) end)
    [{pid, _}] = Registry.lookup(Website45sV3.Registry, game)
    on_exit(fn -> Process.exit(pid, :kill) end)
    {game, pid}
  end

  defp wait_for(fun, tries \\ 200) do
    cond do
      value = fun.() ->
        value

      tries == 0 ->
        flunk("condition never became true")

      true ->
        Process.sleep(10)
        wait_for(fun, tries - 1)
    end
  end

  # A game of `variant_id` with `me` and bots, called Bot1 and so on.
  defp start_game(me, variant_id) do
    n = Variant.get(variant_id).players
    name = unique("vlt_game_")
    players = [{"Me", me} | for(b <- 1..(n - 1), do: {"Bot#{b}", "bot_#{name}_#{b}"})]
    {:ok, pid} = GameSupervisor.start_game(name, players, variant: variant_id)
    on_exit(fn -> Process.exit(pid, :kill) end)
    {name, pid, Enum.map(players, &elem(&1, 1))}
  end

  describe "the Play a Friend tab" do
    test "the second half of a double tap on Create says nothing", %{conn: conn} do
      user = unique("vlt_")
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play?tab=private")
      :ok = PrivateQueueManager.create_queue(TableCodes.fresh(), user)

      render_click(view, "create_private")
      refute_redirected(view)
      refute has_element?(view, "#flash-error")
    end

    test "offers the seven games, four players in two teams first", %{conn: conn} do
      {:ok, view, html} = live(anon_conn(conn, unique("vlt_")), ~p"/play?tab=private")

      for variant <- Variant.all(), do: assert(html =~ Variant.label(variant))
      assert chosen(view) == "4 players, teams"
      assert has_element?(view, "#friend-seats #swap-partners")

      choose(view, "ct5")
      assert chosen(view) == "5 players"
      assert has_element?(view, "#friend-seat-4")
      refute has_element?(view, "#friend-seat-5")
      refute has_element?(view, "#swap-partners")

      choose(view, "team6")
      assert has_element?(view, "#friend-seat-5")

      for teams <- ~w(0-1 0-2 1-2),
          do: assert(has_element?(view, "#friend-seats #swap-partners-#{teams}[disabled]"))

      # Not a game: the page stays as it is.
      choose(view, "ct9")
      assert chosen(view) == "6 players, teams"
    end

    test "makes a table of the game chosen, in the seat tapped", %{conn: conn} do
      user = unique("vlt_")
      conn = anon_conn(conn, user)
      {:ok, view, _html} = live(conn, ~p"/play?tab=private")
      choose(view, "ct6")
      view |> element("#friend-seat-5") |> render_click()

      {path, _flash} = assert_redirect(view)
      "/play/" <> code = path
      {:ok, view, _html} = live(conn, path)
      assert chosen(view) == "6 players"
      assert ids(code) == [nil, nil, nil, nil, nil, user]
      assert TableCodes.variant(code).id == "ct6"
      assert render(view) =~ "1/6"
    end

    test "the game chosen comes along when a deploy moves the page", %{conn: conn} do
      conn = anon_conn(conn, unique("vlt_"))
      {:ok, view, _html} = live(conn, ~p"/play?tab=private")
      choose(view, "team6")

      :persistent_term.put({Website45sV3.Slot, :draining}, true)
      on_exit(fn -> :persistent_term.erase({Website45sV3.Slot, :draining}) end)
      send(view.pid, :slot_draining)
      assert_push_event(view, "ff-reload", %{to: to})
      :persistent_term.erase({Website45sV3.Slot, :draining})

      {:ok, view, _html} = live(conn, to)
      assert chosen(view) == "6 players, teams"
    end

    test "a page moved by a release from before the menu has the usual game", %{conn: conn} do
      user = unique("vlt_")
      token = Website45sV3.Slot.handoff_token(%{user: user, lobby: nil, join: false, bots: 0})
      {:ok, view, _html} = live(anon_conn(conn, user), ~p"/play?#{[tab: "private", h: token]}")
      assert chosen(view) == "4 players, teams"
    end

    test "the public queue has no menu", %{conn: conn} do
      {:ok, view, _html} = live(anon_conn(conn, unique("vlt_")), ~p"/play")
      refute has_element?(view, "#variant-select")
      render_change(view, "set_variant", %{variant: "ct2"})
      assert has_element?(view, "#queue-seat-3")
    end
  end

  describe "the lobby" do
    test "anyone seated chooses, and every page follows", %{conn: conn} do
      {code, user, host} = lobby(conn, "team4")
      guest_id = unique("vlt_")
      {:ok, guest, _html} = live(anon_conn(conn, guest_id), ~p"/play/#{code}")
      assert ids(code) == [user, nil, guest_id, nil]

      choose(guest, "ct3")
      assert chosen(guest) == "3 players"
      assert chosen(host) == "3 players"
      # A menu in use is told, LiveView leaves its value alone.
      assert_push_event(host, "variant", %{id: "ct3"})
      assert ids(code) == [user, nil, guest_id]
      assert TableCodes.variant(code).id == "ct3"

      # To teams: the two friends are partners again.
      choose(host, "team6")
      assert ids(code) == [user, nil, nil, guest_id, nil, nil]
      assert chosen(guest) == "6 players, teams"
    end

    test "pairs stay together from two teams to three", %{conn: conn} do
      {code, a, host} = lobby(conn, "team4")
      [b, c] = for _ <- 1..2, do: unique("vlt_")
      :ok = PrivateQueueManager.add_player(code, {"B", b}, nil, seat: 1)
      :ok = PrivateQueueManager.add_player(code, {"C", c}, nil, seat: 3)
      assert ids(code) == [a, b, nil, c]

      choose(host, "team6")
      seats = ids(code)
      at = fn id -> Enum.find_index(seats, &(&1 == id)) end
      assert rem(at.(b), 3) == rem(at.(c), 3)
      assert length(Enum.reject(seats, &is_nil/1)) == 3
    end

    test "a game with fewer seats than people is refused, one just big enough starts", %{
      conn: conn
    } do
      {code, user, host} = lobby(conn, "team4")
      others = for _ <- 1..2, do: unique("vlt_")
      for id <- others, do: :ok = PrivateQueueManager.add_player(code, {"P", id})
      render(host)
      assert has_element?(host, "#variant-select option[value=ct2][disabled]")
      refute has_element?(host, "#variant-select option[value=ct3][disabled]")
      # The arrow keys pass over the one that would start (`VariantMenu`).
      assert has_element?(host, "#variant-select option[value=ct3][data-starts=true]")
      assert has_element?(host, "#variant-select option[value=ct4][data-starts=false]")

      choose(host, "ct2")
      assert chosen(host) == "4 players, teams"
      assert_push_event(host, "variant", %{id: "team4"})
      assert ActiveGames.find_game(user) == nil

      choose(host, "ct3")
      {game, pid} = game_of(user)
      assert_redirect(host, "/game/#{game}")
      state = GameController.get_game_state(pid)
      assert state.variant.id == "ct3"
      assert Enum.sort(state.player_ids) == Enum.sort([user | others])
      refute PrivateQueueManager.queue_exists?(code)
    end

    test "someone moved out of a seat the game does not have is seated again", %{conn: conn} do
      {code, user, host} = lobby(conn, "ct6")
      host |> element("#seat-5") |> render_click()
      assert ids(code) == [nil, nil, nil, nil, nil, user]
      choose(host, "ct2")
      assert ids(code) == [user, nil]
    end

    test "only someone seated has a choice", %{conn: conn} do
      code = TableCodes.fresh()
      :ok = PrivateQueueManager.create_queue(code, unique("vlt_"))

      # A page nobody is looking at yet holds no seat.
      conn =
        conn |> Phoenix.ConnTest.init_test_session(%{}) |> Plug.Conn.put_session(:user_id, "vlt")

      {:ok, view, _html} = live(conn, ~p"/play/#{code}")
      assert has_element?(view, "#variant-select[disabled]")
      render_change(view, "set_variant", %{variant: "ct2"})
      assert %{variant: %{id: "team4"}} = PrivateQueueManager.lobby(code)

      assert {:error, :not_changed} =
               PrivateQueueManager.set_variant(code, "x", Variant.get("ct2"))
    end

    test "bots fill the last seats of six, and each swap button changes its two teams", %{
      conn: conn
    } do
      {code, user, host} = lobby(conn, "team6")
      for _ <- 1..4, do: host |> element("#add-bot-button") |> render_click()
      assert render(host) =~ "5/6"
      # The seat across from the player is left to a friend.
      assert [^user, "bot_" <> _, "bot_" <> _, nil, "bot_" <> _, "bot_" <> _] = ids(code)

      before = ids(code)
      host |> element("#swap-partners-1-2") |> render_click()
      swapped = ids(code)
      assert swapped != before
      for seat <- [0, 3], do: assert(Enum.at(swapped, seat) == Enum.at(before, seat))
      host |> element("#swap-partners-0-1") |> render_click()
      for seat <- [2, 5], do: assert(Enum.at(ids(code), seat) == Enum.at(swapped, seat))
      assert Enum.sort(ids(code)) == Enum.sort(before)
      now = ids(code)
      render_click(host, "swap_partners", %{"teams" => "0-9"})
      assert ids(code) == now

      host |> element("#add-bot-button") |> render_click()
      {_game, pid} = game_of(user)
      assert %{variant: %{id: "team6"}} = GameController.get_game_state(pid)
    end

    test "a closed table opens again with its game", %{conn: conn} do
      code = TableCodes.fresh()
      TableCodes.remember(code, Variant.get("ct5"))
      {:ok, view, _html} = live(anon_conn(conn, unique("vlt_")), ~p"/play/#{code}")
      assert chosen(view) == "5 players"
      assert %{variant: %{id: "ct5"}} = PrivateQueueManager.lobby(code)
    end

    test "a code remembered before there was a choice is four players in two teams" do
      now = DateTime.truncate(DateTime.utc_now(), :second)
      Repo.insert!(%TableCodes{code: "KWPX", last_used_at: now})
      assert TableCodes.variant("KWPX").id == "team4"
      assert TableCodes.variant("BCDF").id == "team4"
      assert TableCodes.variant(Ecto.UUID.generate()).id == "team4"
    end
  end

  describe "the table" do
    test "shows every other player, and a partner only where there is one", %{conn: conn} do
      for {id, others, partner} <- [
            {"ct2", 1, nil},
            {"ct3", 2, nil},
            {"team4", 3, 2},
            {"ct4", 3, nil},
            {"ct5", 4, nil},
            {"team6", 5, 3},
            {"ct6", 5, nil}
          ] do
        me = unique("vlt_")
        {name, _pid, _ids} = start_game(me, id)
        {:ok, view, _html} = live(anon_conn(conn, me), ~p"/game/#{name}")

        for at <- 1..others, do: assert(has_element?(view, "#seat-chip-#{at}"))
        refute has_element?(view, "#seat-chip-#{others + 1}")
        assert has_element?(view, "#seat-row.seats-#{others + 1}")

        if partner,
          do: assert(has_element?(view, "#seat-chip-#{partner} .seat-tag-partner")),
          else: refute(has_element?(view, ".seat-tag-partner"))
      end
    end

    test "the top bar and the results name the sides", %{conn: conn} do
      me = unique("vlt_")
      {name, pid, [_, one | _]} = start_game(me, "ct3")

      finish(pid, %{
        winning_team: :team2,
        winning_bid: {20, one, :hearts},
        team_scores: %{team1: 125, team2: 120, team3: 5},
        history: %{team1: ["125 +5"], team2: ["120 +20"], team3: ["5 0"]}
      })

      {:ok, view, html} = live(anon_conn(conn, me), ~p"/game/#{name}")
      # Both got there: it is the bidder's.
      assert html =~ "Bot1 wins"
      assert has_element?(view, "#game-score[aria-label='Game: you 125, Bot1 120']")
      heads = view |> element(".score-sheet thead") |> render() |> text()
      assert heads =~ ~r/You.*Bot1.*Bot2/s
      refute heads =~ "Opponents"
    end

    test "three teams go by their names, each hand's points beside the total", %{conn: conn} do
      me = unique("vlt_")
      {name, pid, [_, _, bidder | _]} = start_game(me, "team6")

      finish(pid, %{
        winning_team: :team3,
        winning_bid: {20, bidder, :hearts},
        team_scores: %{team1: 60, team2: 5, team3: 130},
        history: %{team1: ["60 +5"], team2: ["5 +5"], team3: ["130 +20"]}
      })

      {:ok, _view, html} = live(anon_conn(conn, me), ~p"/game/#{name}")
      assert html =~ "Bot2 and Bot5 win"
      assert html =~ "sides-3"
    end

    test "before a hand is scored the names have the sheet's whole width", %{conn: conn} do
      for {id, columns} <- [{"team4", 4}, {"ct3", 6}, {"team6", 6}, {"ct4", 4}, {"ct6", 6}] do
        me = unique("vlt_")
        {name, _pid, _ids} = start_game(me, id)
        {:ok, view, _html} = live(anon_conn(conn, me), ~p"/game/#{name}")
        view |> element("#open-scores") |> render_click()
        assert has_element?(view, ".score-sheet td[colspan='#{columns}']", "No hands scored yet.")
      end
    end

    test "six sides have a column each", %{conn: conn} do
      me = unique("vlt_")
      {name, pid, _ids} = start_game(me, "ct6")
      teams = Variant.teams(Variant.get("ct6"))

      finish(pid, %{
        winning_team: :team1,
        winning_bid: {20, me, :hearts},
        team_scores: Map.new(teams, &{&1, if(&1 == :team1, do: 120, else: 30)}),
        history: Map.new(teams, &{&1, if(&1 == :team1, do: ["120 +20"], else: ["30 0"])})
      })

      {:ok, view, html} = live(anon_conn(conn, me), ~p"/game/#{name}")
      assert html =~ "You win!"
      assert has_element?(view, ".score-sheet.sides-6 tbody td:nth-child(6)")
      refute has_element?(view, ".score-sheet tbody td:nth-child(7)")
    end

    test "Help gives the keep and the win as this game has them", %{conn: conn} do
      me = unique("vlt_")
      {name, _pid, _ids} = start_game(me, "ct6")
      {:ok, view, _html} = live(anon_conn(conn, me), ~p"/game/#{name}")
      render_click(view, "toggle_rules_overlay")
      assert render_click(view, "help_tab", %{tab: "keep"}) =~ "keeps 2–5 cards"
      assert render_click(view, "help_tab", %{tab: "score"}) =~ "If several get to 120"
      assert has_element?(view, "#player-hand[data-min-keep='2']")
    end

    defp finish(pid, changes) do
      :sys.replace_state(pid, &Map.merge(&1, Map.put(changes, :phase, :final_scoring)))
    end
  end

  test "six at their final scores: each swap button changes its two teams", %{conn: conn} do
    me = unique("vlt_")
    {name, pid, _ids} = start_game(me, "team6")
    order = fn -> GameController.get_game_state(pid).next_order end

    GameController.swap_partners(name, me, {1, 2})
    assert order.() == Enum.to_list(0..5)

    send(pid, {:private_table, Ecto.UUID.generate(), "abcd1234", %{}})
    :sys.replace_state(pid, &%{&1 | phase: :final_scoring, winning_team: :team1})
    {:ok, view, _html} = live(anon_conn(conn, me), ~p"/game/#{name}")

    view |> element("#swap-partners-1-2") |> render_click()
    assert [0, b, c, 3, e, f] = order.()
    assert Enum.sort([b, c, e, f]) == [1, 2, 4, 5]
    assert Enum.sort([b, e]) not in [[1, 4], [2, 5]]

    # The boxes keep their places whoever sits in them.
    view |> element("#swap-partners-0-2") |> render_click()
    assert Enum.at(order.(), 1) == b and Enum.at(order.(), 4) == e

    changed = order.()
    GameController.swap_partners(name, "somebody_else", {0, 1})
    render_click(view, "swap_partners", %{"teams" => "nope"})
    assert order.() == changed
  end

  test "the table's next game is the same one, and its link shows its seats", %{conn: conn} do
    {code, user, host} = lobby(conn, "ct3")
    for _ <- 1..2, do: host |> element("#add-bot-button") |> render_click()
    {first, pid} = game_of(user)

    # A friend with the link sees three seats, two of them open.
    {:ok, visitor, _html} = live(anon_conn(conn, unique("vlt_")), ~p"/play/#{code}")
    assert has_element?(visitor, ".table-seats-single #seat-2")
    refute has_element?(visitor, "#seat-3")
    refute has_element?(visitor, "#swap-partners")

    :sys.replace_state(pid, fn state ->
      %{state | phase: :final_scoring, winning_team: :team1, tally: %{state.tally | team1: 1}}
    end)

    # No partners to change in cutthroat.
    GameController.swap_seat(first, user, 1)
    assert GameController.get_game_state(pid).next_order == [0, 1, 2]

    {:ok, table, _html} = live(anon_conn(conn, user), ~p"/game/#{first}")
    table |> element("#next-game-button") |> render_click()
    next = wait_for(fn -> (game = ActiveGames.find_game(user)) != first && game end)
    [{next_pid, _}] = Registry.lookup(Website45sV3.Registry, next)
    on_exit(fn -> Process.exit(next_pid, :kill) end)
    state = GameController.get_game_state(next_pid)
    assert state.variant.id == "ct3"
    assert state.tally == %{team1: 1, team2: 0, team3: 0}
  end

  test "a saved game says which it was and shows its scores again" do
    me = unique("vlt_")
    {name, pid, ids} = start_game(me, "ct4")
    state = GameController.get_game_state(pid)
    scores = %{t1: 30, d1: 5, t2: 120, d2: 20, t3: 0, d3: 0, t4: -20, d4: -20}

    state =
      state
      |> Map.merge(%{
        phase: :final_scoring,
        winning_team: :team2,
        team_scores: %{team1: 30, team2: 120, team3: 0, team4: -20}
      })
      |> GameEvents.log("score", Map.merge(scores, %{hand: 1, win: :team2}))

    attrs = state |> GameEvents.finalize(:normal) |> Map.put(:player_usernames, ids)
    log = %GameLog{} |> GameLog.changeset(attrs) |> Repo.insert!()
    assert %{variant: "ct4", winner: "team2", ended: "finished"} = log

    assert {:ok, view} = FinishedGame.view(name, me)
    assert view.variant.id == "ct4"
    assert view.team_scores == %{team1: 30, team2: 120, team3: 0, team4: -20}
    assert view.history.team4 == ["-20 -20"]
  end
end
