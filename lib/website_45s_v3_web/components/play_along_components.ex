defmodule Website45sV3Web.PlayAlongComponents do
  @moduledoc """
  The play-along hand on the rules page, drawn as a small table: the four
  seats in a diamond with the reader's partner across, the reader's cards
  below, and the same two steps as the real table (tap, then confirm). A
  scene is a closed row under its section until the reader opens it. `PlayAlong` holds the hand and each
  scene's state; this module only draws them.
  """
  use Website45sV3Web, :html

  alias Website45sV3.Game.Card
  alias Website45sV3Web.PageHTML
  alias Website45sV3Web.PlayAlong

  @titles %{
    bidding: "Play along: bid",
    discarding: "Play along: keep",
    playing: "Play along: tricks 1 to 3",
    reneging: "Play along: renege",
    scoring: "Play along: the last trick"
  }

  @next %{
    bidding: {:discarding, "Next: pick up the kitty"},
    discarding: {:playing, "Next: lead the first trick"},
    playing: {:reneging, "Next: the fourth trick"},
    reneging: {:scoring, "Next: the last trick"}
  }

  @rank_names %{1 => "Ace", 11 => "Jack", 12 => "Queen", 13 => "King"}

  attr :scene, :atom, required: true
  attr :state, :map, required: true
  attr :open, :boolean, default: false

  def play_along(assigns) do
    assigns =
      assign(assigns,
        script: PlayAlong.script(),
        title: Map.fetch!(@titles, assigns.scene),
        next: Map.get(@next, assigns.scene),
        started: assigns.state != Map.fetch!(PlayAlong.new(), assigns.scene)
      )

    ~H"""
    <div id={"play-#{@scene}"} class={["play", @open && "play-open"]} data-stage={@state.stage}>
      <div class="play-head">
        <button
          type="button"
          class="play-toggle"
          aria-expanded={to_string(@open)}
          phx-click="play_along_show"
          phx-value-scene={@scene}
        >
          <svg class="play-toggle-icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
            <rect x="3.5" y="6" width="10" height="14" rx="1.8" transform="rotate(-10 8.5 13)" />
            <rect x="10.5" y="4.5" width="10" height="14" rx="1.8" transform="rotate(10 15.5 11.5)" />
          </svg>
          <span class="play-title">{@title}</span>
          <svg class="play-toggle-chevron" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
            <path d="m6 9 6 6 6-6" />
          </svg>
        </button>
      </div>
      <div :if={@open} class="play-body">
        <.bidding :if={@scene == :bidding} state={@state} script={@script} />
        <.discarding :if={@scene == :discarding} state={@state} script={@script} />
        <.tricks
          :if={@scene in [:playing, :reneging, :scoring]}
          scene={@scene}
          state={@state}
          script={@script}
        />
        <div :if={@started} class="play-foot">
          <a
            :if={@next && @state.stage == :done}
            class="play-next"
            href={"#play-#{elem(@next, 0)}"}
          >
            {elem(@next, 1)}
            <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
              <path d="M12 5v14M6 13l6 6 6-6" />
            </svg>
          </a>
          <button type="button" class="play-reset" {on_tap(@scene, "reset")}>Start over</button>
        </div>
      </div>
    </div>
    """
  end

  # Where a try scene sends the reader once its tricks are played.
  @try_next %{first: {"#cards", "Next: card ranks"}, more: {"#game", "Next: the game"}}

  @doc """
  A scene of tricks to try (`PlayAlong.try_trick/2`), open from the start:
  three cards played, the reader's to choose from, and under them what may
  be played and why, then what came of the card played.
  """
  attr :scene, :atom, required: true
  attr :state, :map, required: true

  def try_trick(assigns) do
    %{scene: scene, state: state} = assigns
    trick = PlayAlong.try_trick(scene, state.index)
    played = state.stage in [:played, :done]
    result = if played, do: PlayAlong.try_result(trick, state.played)

    assigns =
      assign(assigns,
        trick: trick,
        played: played,
        result: result,
        shown: Map.new(if(played, do: result.plays, else: trick.plays)),
        hand: trick.hand -- List.wrap(state.played),
        legal: PlayAlong.try_legal(trick),
        seats: %{players: PlayAlong.script().players, dealer: nil},
        next: Map.fetch!(@try_next, scene)
      )

    ~H"""
    <div id={"play-#{@scene}"} class="play play-try" data-stage={@state.stage}>
      <div class="play-body">
        <p class="play-status">
          <span>
            Trump
            <PageHTML.pip suit={@trick.trump} /><span class="sr-only">{PageHTML.suit_name(
              @trick.trump
            )}</span>
          </span>
        </p>
        <.table
          script={@seats}
          turn={!@played && "You"}
          winner={@played && @result.winner}
          leader={@trick.leader}
        >
          <:seat :let={player}>
            <span
              :if={@shown[player]}
              id={"play-#{@scene}-#{@trick.number}-#{seat_id(player)}"}
              class="play-card"
            >
              <.face card={@shown[player]} />
            </span>
            <span :if={!@shown[player]} class="play-slot"></span>
          </:seat>
        </.table>
        <.hand
          cards={@hand}
          scene={!@played && @scene}
          action="select"
          selected={List.wrap(@state.selected)}
          dimmed={if @played, do: [], else: @hand -- @legal}
        />
        <%!-- The button says what to do next. The note under the cards
             says why they may or may not be played; a card that cannot be
             played marks the note, so nothing moves, and the reason is also
             read out. --%>
        <div :if={@state.stage == :turn} class="play-actions">
          <button
            type="button"
            class="play-confirm"
            disabled={@state.selected == nil}
            {on_tap(@scene, "confirm")}
          >
            {if @state.selected, do: "Play Card", else: "Tap a card"}
          </button>
        </div>
        <div :if={@state.stage == :played} class="play-actions">
          <button type="button" class="play-confirm" {on_tap(@scene, "next")}>Next trick</button>
        </div>
        <p class="sr-only" role="status">{@state.hint}</p>
        <.why marked={@state.hint}>
          <.result
            :if={@played}
            winner={@result.winner}
            note={@result.note}
            best={@result.best}
            beaten={@result.beaten}
          />
          <p :if={!@played}><strong>{@trick.led_note}</strong> {@trick.why}</p>
        </.why>
        <div :if={@played} class="play-foot">
          <a :if={@state.stage == :done} class="play-next" href={elem(@next, 0)}>
            {elem(@next, 1)}
            <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
              <path d="M12 5v14M6 13l6 6 6-6" />
            </svg>
          </a>
          <button type="button" class="play-reset" {on_tap(@scene, "reset")}>Start over</button>
        </div>
      </div>
    </div>
    """
  end

  attr :state, :map, required: true
  attr :script, :map, required: true

  defp bidding(assigns) do
    done = assigns.state.stage == :done

    bids =
      Map.new(assigns.script.bids, fn {player, bid} ->
        cond do
          player == "Opponent 2" -> {player, bid_text(bid, nil)}
          done and player == "You" -> {player, bid_text(bid, assigns.script.trump)}
          done -> {player, bid_text(bid, nil)}
          player == "You" -> {player, "Your bid"}
          true -> {player, nil}
        end
      end)

    assigns = assign(assigns, bids: bids, done: done, options: PlayAlong.bid_options())

    ~H"""
    <.table script={@script} turn={!@done && "You"}>
      <:seat :let={player}>
        <span class={["play-bid", !@bids[player] && "play-bid-waiting"]}>
          {@bids[player] || "…"}
        </span>
      </:seat>
    </.table>
    <.hand cards={@script.dealt} />
    <div :if={!@done} class="play-bidding">
      <div class="play-keys" role="group" aria-label="Bid">
        <button
          :for={{bid, allowed} <- @options}
          type="button"
          class="play-key"
          aria-pressed={to_string(@state.bid == bid)}
          disabled={!allowed}
          {on_tap(:bidding, "bid", bid)}
        >
          {bid}
        </button>
        <button
          type="button"
          class="play-key"
          aria-pressed={to_string(@state.bid == 0)}
          {on_tap(:bidding, "bid", 0)}
        >
          Pass
        </button>
      </div>
      <div class="play-keys" role="group" aria-label="Trump">
        <button
          :for={suit <- [:hearts, :diamonds, :clubs, :spades]}
          type="button"
          class={["play-key play-key-suit", suit in [:hearts, :diamonds] && "play-key-red"]}
          aria-pressed={to_string(@state.suit == suit)}
          {on_tap(:bidding, "suit", suit)}
        >
          <PageHTML.pip suit={suit} /><span class="sr-only">{PageHTML.suit_name(suit)}</span>
        </button>
      </div>
    </div>
    <div :if={!@done} class="play-actions">
      <button
        type="button"
        class="play-confirm"
        disabled={@state.bid == nil or (@state.bid != 0 and @state.suit == nil)}
        {on_tap(:bidding, "confirm")}
      >
        {if @state.bid == 0, do: "Confirm Pass", else: "Confirm Bid"}
      </button>
    </div>
    <.why marked={@state.hint} hint={@state.hint}>
      <.lead text={
        if @done,
          do: "You have the bid: 20 in spades. Opponent 1 and your partner passed.",
          else:
            "Opponent 2 bid 15, so you have to bid more or pass. Tap 20, tap spades, then Confirm Bid."
      } />
    </.why>
    """
  end

  attr :state, :map, required: true
  attr :script, :map, required: true

  defp discarding(assigns) do
    done = assigns.state.stage == :done
    script = assigns.script

    assigns =
      assign(assigns,
        done: done,
        cards: if(done, do: script.keep ++ script.drawn, else: script.dealt ++ script.kitty),
        count: length(assigns.state.selected)
      )

    ~H"""
    <.hand
      cards={@cards}
      scene={!@done && :discarding}
      action="toggle"
      selected={@state.selected}
      marks={
        if @done,
          do: Map.new(@script.drawn, &{&1, "drawn"}),
          else: Map.new(@script.kitty, &{&1, "kitty"})
      }
      wide={!@done}
    />
    <div :if={!@done} class="play-actions">
      <button
        type="button"
        class="play-confirm"
        disabled={@count == 0}
        {on_tap(:discarding, "confirm")}
      >
        Confirm Keep
      </button>
      <span class="play-count">{@count} of 1–5</span>
    </div>
    <.why marked={@state.hint} hint={@state.hint}>
      <.lead text={
        if @done,
          do: "This is your hand. You discarded five and the dealer dealt you two.",
          else:
            "You hold your five cards and the three from the kitty. Tap the ones to keep: the 5 of Spades, the Ace of Hearts and the King of Diamonds. Then Confirm Keep."
      } />
    </.why>
    """
  end

  attr :scene, :atom, required: true
  attr :state, :map, required: true
  attr :script, :map, required: true

  defp tricks(assigns) do
    %{scene: scene, state: state, script: script} = assigns
    trick = PlayAlong.trick_at(scene, state.index)
    hand = PlayAlong.hand_before(trick)
    played = state.stage in [:played, :done]

    shown = if played, do: trick.plays, else: PlayAlong.plays_before(trick)
    yours = Enum.find_index(trick.plays, fn {player, _card} -> player == "You" end)

    # Cards the others play after the reader's arrive one by one.
    late =
      trick.plays
      |> Enum.with_index()
      |> Map.new(fn {{player, _card}, at} ->
        {player, if(played and at > yours, do: at - yours)}
      end)

    taken =
      script.tricks
      |> Enum.take(if(played, do: trick.number, else: trick.number - 1))
      |> Enum.frequencies_by(&(&1.winner in ["You", "Partner"]))

    assigns =
      assign(assigns,
        trick: trick,
        played: played,
        shown: Map.new(shown),
        late: late,
        hand: if(played, do: hand -- [Map.new(trick.plays)["You"]], else: hand),
        legal: PlayAlong.legal(trick, hand),
        ours: Map.get(taken, true, 0),
        theirs: Map.get(taken, false, 0)
      )

    ~H"""
    <p class="play-status">
      <span>Trick {@trick.number} of 5</span>
      <span>
        Trump
        <PageHTML.pip suit={@script.trump} /><span class="sr-only">{PageHTML.suit_name(@script.trump)}</span>
      </span>
      <span>Us {@ours}, them {@theirs}</span>
    </p>
    <.table
      script={@script}
      turn={!@played && "You"}
      winner={@played && @trick.winner}
      leader={@shown[@trick.leader] && @trick.leader}
    >
      <:seat :let={player}>
        <span
          :if={@shown[player]}
          id={"play-#{@scene}-#{@trick.number}-#{seat_id(player)}"}
          class="play-card"
          data-late={@late[player]}
        >
          <.face card={@shown[player]} />
        </span>
        <span :if={!@shown[player]} class="play-slot"></span>
      </:seat>
    </.table>
    <.hand
      cards={@hand}
      scene={!@played && @scene}
      action="select"
      selected={List.wrap(@state.selected)}
      dimmed={if @played, do: [], else: @hand -- @legal}
    />
    <div :if={@state.stage == :turn} class="play-actions">
      <button
        type="button"
        class="play-confirm"
        disabled={@state.selected == nil}
        {on_tap(@scene, "confirm")}
      >
        {if @state.selected, do: "Play Card", else: "Tap a card"}
      </button>
    </div>
    <div :if={@state.stage == :played} class="play-actions">
      <button type="button" class="play-confirm" {on_tap(@scene, "next")}>Next trick</button>
    </div>
    <.why marked={@state.hint} hint={@state.hint}>
      <.result
        :if={@played}
        winner={@trick.winner}
        note={@trick.note}
        best={@trick.best}
        beaten={@trick.beaten}
      />
      <.lead :if={!@played} text={@trick.prompt} />
      <p :if={@scene == :scoring and @state.stage == :done}>
        You and your partner took {@script.tricks_taken.team1} tricks for {@script.tricks_taken.team1 *
          5}.
        Your 5 of Spades was the highest trump: 5 more. That is {@script.points.team1}, and you
        bid {@script.bid}, so you score {PageHTML.signed(@script.changes.team1)}. Your opponents
        score {PageHTML.signed(@script.changes.team2)}.
      </p>
    </.why>
    """
  end

  # The four seats as they sit around a table, the reader at the bottom.
  attr :script, :map, required: true
  attr :turn, :any, default: nil
  attr :winner, :any, default: nil
  attr :leader, :any, default: nil
  slot :seat, required: true

  defp table(assigns) do
    ~H"""
    <div class="play-table">
      <div
        :for={{player, place} <- Enum.zip(@script.players, ~w(you left top right))}
        class={[
          "play-seat play-seat-#{place}",
          @winner == player && "play-seat-wins",
          @turn == player && "play-seat-turn"
        ]}
      >
        <span class="play-name">{player}</span>
        {render_slot(@seat, player)}
        <span :if={player == @script.dealer} class="play-tag">dealer</span>
        <span :if={player == @leader} class="play-tag play-tag-first">First card played</span>
        <span :if={@winner == player} class="play-wins">wins</span>
      </div>
    </div>
    """
  end

  # The reader's cards. With a `scene` they are buttons that send `action`.
  attr :cards, :list, required: true
  attr :scene, :any, default: nil
  attr :action, :string, default: nil
  attr :selected, :list, default: []
  attr :dimmed, :list, default: []
  attr :marks, :map, default: %{}
  attr :wide, :boolean, default: false

  defp hand(assigns) do
    ~H"""
    <div class={["play-hand", @wide && "play-hand-wide"]} role="group" aria-label="Your cards">
      <%= for card <- @cards do %>
        <button
          :if={@scene}
          type="button"
          class={["play-hand-card", card in @dimmed && "play-hand-card-dim"]}
          aria-pressed={to_string(card in @selected)}
          {on_tap(@scene, @action, Card.encode(card))}
        >
          <.face card={card} />
          <span :if={@marks[card]} class="play-mark">{@marks[card]}</span>
        </button>
        <span :if={!@scene} class="play-hand-card">
          <.face card={card} />
          <span :if={@marks[card]} class="play-mark">{@marks[card]}</span>
        </span>
      <% end %>
    </div>
    """
  end

  attr :card, Card, required: true

  defp face(assigns) do
    assigns =
      assign(assigns,
        file: Card.card_to_filename({assigns.card.value, assigns.card.suit}),
        name: card_name(assigns.card)
      )

    ~H"""
    <img src={~p"/images/cards/#{@file <> ".png"}"} alt={@name} width="160" height="245" />
    """
  end

  # The note under the cards of every scene: what to do and why, then what
  # came of it. It is where a scene speaks, so it is set off as a panel.
  # `marked` lights it up, and a `hint` is added as its last line; both come
  # from a tap that was not the one wanted, and neither moves the cards or
  # the button above.
  attr :marked, :any, default: nil
  attr :hint, :any, default: nil
  slot :inner_block, required: true

  defp why(assigns) do
    ~H"""
    <div class={["play-why", @marked && "play-why-marked"]} aria-live="polite">
      {render_slot(@inner_block)}
      <p :if={@hint} class="play-why-hint" role="status">{@hint}</p>
    </div>
    """
  end

  # A line of the note with its first sentence set strong.
  attr :text, :string, required: true

  defp lead(assigns) do
    {first, rest} =
      case String.split(assigns.text, ~r/(?<=\.)\s/, parts: 2) do
        [first, rest] -> {first, rest}
        [first] -> {first, nil}
      end

    assigns = assign(assigns, first: first, rest: rest)

    ~H"""
    <p><strong>{@first}</strong> {@rest}</p>
    """
  end

  # Who took a trick and what it is worth, why, and the winning card over
  # the three it beat.
  attr :winner, :string, required: true
  attr :note, :string, required: true
  attr :best, Card, required: true
  attr :beaten, :list, required: true

  defp result(assigns) do
    ~H"""
    <p>
      <strong>{wins(@winner)} the trick.</strong>
      <span class="play-points">
        +5 points{if @winner not in ["You", "Partner"], do: " for your opponents"}
      </span>
    </p>
    <p>{@note}</p>
    <p class="play-order">
      <PageHTML.rule_card card={@best} />
      <span class="play-order-beats" aria-hidden="true">&gt;</span><span class="sr-only">beats</span>
      <PageHTML.rule_card :for={card <- @beaten} card={card} />
    </p>
    """
  end

  defp on_tap(scene, action, arg \\ nil) do
    %{
      "phx-click" => "play_along",
      "phx-value-scene" => scene,
      "phx-value-do" => action,
      "phx-value-arg" => arg
    }
  end

  defp wins("You"), do: "You win"
  defp wins(player), do: "#{PlayAlong.in_words(player)} wins"

  # A seat's name as part of an id: "opponent-1".
  defp seat_id(player), do: player |> String.downcase() |> String.replace(" ", "-")

  defp bid_text(0, _suit), do: "Pass"
  defp bid_text(bid, nil), do: Integer.to_string(bid)
  defp bid_text(bid, suit), do: "#{bid} #{PageHTML.suit_name(suit)}"

  defp card_name(%Card{value: value, suit: suit}) do
    "#{Map.get(@rank_names, value, value)} of #{PageHTML.suit_name(suit)}"
  end
end
