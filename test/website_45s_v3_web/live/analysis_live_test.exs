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
    path = start(view, %{variant: "ct3", mode: "play", opponents: "site", dealer: "me"})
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
      assert url == Advisor.weights_path(Variant.get!("team4"))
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
      start(view, %{variant: "team4", mode: "analysis", opponents: "site", dealer: "me"})
      assert_push_event(view, "analysis:eval", %{weights: url})
      assert url == Advisor.weights_path(Variant.get!("team4"))
    end

    test "a strong bot plays the browser's best choice", %{conn: conn} do
      # Dealer 0: Bot 1 bids first.
      view = strong_game(conn)
      assert_push_event(view, "analysis:eval", %{id: id, plans: [[_pass, %{cands: bids}]]})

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

  # Makes your moves (pass, keep the first card, play the first legal card)
  # until the game ends or `limit` moves were made.
  defp play_out(view, 0), do: view

  defp play_out(view, limit) do
    html = render(view)

    cond do
      html =~ "Game over" ->
        view

      has_element?(view, "#next-hand-button") ->
        render_click(view, "next_hand", %{})
        play_out(view, limit - 1)

      html =~ "Bagged · choose trump" ->
        render_click(view, "set_bid_suit", %{"bid-suit" => "hearts"})
        render_click(view, "confirm_bid", %{})
        play_out(view, limit - 1)

      html =~ "Your bid" ->
        render_click(view, "set_bid_pass", %{})
        render_click(view, "confirm_bid", %{})
        play_out(view, limit - 1)

      html =~ "Your keep" ->
        [card | _] = cards(view, :any)
        render_click(view, "confirm_discard", %{"cards" => [card]})
        play_out(view, limit - 1)

      html =~ "Your turn" ->
        [card | _] = cards(view, :enabled)
        render_click(view, "play-card", %{"cards" => [card]})
        play_out(view, limit - 1)

      true ->
        # A bot is to move: let its timer fire.
        Process.sleep(5)
        play_out(view, limit - 1)
    end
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
end
