defmodule Website45sV3Web.AnalysisLive do
  @moduledoc """
  The analysis board: play any variant against the bots on the familiar
  table, with the trained network's value for every choice (Analysis), or
  without hints until the game is over (Play). Step back through the game,
  try another card, set up any deal, and review every decision afterwards.

  The moves are a tree (`Website45sV3.Analysis.Tree`): the game as played is
  the mainline, and a different move from any earlier position starts a
  variation beside it, as on a chess analysis board. The board shows one
  line of the tree at a time (`line`, node ids) at a position in it
  (`cursor`, how many of its moves are made).

  The whole tree lives in the URL (`?g=`, see `Website45sV3.Analysis.Codec`),
  so a reload resumes it and a link shares it. Nothing is stored on the server.

  The networks run in the browser: the board sends the inputs for a position
  ("analysis:eval", from `Advisor.plan/2`) and the AnalysisNet hook answers
  with the values ("analysis:values"). Hints, the review and the strong bots
  all wait on that answer; a strong bot whose answer does not come plays the
  site bot's move instead.
  """
  use Website45sV3Web, :live_view

  import Website45sV3Web.AnalysisComponents

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Cards
  alias Website45sV3.Analysis.Codec
  alias Website45sV3.Analysis.Codec.Settings
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Engine.Setup
  alias Website45sV3.Analysis.Tree
  alias Website45sV3.Analysis.Variant

  @me 0

  # How long a strong bot waits for the browser after its own pause
  # (config :website_45s_v3, :analysis_bot_wait_ms).
  @bot_wait_ms 10_000
  # Questions to the browser not yet answered, kept at most.
  @max_evals 50

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Analysis | Forty Fives",
       code: nil,
       setup: nil,
       settings: %Settings{},
       tree: %Tree{},
       line: [],
       actions: [],
       cursor: 0,
       state: nil,
       menu: nil,
       game: nil,
       control_all: false,
       reveal: false,
       peek: nil,
       options: nil,
       options_key: nil,
       judgments: %{},
       judged: MapSet.new(),
       selected_bid: nil,
       selected_suit: nil,
       bid_error: nil,
       dialog: nil,
       editor: nil,
       bot_token: nil,
       bot_options: nil,
       bot_due: false,
       evals: %{},
       eval_seq: 0,
       weights_url: nil,
       values_url: nil,
       finished: false,
       link_cut: false,
       form: default_form()
     )}
  end

  defp default_form,
    do: %{"variant" => "team4", "mode" => "analysis", "dealer" => "random"}

  @impl true
  def handle_params(%{"g" => code} = params, _uri, socket) do
    if code == socket.assigns.code do
      {:noreply, socket}
    else
      case Codec.decode_tree(code) do
        {:ok, setup, settings, tree} ->
          node = node_param(params["at"], tree)

          {:noreply,
           socket
           |> assign(code: code, menu: nil)
           |> assign(control_all: params["all"] == "1" and settings.mode == :analysis)
           |> new_tree(setup, settings, tree)
           |> assign(finished: finished?(setup, tree))
           |> goto_node(node)}

        :error ->
          {:noreply,
           socket
           |> put_flash(:error, "That game link is damaged.")
           |> push_patch(to: ~p"/analysis")}
      end
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     assign(socket, code: nil, setup: nil, state: nil, actions: [], cursor: 0, dialog: nil)}
  end

  # `at` is the current move's place in the tree, counted in preorder; with
  # none, the end of the game as played.
  defp node_param(at, tree) do
    with at when is_binary(at) <- at,
         {n, ""} when n >= 0 <- Integer.parse(at),
         id when id != nil <- Enum.at(Tree.preorder(tree), n) do
      id
    else
      _ -> List.last(Tree.mainline(tree)) || Tree.root()
    end
  end

  # A fresh game, or one opened from a link: its moves, nothing judged yet.
  defp new_tree(socket, setup, settings, tree) do
    assign(socket,
      setup: setup,
      settings: settings,
      tree: tree,
      link_cut: false,
      peek: nil,
      game: make_ref(),
      line: [],
      actions: [],
      judgments: %{},
      judged: MapSet.new(),
      options: nil,
      options_key: nil,
      weights_url: Advisor.weights_path(setup.variant),
      values_url: Advisor.values_path(setup.variant)
    )
  end

  ## Positions

  # The move the board is at: the last one made on the line, or the root.
  def current(%{cursor: 0}), do: Tree.root()
  def current(%{line: line, cursor: cursor}), do: Enum.at(line, cursor - 1)

  defp set_line(socket, line) do
    tree = socket.assigns.tree
    assign(socket, line: line, actions: Enum.map(line, &Tree.action(tree, &1)))
  end

  # Shows the position after the first `cursor` moves of the line.
  defp goto(socket, cursor) do
    %{setup: setup, actions: actions} = socket.assigns
    {:ok, state} = Engine.replay(setup, Enum.take(actions, cursor))

    socket
    |> assign(state: state, cursor: cursor, selected_bid: nil, selected_suit: nil, bid_error: nil)
    |> refresh()
  end

  # Goes to a move of the tree: along the line shown when it is on it, so
  # going forward again follows the same line; else along the line through it.
  defp goto_node(socket, id) do
    %{tree: tree, line: line} = socket.assigns
    i = Enum.find_index(line, &(&1 == id))

    cond do
      id == Tree.root() and line == [] -> socket |> set_line(Tree.mainline(tree)) |> goto(0)
      id == Tree.root() -> goto(socket, 0)
      i != nil -> goto(socket, i + 1)
      true -> socket |> set_line(Tree.line(tree, id)) |> goto(length(Tree.path(tree, id)))
    end
  end

  defp live?(assigns), do: assigns.cursor == length(assigns.actions)

  # Moving around the tree: always while analysing, and once the game is over
  # in Play.
  defp can_browse?(a), do: a.state != nil and (a.settings.mode == :analysis or a.finished)

  # Whether the tree has a variation for ↑/↓ to switch to.
  defp forks?(tree),
    do: Enum.any?(Tree.preorder(tree), &match?([_, _ | _], Tree.children(tree, &1)))

  # Removes `id` and what follows it; the board goes to the move before it
  # when it was on or past it.
  defp delete_from(socket, id) do
    a = socket.assigns
    here = current(a)
    gone = id in Tree.path(a.tree, here)
    parent = Tree.parent(a.tree, id)
    tree = Tree.delete(a.tree, id)
    socket = assign(socket, tree: tree)

    if gone do
      socket = set_line(socket, Tree.line(tree, parent))
      goto(socket, settled(socket.assigns, length(Tree.path(tree, parent))))
    else
      line =
        if id in a.line, do: Tree.path(tree, here) ++ Tree.continuation(tree, here), else: a.line

      socket |> set_line(line) |> goto(a.cursor)
    end
  end

  # Where the board stops after a delete: the move before `cursor` where no
  # bot is to play, so a deleted bot move is not played straight back.
  defp settled(a, cursor) do
    [Engine.new(a.setup)]
    |> Enum.concat(
      Enum.scan(Enum.take(a.actions, cursor), Engine.new(a.setup), fn action, state ->
        {:ok, next} = Engine.apply_action(state, action)
        next
      end)
    )
    |> Enum.with_index()
    |> Enum.filter(fn {state, _} -> yours?(a, Engine.to_act(state)) end)
    |> List.last({nil, cursor})
    |> elem(1)
  end

  # Everyone keeps at once: your own keep is yours to make while the bots
  # have theirs to come.
  defp yours?(_a, []), do: true
  defp yours?(a, acting), do: Enum.any?(acting, &human?(a, &1))

  # ↑ and ↓: the line through the next sibling at the nearest fork ahead of
  # the board, or else the one it is on.
  defp switch_line(socket, step) do
    a = socket.assigns
    tree = a.tree
    here = current(a)

    ahead = if length(Tree.children(tree, here)) > 1, do: {:ahead, here}

    behind =
      tree
      |> Tree.path(here)
      |> Enum.reverse()
      |> Enum.find(&(length(Tree.children(tree, Tree.parent(tree, &1))) > 1))

    case ahead || (behind && {:behind, behind}) do
      nil ->
        socket

      {:ahead, here} ->
        kids = Tree.children(tree, here)
        next = Enum.at(a.line, a.cursor)
        i = Enum.find_index(kids, &(&1 == next)) || 0
        kid = Enum.at(kids, Integer.mod(i + step, length(kids)))

        socket
        |> set_line(Tree.path(tree, here) ++ [kid] ++ Tree.continuation(tree, kid))
        |> goto(a.cursor)

      {:behind, id} ->
        kids = Tree.children(tree, Tree.parent(tree, id))
        i = Enum.find_index(kids, &(&1 == id))
        kid = Enum.at(kids, Integer.mod(i + step, length(kids)))
        socket |> assign(menu: nil) |> goto_node(kid)
    end
  end

  # Everything that follows from a new position: hints, review, bot moves.
  defp refresh(socket) do
    socket
    |> request_options()
    |> request_review()
    |> schedule_bot()
  end

  defp push_game(socket) do
    %{setup: setup, settings: settings, tree: tree} = socket.assigns
    code = Codec.encode(setup, settings, tree)
    node = current(socket.assigns)

    if byte_size(code) <= Codec.max_length() and Tree.size(tree) <= Codec.max_moves() do
      at =
        if node == (List.last(Tree.mainline(tree)) || Tree.root()),
          do: [],
          else: [at: Enum.find_index(Tree.preorder(tree), &(&1 == node))]

      socket
      |> assign(code: code, link_cut: false)
      |> push_patch(to: ~p"/analysis?#{[g: code] ++ at ++ all(socket)}", replace: true)
    else
      push_line(socket)
    end
  end

  # A tree too big for a link: the link holds the line on the board only (the
  # page keeps the whole tree while it is open, and the menu says so).
  defp push_line(socket) do
    %{setup: setup, settings: settings, actions: actions, cursor: cursor} = socket.assigns
    code = Codec.encode(setup, settings, actions)
    at = if cursor == length(actions), do: [], else: [at: cursor]

    socket
    |> assign(code: code, link_cut: true)
    |> push_patch(to: ~p"/analysis?#{[g: code] ++ at ++ all(socket)}", replace: true)
  end

  # "Move for every seat" is in the address: a page that reconnects opens
  # from it, and without this the bots would play the seat you were about to.
  defp all(%{assigns: %{control_all: true}}), do: [all: 1]
  defp all(_socket), do: []

  # A move at the current position: the line's own next move, another move
  # already in the tree, or a new one. A new move where the tree goes on
  # already is a variation beside what is there.
  defp play(socket, action) do
    %{tree: tree, line: line, cursor: cursor, state: state} = socket.assigns

    case Engine.apply_action(state, action) do
      {:ok, next} ->
        {tree, id} = Tree.add(tree, current(socket.assigns), action)

        socket = assign(socket, tree: tree)

        socket =
          if Enum.at(line, cursor) == id,
            do: socket,
            else: set_line(socket, Tree.line(tree, id))

        socket
        |> assign(state: next, cursor: cursor + 1, menu: nil)
        |> assign(finished: socket.assigns.finished or next.phase == :game_over)
        |> assign(selected_bid: nil, selected_suit: nil, bid_error: nil)
        |> refresh()
        |> push_game()

      {:error, _} ->
        socket
    end
  end

  ## Redeal

  # A new deal for this hand, as at the live table: until you have bid it,
  # at the end of the line, and only where no other line of the tree plays
  # this hand (they would be dealt the new cards too).
  @doc false
  def can_redeal?(%{state: %{phase: :bidding} = state} = a) do
    live?(a) and not Map.has_key?(state.bids, @me) and only_line_into_hand?(a)
  end

  def can_redeal?(_assigns), do: false

  # The move that dealt the hand on the board (the root for the first).
  defp hand_start(a) do
    a.line
    |> Enum.take(a.cursor)
    |> Enum.filter(&(Tree.action(a.tree, &1) == :next_hand))
    |> List.last(Tree.root())
  end

  defp only_line_into_hand?(%{state: %{hand_no: 1}}), do: true

  defp only_line_into_hand?(%{tree: tree, state: %{hand_no: hand}} = a),
    do: hand_starts(tree, Tree.root(), 1, hand, []) == [hand_start(a)]

  # The moves of the tree that deal hand `hand`.
  defp hand_starts(tree, id, no, hand, acc) do
    Enum.reduce(Tree.children(tree, id), acc, fn kid, acc ->
      case Tree.action(tree, kid) do
        :next_hand when no + 1 == hand -> [kid | acc]
        :next_hand -> hand_starts(tree, kid, no + 1, hand, acc)
        _ -> hand_starts(tree, kid, no, hand, acc)
      end
    end)
  end

  # The hand's moves go, and it is dealt from a new shuffle.
  defp redeal(socket) do
    a = socket.assigns
    start = hand_start(a)
    tree = Enum.reduce(Tree.children(a.tree, start), a.tree, &Tree.delete(&2, &1))
    setup = %{a.setup | decks: Map.put(a.setup.decks, a.state.hand_no, Enum.shuffle(0..51))}

    socket
    |> assign(setup: setup, tree: tree, menu: nil)
    |> set_line(Tree.path(tree, start))
    |> goto(length(Tree.path(tree, start)))
    |> push_game()
  end

  ## Seats

  # Who the board plays for: you, or every seat when "Move for every seat" is on.
  defp human?(assigns, seat), do: seat == @me or assigns.control_all

  # The seat the board moves for: you, or with "Move for every seat" the
  # one to move.
  def turn_seat(assigns) do
    if assigns.control_all, do: focus_seat(assigns) || @me, else: @me
  end

  # The seat whose hand is in the hand panel: the seat tapped on the table,
  # or the one the board moves for.
  def hand_seat(assigns), do: assigns.peek || turn_seat(assigns)

  # Tapping a seat shows its hand: while analysing, and once the game is over.
  @doc false
  def can_peek?(assigns), do: hints?(assigns)

  # The seat whose decision the hints are about: the next move of the line
  # when looking back, otherwise the seat at the board.
  def focus_seat(%{state: nil}), do: nil

  def focus_seat(assigns) do
    case Enum.at(assigns.actions, assigns.cursor) do
      {_kind, seat, _} ->
        seat

      _ ->
        acting = Engine.to_act(assigns.state)

        cond do
          @me in acting and not assigns.control_all -> @me
          assigns.control_all -> List.first(acting)
          true -> nil
        end
    end
  end

  @doc false
  def hints?(%{settings: %{mode: :analysis}}), do: true
  def hints?(%{finished: true}), do: true
  def hints?(_), do: false

  # Whether the game as played is over.
  defp finished?(setup, tree) do
    actions = Enum.map(Tree.mainline(tree), &Tree.action(tree, &1))
    match?({:ok, %{phase: :game_over}}, Engine.replay(setup, actions))
  end

  # Hints for a bot's decision would show its cards; only with "Show all
  # hands", or when you move for every seat.
  def show_options?(assigns) do
    seat = focus_seat(assigns)

    hints?(assigns) and seat != nil and
      (seat == @me or seat == assigns.peek or assigns.reveal or assigns.control_all)
  end

  ## Hints and review: the browser values the positions

  defp request_options(socket) do
    a = socket.assigns
    seat = focus_seat(a)
    key = {a.setup, current(a), seat}

    cond do
      not show_options?(a) ->
        assign(socket, options: nil, options_key: nil)

      a.options_key == key ->
        socket

      true ->
        case Advisor.plan(a.state, seat) do
          nil ->
            assign(socket, options_key: key, options: [])

          plan ->
            socket
            |> assign(options_key: key, options: :loading)
            |> ask({:options, key, plan}, [plan])
        end
    end
  end

  # Judges every decision of yours in the tree that has not been looked at
  # yet, for the move list and the graph. A move keeps its judgment while the
  # tree changes around it.
  defp request_review(socket) do
    a = socket.assigns

    ids = tl(Tree.preorder(a.tree))

    if hints?(a) and not Enum.all?(ids, &MapSet.member?(a.judged, &1)) do
      items = review_items(a, Tree.root(), Engine.new(a.setup), [])
      # Every move looked at, judged or not (the bots' are not), is done.
      socket = assign(socket, judged: MapSet.new(ids))

      if items == [],
        do: socket,
        else: ask(socket, {:review, a.game, items}, Enum.map(items, &elem(&1, 2)))
    else
      socket
    end
  end

  # `{id, action, plan}` for each decision of yours after `id` (whose
  # position is `state`) not looked at yet, the game as played first.
  defp review_items(a, id, state, acc) do
    Enum.reduce(Tree.children(a.tree, id), acc, fn kid, acc ->
      action = Tree.action(a.tree, kid)
      {:ok, next} = Engine.apply_action(state, action)
      review_items(a, kid, next, acc ++ review_item(a, kid, action, state))
    end)
  end

  defp review_item(a, id, {_kind, seat, _} = action, state) when seat == @me or a.control_all do
    plan = if not MapSet.member?(a.judged, id), do: Advisor.plan(state, seat)
    if plan, do: [{id, action, plan}], else: []
  end

  defp review_item(_a, _id, _action, _state), do: []

  # Asks the browser to value `plans`; the answer comes to "analysis:values"
  # with the same id and is handled by `answer/3` for `purpose`.
  defp ask(socket, purpose, plans) do
    a = socket.assigns
    id = a.eval_seq + 1

    evals =
      a.evals
      |> Map.reject(fn {_id, p} -> superseded?(p, purpose) end)
      |> Map.put(id, purpose)
      |> cap_evals()

    socket
    |> assign(eval_seq: id, evals: evals)
    |> push_event("analysis:eval", %{
      id: id,
      # The bots play with their own nets; hints and the review show the board's values.
      weights: if(match?({:bot, _, _, _}, purpose), do: a.weights_url, else: a.values_url),
      plans: Enum.map(plans, &Advisor.query/1)
    })
  end

  # A newer hint or bot question replaces an older one; reviews each cover
  # their own moves.
  defp superseded?({kind, _, _}, {kind, _, _}) when kind == :options, do: true
  defp superseded?({:bot, _, _, _}, {:bot, _, _, _}), do: true
  defp superseded?(_old, _new), do: false

  defp cap_evals(evals) when map_size(evals) <= @max_evals, do: evals

  defp cap_evals(evals),
    do: evals |> Enum.sort() |> Enum.take(-@max_evals) |> Map.new()

  defp answer(socket, {:options, key, plan}, values) do
    options =
      case Advisor.options_from(plan, first(values)) do
        {:ok, options} -> options
        :error -> []
      end

    if key == socket.assigns.options_key,
      do: assign(socket, options: options),
      else: socket
  end

  defp answer(socket, {:review, game, items}, values)
       when is_list(values) and game == socket.assigns.game do
    judged =
      items
      |> Enum.zip(values)
      |> Enum.reduce(%{}, fn {{id, action, plan}, vals}, acc ->
        with {:ok, options} <- Advisor.options_from(plan, vals),
             %{} = j <- Advisor.judge(options, action) do
          Map.put(acc, id, j)
        else
          _ -> acc
        end
      end)

    # Only moves still in the tree: a deleted line drops the rest.
    judged = Map.filter(judged, fn {id, _} -> Tree.has?(socket.assigns.tree, id) end)

    assign(socket, judgments: Map.merge(socket.assigns.judgments, judged))
  end

  # The browser could not value them (its weights did not download, say): they
  # are asked for again with the next move.
  defp answer(socket, {:review, game, items}, _error) when game == socket.assigns.game do
    ids = MapSet.new(items, &elem(&1, 0))
    assign(socket, judged: MapSet.difference(socket.assigns.judged, ids))
  end

  defp answer(socket, {:review, _game, _items}, _values), do: socket

  defp answer(socket, {:bot, token, seat, plan}, values) do
    options =
      case Advisor.options_from(plan, first(values)) do
        {:ok, options} -> options
        :error -> []
      end

    a = socket.assigns

    cond do
      token != a.bot_token -> socket
      a.bot_due -> bot_play(socket, seat, options)
      true -> assign(socket, bot_options: options)
    end
  end

  defp first([values | _]), do: values
  defp first(_), do: nil

  ## Bots

  defp schedule_bot(socket) do
    a = socket.assigns

    with true <- a.state != nil and live?(a),
         [seat | _] <- Enum.reject(Engine.to_act(a.state), &human?(a, &1)) do
      token = make_ref()
      Process.send_after(self(), {:bot, token, seat}, bot_delay(a.state))
      socket = assign(socket, bot_token: token, bot_options: nil, bot_due: false)

      # A strong bot asks the browser now, to have its move when its pause is over.
      case strength(a, seat) == :strong && Advisor.plan(a.state, seat) do
        %{} = plan -> ask(socket, {:bot, token, seat, plan}, [plan])
        _ -> assign(socket, bot_options: [])
      end
    else
      _ -> assign(socket, bot_token: nil, bot_options: nil, bot_due: false)
    end
  end

  defp strength(a, seat) do
    if a.setup.variant.teams and seat == 2, do: a.settings.partner, else: a.settings.opponents
  end

  # Plays the bot's move: the best of `options`, or the site bot's.
  defp bot_play(socket, seat, options) do
    a = socket.assigns

    with true <- live?(a) and seat in Engine.to_act(a.state),
         action when action != nil <- Advisor.move(a.state, seat, options) do
      play(socket, action)
    else
      _ -> socket
    end
  end

  # Pauses so a bot's card can be seen, longer after a trick so it can be
  # read. Tests set them to zero (config :website_45s_v3, :analysis_delays).
  defp bot_delay(state) do
    delays =
      Application.get_env(:website_45s_v3, :analysis_delays, %{move: 550, trick: 1100, keep: 250})

    case state do
      %{phase: :discard} -> delays.keep
      %{last_trick: {_, _}, trick: []} -> delays.trick
      _ -> delays.move
    end
  end

  @impl true
  def handle_info({:bot, token, seat}, %{assigns: %{bot_token: token}} = socket) do
    case socket.assigns.bot_options do
      nil ->
        wait = Application.get_env(:website_45s_v3, :analysis_bot_wait_ms, @bot_wait_ms)
        Process.send_after(self(), {:bot_late, token, seat}, wait)
        {:noreply, assign(socket, bot_due: true)}

      options ->
        {:noreply, bot_play(socket, seat, options)}
    end
  end

  # The browser never answered: the site bot moves instead.
  def handle_info(
        {:bot_late, token, seat},
        %{assigns: %{bot_token: token, bot_due: true}} = socket
      ),
      do: {:noreply, bot_play(socket, seat, [])}

  def handle_info(_msg, socket), do: {:noreply, socket}

  ## Events: starting a game

  @impl true
  def handle_event("setup_change", %{"game" => params}, socket) do
    {:noreply,
     assign(socket,
       form: Map.merge(socket.assigns.form, Map.take(params, Map.keys(default_form())))
     )}
  end

  def handle_event("start", %{"game" => params}, socket) do
    form = Map.merge(socket.assigns.form, params)
    {:noreply, start_game(socket, form, %{})}
  end

  def handle_event("new_game", _params, socket) do
    form =
      if socket.assigns.setup do
        %{
          socket.assigns.form
          | "variant" => socket.assigns.setup.variant.id,
            "mode" => Atom.to_string(socket.assigns.settings.mode)
        }
      else
        socket.assigns.form
      end

    {:noreply, socket |> assign(form: form, dialog: nil) |> push_patch(to: ~p"/analysis")}
  end

  def handle_event("rematch", _params, socket) do
    %{setup: setup, settings: settings} = socket.assigns

    setup = %Setup{
      variant: setup.variant,
      seed: new_seed(),
      dealer: :rand.uniform(setup.variant.n) - 1
    }

    {:noreply, socket |> assign(dialog: nil) |> fresh_game(setup, settings)}
  end

  ## Events: moves

  def handle_event("play-card", %{"cards" => [value]}, socket) do
    with {:ok, card} <- Cards.parse(value),
         seat when seat != nil <- hand_seat_if_acting(socket.assigns) do
      {:noreply, play(socket, {:play, seat, card})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("play-card", _params, socket), do: {:noreply, socket}

  def handle_event("confirm_discard", %{"cards" => values}, socket) when is_list(values) do
    cards =
      values
      |> Enum.map(&Cards.parse/1)
      |> Enum.flat_map(fn
        {:ok, c} -> [c]
        _ -> []
      end)

    case hand_seat_if_acting(socket.assigns) do
      nil -> {:noreply, socket}
      seat -> {:noreply, play(socket, {:keep, seat, cards})}
    end
  end

  def handle_event("confirm_discard", _params, socket), do: {:noreply, socket}

  # The hint list's rows play their move.
  def handle_event("play_option", %{"i" => i}, socket) do
    with {i, ""} <- Integer.parse(i),
         options when is_list(options) <- socket.assigns.options,
         %{action: {_, seat, _} = action} <- Enum.at(options, i),
         true <- human?(socket.assigns, seat) or not live?(socket.assigns) do
      {:noreply, play(socket, action)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("set_bid_number", %{"bid-number" => bid}, socket)
      when bid in ["15", "20", "25", "30"] do
    suit = if socket.assigns.selected_suit == "pass", do: nil, else: socket.assigns.selected_suit
    {:noreply, assign(socket, selected_bid: bid, selected_suit: suit, bid_error: nil)}
  end

  def handle_event("set_bid_suit", %{"bid-suit" => suit}, socket)
      when suit in ["hearts", "diamonds", "clubs", "spades"] do
    bid = if socket.assigns.selected_bid == "0", do: nil, else: socket.assigns.selected_bid
    {:noreply, assign(socket, selected_bid: bid, selected_suit: suit, bid_error: nil)}
  end

  def handle_event("set_bid_pass", _params, socket) do
    {:noreply, assign(socket, selected_bid: "0", selected_suit: "pass", bid_error: nil)}
  end

  def handle_event("confirm_bid", _params, socket) do
    a = socket.assigns
    bagged = Engine.bagged?(a.state)

    bid =
      case {if(bagged, do: "15", else: a.selected_bid), a.selected_suit} do
        {"0", "pass"} ->
          {0, nil}

        {b, s} when is_binary(b) and s in ["hearts", "diamonds", "clubs", "spades"] ->
          {String.to_integer(b), Cards.suit_index(String.to_existing_atom(s))}

        _ ->
          nil
      end

    with seat when seat != nil <- turn_seat_if_acting(a),
         true <- bid in Engine.legal_bids(a.state) do
      {:noreply, play(socket, {:bid, seat, bid})}
    else
      _ ->
        {:noreply,
         assign(socket, bid_error: "Choose a bid higher than the current one, and a suit.")}
    end
  end

  def handle_event("redeal", _params, socket) do
    if can_redeal?(socket.assigns),
      do: {:noreply, redeal(socket)},
      else: {:noreply, socket}
  end

  def handle_event("next_hand", _params, socket) do
    if socket.assigns.state.phase == :hand_over,
      do: {:noreply, play(socket, :next_hand)},
      else: {:noreply, socket}
  end

  ## Events: moving through the game

  def handle_event("nav", %{"to" => to}, socket) do
    a = socket.assigns

    len = length(a.line)

    cursor =
      case to do
        "start" -> 0
        "back" -> max(a.cursor - 1, 0)
        "forward" -> min(a.cursor + 1, len)
        "end" -> len
        _ -> nil
      end

    if can_browse?(a) and cursor != nil,
      do: {:noreply, socket |> assign(menu: nil) |> goto(cursor) |> push_game()},
      else: {:noreply, socket}
  end

  # A move in the move list, the fork list or the graph.
  def handle_event("node", %{"id" => id}, socket) do
    a = socket.assigns

    case parse_int(id, 0..(a.tree.next - 1)) do
      id when is_integer(id) ->
        if can_browse?(a) and Tree.has?(a.tree, id),
          do: {:noreply, socket |> assign(menu: nil) |> goto_node(id) |> push_game()},
          else: {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("key", %{"key" => "Escape"}, socket), do: {:noreply, assign(socket, menu: nil)}

  def handle_event("key", %{"key" => key}, socket) when key in ["ArrowUp", "ArrowDown"] do
    a = socket.assigns

    if can_browse?(a),
      do: {:noreply, socket |> switch_line(if(key == "ArrowUp", do: -1, else: 1)) |> push_game()},
      else: {:noreply, socket}
  end

  def handle_event("key", %{"key" => key}, socket) do
    to =
      %{"ArrowLeft" => "back", "ArrowRight" => "forward", "Home" => "start", "End" => "end"}[key]

    if to, do: handle_event("nav", %{"to" => to}, socket), else: {:noreply, socket}
  end

  def handle_event("back_to_game", _params, socket) do
    a = socket.assigns

    if can_browse?(a),
      do:
        {:noreply,
         socket
         |> assign(menu: nil)
         |> goto_node(List.last(Tree.mainline(a.tree)) || Tree.root())
         |> push_game()},
      else: {:noreply, socket}
  end

  def handle_event("takeback", _params, socket) do
    a = socket.assigns

    if a.settings.mode == :analysis and live?(a) and a.cursor > 0 do
      # Back to your previous decision, dropping the bots' replies too.
      path = Enum.take(a.line, a.cursor)
      # Moving for every seat, each move is yours: only the last one goes.
      target =
        if a.control_all,
          do: List.last(path),
          else: path |> Enum.filter(&match?({_, @me, _}, Tree.action(a.tree, &1))) |> List.last()

      {:noreply, socket |> delete_from(target || hd(path)) |> push_game()}
    else
      {:noreply, socket}
    end
  end

  ## Events: the move menu (right-click or long-press on a move)

  def handle_event("menu", %{"id" => id} = params, socket) do
    a = socket.assigns

    with true <- can_browse?(a),
         id when is_integer(id) <- parse_int(id, 1..(a.tree.next - 1)//1),
         true <- Tree.has?(a.tree, id) do
      x = parse_int(params["x"], 0..20_000) || 0
      y = parse_int(params["y"], 0..20_000) || 0
      {:noreply, assign(socket, menu: %{id: id, x: x, y: y})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("menu_close", _params, socket), do: {:noreply, assign(socket, menu: nil)}

  def handle_event("menu_" <> what, _params, %{assigns: %{menu: %{id: id}}} = socket)
      when what in ["promote", "mainline", "delete"] do
    a = socket.assigns
    socket = assign(socket, menu: nil)

    cond do
      not Tree.has?(a.tree, id) ->
        {:noreply, socket}

      what == "delete" ->
        {:noreply, socket |> delete_from(id) |> push_game()}

      true ->
        tree = Tree.promote(a.tree, id, all: what == "mainline")

        {:noreply,
         socket
         |> assign(tree: tree, finished: a.finished or finished?(a.setup, tree))
         |> push_game()}
    end
  end

  # "7♣ was best" under a mistake: tries the best move instead.
  def handle_event("try_best", %{"id" => id}, socket) do
    a = socket.assigns

    with true <- can_browse?(a),
         id when is_integer(id) <- parse_int(id, 1..(a.tree.next - 1)//1),
         %{best: %{action: best}} <- a.judgments[id],
         true <- Tree.has?(a.tree, id) do
      {:noreply,
       socket
       |> assign(menu: nil)
       |> goto_node(Tree.parent(a.tree, id))
       |> play(best)}
    else
      _ -> {:noreply, socket}
    end
  end

  # A count over the graph: the next move of yours of that kind.
  def handle_event("next_judged", %{"class" => class}, socket)
      when class in ["inaccuracy", "mistake", "blunder"] do
    a = socket.assigns
    class = String.to_existing_atom(class)
    main = Tree.mainline(a.tree)

    marked =
      Enum.filter(main, fn id ->
        match?({_, @me, _}, Tree.action(a.tree, id)) and match?(%{class: ^class}, a.judgments[id])
      end)

    here = Enum.find_index(main, &(&1 == current(a))) || -1

    # The position before each: the decision, with the move played among the choices.
    case Enum.find(marked, &(Enum.find_index(main, fn m -> m == &1 end) > here + 1)) ||
           List.first(marked) do
      nil -> {:noreply, socket}
      id -> {:noreply, socket |> goto_node(Tree.parent(a.tree, id)) |> push_game()}
    end
  end

  ## Events: board settings

  def handle_event("toggle", %{"what" => what}, socket) when what in ["reveal", "control_all"] do
    key = String.to_existing_atom(what)

    if socket.assigns.settings.mode == :analysis do
      {:noreply,
       socket
       |> assign(key, not socket.assigns[key])
       |> assign(
         options_key: nil,
         # Moving for every seat judges their moves too.
         judged: MapSet.new(Map.keys(socket.assigns.judgments))
       )
       |> refresh()
       |> push_game()}
    else
      {:noreply, socket}
    end
  end

  # A tap on a seat shows its hand; on the seat shown, or "Your hand", yours.
  def handle_event("peek", %{"seat" => seat}, socket) do
    a = socket.assigns

    case a.state && parse_int(seat, 0..(a.setup.variant.n - 1)) do
      seat when is_integer(seat) ->
        peek = if seat == @me or seat == a.peek or not can_peek?(a), do: nil, else: seat
        {:noreply, socket |> assign(peek: peek, options_key: nil) |> request_options()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("show_hints", _params, socket) do
    # Play mode keeps hints hidden; turning them on makes it an analysis game.
    settings = %{socket.assigns.settings | mode: :analysis}
    {:noreply, socket |> assign(settings: settings, options_key: nil) |> refresh() |> push_game()}
  end

  def handle_event("dialog", %{"open" => which}, socket)
      when which in ["scores", "rules", "menu"] do
    {:noreply, assign(socket, dialog: String.to_existing_atom(which))}
  end

  def handle_event(close, _params, socket) when close in ["close_dialog", "close_game_dialog"],
    do: {:noreply, assign(socket, dialog: nil, editor: nil)}

  ## Events: the deal editor

  def handle_event("edit_deal", _params, socket) do
    {:noreply, assign(socket, dialog: :editor, editor: editor_from(socket.assigns))}
  end

  # The editor's events do nothing while it is closed.
  def handle_event("editor_" <> _, _params, %{assigns: %{editor: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("editor_target", %{"target" => target}, socket) do
    editor = socket.assigns.editor
    target = if target == "kitty", do: :kitty, else: parse_int(target, 0..(editor.variant.n - 1))

    if target,
      do: {:noreply, assign(socket, editor: %{editor | target: target})},
      else: {:noreply, socket}
  end

  def handle_event("editor_card", %{"card" => card}, socket) do
    case parse_int(card, 0..51) do
      nil -> {:noreply, socket}
      card -> {:noreply, toggle_editor_card(socket, card)}
    end
  end

  def handle_event("editor_clear", _params, socket) do
    editor = socket.assigns.editor

    {:noreply,
     assign(socket, editor: %{editor | places: Map.put(editor.places, editor.target, [])})}
  end

  def handle_event("editor_clear_all", _params, socket) do
    editor = socket.assigns.editor
    {:noreply, assign(socket, editor: %{editor | places: %{}})}
  end

  def handle_event("editor_form", %{"editor" => params}, socket) do
    editor = socket.assigns.editor
    n = editor.variant.n

    dealer =
      case Integer.parse(params["dealer"] || "") do
        {d, ""} when d in 0..(n - 1)//1 -> d
        _ -> editor.dealer
      end

    scores =
      editor.scores
      |> Enum.with_index()
      |> Enum.map(fn {old, i} ->
        case Integer.parse(params["score_#{i}"] || "") do
          {s, ""} when s in -995..995 -> s
          _ -> old
        end
      end)

    {:noreply, assign(socket, editor: %{editor | dealer: dealer, scores: scores})}
  end

  def handle_event("editor_apply", _params, socket) do
    editor = socket.assigns.editor
    deck = deck_from(editor)

    setup = %Setup{
      variant: editor.variant,
      seed: new_seed(),
      dealer: editor.dealer,
      scores: editor.scores,
      decks: %{1 => deck}
    }

    {:noreply,
     socket
     |> assign(dialog: nil, editor: nil)
     |> fresh_game(setup, socket.assigns.settings || %Settings{})}
  end

  def handle_event("setup_deal", %{"game" => params}, socket) do
    form = Map.merge(socket.assigns.form, params)
    {:ok, variant} = Variant.get(form["variant"])
    settings = settings_from(form)

    editor = %{
      variant: variant,
      places: %{},
      target: 0,
      dealer: variant.n - 1,
      scores: List.duplicate(0, Variant.sides(variant))
    }

    {:noreply, assign(socket, form: form, settings: settings, dialog: :editor, editor: editor)}
  end

  def handle_event("analysis:values", %{"id" => id} = params, socket) when is_integer(id) do
    case Map.pop(socket.assigns.evals, id) do
      {nil, _} ->
        {:noreply, socket}

      {purpose, evals} ->
        values = if is_list(params["values"]), do: params["values"]
        {:noreply, socket |> assign(evals: evals) |> answer(purpose, values)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## Helpers

  # Puts a card in the chosen seat's hand, takes it back out, or moves it there
  # from another seat; a full hand takes no more.
  defp toggle_editor_card(socket, card) do
    editor = socket.assigns.editor
    owner = Enum.find_value(editor.places, fn {place, cards} -> if card in cards, do: place end)
    limit = if editor.target == :kitty, do: 3, else: 5

    places =
      cond do
        owner == editor.target ->
          Map.update!(editor.places, owner, &List.delete(&1, card))

        length(Map.get(editor.places, editor.target, [])) >= limit ->
          editor.places

        owner != nil ->
          editor.places
          |> Map.update!(owner, &List.delete(&1, card))
          |> Map.update(editor.target, [card], &(&1 ++ [card]))

        true ->
          Map.update(editor.places, editor.target, [card], &(&1 ++ [card]))
      end

    assign(socket, editor: %{editor | places: places})
  end

  # A whole number in `range` from the client, else nil.
  defp parse_int(value, range) when is_binary(value) and byte_size(value) <= 8 do
    case Integer.parse(value) do
      {n, ""} -> if n in range, do: n
      _ -> nil
    end
  end

  defp parse_int(_value, _range), do: nil

  # The seat whose hand is shown, when it is that seat's move and the board
  # plays for it.
  defp hand_seat_if_acting(a), do: acting_seat(a, hand_seat(a))

  # The seat the board moves for, when it is that seat's move (bids are made
  # with a hand of another seat shown).
  defp turn_seat_if_acting(a), do: acting_seat(a, turn_seat(a))

  defp acting_seat(a, seat) do
    if (a.state && seat in Engine.to_act(a.state)) and human?(a, seat), do: seat
  end

  defp start_game(socket, form, decks) do
    {:ok, variant} = Variant.get(form["variant"] || "team4")
    settings = settings_from(form)

    dealer =
      case form["dealer"] do
        "me" -> 0
        "left" -> 1
        _ -> :rand.uniform(variant.n) - 1
      end

    setup = %Setup{variant: variant, seed: new_seed(), dealer: dealer, decks: decks}

    socket
    |> assign(form: form, control_all: false, reveal: false, dialog: nil)
    |> fresh_game(setup, settings)
  end

  defp fresh_game(socket, setup, settings) do
    socket
    |> new_tree(setup, settings, %Tree{})
    |> assign(finished: false, menu: nil)
    |> goto_node(Tree.root())
    |> push_game()
  end

  # New games always play the trained bots; a link from before keeps its own.
  defp settings_from(form) do
    %Settings{
      mode: if(form["mode"] == "play", do: :play, else: :analysis),
      opponents: :strong,
      partner: :strong
    }
  end

  defp new_seed, do: :rand.uniform(0xFFFFFFF)

  # The editor opens on the current hand as dealt.
  defp editor_from(%{state: state, setup: setup}) do
    n = setup.variant.n
    kitty = Enum.slice(state.deck, 5 * n, 3)

    %{
      variant: setup.variant,
      places: Map.put(Map.new(0..(n - 1), &{&1, Enum.take(state.dealt[&1], 5)}), :kitty, kitty),
      target: 0,
      dealer: state.dealer,
      scores: state_scores_before(state)
    }
  end

  defp state_scores_before(%{phase: phase, result: %{change: change}} = state)
       when phase in [:hand_over, :game_over],
       do: Enum.zip_with(state.scores, change, &(&1 - &2))

  defp state_scores_before(state), do: state.scores

  # Chosen cards go where they were put; everything else is shuffled in.
  defp deck_from(editor) do
    n = editor.variant.n
    chosen = editor.places |> Map.values() |> List.flatten()
    pool = Enum.shuffle(Enum.to_list(0..51) -- chosen)

    {seats, pool} =
      Enum.map_reduce(0..(n - 1), pool, fn p, pool ->
        mine = Map.get(editor.places, p, [])
        {fill, pool} = Enum.split(pool, 5 - length(mine))
        {mine ++ fill, pool}
      end)

    kitty = Map.get(editor.places, :kitty, [])
    {fill, pool} = Enum.split(pool, 3 - length(kitty))
    List.flatten(seats) ++ kitty ++ fill ++ pool
  end

  ## Render

  @impl true
  def render(%{state: nil} = assigns) do
    ~H"""
    <.setup_screen form={@form} dialog={@dialog} editor={@editor} />
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign(:hints, hints?(assigns))
      |> assign(:focus, focus_seat(assigns))
      |> assign(:hand_seat, hand_seat(assigns))
      |> assign(:turn_seat, turn_seat(assigns))
      |> assign(:hand_mine, human?(assigns, hand_seat(assigns)))
      |> assign(:can_peek, can_peek?(assigns))
      |> assign(:live, live?(assigns))
      |> assign(:show_options, show_options?(assigns))
      |> assign(:switch_lines, can_browse?(assigns) and forks?(assigns.tree))
      |> assign(:can_redeal, can_redeal?(assigns))

    ~H"""
    <.board {assigns} />
    """
  end
end
