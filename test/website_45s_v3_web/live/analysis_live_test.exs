defmodule Website45sV3Web.AnalysisLiveTest do
  use Website45sV3Web.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Cards
  alias Website45sV3.Analysis.Codec
  alias Website45sV3.Analysis.Codec.Settings
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Engine.Setup
  alias Website45sV3.Analysis.Net
  alias Website45sV3.Analysis.Tree
  alias Website45sV3.Analysis.Variant

  defp start(view, params) do
    view
    |> form("#setup-form", game: params)
    |> render_submit()

    assert_patch(view)
  end

  defp game_url(variant, actions \\ [], settings \\ %Settings{}) do
    v = Variant.get!(variant)
    setup = %Setup{variant: v, seed: 31, dealer: v.n - 1}
    "/analysis?g=" <> Codec.encode(setup, settings, actions)
  end

  test "the setup screen offers every variant and both modes", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/analysis")
    assert html =~ "Partners"
    for n <- 2..6, do: assert(html =~ "Cutthroat #{n}")
    assert html =~ "Analysis"
    assert html =~ "Play"
    refute html =~ ~s(<nav aria-label="Main")
    assert has_element?(view, "#start-button")
  end

  test "dealing starts a game whose link holds it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/analysis")
    path = start(view, %{variant: "ct3", mode: "play", dealer: "me"})
    assert path =~ "/analysis?g="
    assert render(view) =~ "Bidding"
    # Play mode: no hints or panel.
    refute has_element?(view, ".board-rail")
  end

  test "a partners game can be played to the end against site bots", %{conn: conn} do
    {:ok, view, _html} = live(conn, game_url("team4", [], %Settings{mode: :play}))
    play_out(view, 400)
    html = render(view)
    assert html =~ "Game over"
    # The review opens once the game is over.
    assert has_element?(view, ".board-rail")
    assert has_element?(view, "#move-list")
  end

  test "cutthroat for six seats plays with every seat on the table", %{conn: conn} do
    {:ok, view, _html} = live(conn, game_url("ct6", [], %Settings{mode: :play}))
    html = render(view)
    for p <- 1..5, do: assert(html =~ "Bot #{p}")
    play_out(view, 25)
    assert render(view) =~ ~r/Hand results|Game over|Playing|Discard/
  end

  test "bid buttons carry a points pill, the best in gold", %{conn: conn} do
    {:ok, view, _} = live(conn, game_url("team4"))
    answer_evals(view)

    # The pill line is there with or without weights, so buttons keep one size.
    assert has_element?(view, ".bid-numbers .bid-hinted .pill")
    assert has_element?(view, ".bid-suits .bid-hinted .pill")
    assert has_element?(view, "#pass-bid-button .pill")
    assert has_element?(view, ".bid-keys > #pass-bid-button.bid-key.pass-key")
    refute render(view) =~ "bid-best"

    if Advisor.available?(Variant.get!("team4")) do
      assert has_element?(view, ".bidding-panel .pill-best, #pass-bid-button .pill-best")
      assert has_element?(view, ~s(.bid-suits button[title*="points this hand, you minus them"]))

      render_click(view, "set_bid_number", %{"bid-number" => "30"})
      render_click(view, "set_bid_suit", %{"bid-suit" => "spades"})
      assert has_element?(view, ".selection-summary .pill")
    end
  end

  describe "the browser values the positions" do
    @describetag weights: "team4"

    test "hints wait for its answer and show its numbers", %{conn: conn} do
      {:ok, view, _} = live(conn, game_url("team4"))
      assert_push_event(view, "analysis:eval", %{id: id, weights: url, plans: [plan]})
      # Hints use the board's values: the display nets when there are some.
      assert url == Advisor.values_path(Variant.get!("team4"))
      assert [%{net: "pass", base: [], cands: [_]}, %{net: "bid", cands: bids}] = plan
      assert length(bids) == 16
      assert render(view) =~ "Thinking…"

      # A pass worth 1.0 and every bid less: pass is the best choice.
      values = [[1 / 30], Enum.map(bids, fn _ -> 0.0 end)]
      render_hook(view, "analysis:values", %{"id" => id, "values" => [values]})
      assert has_element?(view, "#pass-bid-button .pill-best")
      assert view |> element("#pass-bid-button .pill") |> render() =~ "1"
    end

    test "an answer that does not fit, or an error, leaves no hints", %{conn: conn} do
      {:ok, view, _} = live(conn, game_url("team4"))
      assert_push_event(view, "analysis:eval", %{id: id, plans: [_plan]})
      render_hook(view, "analysis:values", %{"id" => id, "values" => [[[1.0]]]})
      assert render(view) =~ "No hints for"

      render_click(view, "set_bid_pass", %{})
      render_click(view, "confirm_bid", %{})
      # Later positions ask again (the hint, the review of the pass); an
      # error answer is no hints too.
      assert_push_event(view, "analysis:eval", %{id: id2})
      assert id2 > id
      answer_errors(view, id2)
      refute render(view) =~ "Thinking…"
    end

    test "a game dealt from the setup screen asks with its weights", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/analysis")
      start(view, %{variant: "team4", mode: "analysis", dealer: "me"})
      assert_push_event(view, "analysis:eval", %{weights: url})
      assert url == Advisor.values_path(Variant.get!("team4"))
    end

    test "a strong bot plays the browser's best choice", %{conn: conn} do
      # Dealer 0: Bot 1 bids first.
      view = strong_game(conn)

      assert_push_event(view, "analysis:eval", %{
        id: id,
        weights: url,
        plans: [[_pass, %{cands: bids}]]
      })

      # A bot plays with the bots' own nets, whatever the board shows.
      assert url == Advisor.weights_path(Variant.get!("team4"))

      # Values rising through the bids: 30 in the last suit is best.
      values = [[0.0], Enum.map(Enum.with_index(bids), fn {_, i} -> i / 10 end)]
      render_hook(view, "analysis:values", %{"id" => id, "values" => [values]})

      assert [{:bid, 1, {30, 3}} | _] = game_actions(view)
    end

    test "a strong bot whose answer is an error plays the site bot's move", %{conn: conn} do
      view = strong_game(conn)
      assert_push_event(view, "analysis:eval", %{id: id})
      render_hook(view, "analysis:values", %{"id" => id, "error" => "no WebAssembly"})

      {:ok, state} = Engine.replay(strong_setup(), [])
      assert [first | _] = game_actions(view)
      assert first == Advisor.move(state, 1, [])
    end
  end

  describe "variations" do
    # The game up to and with your first card, every seat moving as the site
    # bot; `k` is how many moves come before your card (so its id is k + 1).
    defp to_first_card do
      setup = %Setup{variant: Variant.get!("team4"), seed: 31, dealer: 3}

      Stream.iterate({Engine.new(setup), []}, fn {state, acc} ->
        action =
          case Engine.to_act(state) do
            [seat | _] -> Advisor.move(state, seat, [])
            [] -> :next_hand
          end

        {:ok, next} = Engine.apply_action(state, action)
        {next, [action | acc]}
      end)
      |> Enum.find(fn {_, acc} -> match?([{:play, 0, _} | _], acc) end)
      |> then(fn {_, acc} -> Enum.reverse(acc) end)
    end

    # The tree in the newest game link, and the link.
    defp tree_of(view) do
      Process.sleep(20)
      path = last_patch(view)
      %{"g" => code} = URI.decode_query(URI.parse(path).query)
      {:ok, _setup, _settings, tree} = Codec.decode_tree(code)
      {tree, path}
    end

    # The id the page gives the first move of the first variation.
    defp first_variation(view) do
      [_, id] = Regex.run(~r/class="move-line".*?data-node="(\d+)"/s, render(view))
      id
    end

    # Goes back before your first card and plays another one.
    defp branch(view, actions) do
      k = length(actions) - 1
      {:play, 0, played} = List.last(actions)
      render_click(view, "node", %{"id" => "#{k}"})
      assert render(view) =~ "Move #{k} of"
      {:ok, state} = Engine.replay(game_url_setup(), Enum.take(actions, k))
      other = Enum.find(Engine.legal_cards(state, 0), &(&1 != played))
      render_click(view, "play-card", %{"cards" => [Cards.encode(other)]})
      {k, other}
    end

    defp game_url_setup, do: %Setup{variant: Variant.get!("team4"), seed: 31, dealer: 3}

    test "another move from an earlier position is a variation beside the game", %{conn: conn} do
      actions = to_first_card()
      {:ok, view, _} = live(conn, game_url("team4", actions))
      {k, other} = branch(view, actions)

      assert has_element?(view, ".move-line")
      assert has_element?(view, ".rail-mainline", "Back to game")
      {tree, path} = tree_of(view)
      assert [main, alt] = Tree.children(tree, k)
      assert Tree.action(tree, main) == List.last(actions)
      assert Tree.action(tree, alt) == {:play, 0, other}

      # The variation stays in the link: it opens again with it.
      {:ok, view2, _} = live(conn, path)
      assert has_element?(view2, ".move-line")

      render_click(view, "back_to_game", %{})
      refute has_element?(view, ".rail-mainline")
    end

    test "the move menu makes a variation the mainline, and deletes it", %{conn: conn} do
      actions = to_first_card()
      {:ok, view, _} = live(conn, game_url("team4", actions))
      {k, other} = branch(view, actions)
      alt = first_variation(view)

      render_hook(view, "menu", %{"id" => alt, "x" => "20", "y" => "40"})
      assert has_element?(view, "#move-menu", "Make mainline")
      render_click(view, "menu_mainline", %{})
      refute has_element?(view, "#move-menu")
      {tree, _} = tree_of(view)
      assert Tree.action(tree, Enum.at(Tree.mainline(tree), k)) == {:play, 0, other}

      # Now the game as played is the variation: delete it.
      render_hook(view, "menu", %{"id" => first_variation(view), "x" => "20", "y" => "40"})
      render_click(view, "menu_delete", %{})
      {tree, _} = tree_of(view)
      assert [_] = Tree.children(tree, k)
      refute has_element?(view, ".move-line")
      assert Tree.action(tree, Enum.at(Tree.mainline(tree), k)) == {:play, 0, other}
    end

    test "deleting a bot's last move goes back to your decision, and the bot waits",
         %{conn: conn} do
      actions = to_first_card()
      k = length(actions) - 1
      {:ok, state} = Engine.replay(game_url_setup(), actions)
      [seat | _] = Engine.to_act(state)
      actions = actions ++ [Advisor.move(state, seat, [])]

      {:ok, view, _} = live(conn, game_url("team4", actions))
      refute has_element?(view, "#analysis[data-switch-lines=true]")
      render_hook(view, "menu", %{"id" => "#{k + 2}", "x" => "0", "y" => "0"})
      render_click(view, "menu_delete", %{})

      # Past the bots' pause: nothing was played back.
      Process.sleep(700)
      assert render(view) =~ "Move #{k} of"
      {tree, _} = tree_of(view)
      assert length(Tree.mainline(tree)) == k + 1
    end

    test "↑/↓ are taken only when there is another line", %{conn: conn} do
      actions = to_first_card()
      {:ok, view, _} = live(conn, game_url("team4", actions))
      refute has_element?(view, "#analysis[data-switch-lines=true]")
      branch(view, actions)
      assert has_element?(view, "#analysis[data-switch-lines=true]")
    end

    test "in Play the moves stay put until the game is over", %{conn: conn} do
      actions = to_first_card()
      {:ok, view, _} = live(conn, game_url("team4", actions, %Settings{mode: :play}))
      render_click(view, "node", %{"id" => "1"})
      render_hook(view, "menu", %{"id" => "1", "x" => "0", "y" => "0"})
      refute render(view) =~ "Move 1 of"
      refute has_element?(view, "#move-menu")
    end
  end

  def strong_setup, do: %Setup{variant: Variant.get!("team4"), seed: 31, dealer: 0}

  def strong_game(conn) do
    settings = %Settings{opponents: :strong, partner: :strong}
    {:ok, view, _} = live(conn, "/analysis?g=" <> Codec.encode(strong_setup(), settings, []))
    view
  end

  # The moves in the game link the view patched to last.
  def game_actions(view) do
    Process.sleep(20)
    path = last_patch(view)
    %{"g" => code} = URI.decode_query(URI.parse(path).query)
    {:ok, _setup, _settings, actions} = Codec.decode(code)
    actions
  end

  test "a game link reopens the same position and steps back", %{conn: conn} do
    {:ok, view, _} = live(conn, game_url("ct2"))
    play_out(view, 6)
    path = last_patch(view)
    assert path =~ "/analysis?g="
    {:ok, view2, _} = live(conn, path)
    assert render(view2) =~ "Playing" or render(view2) =~ "Discard" or render(view2) =~ "Bidding"
    render_click(view2, "nav", %{"to" => "start"})
    assert render(view2) =~ "Move 0 of"
    render_click(view2, "nav", %{"to" => "end"})
    refute render(view2) =~ "Move 0 of"
  end

  test "the deal editor deals the chosen cards", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/analysis")

    render_click(view, "setup_deal", %{
      "game" => %{
        "variant" => "team4",
        "mode" => "analysis",
        "opponents" => "site",
        "dealer" => "me"
      }
    })

    assert has_element?(view, ".editor")

    # Four fives and the ace of hearts for you.
    for card <- [Cards.id(0, 1), Cards.id(0, 5), Cards.id(1, 5), Cards.id(2, 5), Cards.id(3, 5)] do
      render_click(view, "editor_card", %{"card" => Integer.to_string(card)})
    end

    view
    |> form("#editor-form", editor: %{dealer: "3", score_0: "100", score_1: "110"})
    |> render_change()

    view |> form("#editor-form") |> render_submit()
    path = assert_patch(view)

    {:ok, setup, _, []} =
      path
      |> URI.parse()
      |> Map.get(:query)
      |> URI.decode_query()
      |> Map.fetch!("g")
      |> Codec.decode()

    assert setup.scores == [100, 110]
    assert setup.dealer == 3
    assert Enum.sort(Engine.new(setup).dealt[0]) == Enum.sort([0, 4, 17, 30, 43])
    html = render(view)
    assert html =~ "100"
    assert html =~ "110"
  end

  test "the deal editor ignores cards and seats that are not in the game", %{conn: conn} do
    {:ok, view, _} = live(conn, game_url("team4"))

    # Nothing happens before the editor is open.
    render_click(view, "editor_card", %{"card" => "3"})
    render_click(view, "editor_target", %{"target" => "1"})
    render_click(view, "editor_apply", %{})
    refute has_element?(view, ".editor")

    view |> element("#open-menu") |> render_click()
    view |> element("#edit-deal-button") |> render_click()
    assert has_element?(view, ".editor")
    render_click(view, "editor_clear_all", %{})

    for card <- ["52", "-1", "99999999999999999999", "x", "3.0", " 3", ""] do
      render_click(view, "editor_card", %{"card" => card})
    end

    render_click(view, "editor_card", %{"card" => ["3"]})

    for target <- ["4", "-1", "x", "1.0", ""] do
      render_click(view, "editor_target", %{"target" => target})
    end

    # Still on your seat, with no cards chosen.
    assert has_element?(view, ~s(.editor-target-on[phx-value-target="0"]))
    assert has_element?(view, ".editor-picked .hint-muted")

    render_click(view, "editor_card", %{"card" => "51"})
    view |> form("#editor-form") |> render_submit()
    path = assert_patch(view)

    {:ok, setup, _, []} =
      path
      |> URI.parse()
      |> Map.get(:query)
      |> URI.decode_query()
      |> Map.fetch!("g")
      |> Codec.decode()

    deck = setup.decks[1]
    assert Enum.sort(deck) == Enum.to_list(0..51)
    assert 51 in Engine.new(setup).dealt[0]
  end

  test "Pass is a bid key beside the numbers and suits, Confirm is alone under the hand",
       %{conn: conn} do
    {:ok, view, _} = live(conn, game_url("team4", [], %Settings{mode: :play}))
    assert has_element?(view, ".bid-keys #pass-bid-button.pass-key")
    assert has_element?(view, ".bid-keys .bid-numbers .bid-key")
    assert has_element?(view, ".bid-keys .bid-suits .bid-key")
    refute has_element?(view, ".bid-keys .pill")
    # Under the hand, Confirm alone.
    refute has_element?(view, "#player-hand #pass-bid-button")
    assert has_element?(view, "#player-hand #confirm-bid-button")
  end

  test "new games play the strong bots, with no choice offered", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/analysis")
    refute html =~ "Site bot"
    refute html =~ "Strong bot"
    path = start(view, %{variant: "team4", mode: "play", dealer: "me"})
    %{"g" => code} = URI.decode_query(URI.parse(path).query)
    {:ok, _setup, settings, _actions} = Codec.decode(code)
    assert settings.opponents == :strong
    assert settings.partner == :strong
  end

  test "Redeal deals your hand again until you bid", %{conn: conn} do
    # Dealer 3: you bid first.
    {:ok, view, _} = live(conn, game_url("team4", [], %Settings{mode: :play}))
    before = hand_cards(view)
    view |> element("#redeal-button") |> render_click()

    path = last_patch(view)
    %{"g" => code} = URI.decode_query(URI.parse(path).query)
    {:ok, setup, _settings, []} = Codec.decode(code)
    assert Map.has_key?(setup.decks, 1)

    assert Enum.sort(hand_cards(view)) ==
             Enum.sort(Enum.map(Engine.new(setup).dealt[0], &Cards.encode/1))

    refute Enum.sort(hand_cards(view)) == Enum.sort(before)

    render_click(view, "set_bid_pass", %{})
    render_click(view, "confirm_bid", %{})
    refute has_element?(view, "#redeal-button")
    render_click(view, "redeal", %{})
    assert {:ok, ^setup, _, [_ | _]} = Codec.decode(game_code(view))
  end

  test "Redeal is not offered for a hand another line also plays" do
    v = Variant.get!("ct2")
    setup = %Setup{variant: v, seed: 31, dealer: 1}
    state = Engine.new(setup)
    first = bot_hand(state, [])

    # The same hand with another first card from the leader.
    {:ok, at_lead} = Engine.replay(setup, Enum.take(first, length(first) - 10))
    [{:play, leader, card} | _] = Enum.drop(first, length(first) - 10)
    other = Enum.find(Engine.legal_cards(at_lead, leader), &(&1 != card))
    {:ok, next} = Engine.apply_action(at_lead, {:play, leader, other})
    second = bot_hand(next, Enum.take(first, length(first) - 10) ++ [{:play, leader, other}])

    a = fn lines ->
      tree =
        Enum.reduce(lines, %Tree{}, fn line, tree ->
          {tree, _} =
            Enum.reduce(line, {tree, Tree.root()}, fn action, {tree, parent} ->
              Tree.add(tree, parent, action)
            end)

          tree
        end)

      line = Tree.mainline(tree)
      actions = Enum.map(line, &Tree.action(tree, &1))
      {:ok, state} = Engine.replay(setup, actions)
      %{state: state, tree: tree, line: line, actions: actions, cursor: length(line)}
    end

    assert Website45sV3Web.AnalysisLive.can_redeal?(a.([first ++ [:next_hand]]))

    refute Website45sV3Web.AnalysisLive.can_redeal?(
             a.([first ++ [:next_hand], second ++ [:next_hand]])
           )

    # A line that stops before the second hand does not count.
    assert Website45sV3Web.AnalysisLive.can_redeal?(a.([first ++ [:next_hand], second]))
  end

  # The moves to the end of the hand from `state`, every seat the site bot.
  defp bot_hand(%{phase: :hand_over}, acc), do: acc

  defp bot_hand(state, acc) do
    [seat | _] = Engine.to_act(state)
    action = Advisor.move(state, seat, [])
    {:ok, next} = Engine.apply_action(state, action)
    bot_hand(next, acc ++ [action])
  end

  # "Thinking…" needs the network: without the weights there are no hints.
  @tag weights: "team4"
  test "a tap on a seat shows its hand, and its choices when looking back", %{conn: conn} do
    setup = %Setup{variant: Variant.get!("team4"), seed: 31, dealer: 3}
    # You pass; the site bots bid after you.
    {:ok, view, _} = live(conn, game_url("team4", [{:bid, 0, {0, nil}}]))
    actions = game_actions(view)
    {:ok, state} = Engine.replay(setup, actions)
    mine = hand_cards(view)

    view |> element("#seat-chip-1") |> render_click()
    assert has_element?(view, "#seat-chip-1.seat-peek")
    assert Enum.sort(hand_cards(view)) == Enum.sort(Enum.map(state.hands[1], &Cards.encode/1))
    assert cards(view, :enabled) == []

    # Back to the position before Left's bid: its choices are asked for.
    render_click(view, "nav", %{"to" => "start"})
    render_click(view, "nav", %{"to" => "forward"})
    assert render(view) =~ "Thinking…"

    view |> element("#peek-back") |> render_click()
    refute has_element?(view, ".seat-peek")
    assert Enum.sort(hand_cards(view)) == Enum.sort(mine)
    refute render(view) =~ "Thinking…"
  end

  test "another seat's bid shows its number only, until every hand is shown", %{conn: conn} do
    # You pass, Left bids 15 ♥, Partner outbids it: Left's suit is never said.
    actions = [{:bid, 0, {0, nil}}, {:bid, 1, {15, 0}}, {:bid, 2, {20, 3}}]
    {:ok, view, _} = live(conn, game_url("team4", actions))
    render_click(view, "nav", %{"to" => "start"})
    render_click(view, "nav", %{"to" => "forward"})
    render_click(view, "nav", %{"to" => "forward"})

    chip = view |> element("#seat-chip-1") |> render()
    assert chip =~ "15"
    refute chip =~ "♥"
    refute view |> element(~s(#move-list [aria-label="Left: 15 ♥"])) |> has_element?()
    assert view |> element(~s(#move-list [aria-label="Left: 15"])) |> has_element?()

    render_click(view, "toggle", %{"what" => "reveal"})
    assert view |> element("#seat-chip-1") |> render() =~ "♥"
    assert view |> element(~s(#move-list [aria-label="Left: 15 ♥"])) |> has_element?()
  end

  test "in Play the seats are not for tapping", %{conn: conn} do
    {:ok, view, _} = live(conn, game_url("team4", [], %Settings{mode: :play}))
    refute has_element?(view, "button#seat-chip-1")
    mine = hand_cards(view)
    render_click(view, "peek", %{"seat" => "1"})
    assert hand_cards(view) == mine
  end

  defp hand_cards(view), do: cards(view, :any)

  defp game_code(view) do
    Process.sleep(20)
    %{"g" => code} = URI.decode_query(URI.parse(last_patch(view)).query)
    code
  end

  # Makes your moves (pass, keep the first card, play the first legal card)
  # until the game ends or `limit` moves were made.
  defp play_out(view, 0), do: view

  defp play_out(view, limit) do
    cond do
      render(view) =~ "Game over" ->
        view

      has_element?(view, "#next-hand-button") ->
        render_click(view, "next_hand", %{})
        play_out(view, limit - 1)

      has_element?(view, ~s(#turn-line[data-your-turn="true"])) ->
        my_move(view, phase(view))
        play_out(view, limit - 1)

      true ->
        # A bot is to move: let its timer fire.
        Process.sleep(5)
        play_out(view, limit - 1)
    end
  end

  defp phase(view) do
    [_, phase] = Regex.run(~r/id="game-container"[^>]*data-phase="([^"]+)"/, render(view))
    phase
  end

  defp my_move(view, "Bidding") do
    # Bagged: Pass is off, so choose trump.
    if has_element?(view, "#pass-bid-button[disabled]"),
      do: render_click(view, "set_bid_suit", %{"bid-suit" => "hearts"}),
      else: render_click(view, "set_bid_pass", %{})

    render_click(view, "confirm_bid", %{})
  end

  defp my_move(view, "Discard") do
    [card | _] = cards(view, :any)
    render_click(view, "confirm_discard", %{"cards" => [card]})
  end

  defp my_move(view, "Playing") do
    [card | _] = cards(view, :enabled)
    render_click(view, "play-card", %{"cards" => [card]})
  end

  defp cards(view, selector) do
    html = view |> element("#player-hand") |> render()

    ~r/<button[^>]*data-card="([^"]+)"[^>]*>/
    |> Regex.scan(html)
    |> Enum.filter(fn [tag, _] -> selector == :any or not String.contains?(tag, " disabled") end)
    |> Enum.map(fn [_, card] -> card end)
  end

  # Answers the board's questions to the browser ("analysis:eval") with the
  # server's own evaluation of the same inputs, as the AnalysisNet hook would.
  def answer_evals(view, timeout \\ 200) do
    assert_push_event(view, "analysis:eval", %{id: id, weights: url, plans: plans}, timeout)
    values = Enum.map(plans, &evaluate(url, &1))
    render_hook(view, "analysis:values", %{"id" => id, "values" => values})
    answer_evals(view, 50)
  rescue
    ExUnit.AssertionError -> view
  end

  defp answer_errors(view, id) do
    render_hook(view, "analysis:values", %{"id" => id, "error" => "weights 404"})
    assert_push_event(view, "analysis:eval", %{id: next}, 100)
    answer_errors(view, next)
  rescue
    ExUnit.AssertionError -> view
  end

  defp evaluate("/analysis/weights/" <> name, plan) do
    [variant, _] = String.split(name, "-", parts: 2)
    policy = Net.policy(variant)

    for %{net: net, base: base, cands: cands} <- plan do
      net = Map.fetch!(policy.nets, String.to_existing_atom(net))
      shared = Net.base(net, base)

      Enum.map(
        cands,
        &Net.tail(net, Net.add_rows(shared, net, &1))
      )
    end
  end

  # The newest path the view patched to.
  defp last_patch(view, last \\ nil) do
    last_patch(view, assert_patch(view, 100))
  rescue
    _ in [ExUnit.AssertionError, ArgumentError] -> last
  end

  describe "moving for every seat" do
    @every_seat %Settings{opponents: :strong, partner: :strong}

    defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

    defp pass(view) do
      render_click(view, "set_bid_pass", %{})
      render_click(view, "confirm_bid", %{})
    end

    test "Take back undoes one move, whoever made it", %{conn: conn} do
      {:ok, view, _} = live(conn, game_url("team4", [], @every_seat))
      render_click(view, "toggle", %{"what" => "control_all"})
      for _ <- 1..3, do: pass(view)
      assert length(assigns(view).actions) == 3

      render_click(view, "takeback", %{})
      assert length(assigns(view).actions) == 2
    end

    test "is in the address, so a page that reconnects goes on with it", %{conn: conn} do
      {:ok, view, _} = live(conn, game_url("team4", [], @every_seat))
      render_click(view, "toggle", %{"what" => "control_all"})
      pass(view)
      path = last_patch(view)
      assert path =~ "all=1"

      {:ok, back, _} = live(conn, path)
      assert assigns(back).control_all
      assert length(assigns(back).actions) == 1

      render_click(back, "toggle", %{"what" => "control_all"})
      refute last_patch(back) =~ "all=1"
    end
  end

  describe "choosing your keep" do
    @bids [{:bid, 0, {15, 0}}, {:bid, 1, {0, nil}}, {:bid, 2, {0, nil}}, {:bid, 3, {0, nil}}]

    defp selection_version(view) do
      [_, version] = Regex.run(~r/data-selection-version="([^"]+)"/, render(view))
      version
    end

    @tag weights: "team4"
    test "goes on while the bots' keeps come in", %{conn: conn} do
      settings = %Settings{opponents: :strong, partner: :strong}
      {:ok, view, _} = live(conn, game_url("team4", @bids, settings))
      before = selection_version(view)
      assert_push_event(view, "analysis:eval", %{id: id})
      answer_errors(view, id)

      state = assigns(view).state
      assert state.phase == :discard
      assert map_size(state.kept) > 0, "no bot has kept yet"
      assert selection_version(view) == before
    end

    test "Take back of a keep made before the bots' leaves the bids", %{conn: conn} do
      setup = %Setup{variant: Variant.get!("team4"), seed: 31, dealer: 3}
      {:ok, state} = Engine.replay(setup, @bids)
      keep = {:keep, 0, Enum.take(state.hands[0], 3)}
      {:ok, view, _} = live(conn, game_url("team4", @bids ++ [keep]))

      render_click(view, "takeback", %{})
      assert %{phase: :discard, kept: kept} = assigns(view).state
      refute Map.has_key?(kept, 0)
    end
  end

  test "the move menu does not name the suit of a bid the list hides", %{conn: conn} do
    setup = %Setup{variant: Variant.get!("team4"), seed: 31, dealer: 0}
    code = Codec.encode(setup, %Settings{}, [{:bid, 1, {15, 2}}, {:bid, 2, {20, 1}}])
    {:ok, view, _} = live(conn, "/analysis?g=" <> code)
    refute has_element?(view, "#move-list [data-node='1'] .suit")

    render_hook(view, "menu", %{"id" => "1", "x" => "5", "y" => "5"})
    title = view |> element("#move-menu .move-menu-title") |> render()
    assert title =~ "15"
    refute title =~ ~r/[♥♦♣♠]/u
  end
end
