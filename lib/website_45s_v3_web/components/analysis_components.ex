defmodule Website45sV3Web.AnalysisComponents do
  @moduledoc """
  Markup for the analysis board. The table, hand and bidding controls reuse
  the live game's classes and the `CardSelection` hook, so the board looks
  and plays like a real table; the rail beside it (below it on a phone)
  holds the hints, the graph and the move list.
  """
  use Phoenix.Component

  use Phoenix.VerifiedRoutes,
    endpoint: Website45sV3Web.Endpoint,
    router: Website45sV3Web.Router,
    statics: Website45sV3Web.static_paths()

  alias Phoenix.LiveView.JS
  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Cards
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Tree
  alias Website45sV3.Analysis.Variant
  alias Website45sV3.Game.Card
  alias Website45sV3Web.RulesComponents

  @symbols %{0 => "♥", 1 => "♦", 2 => "♣", 3 => "♠"}
  @letters %{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}
  @suit_buttons [
    {"hearts", "♥", "red"},
    {"diamonds", "♦", "red"},
    {"clubs", "♣", "black"},
    {"spades", "♠", "black"}
  ]

  ## Names and labels

  @doc "A seat's name at the board: You, Partner, Left, Right or Bot N."
  def seat_name(_variant, 0), do: "You"
  def seat_name(%Variant{teams: true}, 1), do: "Left"
  def seat_name(%Variant{teams: true}, 2), do: "Partner"
  def seat_name(%Variant{teams: true}, 3), do: "Right"
  def seat_name(%Variant{}, seat), do: "Bot #{seat}"

  def side_name(%Variant{teams: true}, 0), do: "You"
  def side_name(%Variant{teams: true}, 1), do: "Them"
  def side_name(variant, seat), do: seat_name(variant, seat)

  def card_text(id),
    do:
      Map.get(@letters, Cards.value(id), Integer.to_string(Cards.value(id))) <>
        @symbols[Cards.suit(id)]

  def red?(id), do: Cards.suit(id) in [0, 1]

  attr :id, :integer, required: true

  def ctext(assigns) do
    ~H"""
    <span class={["ctext", red?(@id) && "suit-red"]}>{card_text(@id)}</span>
    """
  end

  attr :suit, :integer, default: nil

  def suit(assigns) do
    ~H"""
    <span
      :if={@suit}
      class={["suit", @suit in [0, 1] && "suit-red"]}
      role="img"
      aria-label={Enum.at(~w(hearts diamonds clubs spades), @suit)}
    >{suit_symbol(@suit)}</span>
    """
  end

  def suit_symbol(s), do: @symbols[s]

  def bid_label({0, _}), do: "Pass"
  def bid_label({v, nil}), do: "#{v}"
  def bid_label({v, s}), do: "#{v} #{@symbols[s]}"

  def points(p) when is_float(p) do
    rounded = Float.round(p, 1)

    cond do
      rounded > 0 -> "+#{:erlang.float_to_binary(rounded, decimals: 1)}"
      rounded < 0 -> "−#{:erlang.float_to_binary(abs(rounded), decimals: 1)}"
      true -> "0.0"
    end
  end

  def glyph(:inaccuracy), do: "?!"
  def glyph(:mistake), do: "?"
  def glyph(:blunder), do: "??"
  def glyph(_), do: nil

  def class_name(:best), do: "Best"
  def class_name(:good), do: "Good"
  def class_name(:inaccuracy), do: "Inaccuracy"
  def class_name(:mistake), do: "Mistake"
  def class_name(:blunder), do: "Blunder"

  defp image(id),
    do:
      "/images/cards/#{Card.card_to_filename({Cards.value(id), Cards.suit_atom(Cards.suit(id))})}.png"

  ## The board

  # The live table's markup and classes (`game-live`), so the board looks and
  # plays like a game at /play; the analysis panel sits beside it.
  def board(assigns) do
    s = assigns.state
    in_hand = s.phase in [:bidding, :discard, :playing]

    assigns =
      assign(assigns,
        in_hand: in_hand,
        keep_eight: s.phase == :discard and length(s.hands[assigns.hand_seat] || []) > 5
      )

    ~H"""
    <div
      id="analysis"
      class={["board", @hints && "board-hints"]}
      phx-hook="AnalysisKeys"
      data-switch-lines={to_string(@switch_lines)}
    >
      <div
        id="analysis-net"
        phx-hook="AnalysisNet"
        data-weights={@weights_url}
        data-values={@values_url}
        hidden
      >
      </div>
      <div
        id="game-container"
        class="game game-live board-game"
        data-phase={phase_label(@state.phase)}
        data-seats={@state.variant.n}
        data-mode={@settings.mode}
      >
        <.board_header state={@state} />
        <.status {assigns} />
        <div class={["game-play-area", @keep_eight && "keep-eight"]}>
          <section
            class={["phase-area", @in_hand && "hand-area"]}
            aria-label={phase_label(@state.phase)}
          >
            <%= case @state.phase do %>
              <% :bidding -> %>
                <.seat_row
                  state={@state}
                  can_peek={@can_peek}
                  peek={@peek}
                  show_suits={@reveal or @control_all or @finished}
                />
                <.bidding_panel {assigns} />
              <% phase when phase in [:discard, :playing] -> %>
                <.seat_row
                  state={@state}
                  can_peek={@can_peek}
                  peek={@peek}
                  show_suits={@reveal or @control_all or @finished}
                />
                <.trick_table state={@state} />
              <% _ -> %>
                <.results state={@state} settings={@settings} live={@live} />
            <% end %>
          </section>
          <.hand_panel :if={@in_hand} {assigns} />
        </div>
      </div>
      <.rail :if={@hints} {assigns} />
    </div>
    <.dialogs {assigns} />
    """
  end

  defp phase_label(:bidding), do: "Bidding"
  defp phase_label(:discard), do: "Discard"
  defp phase_label(:playing), do: "Playing"
  defp phase_label(:hand_over), do: "Scoring"
  defp phase_label(:game_over), do: "Final Scoring"

  defp phase_title(:discard), do: "Discarding"
  defp phase_title(:hand_over), do: "Hand results"
  defp phase_title(:game_over), do: "Game over"
  defp phase_title(phase), do: phase_label(phase)

  attr :state, :map, required: true

  # The live table's top bar: the totals, or while a hand is played that
  # hand's points; Scores and ? as at /play, and the board's menu.
  defp board_header(assigns) do
    assigns = assign(assigns, :score, header_score(assigns.state))

    ~H"""
    <header class="game-header">
      <a href="/" class="game-brand" aria-label="Forty Fives home">
        <img src={~p"/images/logo-mark.png"} alt="Forty Fives" width="44" height="40" />
      </a>
      <div
        id="game-score"
        class={["game-score", @score.hand && "score-hand"]}
        role="img"
        aria-label={@score.label}
      >
        <span class="score-side" aria-hidden="true">
          {@score.left} <strong>{figure(@score.left_points, @score.left_bid)}</strong>
        </span>
        <span class="score-divider" aria-hidden="true">/</span>
        <span class="score-side" aria-hidden="true">
          {@score.right} <strong>{figure(@score.right_points, @score.right_bid)}</strong>
        </span>
        <span :if={@score.high} id="high-card" class="score-high" aria-hidden="true">
          High <strong class={red?(@score.high) && "suit-red"}>{card_text(@score.high)}</strong>
        </span>
      </div>
      <button
        id="open-scores"
        type="button"
        class="score-button"
        phx-click="dialog"
        phx-value-open="scores"
      >Scores</button>
      <button
        id="open-rules"
        type="button"
        class="score-button"
        phx-click="dialog"
        phx-value-open="rules"
        aria-label="Help"
      >?</button>
      <button
        id="open-menu"
        type="button"
        class="score-button board-menu-button"
        phx-click="dialog"
        phx-value-open="menu"
        aria-label="Menu"
      ><.icon d="M4 7h16M4 12h16M4 17h16" /></button>
    </header>
    """
  end

  defp figure(points, nil), do: minus(points)
  defp figure(points, bid), do: "#{minus(points)}/#{bid}"

  attr :d, :string, required: true
  attr :fill, :boolean, default: false

  defp icon(assigns) do
    ~H"""
    <svg
      class={["board-icon", @fill && "board-icon-fill"]}
      viewBox="0 0 24 24"
      aria-hidden="true"
      focusable="false"
    >
      <path d={@d} />
    </svg>
    """
  end

  # As at the live table: between hands the totals; while a hand is played,
  # that hand's points so far (the high trump's 5 included), the bidders'
  # out of their bid ("5/15"), and the high trump once one is down. In
  # cutthroat, you and the bidder (or the leader when you bid).
  defp header_score(%{phase: :playing, variant: v} = s) do
    {points, high} = hand_points(s)
    bid_side = Variant.side(v, s.bidder)
    other = if bid_side != 0, do: bid_side, else: best_other(points)
    bid = fn side -> if side == bid_side, do: s.bid end

    %{
      hand: true,
      left: side_name(v, 0),
      left_points: Enum.at(points, 0),
      left_bid: bid.(0),
      right: side_name(v, other),
      right_points: Enum.at(points, other),
      right_bid: bid.(other),
      high: high,
      label:
        "This hand: #{side_name(v, 0)} #{Enum.at(points, 0)}, " <>
          "#{side_name(v, other)} #{Enum.at(points, other)}, bid #{s.bid}"
    }
  end

  defp header_score(%{variant: v, scores: scores}) do
    other = best_other(scores)

    %{
      hand: false,
      left: side_name(v, 0),
      left_points: hd(scores),
      left_bid: nil,
      right: side_name(v, other),
      right_points: Enum.at(scores, other),
      right_bid: nil,
      high: nil,
      label:
        "Game: #{side_name(v, 0)} #{hd(scores)}, #{side_name(v, other)} #{Enum.at(scores, other)}"
    }
  end

  # The side after yours with the most.
  defp best_other([_me | others]) do
    others |> Enum.with_index(1) |> Enum.max_by(&elem(&1, 0)) |> elem(1)
  end

  # Each side's points in the hand so far, 5 a trick and 5 for holding the
  # highest trump played yet; and that trump.
  defp hand_points(%{variant: v} = s) do
    points =
      s.tricks
      |> Enum.with_index()
      |> Enum.reduce(List.duplicate(0, Variant.sides(v)), fn {t, p}, acc ->
        List.update_at(acc, Variant.side(v, p), &(&1 + 5 * t))
      end)

    case high_trump(s) do
      nil -> {points, nil}
      {seat, card} -> {List.update_at(points, Variant.side(v, seat), &(&1 + 5)), card}
    end
  end

  defp high_trump(%{hist: hist, trump: trump}) do
    hist
    |> Enum.filter(fn {_seat, card} -> Cards.trump?(card, trump) end)
    |> Enum.max_by(fn {_seat, card} -> Cards.trump_rank(card, trump) end, fn -> nil end)
  end

  ## Status: one line for whose turn, one for the facts of the hand

  # The live table's status: the turn line while a hand is played, the
  # phase's headline and the bid between hands.
  def status(assigns) do
    message = turn_message(assigns)

    assigns =
      assign(assigns,
        message: message,
        your_turn:
          assigns.live and assigns.hand_seat == assigns.turn_seat and
            assigns.turn_seat in Engine.to_act(assigns.state)
      )

    ~H"""
    <div id="game-status" class="game-status">
      <div id="phase-heading" class={["phase-heading", @in_hand && "sr-only"]}>
        <h1 class="phase-title" aria-live="polite">{phase_title(@state.phase)}</h1>
      </div>
      <.hand_bid :if={@state.phase in [:hand_over, :game_over]} state={@state} />
      <div
        id="turn-line"
        class={["turn-line", @message == "" && "turn-line-empty"]}
        data-your-turn={to_string(@your_turn)}
      >
        <p class="turn-text" aria-live="polite" title={@message}>
          <.turn_words message={@message} />
        </p>
      </div>
    </div>
    """
  end

  attr :message, :string, required: true

  # What is happening ("Your turn"), then, lighter, the rest ("· Choose trump").
  defp turn_words(assigns) do
    {head, rest} =
      case String.split(assigns.message, " · ", parts: 2) do
        [head, rest] -> {head, rest}
        [head] -> {head, nil}
      end

    assigns = assign(assigns, head: head, rest: rest)

    ~H"""
    <span class="turn-head">{@head}</span><span :if={@rest} class="turn-rest"> · {@rest}</span>
    """
  end

  attr :state, :map, required: true

  # "Bot3 bid 20 ♦, made 15" under the hand's results, as at the live table.
  defp hand_bid(assigns) do
    r = assigns.state.result
    v = assigns.state.variant
    assigns = assign(assigns, r: r, v: v, took: r && Enum.at(r.points, Variant.side(v, r.bidder)))

    ~H"""
    <p :if={@r} id="hand-bid" class="hand-bid" aria-live="polite">
      <span class="facts-name">{seat_name(@v, @r.bidder)}</span><span>bid {@r.bid}</span><.suit suit={
        @r.trump
      } /><span class="hand-made">, {if @r.made, do: "made", else: "set with"} {@took}</span>
    </p>
    """
  end

  defp turn_message(%{state: %{phase: :game_over} = state}), do: winner_message(state)
  defp turn_message(%{state: %{phase: :hand_over}}), do: ""

  defp turn_message(%{state: %{phase: :discard} = state} = a) do
    cond do
      a.turn_seat in Engine.to_act(state) -> "#{whose(state.variant, a.turn_seat)} turn"
      Map.has_key?(state.kept, a.turn_seat) -> "Cards kept · Waiting for others"
      true -> ""
    end
  end

  defp turn_message(%{state: state} = a) do
    if trick_just_won?(a),
      do: "#{seat_name(state.variant, elem(state.last_trick, 1))} won the trick",
      else: whose_turn(state, a.turn_seat)
  end

  # A finished trick stays on the table until the next card; say who took it,
  # unless it is your lead now.
  defp trick_just_won?(%{state: state} = a) do
    match?({_, _}, state.last_trick) and state.trick == [] and
      not (a.live and a.turn_seat in Engine.to_act(state))
  end

  defp whose_turn(state, hand_seat) do
    v = state.variant

    case Engine.to_act(state) do
      [0] when state.phase == :bidding and hand_seat == 0 ->
        if Engine.bagged?(state), do: "Bagged · Choose trump", else: "Your turn"

      [seat] when state.phase == :bidding ->
        if Engine.bagged?(state),
          do: "#{seat_name(v, seat)} is bagged",
          else: "#{whose(v, seat)} turn"

      [seat] ->
        "#{whose(v, seat)} turn"

      _ ->
        ""
    end
  end

  defp whose(_v, 0), do: "Your"
  defp whose(v, seat), do: "#{seat_name(v, seat)}'s"

  defp winner_message(%{winner: w, variant: v}) do
    cond do
      v.teams and w == 0 -> "Your team wins!"
      v.teams -> "Opponents win"
      w == 0 -> "You win!"
      true -> "#{seat_name(v, w)} wins"
    end
  end

  defp short_name(_v, 0), do: "You"
  defp short_name(%{teams: true} = v, p), do: seat_name(v, p)
  defp short_name(_v, p), do: "B#{p}"

  defp loss_text(%{loss: loss}),
    do: "−#{:erlang.float_to_binary(Float.round(loss, 1), decimals: 1)}"

  # Points for each bid button, given what is already picked: a number shows
  # its value with the chosen trump (or its best trump), a suit its value
  # with the chosen number (or its best number). nil when there are no hints.
  defp bid_values(
         %{
           show_options: true,
           options: [%{action: {:bid, _, _}} | _] = options,
           focus: seat,
           hand_seat: seat
         },
         selected_bid,
         selected_suit
       ) do
    bids =
      for %{action: {:bid, _, {v, i}}, points: p} <- options, v > 0, into: %{}, do: {{v, i}, p}

    num = if selected_bid not in [nil, "0"], do: String.to_integer(selected_bid)
    suit = Enum.find_index(@suit_buttons, &(elem(&1, 0) == selected_suit))

    pick = fn pairs ->
      pairs |> Enum.map(&bids[&1]) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
    end

    %{
      best: hd(options).points,
      pass:
        Enum.find_value(options, fn %{action: {:bid, _, {v, _}}, points: p} -> v == 0 && p end),
      numbers:
        Map.new([15, 20, 25, 30], fn v ->
          {v, pick.(if suit, do: [{v, suit}], else: for(i <- 0..3, do: {v, i}))}
        end),
      suits:
        Map.new(0..3, fn i ->
          {i, pick.(if num, do: [{num, i}], else: for(v <- [15, 20, 25, 30], do: {v, i}))}
        end)
    }
  end

  defp bid_values(_assigns, _bid, _suit), do: nil

  # The points pill on a bid button: gold when the choice reaches the best
  # value. Always rendered while hints are on, so the buttons keep one size.
  attr :vals, :map, default: nil
  attr :p, :any, default: nil

  defp pill(assigns) do
    ~H"""
    <span
      class={[
        "pill",
        @p == nil && "pill-empty",
        (@p != nil and @p == @vals.best) && "pill-best"
      ]}
      aria-hidden="true"
    >{if @p, do: points(@p), else: "0.0"}</span>
    """
  end

  defp pill_label(_vals, nil), do: ""
  defp pill_label(vals, p), do: ", #{points(p)}#{if p == vals.best, do: ", best", else: ""}"

  defp pill_title(_vals, nil, _v), do: nil

  defp pill_title(vals, p, v),
    do: "#{points(p)}#{if p == vals.best, do: " · best", else: ""} · #{points_meaning(v)}"

  @doc false
  def points_meaning(%{teams: true}), do: "points this hand, you minus them"
  def points_meaning(_), do: "points this hand, you minus the others' average"

  # Your most recent judged decision on the way to this position.
  defp last_judgment(%{judgments: judgments, line: line, cursor: cursor}) do
    line
    |> Enum.take(cursor)
    |> Enum.reverse()
    |> Enum.find_value(&judgments[&1])
  end

  def action_label({:bid, _, bid}, _state), do: bid_label(bid)
  def action_label({:play, _, card}, _state), do: card_text(card)

  def action_label({:keep, _, kept}, state),
    do:
      if(kept == [],
        do: "nothing",
        else:
          kept |> Cards.sort_for_display(state && state.trump) |> Enum.map_join(" ", &card_text/1)
      )

  def action_label(:next_hand, _), do: "Next hand"

  attr :action, :any, required: true
  attr :trump, :integer, default: nil

  @doc "An action as it reads at the table, with red suits in red."
  def act(%{action: {:bid, _, {0, _}}} = assigns), do: ~H"Pass"

  def act(%{action: {:bid, _, {v, s}}} = assigns) do
    assigns = assign(assigns, v: v, s: s)
    ~H"{@v} <.suit suit={@s} />"
  end

  def act(%{action: {:play, _, card}} = assigns) do
    assigns = assign(assigns, :card, card)
    ~H"<.ctext id={@card} />"
  end

  def act(%{action: {:keep, _, []}} = assigns), do: ~H"nothing"

  def act(%{action: {:keep, _, kept}} = assigns) do
    assigns = assign(assigns, :cards, Cards.sort_for_display(kept, assigns.trump))
    ~H"<.ctext :for={c <- @cards} id={c} />"
  end

  def act(assigns), do: ~H""

  ## The table

  attr :state, :map, required: true
  attr :can_peek, :boolean, default: false
  attr :peek, :integer, default: nil
  attr :show_suits, :boolean, default: false

  # The other seats in one row that holds its place for the whole hand, as
  # at the live table: left to right as they sit, each with their bid, then
  # how many they kept, then the star on the high trump. While analysing, a
  # tap on a seat puts its hand in the hand panel.
  defp seat_row(assigns) do
    s = assigns.state
    winner = trick_winner(s)
    high = s.phase == :playing && high_trump(s)

    seats =
      for p <- 1..(s.variant.n - 1)//1,
          do: %{
            seat: p,
            name: seat_name(s.variant, p),
            bidder: s.phase != :bidding and s.bidder == p,
            status:
              seat_status(s, p, high) |> veil_status(assigns.show_suits or p == assigns.peek),
            on_turn: p in Engine.to_act(s) and winner == nil
          }

    assigns = assign(assigns, seats: seats, winner: winner, n: s.variant.n)

    ~H"""
    <div id="seat-row" class={["seat-row", "seats-#{@n}"]} aria-label="Players">
      <%= for seat <- @seats do %>
        <button
          :if={@can_peek}
          type="button"
          id={"seat-chip-#{seat.seat}"}
          class={seat_class(seat, @winner, @peek)}
          phx-click="peek"
          phx-value-seat={seat.seat}
          aria-pressed={to_string(seat.seat == @peek)}
        >
          <.seat_chip_body seat={seat} />
        </button>
        <div :if={!@can_peek} id={"seat-chip-#{seat.seat}"} class={seat_class(seat, @winner, nil)}>
          <.seat_chip_body seat={seat} />
        </div>
      <% end %>
    </div>
    """
  end

  defp seat_class(seat, winner, peek),
    do: [
      "seat-chip",
      "seat-#{seat.seat}",
      seat.on_turn && "seat-on-turn",
      seat.seat == winner && "trick-winner",
      seat.seat == peek && "seat-peek"
    ]

  attr :seat, :map, required: true

  defp seat_chip_body(assigns) do
    ~H"""
    <span class="seat-name">
      <span class="seat-name-text" title={@seat.name}>{@seat.name}</span>
      <span :if={@seat.bidder} class="seat-tag">· bidder</span>
    </span>
    <span class="seat-line"><.seat_status_line status={@seat.status} /></span>
    """
  end

  # Another seat's bid shows its number only (see `veil/1`).
  defp veil_status(status, true), do: status

  defp veil_status(status, false),
    do:
      Enum.map(status, fn
        {:bid, v, _suit, high} -> {:bid, v, nil, high}
        part -> part
      end)

  defp trick_winner(%{phase: :playing, trick: [], last_trick: {_, winner}}), do: winner
  defp trick_winner(_), do: nil

  attr :status, :list, required: true

  defp seat_status_line(assigns) do
    ~H"""
    <span class="seat-status">
      <%= for {part, at} <- Enum.with_index(@status) do %>
        <span :if={at > 0} class="seat-sep" aria-hidden="true">·</span>
        <%= case part do %>
          <% {:bid, bid, suit, high} -> %>
            <span class={["seat-bid", !high && "outbid"]}>{bid} <.suit suit={suit} /></span>
          <% :pass -> %>
            <span class="seat-pass">Pass</span>
          <% :dealer -> %>
            <span class="seat-note">Dealer</span>
          <% :bagged -> %>
            <span class="seat-note">Bagged</span>
          <% :high -> %>
            <span class="seat-high">
              <span aria-hidden="true">★<span class="seat-high-word"> High</span></span>
              <span class="sr-only">High card</span>
            </span>
          <% {:kept, kept} -> %>
            <span class="seat-kept">Kept {kept}</span>
          <% :waiting -> %>
            <span class="seat-waiting" aria-label="Not yet">–</span>
        <% end %>
      <% end %>
    </span>
    """
  end

  # What sits under a seat's name, as at the live table: while bidding their
  # bid or pass, Dealer (Bagged once the others have passed); through the
  # keep how many they kept; in the tricks the star on the high trump.
  defp seat_status(%{phase: :bidding} = s, p, _high) do
    case Map.get(s.bids, p) do
      {0, _} -> [:pass]
      {v, suit} -> [{:bid, v, suit, s.high_seat == p}]
      nil when p == s.dealer -> if Engine.bagged?(s), do: [:bagged], else: [:dealer]
      nil -> [:waiting]
    end
  end

  defp seat_status(%{phase: :discard} = s, p, _high) do
    case Map.get(s.kept, p) do
      nil when p == s.bidder -> []
      nil -> [:waiting]
      kept -> [{:kept, length(kept)}]
    end
  end

  defp seat_status(%{phase: :playing}, p, {p, _card}), do: [:high]
  defp seat_status(_s, _p, _high), do: []

  attr :state, :map, required: true

  # Where the trick is played, as at the live table: with four seats your
  # partner's card at the top, yours below it, left and right between;
  # otherwise the others' cards in a row under their names and yours below.
  # The places are set out from the keep on; trump keeps a corner.
  defp trick_table(assigns) do
    s = assigns.state
    winner = trick_winner(s)

    cards =
      case {s.trick, s.last_trick} do
        {[], {cards, _}} when winner != nil -> cards
        {trick, _} -> trick
      end

    on_turn = Engine.to_act(s)

    seats =
      for p <- 0..(s.variant.n - 1) do
        %{
          seat: p,
          name: seat_name(s.variant, p),
          card: Enum.find_value(cards, fn {q, c} -> if q == p, do: c end),
          on_turn: s.phase == :playing and p in on_turn and winner == nil
        }
      end

    assigns = assign(assigns, seats: seats, winner: winner, n: s.variant.n)

    ~H"""
    <div
      id="table"
      class={["trick", "seats-#{@n}", @winner && "trick-done"]}
      aria-label="Current trick"
    >
      <div
        :for={seat <- @seats}
        id={"seat-#{seat.seat}"}
        class={[
          "trick-slot",
          "slot-#{seat.seat}",
          seat.on_turn && "seat-on-turn",
          seat.seat == @winner && "trick-winner"
        ]}
      >
        <%= if seat.card do %>
          <img
            class="card"
            src={image(seat.card)}
            alt={"#{seat.name} played the #{Cards.name(seat.card)}"}
            width="160"
            height="245"
          />
        <% else %>
          <div class="empty-card" aria-label={"#{seat.name} has not played"}></div>
        <% end %>
      </div>
      <.trump_chip suit={@state.trump} />
    </div>
    """
  end

  attr :suit, :integer, default: nil

  # Trump keeps a corner of the table from the keep to the last trick, in the
  # chip it was bid with, as at the live table.
  defp trump_chip(assigns) do
    assigns =
      assign(
        assigns,
        :name,
        assigns.suit && Enum.at(~w(hearts diamonds clubs spades), assigns.suit)
      )

    ~H"""
    <div :if={@suit} id="trump-chip" class={["trump-chip", @suit in [0, 1] && "red-suit"]}>
      <span class="trump-chip-suit" aria-hidden="true">{suit_symbol(@suit)}</span>
      <span class="trump-chip-label">Trump<span class="sr-only">{@name}</span></span>
    </div>
    """
  end

  ## Bidding

  defp bidding_panel(assigns) do
    s = assigns.state
    acting = hd(Engine.to_act(s))
    can = acting == assigns.turn_seat and (acting == 0 or assigns.control_all)
    legal = Engine.legal_bids(s)
    values = for {v, _} <- legal, v > 0, uniq: true, do: v
    bagged = Engine.bagged?(s)
    selected_bid = if bagged and can, do: "15", else: assigns.selected_bid

    assigns =
      assign(assigns,
        can: can,
        values: values,
        bagged: bagged,
        selected_bid: selected_bid,
        buttons: @suit_buttons,
        vals: bid_values(assigns, selected_bid, assigns.selected_suit)
      )

    ~H"""
    <div class="bidding-panel">
      <div class="bid-keys">
        <button
          type="button"
          id="pass-bid-button"
          class={["bid-key pass-key", @hints && "bid-hinted", @selected_suit == "pass" && "active"]}
          phx-click="set_bid_pass"
          aria-pressed={to_string(@selected_suit == "pass")}
          aria-label={"Pass#{pill_label(@vals, @vals && @vals.pass)}"}
          title={pill_title(@vals, @vals && @vals.pass, @state.variant)}
          disabled={not @can or @bagged}
        >
          Pass<.pill :if={@hints} vals={@vals} p={@vals && @vals.pass} /><span
            class="key-check"
            aria-hidden="true"
          >✓</span>
        </button>
        <div class="bid-numbers" role="group" aria-label="Bid amount">
          <button
            :for={bid <- [15, 20, 25, 30]}
            type="button"
            class={[
              "bid-key",
              @hints && "bid-hinted",
              @selected_bid == Integer.to_string(bid) && "active"
            ]}
            phx-click="set_bid_number"
            phx-value-bid-number={bid}
            aria-pressed={to_string(@selected_bid == Integer.to_string(bid))}
            aria-label={"#{bid}#{pill_label(@vals, @vals && @vals.numbers[bid])}"}
            title={pill_title(@vals, @vals && @vals.numbers[bid], @state.variant)}
            disabled={not @can or bid not in @values}
          >
            {bid}<.pill :if={@hints} vals={@vals} p={@vals && @vals.numbers[bid]} /><span
              class="key-check"
              aria-hidden="true"
            >✓</span>
          </button>
        </div>
        <div class="bid-suits" role="group" aria-label="Trump suit">
          <button
            :for={{{suit, symbol, color}, i} <- Enum.with_index(@buttons)}
            type="button"
            class={[
              "bid-key",
              @hints && "bid-hinted",
              color == "red" && "red-suit",
              @selected_suit == suit && "active"
            ]}
            phx-click="set_bid_suit"
            phx-value-bid-suit={suit}
            aria-label={"#{String.capitalize(suit)}#{pill_label(@vals, @vals && @vals.suits[i])}"}
            title={pill_title(@vals, @vals && @vals.suits[i], @state.variant)}
            aria-pressed={to_string(@selected_suit == suit)}
            disabled={not @can}
          >
            {symbol}<.pill :if={@hints} vals={@vals} p={@vals && @vals.suits[i]} /><span
              class="key-check"
              aria-hidden="true"
            >✓</span>
          </button>
        </div>
      </div>
    </div>
    """
  end

  ## The hand

  def hand_panel(assigns) do
    s = assigns.state
    seat = assigns.hand_seat
    acting = seat in Engine.to_act(s)
    decision = acting && Engine.decision(s, seat)
    locked = not (acting and assigns.hand_mine) or s.phase == :bidding
    cards = hand_cards(s, seat, decision, locked)
    badges = badges(assigns, s.phase)
    confirmed = s.phase == :discard and Map.has_key?(s.kept, seat)

    assigns =
      assign(assigns,
        cards: cards,
        locked: locked,
        badges: badges,
        confirmed: confirmed,
        # Your own line has no "not yet" dash: the turn line says it is on you.
        my_status: seat_status(s, seat, s.phase == :playing && high_trump(s)) -- [:waiting],
        can_bid: acting and s.phase == :bidding,
        bid_vals: bid_values(assigns, nil, nil),
        version: selection_version(assigns, s, seat)
      )

    ~H"""
    <section
      id="player-hand"
      class={["hand-panel", @hints && "hand-panel-hints"]}
      phx-hook="CardSelection"
      aria-label={
        if @hand_seat == 0, do: "Your hand", else: "#{seat_name(@state.variant, @hand_seat)}'s hand"
      }
      data-phase={phase_label(@state.phase)}
      data-locked={to_string(@locked)}
      data-auto-playing="false"
      data-confirmed={to_string(@confirmed)}
      data-selection-version={@version}
    >
      <p class="hand-seat">
        <span class="hand-seat-me">
          <span class="seat-name-text">{seat_name(@state.variant, @hand_seat)}</span>
          <span :if={@my_status != []} class="seat-sep" aria-hidden="true">·</span>
          <.seat_status_line status={@my_status} />
        </span>
        <button
          :if={@peek}
          id="peek-back"
          type="button"
          class="hand-peek-back"
          phx-click="peek"
          phx-value-seat="0"
        >Your hand</button>
      </p>
      <div
        class={["player-hand", if(length(@cards) > 5, do: "player-hand-eight", else: "hand-fan")]}
        data-count={length(@cards)}
      >
        <span :if={@cards == []} class="hand-placeholder" aria-hidden="true"></span>
        <button
          :for={card <- @cards}
          type="button"
          id={"card-button-#{card.value}"}
          class={[
            "card-button",
            @badges[card.id] && "has-badge",
            @badges[card.id] && @badges[card.id].best && "card-best"
          ]}
          data-card={card.value}
          aria-label={card.name <> badge_label(@badges[card.id])}
          title={badge_title(@badges[card.id], @state.variant)}
          aria-pressed="false"
          aria-disabled={to_string(not card.playable)}
          disabled={not card.playable}
        >
          <img
            id={"hand-card-#{card.value}"}
            src={image(card.id)}
            alt={card.name}
            class={["card", card.illegal && "grayed-out"]}
            data-card-value={card.value}
            draggable="false"
          />
          <span class="card-check" aria-hidden="true">✓</span>
          <span
            :if={@badges[card.id]}
            class={["card-value", @badges[card.id].best && "card-value-best"]}
            aria-hidden="true"
          >{@badges[card.id].text}</span>
        </button>
      </div>
      <.hand_action {assigns} />
    </section>
    """
  end

  # Cards picked are dropped when this changes. While you choose your keep the
  # others' keeps arrive, which must not drop them.
  defp selection_version(%{live: true}, %{phase: :discard} = s, seat),
    do: "h#{s.hand_no}|#{seat}|discard|#{Map.has_key?(s.kept, seat)}"

  defp selection_version(a, s, seat),
    do: "#{a.cursor}|#{length(a.actions)}|#{seat}|#{s.phase}"

  defp badge_title(%{text: "Keep"}, _v), do: "Best keep"

  defp badge_title(%{text: t, best: b}, v),
    do: "#{t}#{if b, do: " · best", else: ""} · #{points_meaning(v)}"

  defp badge_title(nil, _v), do: nil

  defp badge_label(nil), do: ""
  defp badge_label(%{text: text, best: best}), do: ", #{text}#{if best, do: ", best", else: ""}"

  defp hand_cards(s, seat, decision, locked) do
    legal =
      case decision do
        {:play, cards} -> cards
        _ -> nil
      end

    s.hands[seat]
    |> Cards.sort_for_display(s.trump)
    |> Enum.map(fn id ->
      ok = legal == nil or id in legal

      %{
        id: id,
        value: Cards.encode(id),
        name: Cards.name(id),
        playable: not locked and ok,
        illegal: legal != nil and not ok
      }
    end)
  end

  # Values on the cards: each legal card's points while playing, and the
  # best keep's cards while discarding.
  defp badges(
         %{show_options: true, options: [_ | _] = options, focus: focus, hand_seat: focus},
         :playing
       ) do
    best = hd(options).points

    Map.new(options, fn %{action: {:play, _, c}, points: p} ->
      {c, %{text: points(p), best: p == best}}
    end)
  end

  defp badges(
         %{
           show_options: true,
           options: [%{action: {:keep, _, kept}} | _],
           focus: focus,
           hand_seat: focus
         },
         :discard
       ) do
    Map.new(kept, &{&1, %{text: "Keep", best: true}})
  end

  defp badges(_assigns, _phase), do: %{}

  defp hand_action(assigns) do
    ~H"""
    <%= if @state.phase == :bidding do %>
      <p class="selection-summary" aria-live="polite">
        {@bid_error || bid_summary(@selected_bid, @selected_suit)}<.pill
          :if={!@bid_error and picked_points(@bid_vals, @options, @selected_bid, @selected_suit)}
          vals={@bid_vals}
          p={picked_points(@bid_vals, @options, @selected_bid, @selected_suit)}
        />
      </p>
      <div class={["hand-actions", @can_redeal && "with-redeal"]}>
        <button
          :if={@can_redeal}
          id="redeal-button"
          type="button"
          class="redeal-button redeal-side"
          phx-click="redeal"
        >
          <svg viewBox="0 0 24 24" aria-hidden="true">
            <path d="M20 12a8 8 0 1 1-2.34-5.66" />
            <path d="M20 4v5h-5" />
          </svg>
          <span>Redeal</span>
        </button>
        <button
          type="button"
          id="confirm-bid-button"
          class="blue-button hand-action"
          phx-click="confirm_bid"
          disabled={
            not @can_bid or not bid_ready?(@selected_bid, @selected_suit, Engine.bagged?(@state))
          }
        >{if @selected_suit == "pass", do: "Confirm Pass", else: "Confirm Bid"}</button>
      </div>
    <% else %>
      <p id="selection-summary" class="selection-summary" aria-live="polite"></p>
      <div class="hand-actions">
        <button
          :if={@state.phase == :discard}
          type="button"
          id="confirm-discard-button"
          class="blue-button hand-action"
          data-hand-action="confirm_discard"
          disabled
        >Choose cards to keep</button>
        <button
          :if={@state.phase == :playing}
          type="button"
          id="play-card-button"
          class="blue-button hand-action"
          data-hand-action="play-card"
          disabled
        >Play Card</button>
      </div>
    <% end %>
    """
  end

  defp bid_ready?(_bid, suit, true), do: suit not in [nil, "pass"]
  defp bid_ready?(nil, _suit, _), do: false
  defp bid_ready?(_bid, nil, _), do: false
  defp bid_ready?("0", suit, _), do: suit == "pass"
  defp bid_ready?(_bid, suit, _), do: suit != "pass"

  # The value of the bid picked so far, once both number and trump are in.
  defp picked_points(nil, _options, _bid, _suit), do: nil
  defp picked_points(vals, _options, "0", "pass"), do: vals.pass
  defp picked_points(_vals, _options, nil, _suit), do: nil
  defp picked_points(_vals, _options, _bid, nil), do: nil

  defp picked_points(_vals, options, bid, suit) do
    v = String.to_integer(bid)
    i = Enum.find_index(@suit_buttons, &(elem(&1, 0) == suit))
    Enum.find_value(options, fn %{action: {:bid, _, b}, points: p} -> b == {v, i} && p end)
  end

  defp bid_summary("0", "pass"), do: "Pass"
  defp bid_summary(nil, nil), do: ""

  defp bid_summary(nil, suit),
    do: "#{@symbols[Cards.suit_index(String.to_existing_atom(suit))]} · choose a bid"

  defp bid_summary(bid, nil), do: "#{bid} · choose trump"

  defp bid_summary(bid, suit),
    do: "Bid #{bid} #{@symbols[Cards.suit_index(String.to_existing_atom(suit))]}"

  ## Hand results

  attr :state, :map, required: true
  attr :settings, :map, required: true
  attr :live, :boolean, required: true

  defp results(assigns) do
    s = assigns.state
    v = s.variant
    r = s.result

    sides =
      for i <- 0..(Variant.sides(v) - 1),
          do: %{name: side_name(v, i), score: Enum.at(s.scores, i), change: Enum.at(r.change, i)}

    assigns = assign(assigns, v: v, r: r, sides: sides)

    ~H"""
    <div class="scoring-panel">
      <div class={["score-totals", "score-totals-#{length(@sides)}"]}>
        <div :for={side <- @sides}>
          <span>{side.name}</span>
          <strong>{minus(side.score)}</strong>
          <small class={[side.change < 0 && "negative"]}>{signed(side.change)}</small>
        </div>
      </div>
      <div :if={@live} class="final-actions">
        <button
          :if={@state.phase == :hand_over}
          id="next-hand-button"
          type="button"
          class="blue-button"
          phx-click="next_hand"
        >Next hand</button>
        <button
          :if={@state.phase == :game_over}
          id="rematch-button"
          type="button"
          class="blue-button"
          phx-click="rematch"
        >Play again</button>
        <button
          :if={@state.phase == :game_over}
          type="button"
          class="blue-button pass-button"
          phx-click="new_game"
        >New game</button>
      </div>
    </div>
    """
  end

  defp signed(0), do: "±0"
  defp signed(n) when n > 0, do: "+#{n}"
  defp signed(n), do: "−#{abs(n)}"
  defp minus(n) when n < 0, do: "−#{abs(n)}"
  defp minus(n), do: "#{n}"

  ## The panel: the best choices, the review once the game is over, the
  ## moves, and the controls to step through them. Everything else is in
  ## the menu.

  def rail(assigns) do
    tree = assigns.tree
    main = Tree.mainline(tree)
    here = Website45sV3Web.AnalysisLive.current(assigns)

    mine =
      for id <- main,
          j = assigns.judgments[id],
          match?({_, 0, _}, Tree.action(tree, id)),
          do: {id, j}

    assigns =
      assign(assigns,
        mine: mine,
        main: main,
        here: here,
        on_main: Tree.mainline?(tree, here)
      )

    ~H"""
    <aside class="board-rail" aria-label="Analysis">
      <.choices {assigns} />
      <.review
        :if={@finished and @mine != []}
        mine={@mine}
        main={@main}
        tree={@tree}
        here={@here}
        on_main={@on_main}
      />
      <.move_list {assigns} />
      <.fork {assigns} />
      <.hands_card :if={@reveal} state={@state} />
      <.nav_bar {assigns} />
      <.move_menu :if={@menu} menu={@menu} tree={@tree} setup={@setup} veil={veil(assigns)} />
    </aside>
    """
  end

  defp nav_bar(assigns) do
    ~H"""
    <div class="rail-nav-wrap">
      <div :if={not @on_main or not @live} class="rail-where">
        <span :if={not @live} class="rail-move-count">Move {@cursor} of {length(@actions)}</span>
        <button
          :if={not @on_main}
          type="button"
          class="rail-mainline"
          phx-click="back_to_game"
        >Back to game</button>
      </div>
      <div class="rail-nav" role="group" aria-label="Move through the game">
        <button
          :if={@settings.mode == :analysis}
          type="button"
          class="rail-nav-button"
          phx-click="takeback"
          aria-label="Take back"
          title="Take back"
          disabled={@actions == [] or not @live}
        ><.icon d="M9 7L4 12l5 5M4 12h11a5 5 0 0 1 0 10h-2" /></button>
        <button
          type="button"
          class="rail-nav-button"
          phx-click="nav"
          phx-value-to="start"
          aria-label="First move"
          disabled={@cursor == 0}
        ><.icon fill d="M6 5v14M18 6l-8 6 8 6z" /></button>
        <button
          type="button"
          class="rail-nav-button"
          phx-click="nav"
          phx-value-to="back"
          aria-label="Previous move"
          disabled={@cursor == 0}
        ><.icon fill d="M16 6l-8 6 8 6z" /></button>
        <button
          type="button"
          class="rail-nav-button"
          phx-click="nav"
          phx-value-to="forward"
          aria-label="Next move"
          disabled={@live}
        ><.icon fill d="M8 6l8 6-8 6z" /></button>
        <button
          type="button"
          class="rail-nav-button"
          phx-click="nav"
          phx-value-to="end"
          aria-label="Last move"
          disabled={@live}
        ><.icon fill d="M18 5v14M6 6l8 6-8 6z" /></button>
      </div>
    </div>
    """
  end

  # The top choices for the decision at hand, best first, and a note on
  # your last decision when it lost points.
  defp choices(assigns) do
    played = Enum.at(assigns.actions, assigns.cursor)
    played = if played == :next_hand, do: nil, else: played
    last = last_judgment(assigns)
    last = if last && last.class in [:inaccuracy, :mistake, :blunder], do: last

    options =
      if is_list(assigns.options) and assigns.show_options do
        top = Enum.take(assigns.options, 3)

        # When looking back, the move that was played stays in view.
        case played && Enum.find(Enum.drop(assigns.options, 3), &same_action?(&1.action, played)) do
          nil -> top
          opt -> top ++ [opt]
        end
      end

    over = assigns.state.phase in [:hand_over, :game_over]
    assigns = assign(assigns, played: played, last: last, top: options, over: over)

    ~H"""
    <section
      :if={not @over or @last != nil}
      class="rail-sec rail-choices"
      aria-label="Choices"
      aria-live="polite"
    >
      <%= cond do %>
        <% @over -> %>
        <% not @show_options -> %>
          <p class="rail-empty">{choices_empty_text(%{focus: @focus, state: @state})}</p>
        <% @options == :loading -> %>
          <p class="rail-empty">Thinking…</p>
        <% @options == [] -> %>
          <p class="rail-empty">No hints for {Variant.label(@state.variant)}</p>
        <% true -> %>
          <ol class="option-list">
            <li :for={opt <- @top}>
              <% i = Enum.find_index(@options, &(&1 == opt)) %>
              <button
                type="button"
                class={[
                  "option-row",
                  i == 0 && "option-best",
                  @played && same_action?(opt.action, @played) && "option-played"
                ]}
                phx-click="play_option"
                phx-value-i={i}
                aria-label={if i == 0, do: "Best", else: nil}
              >
                <span class="option-label"><.act action={opt.action} trump={@state.trump} /></span>
                <span :if={@played && same_action?(opt.action, @played)} class="option-tag">played</span>
                <span class="pts">{points(opt.points)}</span>
              </button>
            </li>
          </ol>
      <% end %>
      <p :if={@last} class={["rail-comment", "judge-#{@last.class}"]}>
        <span class="rail-comment-move">
          <.act action={@last.chosen.action} trump={@state.trump} /><span class="move-glyph">{glyph(
            @last.class
          )}</span>
        </span>
        <span class="pts">{loss_text(@last)}</span>
        <span class="rail-comment-best">best <.act action={@last.best.action} trump={@state.trump} /></span>
      </p>
    </section>
    """
  end

  defp choices_empty_text(%{focus: nil}), do: ""
  defp choices_empty_text(a), do: "#{seat_name(a.state.variant, a.focus)} to move"

  attr :mine, :list, required: true
  attr :main, :list, required: true
  attr :tree, :any, required: true
  attr :here, :integer, required: true
  attr :on_main, :boolean, required: true

  # After the game: your accuracy, the count of each kind of slip (a tap goes
  # to the next one), and the graph.
  defp review(assigns) do
    judged = Enum.map(assigns.mine, &elem(&1, 1))
    counts = Enum.frequencies_by(judged, & &1.class)
    assigns = assign(assigns, accuracy: Advisor.accuracy(judged), counts: counts)

    ~H"""
    <section class="rail-sec rail-review" aria-label="Your play">
      <div class="review-line">
        <strong class="review-accuracy">{@accuracy}%</strong>
        <span class="review-unit">accuracy</span>
        <button
          :for={class <- [:inaccuracy, :mistake, :blunder]}
          type="button"
          class={["review-count", "judge-#{class}"]}
          title={class_name(class)}
          aria-label={"#{Map.get(@counts, class, 0)} #{class_name(class)}"}
          disabled={Map.get(@counts, class, 0) == 0}
          phx-click="next_judged"
          phx-value-class={class}
        ><span class="move-glyph">{glyph(class)}</span>{Map.get(@counts, class, 0)}</button>
      </div>
      <.graph mine={@mine} main={@main} tree={@tree} here={@here} on_main={@on_main} />
    </section>
    """
  end

  defp same_action?({:keep, s, a}, {:keep, s, b}), do: Enum.sort(a) == Enum.sort(b)
  defp same_action?(a, b), do: a == b

  ## The graph: your expected points after each decision, mistakes marked

  attr :mine, :list, required: true
  attr :main, :list, required: true
  attr :tree, :any, required: true
  attr :here, :integer, required: true
  attr :on_main, :boolean, required: true

  defp graph(assigns) do
    %{mine: mine, main: main, tree: tree, here: here} = assigns
    hands = hand_numbers(tree, main)
    place = main |> Enum.with_index() |> Map.new()
    n = length(mine)
    w = 360
    h = 132
    mid = h / 2
    scale = (h / 2 - 8) / 30
    x = fn k -> if n <= 1, do: w / 2, else: 10 + k * (w - 20) / (n - 1) end
    y = fn p -> mid - max(min(p, 30), -30) * scale end

    pts =
      mine
      |> Enum.with_index()
      |> Enum.map(fn {{id, j}, k} ->
        %{
          id: id,
          before: Tree.parent(tree, id),
          at: Map.get(place, Tree.parent(tree, id), -1),
          x: x.(k),
          y: y.(j.chosen.points),
          j: j,
          hand: hands[id]
        }
      end)

    seps =
      pts
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [a, b] -> a.hand != b.hand end)
      |> Enum.map(fn [a, b] -> %{x: (a.x + b.x) / 2, hand: b.hand} end)

    line = Enum.map_join(pts, " ", &"#{fmt(&1.x)},#{fmt(&1.y)}")

    area =
      if pts == [],
        do: "",
        else: "#{fmt(hd(pts).x)},#{mid} #{line} #{fmt(List.last(pts).x)},#{mid}"

    # The board's place in the game as played (off it, where its line left);
    # a point is the decision it marks, so it is current from the position
    # before it.
    from =
      Enum.find(Enum.reverse([Tree.root() | Tree.path(tree, here)]), &Map.has_key?(place, &1))

    at = Map.get(place, from, -1)
    current = pts |> Enum.filter(&(&1.at <= at)) |> List.last()

    assigns =
      assign(assigns,
        w: w,
        h: h,
        mid: mid,
        pts: pts,
        seps: seps,
        line: line,
        area: area,
        current: current
      )

    ~H"""
    <svg
      :if={@pts != []}
      class="eval-graph"
      viewBox={"0 0 #{@w} #{@h}"}
      role="img"
      aria-label="Expected points after each of your decisions"
    >
      <defs>
        <clipPath id="graph-above"><rect x="0" y="0" width={@w} height={@mid} /></clipPath>
        <clipPath id="graph-below"><rect x="0" y={@mid} width={@w} height={@mid} /></clipPath>
      </defs>
      <polygon points={@area} class="graph-area graph-up" clip-path="url(#graph-above)" />
      <polygon points={@area} class="graph-area graph-down" clip-path="url(#graph-below)" />
      <line x1="0" x2={@w} y1={@mid} y2={@mid} class="graph-zero" />
      <text x="3" y="10" class="graph-label">+30</text>
      <text x="3" y={@h - 3} class="graph-label">−30</text>
      <g :for={sep <- @seps}>
        <line x1={fmt(sep.x)} x2={fmt(sep.x)} y1="0" y2={@h} class="graph-sep" />
        <text
          :if={length(@seps) <= 8 or rem(sep.hand, div(length(@seps) + 7, 8)) == 0}
          x={fmt(sep.x + 3)}
          y="11"
          class="graph-label"
        >
          H{sep.hand}
        </text>
      </g>
      <polyline points={@line} class="graph-line" />
      <line
        :if={@current}
        x1={fmt(@current.x)}
        x2={fmt(@current.x)}
        y1="0"
        y2={@h}
        class={["graph-cursor", not @on_main && "graph-cursor-off"]}
      />
      <g :for={p <- @pts}>
        <circle
          :if={p.j.class in [:inaccuracy, :mistake, :blunder]}
          cx={fmt(p.x)}
          cy={fmt(p.y)}
          r="4"
          class={"graph-dot judge-#{p.j.class}"}
        />
        <rect
          x={fmt(p.x - 6)}
          y="0"
          width="12"
          height={@h}
          class="graph-hit"
          phx-click="node"
          phx-value-id={p.before}
        >
          <title>Hand {p.hand}: {class_name(p.j.class)} {points(p.j.chosen.points)}</title>
        </rect>
      </g>
    </svg>
    """
  end

  defp fmt(x), do: :erlang.float_to_binary(x / 1, decimals: 1)

  # The hand each move of the line belongs to, by id.
  defp hand_numbers(tree, line) do
    {nums, _} =
      Enum.map_reduce(line, 1, fn id, h ->
        if Tree.action(tree, id) == :next_hand, do: {{id, h}, h + 1}, else: {{id, h}, h}
      end)

    Map.new(nums)
  end

  ## Bid suits: at the table only the number is said. You know your own
  ## suit, and the winner's once the bidding is over (it is trump); the
  ## others' show with every hand shown, moving for every seat, or once the
  ## game is over.

  defp veil(a) do
    %{
      show: a.reveal or a.control_all or a.finished,
      won: winning_bids(a.tree, Tree.root(), Engine.new(a.setup), %{}, MapSet.new())
    }
  end

  # The moves of the tree that won their bidding.
  defp winning_bids(tree, id, state, bids, acc) do
    Enum.reduce(Tree.children(tree, id), acc, fn kid, acc ->
      action = Tree.action(tree, kid)
      {:ok, next} = Engine.apply_action(state, action)

      bids =
        case action do
          {:bid, seat, _} -> Map.put(bids, seat, kid)
          :next_hand -> %{}
          _ -> bids
        end

      acc =
        if state.phase == :bidding and next.phase != :bidding,
          do: MapSet.put(acc, bids[next.bidder]),
          else: acc

      winning_bids(tree, kid, next, bids, acc)
    end)
  end

  defp veiled({:bid, seat, {value, _suit}} = action, id, veil) when seat != 0 and value > 0 do
    if veil.show or MapSet.member?(veil.won, id), do: action, else: {:bid, seat, {value, nil}}
  end

  defp veiled(action, _id, _veil), do: action

  defp cell_label(%{hidden: true} = m, _veil), do: m.label

  defp cell_label(%{action: {:bid, _, _} = a} = m, veil),
    do: action_label(veiled(a, m.id, veil), nil)

  defp cell_label(m, _veil), do: m.label

  ## The move list: the game as played in one column per seat, one row for
  ## the bids, one for the keeps and one per trick, a block per hand. Under a
  ## row, what was played instead of its moves: the variations, inline, and
  ## for your slips the move that was best.

  defp move_list(assigns) do
    v = assigns.setup.variant
    hands = group_moves(assigns.setup, assigns.tree, assigns.main, assigns.judgments)

    assigns =
      assign(assigns, hands: hands, v: v, seats: Enum.to_list(0..(v.n - 1)), veil: veil(assigns))

    ~H"""
    <section class="rail-sec rail-moves" aria-label="Moves">
      <div class="move-list" id="move-list" phx-hook="MoveTree">
        <table class={["move-grid", "move-grid-#{@v.n}"]}>
          <thead>
            <tr>
              <th scope="col"><span class="sr-only">Hand</span></th>
              <th :for={p <- @seats} scope="col">{short_name(@v, p)}</th>
            </tr>
          </thead>
          <tbody :for={hand <- @hands}>
            <tr :if={length(@hands) > 1 or hand.no > 1} class="move-hand">
              <th colspan={@v.n + 1} scope="rowgroup">Hand {hand.no}</th>
            </tr>
            <%= for row <- hand.rows do %>
              <tr>
                <th scope="row" class="move-row-label">{row.label}</th>
                <td :for={p <- @seats}>
                  <button
                    :if={m = row.cells[p]}
                    type="button"
                    class={[
                      "move-cell",
                      m.id == @here && "move-current",
                      m.winner && "move-winner",
                      @judgments[m.id] && "judge-#{@judgments[m.id].class}"
                    ]}
                    data-node={m.id}
                    phx-click="node"
                    phx-value-id={m.id}
                    aria-label={"#{seat_name(@v, m.seat)}: #{cell_label(m, @veil)}"}
                  >
                    <%= if m.hidden do %>
                      <span class="move-count">{m.label}</span>
                    <% else %>
                      <.act action={veiled(m.action, m.id, @veil)} trump={m.trump} />
                    <% end %>
                    <span
                      :if={@judgments[m.id] && glyph(@judgments[m.id].class)}
                      class="move-glyph"
                    >{glyph(@judgments[m.id].class)}</span>
                  </button>
                </td>
              </tr>
              <tr :for={b <- row.interrupts} class="move-interrupt">
                <td colspan={@v.n + 1}>
                  <p :if={b.comment} class={["move-comment", "judge-#{b.comment.class}"]}>
                    {class_name(b.comment.class)}.
                    <button
                      type="button"
                      class="move-best"
                      phx-click="try_best"
                      phx-value-id={b.id}
                    ><.act action={b.comment.best.action} trump={b.trump} /></button>
                    was best <span class="pts">{loss_text(b.comment)}</span>
                  </p>
                  <div :if={b.lines != []} class="move-lines">
                    <div :for={items <- b.lines} class="move-line">
                      <.inline_moves items={items} here={@here} judgments={@judgments} veil={@veil} />
                    </div>
                  </div>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
        <p :if={@hands == []} class="rail-empty">No moves yet</p>
      </div>
    </section>
    """
  end

  attr :items, :list, required: true
  attr :here, :integer, required: true
  attr :judgments, :map, required: true
  attr :veil, :map, required: true

  # A variation in a line of text: trick numbers, a seat letter before each
  # move, and its own variations in brackets.
  defp inline_moves(assigns) do
    ~H"""
    <%= for item <- @items do %>
      <%= case item do %>
        <% {:vars, items} -> %>
          <span class="move-paren"><.inline_moves
            items={items}
            here={@here}
            judgments={@judgments}
            veil={@veil}
          /></span>
        <% m -> %>
          <span :if={m.index} class="move-index">{m.index}</span>
          <button
            type="button"
            class={[
              "move-inline",
              m.id == @here && "move-current",
              @judgments[m.id] && "judge-#{@judgments[m.id].class}"
            ]}
            data-node={m.id}
            phx-click="node"
            phx-value-id={m.id}
          >
            <%= cond do %>
              <% m.action == :next_hand -> %>
                <span class="move-hand-mark">Hand {m.hand}</span>
              <% m.hidden -> %>
                <span class="move-seat">{m.tag}</span><span class="move-count">{m.label}</span>
              <% true -> %>
                <span class="move-seat">{m.tag}</span><.act
                  action={veiled(m.action, m.id, @veil)}
                  trump={m.trump}
                />
            <% end %>
            <span
              :if={@judgments[m.id] && glyph(@judgments[m.id].class)}
              class="move-glyph"
            >{glyph(@judgments[m.id].class)}</span>
          </button>
      <% end %>
    <% end %>
    """
  end

  defp group_moves(setup, tree, main, judgments) do
    state = Engine.new(setup)

    {hands, _state, current} =
      Enum.reduce(main, {[], state, new_hand(state)}, fn id, {hands, state, cur} ->
        action = Tree.action(tree, id)
        {:ok, next} = Engine.apply_action(state, action)

        if action == :next_hand do
          {[cur | hands], next, new_hand(next)}
        else
          cur = add_action(cur, action, id, state, next)
          {hands, next, add_interrupt(cur, tree, id, state, judgments)}
        end
      end)

    Enum.reverse([current | hands]) |> Enum.reject(&(&1.rows == []))
  end

  # What goes under the row of mainline move `id`: the other moves from the
  # same position as lines, and the best move when yours was a slip.
  defp add_interrupt(%{rows: rows} = hand, tree, id, state, judgments) do
    [_main | alts] = Tree.children(tree, Tree.parent(tree, id))
    j = judgments[id]
    comment = if j && j.class in [:inaccuracy, :mistake, :blunder] && j.best, do: j

    if alts == [] and comment == nil do
      hand
    else
      lines = Enum.map(alts, &line_items(tree, &1, state, true))
      b = %{id: id, comment: comment, lines: lines, trump: state.trump}
      rows = List.update_at(rows, -1, &%{&1 | interrupts: &1.interrupts ++ [b]})
      %{hand | rows: rows}
    end
  end

  # The moves of a line from `id` (played at `state`), with the variations
  # of its moves in brackets after them.
  defp line_items(tree, id, state, first) do
    action = Tree.action(tree, id)
    {:ok, next} = Engine.apply_action(state, action)
    item = inline_item(id, action, state, first)

    case Tree.children(tree, id) do
      [] ->
        [item]

      [main | alts] ->
        [main_item | main_rest] = line_items(tree, main, next, false)
        vars = Enum.map(alts, &{:vars, line_items(tree, &1, next, true)})
        [item, main_item | vars] ++ main_rest
    end
  end

  defp inline_item(id, :next_hand, state, _first),
    do: %{id: id, action: :next_hand, hand: state.hand_no + 1, index: nil, hidden: false}

  defp inline_item(id, {_, seat, _} = action, state, first) do
    v = state.variant
    hidden = match?({:keep, s, _} when s != 0, action)

    %{
      id: id,
      action: action,
      seat: seat,
      tag: seat_tag(v, seat),
      trump: state.trump,
      hidden: hidden,
      label: if(hidden, do: "#{length(elem(action, 2))}", else: action_label(action, state)),
      index: inline_index(state, first)
    }
  end

  # The mark before a move that starts a line, the bidding, the keeps or a
  # trick: "Bid", "Keep", "3." (or "3…" partway through trick 3).
  defp inline_index(%{phase: :bidding} = s, first),
    do: if(first or s.bid_turn == 0, do: "Bid")

  defp inline_index(%{phase: :discard} = s, first),
    do: if(first or map_size(s.kept) == 0, do: "Keep")

  defp inline_index(%{phase: :playing} = s, first) do
    n = s.variant.n
    played = length(s.hist)
    trick = div(played, n) + 1

    cond do
      rem(played, n) == 0 -> "#{trick}."
      first -> "#{trick}…"
      true -> nil
    end
  end

  defp inline_index(_s, _first), do: nil

  # One letter for a seat in a line of moves.
  def seat_tag(%Variant{teams: true}, seat), do: Enum.at(~w(Y L P R), seat)
  def seat_tag(_v, 0), do: "Y"
  def seat_tag(_v, seat), do: "B#{seat}"

  defp add_action(cur, {:bid, seat, bid}, id, _state, _next),
    do: add_move(cur, "Bid", move(id, seat, {:bid, seat, bid}, bid_label(bid), nil))

  defp add_action(cur, {:keep, seat, kept} = action, id, state, _next) do
    m = move(id, seat, action, action_label(action, state), state.trump)
    m = if seat == 0, do: m, else: %{m | hidden: true, label: "#{length(kept)}"}
    add_move(cur, "Keep", m)
  end

  defp add_action(cur, {:play, seat, card}, id, state, next) do
    row = "#{div(length(state.hist), state.variant.n) + 1}"
    cur = add_move(cur, row, move(id, seat, {:play, seat, card}, card_text(card), state.trump))

    case next do
      %{trick: [], last_trick: {_, winner}} -> mark_winner(cur, row, winner)
      _ -> cur
    end
  end

  defp move(id, seat, action, label, trump),
    do: %{
      id: id,
      seat: seat,
      action: action,
      label: label,
      trump: trump,
      winner: false,
      hidden: false
    }

  defp new_hand(state), do: %{no: state.hand_no, rows: []}

  # A row holds one move per seat; a seat moving again starts a new row.
  defp add_move(%{rows: rows} = hand, label, move) do
    rows =
      case List.last(rows) do
        %{label: ^label, cells: cells} = row when not is_map_key(cells, move.seat) ->
          List.replace_at(rows, -1, %{row | cells: Map.put(cells, move.seat, move)})

        _ ->
          rows ++ [%{label: label, cells: %{move.seat => move}, interrupts: []}]
      end

    %{hand | rows: rows}
  end

  defp mark_winner(hand, label, winner) do
    rows =
      Enum.map(hand.rows, fn
        %{label: ^label, cells: cells} = row ->
          %{row | cells: Map.new(cells, fn {p, m} -> {p, %{m | winner: p == winner}} end)}

        row ->
          row
      end)

    %{hand | rows: rows}
  end

  ## Choosing among the lines that go on from the board's position

  defp fork(assigns) do
    kids = Tree.children(assigns.tree, assigns.here)
    next = Enum.at(assigns.line, assigns.cursor)

    items =
      for id <- kids do
        action = Tree.action(assigns.tree, id)
        hidden = match?({:keep, s, _} when s != 0, action)
        %{id: id, action: action, hidden: hidden, selected: id == next}
      end

    assigns = assign(assigns, items: items, veil: veil(assigns))

    ~H"""
    <div :if={length(@items) > 1} class="move-fork" role="group" aria-label="Lines from here">
      <button
        :for={f <- @items}
        type="button"
        class={["fork-move", f.selected && "fork-selected"]}
        aria-pressed={to_string(f.selected)}
        phx-click="node"
        phx-value-id={f.id}
      >
        <%= cond do %>
          <% f.action == :next_hand -> %>
            Next hand
          <% f.hidden -> %>
            <span class="move-seat">{seat_tag(@setup.variant, elem(f.action, 1))}</span>keep {length(
              elem(f.action, 2)
            )}
          <% true -> %>
            <span class="move-seat">{seat_tag(@setup.variant, elem(f.action, 1))}</span><.act
              action={veiled(f.action, f.id, @veil)}
              trump={@state.trump}
            />
        <% end %>
      </button>
    </div>
    """
  end

  ## The move menu: right-click or long-press on a move

  attr :menu, :map, required: true
  attr :tree, :any, required: true
  attr :setup, :any, required: true
  attr :veil, :map, required: true

  defp move_menu(assigns) do
    %{tree: tree, menu: %{id: id}} = assigns
    parent = Tree.parent(tree, id)
    first = hd(Tree.children(tree, parent)) == id
    on_main = Tree.mainline?(tree, id)
    # "Promote" moves the line up at the nearest place it is not first.
    promotable = not on_main

    assigns =
      assign(assigns,
        on_main: on_main,
        promotable: promotable and not (first and Tree.mainline?(tree, parent)),
        label: menu_label(tree, id, assigns.setup, assigns.veil)
      )

    ~H"""
    <div
      id="move-menu"
      class="move-menu"
      role="menu"
      style={"left: #{@menu.x}px; top: #{@menu.y}px"}
      phx-hook="KeepInView"
      phx-click-away="menu_close"
    >
      <p class="move-menu-title">{@label}</p>
      <button :if={@promotable} type="button" role="menuitem" phx-click="menu_promote">
        Promote variation
      </button>
      <button :if={not @on_main} type="button" role="menuitem" phx-click="menu_mainline">
        Make mainline
      </button>
      <button type="button" role="menuitem" class="move-menu-delete" phx-click="menu_delete">
        Delete from here
      </button>
    </div>
    """
  end

  defp menu_label(tree, id, setup, veil) do
    actions = Tree.actions(tree, id)
    {:ok, state} = Engine.replay(setup, Enum.drop(actions, -1))

    case List.last(actions) do
      :next_hand ->
        "Hand #{state.hand_no + 1}"

      {_, seat, _} = action ->
        hidden = match?({:keep, s, _} when s != 0, action)

        label =
          if hidden,
            do: "keep #{length(elem(action, 2))}",
            else: action_label(veiled(action, id, veil), state)

        "#{seat_name(setup.variant, seat)} #{label}"
    end
  end

  attr :state, :map, required: true

  defp hands_card(assigns) do
    s = assigns.state

    seats =
      for p <- 0..(s.variant.n - 1), do: {p, Cards.sort_for_display(s.hands[p] || [], s.trump)}

    kitty = if s.phase == :bidding, do: Enum.slice(s.deck, 5 * s.variant.n, 3), else: []
    assigns = assign(assigns, seats: seats, kitty: kitty)

    ~H"""
    <section class="rail-sec" aria-label="All hands">
      <dl class="hands-list">
        <div :for={{p, cards} <- @seats}>
          <dt>{seat_name(@state.variant, p)}</dt>
          <dd><.ctext :for={c <- cards} id={c} /></dd>
        </div>
        <div :if={@kitty != []}>
          <dt>Kitty</dt>
          <dd><.ctext :for={c <- @kitty} id={c} /></dd>
        </div>
      </dl>
    </section>
    """
  end

  ## Dialogs: menu, scores, rules, deal editor

  def dialogs(assigns) do
    ~H"""
    <dialog
      :if={@dialog}
      id="game-dialog"
      class="score-overlay"
      phx-hook="GameDialog"
      phx-mounted={JS.ignore_attributes(["open"])}
      aria-labelledby="game-dialog-title"
      role="dialog"
    >
      <div class="dialog-backdrop" phx-click="close_dialog" aria-hidden="true"></div>
      <section class={["game-dialog-panel", @dialog == :editor && "editor-panel"]}>
        <header class="dialog-header">
          <h2 id="game-dialog-title">{dialog_title(@dialog)}</h2>
          <button id="close-score-overlay" type="button" class="score-button" phx-click="close_dialog">Close</button>
        </header>
        <div class="dialog-body">
          <%= case @dialog do %>
            <% :menu -> %>
              <.menu {assigns} />
            <% :scores -> %>
              <.score_table state={@state} />
            <% :rules -> %>
              <.rules variant={@setup.variant} />
            <% :editor -> %>
              <.editor editor={@editor} />
          <% end %>
        </div>
      </section>
    </dialog>
    """
  end

  defp dialog_title(:menu), do: "Menu"
  defp dialog_title(:scores), do: "Scores"
  defp dialog_title(:rules), do: "Quick rules"
  defp dialog_title(:editor), do: "Set up a deal"

  defp menu(assigns) do
    ~H"""
    <div class="menu-list">
      <p class="menu-variant">
        {Variant.label(@setup.variant)} · {if @settings.mode == :play, do: "Play", else: "Analysis"}
      </p>
      <div class="menu-actions">
        <button type="button" class="blue-button" phx-click="new_game">New game</button>
        <button type="button" class="blue-button pass-button" phx-click="rematch">New deal</button>
        <button
          type="button"
          id="edit-deal-button"
          class="blue-button pass-button"
          phx-click="edit_deal"
        >Edit deal</button>
        <button type="button" class="blue-button pass-button" id="copy-link" phx-hook="CopyPageLink">Copy link</button>
      </div>
      <p :if={@link_cut} class="menu-variant">The link holds this line only.</p>
      <div :if={@settings.mode == :analysis} class="menu-group">
        <label class="rail-toggle">
          <input type="checkbox" checked={@reveal} phx-click="toggle" phx-value-what="reveal" />
          <span>Show all hands</span>
        </label>
        <label class="rail-toggle">
          <input
            type="checkbox"
            checked={@control_all}
            phx-click="toggle"
            phx-value-what="control_all"
          />
          <span>Move for every seat</span>
        </label>
      </div>
      <button
        :if={@settings.mode == :play and @state.phase != :game_over}
        type="button"
        class="blue-button pass-button"
        phx-click="show_hints"
      >Turn on hints</button>
      <div class="menu-links">
        <button type="button" class="menu-link" phx-click="dialog" phx-value-open="rules">Quick rules</button>
        <a href="/" class="menu-link">Forty Fives home</a>
      </div>
    </div>
    """
  end

  attr :state, :map, required: true

  defp score_table(assigns) do
    v = assigns.state.variant
    sides = Variant.sides(v)
    assigns = assign(assigns, v: v, sides: sides, history: Enum.reverse(assigns.state.history))

    ~H"""
    <div class="scoring-panel">
      <div class="score-history" tabindex="0" aria-label="Score history, latest hand first">
        <table>
          <thead>
            <tr>
              <th scope="col">Hand</th>
              <th :for={i <- 0..(@sides - 1)} scope="col">{side_name(@v, i)}</th>
            </tr>
          </thead>
          <tbody>
            <tr>
              <th scope="row">Now</th>
              <td :for={sc <- @state.scores}><span class="score-total">{minus(sc)}</span></td>
            </tr>
            <tr :for={r <- @history}>
              <th scope="row">{r.hand}</th>
              <td :for={i <- 0..(@sides - 1)}>
                <span class="score-total">{minus(Enum.at(r.scores, i))}</span>
                <span class={["score-change", Enum.at(r.change, i) < 0 && "negative"]}>{signed(
                  Enum.at(r.change, i)
                )}</span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :variant, :map, required: true

  defp rules(assigns) do
    ~H"""
    <RulesComponents.quick_rules teams={@variant.teams} min_keep={@variant.min_keep}>
      <:lead>
        <p :if={not @variant.teams}><strong>Cutthroat</strong> {Variant.summary(@variant)}</p>
      </:lead>
      <p>
        <strong>Hints</strong>
        Points are what the trained bot expects for the hand: {if @variant.teams,
          do: "your team's score change minus theirs",
          else: "your score change minus the average of the others'"}. ?! inaccuracy (1.5+ points lost), ? mistake (4+), ?? blunder (8+).
      </p>
    </RulesComponents.quick_rules>
    """
  end

  ## The deal editor

  attr :editor, :map, required: true

  def editor(assigns) do
    e = assigns.editor
    n = e.variant.n
    owner = for {place, cards} <- e.places, c <- cards, into: %{}, do: {c, place}
    targets = Enum.map(0..(n - 1), &{&1, seat_name(e.variant, &1), 5}) ++ [{:kitty, "Kitty", 3}]
    assigns = assign(assigns, e: e, n: n, owner: owner, targets: targets)

    ~H"""
    <div class="editor">
      <p class="editor-help">
        Pick a seat, then tap its cards. Anything left empty is dealt at random.
      </p>
      <div class="editor-targets" role="tablist" aria-label="Whose cards">
        <button
          :for={{place, name, limit} <- @targets}
          type="button"
          role="tab"
          class={["editor-target", @e.target == place && "editor-target-on"]}
          aria-selected={to_string(@e.target == place)}
          phx-click="editor_target"
          phx-value-target={place}
        >
          <span>{name}</span>
          <span class="editor-count">{length(Map.get(@e.places, place, []))}/{limit}</span>
        </button>
      </div>
      <div class="editor-picked" aria-live="polite">
        <%= case Map.get(@e.places, @e.target, []) do %>
          <% [] -> %>
            <span class="hint-muted">No cards chosen · random</span>
          <% cards -> %>
            <.ctext :for={c <- cards} id={c} />
        <% end %>
      </div>
      <div class="editor-grid">
        <div
          :for={s <- 0..3}
          class="editor-suit"
          role="group"
          aria-label={Enum.at(~w(Hearts Diamonds Clubs Spades), s)}
        >
          <button
            :for={v <- [1, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2]}
            type="button"
            class={[
              "editor-card",
              s in [0, 1] && "suit-red",
              Map.has_key?(@owner, Cards.id(s, v)) && "editor-card-taken",
              @owner[Cards.id(s, v)] == @e.target && "editor-card-mine"
            ]}
            phx-click="editor_card"
            phx-value-card={Cards.id(s, v)}
            aria-pressed={to_string(@owner[Cards.id(s, v)] == @e.target)}
            aria-label={Cards.name(Cards.id(s, v)) <> owner_label(@owner[Cards.id(s, v)], @e.variant)}
          >
            {card_text(Cards.id(s, v))}
            <span
              :if={Map.has_key?(@owner, Cards.id(s, v)) and @owner[Cards.id(s, v)] != @e.target}
              class="editor-owner"
            >{owner_short(@owner[Cards.id(s, v)], @e.variant)}</span>
          </button>
        </div>
      </div>
      <form id="editor-form" class="editor-form" phx-change="editor_form" phx-submit="editor_apply">
        <label>
          <span>Dealer</span>
          <select name="editor[dealer]">
            <option :for={p <- 0..(@n - 1)} value={p} selected={p == @e.dealer}>
              {seat_name(@e.variant, p)}
            </option>
          </select>
        </label>
        <label :for={{sc, i} <- Enum.with_index(@e.scores)}>
          <span>{score_label(@e.variant, i)}</span>
          <input
            type="number"
            name={"editor[score_#{i}]"}
            value={sc}
            min="-995"
            max="995"
            step="5"
            inputmode="numeric"
          />
        </label>
        <div class="editor-buttons">
          <button type="button" class="blue-button pass-button" phx-click="editor_clear">Clear seat</button>
          <button type="button" class="blue-button pass-button" phx-click="editor_clear_all">Clear all</button>
          <button type="submit" class="blue-button editor-start">Deal and play</button>
        </div>
      </form>
    </div>
    """
  end

  defp score_label(%Variant{teams: true}, 0), do: "Your team's score"
  defp score_label(%Variant{teams: true}, 1), do: "Their score"
  defp score_label(_v, 0), do: "Your score"
  defp score_label(v, p), do: "#{seat_name(v, p)}'s score"

  defp owner_label(nil, _v), do: ""
  defp owner_label(:kitty, _v), do: ", in the kitty"
  defp owner_label(p, v), do: ", #{seat_name(v, p)}"

  defp owner_short(:kitty, _v), do: "K"
  defp owner_short(0, _v), do: "Y"
  defp owner_short(p, %{teams: true}), do: Enum.at(~w(Y L P R), p)
  defp owner_short(p, _v), do: Integer.to_string(p)

  ## Starting a game

  defp variant_name(%Variant{teams: true}), do: "Partners"
  defp variant_name(%Variant{n: n}), do: "Cutthroat #{n}"

  attr :legend, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :choices, :list, required: true

  # A row of radio choices that look like a segmented control.
  defp seg_group(assigns) do
    ~H"""
    <fieldset class="setup-group">
      <legend>{@legend}</legend>
      <div class="setup-segs">
        <label :for={{value, label} <- @choices} class={["seg-label", @value == value && "setup-on"]}>
          <input type="radio" name={@name} value={value} checked={@value == value} />
          <span>{label}</span>
        </label>
      </div>
    </fieldset>
    """
  end

  attr :form, :map, required: true
  attr :dialog, :atom, default: nil
  attr :editor, :map, default: nil

  def setup_screen(assigns) do
    assigns = assign(assigns, variants: Variant.all())

    ~H"""
    <div id="analysis" class="board board-setup-page">
      <div class="game board-setup">
        <header class="game-header">
          <a href="/" class="game-brand" aria-label="Forty Fives home">
            <img src={~p"/images/logo-mark.png"} alt="Forty Fives" width="44" height="40" />
          </a>
          <div class="game-score"><span class="setup-heading">Practice & analysis</span></div>
          <a href="/play" class="score-button setup-link">Play online</a>
        </header>
        <form id="setup-form" class="setup-form" phx-change="setup_change" phx-submit="start">
          <.seg_group
            legend="Game"
            name="game[variant]"
            value={@form["variant"]}
            choices={for v <- @variants, do: {v.id, variant_name(v)}}
          />
          <.seg_group
            legend="Mode"
            name="game[mode]"
            value={@form["mode"]}
            choices={[{"analysis", "Analysis"}, {"play", "Play"}]}
          />
          <.seg_group
            legend="First dealer"
            name="game[dealer]"
            value={@form["dealer"]}
            choices={[{"random", "Random"}, {"me", "You"}, {"left", "Left of you"}]}
          />
          <div class="setup-actions">
            <button type="submit" id="start-button" class="blue-button">Deal</button>
            <button
              type="button"
              id="setup-deal-button"
              class="setup-deal-link"
              phx-click={JS.push("setup_deal", value: %{"game" => @form})}
            >Set up a deal</button>
          </div>
        </form>
      </div>
    </div>
    <dialog
      :if={@dialog == :editor}
      id="game-dialog"
      class="score-overlay"
      phx-hook="GameDialog"
      phx-mounted={JS.ignore_attributes(["open"])}
      aria-labelledby="game-dialog-title"
      role="dialog"
    >
      <div class="dialog-backdrop" phx-click="close_dialog" aria-hidden="true"></div>
      <section class="game-dialog-panel editor-panel">
        <header class="dialog-header">
          <h2 id="game-dialog-title">Set up a deal</h2>
          <button id="close-score-overlay" type="button" class="score-button" phx-click="close_dialog">Close</button>
        </header>
        <div class="dialog-body"><.editor editor={@editor} /></div>
      </section>
    </dialog>
    """
  end
end
