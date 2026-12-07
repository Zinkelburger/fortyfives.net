defmodule Website45sV3Web.PlayAlongComponents do
  @moduledoc """
  The play-along hand on the rules page, drawn as a small table: the four
  seats in a diamond with the reader's partner across, the reader's cards
  below, and the same two steps as the real table (tap, then confirm).
  `PlayAlong` holds the hand and each scene's state.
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

  # The way on from a finished scene. It goes to the section the next scene
  # sits under, so that section's rules are read before its exercise.
  @next %{
    bidding: "Next: pick up the kitty",
    discarding: "Next: lead the first trick",
    playing: "Next: reneging",
    reneging: "Next: score the hand"
  }

  @rank_names %{1 => "Ace", 11 => "Jack", 12 => "Queen", 13 => "King"}

  attr :scene, :atom, required: true
  attr :state, :map, required: true
  attr :open, :boolean, default: false
  # Whether the scene's "Why ..." row under its button is open.
  attr :why, :boolean, default: false

  def play_along(assigns) do
    next_scene = PlayAlong.next_scene(assigns.scene)

    assigns =
      assign(assigns,
        script: PlayAlong.script(),
        title: Map.fetch!(@titles, assigns.scene),
        next: Map.get(@next, assigns.scene),
        next_section: next_scene && PlayAlong.section(next_scene),
        started: not PlayAlong.untouched?(assigns.scene, assigns.state)
      )

    ~H"""
    <div
      id={"play-#{@scene}"}
      class={["play", @open && "play-open"]}
      data-stage={@state.stage}
      phx-hook={@scene == :discarding && "KeepDeal"}
    >
      <div class="play-head">
        <button
          type="button"
          class="play-toggle"
          aria-expanded={to_string(@open)}
          aria-controls={"play-#{@scene}-body"}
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
      <div id={"play-#{@scene}-body"} class="play-body" hidden={!@open}>
        <%= if @open do %>
          <.bidding
            :if={@scene == :bidding}
            state={@state}
            script={@script}
            why={@why}
            started={@started}
          />
          <.discarding
            :if={@scene == :discarding}
            state={@state}
            script={@script}
            why={@why}
            started={@started}
          />
          <.tricks
            :if={@scene in [:playing, :reneging, :scoring]}
            scene={@scene}
            state={@state}
            script={@script}
            started={@started}
          />
          <%!-- Under a finished scene: the way on. Start over never has a
               line to itself: it ends the why row (bid, keep), the button's
               row (tricks) or, once a trick scene is done, this one. --%>
          <div :if={@state.stage == :done} class="play-foot">
            <a
              :if={@next}
              class="play-next"
              href={"##{@next_section}"}
              phx-click="play_along_next"
              phx-value-scene={@scene}
            >
              {@next}
              <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                <path d="M12 5v14M6 13l6 6 6-6" />
              </svg>
            </a>
            <.reset :if={@scene not in [:bidding, :discarding]} scene={@scene} started />
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  attr :state, :map, required: true
  attr :script, :map, required: true
  attr :why, :boolean, default: false
  attr :started, :boolean, default: false

  defp bidding(assigns) do
    done = assigns.state.stage == :done
    {early, [_you | later]} = Enum.split_while(assigns.script.bids, &(elem(&1, 0) != "You"))

    bids =
      Map.new(assigns.script.bids, fn {player, bid} = entry ->
        cond do
          entry in early -> {player, bid_text(bid, nil)}
          done and player == "You" -> {player, bid_text(bid, assigns.script.trump)}
          done -> {player, bid_text(bid, nil)}
          player == "You" -> {player, "Your bid"}
          true -> {player, nil}
        end
      end)

    # Once the reader's bid is in, the seats after them bid one at a time
    # (in app.css, by their place: 1, 2) and then the bid is theirs.
    late =
      if done,
        do: later |> Enum.with_index(1) |> Map.new(fn {{player, _bid}, at} -> {player, at} end),
        else: %{}

    assigns =
      assign(assigns, bids: bids, late: late, done: done, options: PlayAlong.bid_options())

    ~H"""
    <p :if={!@done} class="play-instruction">
      Choose 20 and spades, then Confirm Bid. Opponent 2 already bid 15.
    </p>
    <p :if={@done} class="play-instruction">
      You bid 20 in spades. Opponent 1 and your partner go after you.
    </p>
    <.table script={@script} turn={!@done && "You"} bidder={@done && @script.bidder} late={@late}>
      <:seat :let={player}>
        <span class={["play-bid", !@bids[player] && "play-bid-waiting"]}>
          {@bids[player] || "…"}
        </span>
      </:seat>
    </.table>
    <.hand cards={@script.dealt} lit={@script.keep} />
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
    <.why result={@done} hint={@state.hint}>
      <.lead :if={@done} text="You won the bid. Spades are trump, and you pick up the kitty." />
    </.why>
    <%!-- The two cards it names are outlined in the hand. --%>
    <.reasons
      scene={:bidding}
      open={@why}
      started={@started}
      title="Why 20 is a good bid on this hand"
    >
      <li>
        <strong>5 of Spades:</strong>
        It is a guaranteed 10 points. It wins a trick, and it is the highest trump.
      </li>
      <li>
        <strong>Ace of Hearts:</strong> It is likely 5 points. It is the third-highest trump.
      </li>
      <li>
        <strong>Your partner and the kitty:</strong> Between them you will likely take one more trick.
      </li>
    </.reasons>
    """
  end

  attr :state, :map, required: true
  attr :script, :map, required: true
  attr :why, :boolean, default: false
  attr :started, :boolean, default: false

  defp discarding(assigns) do
    stage = assigns.state.stage
    done = stage == :done
    script = assigns.script

    # The hand grows and shrinks: five, eight with the kitty, five again.
    cards =
      case stage do
        :pickup -> script.dealt
        :turn -> script.dealt ++ script.kitty
        :done -> script.keep ++ script.drawn
      end

    # Who is dealt what after the keep, as {{place in the deal, card's
    # place in what that seat is dealt}, card}; the others' cards are nil.
    dealt =
      PlayAlong.deal_order()
      |> Enum.with_index()
      |> Map.new(fn {player, round} ->
        cards =
          if player == "You",
            do: script.drawn,
            else: List.duplicate(nil, 5 - script.kept[player])

        {player, cards |> Enum.with_index() |> Enum.map(fn {card, at} -> {{round, at}, card} end)}
      end)

    assigns =
      assign(assigns,
        stage: stage,
        done: done,
        cards: cards,
        # Where each kitty card lay on the table, for its way to the hand.
        from:
          script.kitty |> Enum.with_index() |> Map.new(fn {card, at} -> {card, "kitty-#{at}"} end),
        count: length(assigns.state.selected),
        backs: Map.new(script.players, &{&1, backs(&1, script.kept[&1], done && dealt[&1])}),
        deal: if(done, do: Map.new(dealt["You"], fn {at, card} -> {card, at} end), else: %{})
      )

    ~H"""
    <%!-- Both instructions take one place, so the table under them stays
         where it is when the kitty is picked up. --%>
    <div class="play-instructions">
      <p class="play-instruction" aria-hidden={@stage != :pickup && "true"}>
        Pick up the kitty. You are the high bidder, so its 3 cards are yours.
      </p>
      <p class="play-instruction" aria-hidden={@stage == :pickup && "true"}>
        Keep the 5 of Spades and the Ace of Hearts. Select them, then Confirm Keep.
      </p>
    </div>
    <p class="play-status">
      <span>
        Trump
        <PageHTML.pip suit={@script.trump} /><span class="sr-only">{PageHTML.suit_name(@script.trump)}</span>
      </span>
    </p>
    <%!-- The kitty lies on the table, outlined, until the reader picks it
         up. After Confirm Keep the discards go and the dealer deals each
         seat back up to five (assets/js/keep_deal.mjs moves the cards). --%>
    <.table script={@script} deck kitty={if @stage == :pickup, do: length(@script.kitty), else: 0}>
      <:seat :let={player}>
        <span :if={player != "You"} class="play-backs">
          <span
            :for={{key, at} <- @backs[player]}
            class="play-back"
            data-flip={key}
            data-deal={at && elem(at, 0)}
            data-deal-card={at && elem(at, 1)}
          ></span>
          <span class="sr-only">5 cards</span>
        </span>
      </:seat>
    </.table>
    <.hand
      cards={@cards}
      flip
      deal={@deal}
      from={@from}
      lit={if @stage == :turn, do: @script.keep, else: []}
      scene={@stage == :turn && :discarding}
      action="toggle"
      selected={@state.selected}
      marks={
        if @done,
          do: Map.new(@script.drawn, &{&1, "drawn"}),
          else: Map.new(@script.kitty, &{&1, "kitty"})
      }
      wide={@stage == :turn}
    />
    <div :if={@stage == :pickup} class="play-actions">
      <button
        id="play-discarding-pickup"
        type="button"
        class="play-confirm play-confirm-wanted"
        {on_tap(:discarding, "pickup")}
      >
        Pick up the kitty
      </button>
    </div>
    <div :if={@stage == :turn} class="play-actions">
      <button
        id="play-discarding-confirm"
        type="button"
        class="play-confirm"
        disabled={@count == 0}
        {on_tap(:discarding, "confirm")}
      >
        Confirm Keep
      </button>
      <span class="play-count">{@count} of 1–5</span>
    </div>
    <.why result={@done} hint={@state.hint}>
      <.lead :if={@done} text="This is your hand. You discarded six and the dealer dealt you three." />
    </.why>
    <.reasons
      :if={@stage != :pickup}
      scene={:discarding}
      open={@why}
      started={@started}
      title="Why keep only these two"
    >
      <li><strong>5 of Spades and Ace of Hearts:</strong> They are your trumps.</li>
      <li>
        <strong>The other six cards:</strong>
        None is a trump. It is better to discard them: the dealer deals you three new cards,
        and they may be trumps.
      </li>
    </.reasons>
    """
  end

  attr :scene, :atom, required: true
  attr :state, :map, required: true
  attr :script, :map, required: true
  attr :started, :boolean, default: false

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
    <%!-- Every trick's instruction takes the same place, as tall as the
         scene's longest, so the table under it stays where it is. --%>
    <div class="play-instructions">
      <p
        :for={{prompt, at} <- Enum.with_index(PlayAlong.prompts(@scene))}
        class="play-instruction"
        aria-hidden={at != @state.index && "true"}
      >
        {prompt}
      </p>
    </div>
    <p class="play-status">
      <span>Trick {@trick.number} of 5</span>
      <span>
        Trump
        <PageHTML.pip suit={@script.trump} /><span class="sr-only">{PageHTML.suit_name(@script.trump)}</span>
      </span>
      <span>Tricks: us {@ours}, them {@theirs}</span>
    </p>
    <.table
      script={@script}
      tags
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
      lit={if @played, do: [], else: [Map.new(@trick.plays)["You"]]}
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
      <.reset scene={@scene} started={@started} />
    </div>
    <.why result={@played} hint={@state.hint}>
      <.result
        :if={@played}
        winner={@trick.winner}
        note={@trick.note}
        best={@trick.best}
        beaten={@trick.beaten}
      />
      <p :if={@scene == :scoring and @state.stage == :done}>
        You and your partner took {@script.tricks_taken.team1} tricks for {@script.tricks_taken.team1 *
          5}.
        Your 5 of Spades was the highest trump: 5 more. That is {@script.points.team1}, and you
        bid {@script.bid}, so you score {PageHTML.signed(@script.changes.team1)}. Your opponents
        score {PageHTML.signed(@script.changes.team2)}.
      </p>
    </.why>
    <div :if={@state.stage == :played} class="play-actions">
      <button type="button" class="play-confirm" {on_tap(@scene, "next")}>Next trick</button>
      <.reset scene={@scene} started={@started} />
    </div>
    """
  end

  # Why the exercise asks for what it does: a row under its button that
  # opens the reasons. It is under the table, the hand and the button, so
  # those fit one phone screen and nothing over them comes or goes. Opened,
  # the page moves to show the reasons (RulesNav's updated, rules_nav.mjs).
  attr :scene, :atom, required: true
  attr :open, :boolean, required: true
  attr :started, :boolean, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp reasons(assigns) do
    ~H"""
    <div class="play-reasons">
      <div class="play-reasons-row">
        <.reasons_toggle scene={@scene} open={@open} title={@title} />
        <.reset scene={@scene} started={@started} />
      </div>
      <ul id={"play-#{@scene}-reasons"} class="learn-list learn-points" hidden={!@open}>
        {render_slot(@inner_block)}
      </ul>
    </div>
    """
  end

  attr :scene, :atom, required: true
  attr :open, :boolean, required: true
  attr :title, :string, required: true

  # The chevron is tied to the title's last word, so a narrow row never
  # leaves it on a line by itself.
  defp reasons_toggle(assigns) do
    {last, head} = assigns.title |> String.split() |> List.pop_at(-1)
    assigns = assign(assigns, head: Enum.map(head, &(&1 <> " ")), last: last)

    ~H"""
    <button
      id={"play-#{@scene}-why"}
      type="button"
      class="play-reasons-toggle"
      aria-expanded={to_string(@open)}
      aria-controls={"play-#{@scene}-reasons"}
      phx-click="play_along_why"
      phx-value-scene={@scene}
      phx-no-format
    >{@head}<span class="play-reasons-end">{@last}<svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="m6 9 6 6 6-6" /></svg></span></button>
    """
  end

  # Start over, at the right end of a row that is there anyway. It has its
  # place in that row from the start, unseen until there is something to
  # start over, so the first tap moves nothing in the row.
  attr :scene, :atom, required: true
  attr :started, :boolean, required: true

  defp reset(assigns) do
    ~H"""
    <button type="button" class="play-reset" disabled={!@started} {on_tap(@scene, "reset")}>
      <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
        <path d="M4 12a8 8 0 1 0 2.34-5.66" />
        <path d="M4 4v5h5" />
      </svg>
      Start over
    </button>
    """
  end

  # The four seats as they sit around a table, the reader at the bottom.
  attr :script, :map, required: true
  attr :turn, :any, default: nil
  attr :winner, :any, default: nil
  attr :leader, :any, default: nil
  attr :deck, :boolean, default: false
  # For the bids: who has the bid, and the seats that bid after the reader
  # with their place in that order.
  attr :bidder, :any, default: nil
  attr :late, :map, default: %{}
  # For the keep: how many cards of the kitty still lie in the middle, where
  # a tap picks them up. Its place is kept once they are gone, so the table
  # stays the size it was.
  attr :kitty, :any, default: nil
  # For the tricks: the reader's seat and their partner's keep room under the
  # card for what it did (led, wins), so the table and the hand under it stay
  # where they are when a trick is played.
  attr :tags, :boolean, default: false
  slot :seat, required: true

  defp table(assigns) do
    ~H"""
    <div class={["play-table", @kitty && "play-table-kitty"]}>
      <div
        :for={{player, place} <- Enum.zip(@script.players, ~w(you left top right))}
        class={[
          "play-seat play-seat-#{place}",
          @winner == player && "play-seat-wins",
          @bidder == player && "play-seat-bidder",
          @turn == player && "play-seat-turn"
        ]}
        data-late={@late[player]}
      >
        <span class="play-name">{player}</span>
        {render_slot(@seat, player)}
        <span :if={player == @script.dealer} class="play-tag">
          <span :if={@deck} class="play-deck" data-deck></span>dealer
        </span>
        <span :if={player == @leader} class="play-tag play-tag-first">First card played</span>
        <span
          :if={@tags and player != @leader and place in ~w(you top)}
          class="play-tag play-tag-first play-tag-room"
          aria-hidden="true"
        >
          First card played
        </span>
        <span :if={@winner == player} class="play-wins">wins</span>
        <span
          :if={@tags and @winner != player and place in ~w(you top)}
          class="play-wins play-tag-room"
          aria-hidden="true"
        >
          wins
        </span>
        <span :if={@bidder == player} class="play-wins">high bidder</span>
      </div>
      <div :if={@kitty} class="play-middle">
        <%!-- The kitty can be picked up from the table too. --%>
        <button
          :if={@kitty > 0}
          id="play-kitty"
          type="button"
          class="play-backs play-backs-lit"
          {on_tap(:discarding, "pickup")}
        >
          <span :for={at <- 0..(@kitty - 1)//1} class="play-back" data-flip={"kitty-#{at}"}></span>
          <span class="sr-only">Pick up the kitty: {@kitty} cards</span>
        </button>
        <span :if={@kitty > 0} class="play-tag">kitty</span>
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
  # The cards a note is about, outlined as a winning card is at the table.
  attr :lit, :list, default: []
  # For the keep's deal: every card keyed, and those dealt with their place;
  # for the kitty, the key of the card on the table each one was.
  attr :flip, :boolean, default: false
  attr :deal, :map, default: %{}
  attr :from, :map, default: %{}

  defp hand(assigns) do
    ~H"""
    <div class={["play-hand", @wide && "play-hand-wide"]} role="group" aria-label="Your cards">
      <%= for card <- @cards do %>
        <button
          :if={@scene}
          type="button"
          class={[
            "play-hand-card",
            card in @dimmed && "play-hand-card-dim",
            card in @lit && "play-hand-card-lit"
          ]}
          aria-pressed={to_string(card in @selected)}
          data-flip={@flip && Card.encode(card)}
          data-from={@from[card]}
          {on_tap(@scene, @action, Card.encode(card))}
        >
          <.face card={card} />
          <span :if={@marks[card]} class="play-mark">{@marks[card]}</span>
        </button>
        <span
          :if={!@scene}
          class={["play-hand-card", card in @lit && "play-hand-card-lit"]}
          data-flip={@flip && Card.encode(card)}
          data-deal={@deal[card] && elem(@deal[card], 0)}
          data-deal-card={@deal[card] && elem(@deal[card], 1)}
        >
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

  # Keep a live region in place to announce hints and outcomes as they appear.
  attr :result, :boolean, required: true
  attr :hint, :any, default: nil
  slot :inner_block, required: true

  defp why(assigns) do
    ~H"""
    <div class={[@result && "play-why", @hint && "play-why play-why-marked"]} aria-live="polite">
      {render_slot(@inner_block)}
      <p :if={@hint} class="play-why-hint">{@hint}</p>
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

  # A seat's face-down cards in the keep, each keyed: the five it holds, or
  # once dealt (`dealt`, as {place in the deal, nil}) the ones it kept and
  # then the ones dealt to it.
  defp backs(player, _kept, false), do: for(at <- 0..4, do: {"#{seat_id(player)}-#{at}", nil})

  defp backs(player, kept, dealt) do
    held = for at <- 0..(kept - 1)//1, do: {"#{seat_id(player)}-#{at}", nil}
    held ++ for {at, _card} <- dealt, do: {"#{seat_id(player)}-d#{elem(at, 1)}", at}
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
