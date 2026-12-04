defmodule Website45sV3Web.PageHTML do
  use Website45sV3Web, :html

  import Website45sV3Web.PlayAlongComponents, only: [play_along: 1]

  alias Website45sV3.Game.Card

  embed_templates "page_html/*"

  @rank_letters %{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}
  @rank_names %{1 => "Ace", 11 => "Jack", 12 => "Queen", 13 => "King"}
  @suit_names %{hearts: "Hearts", diamonds: "Diamonds", clubs: "Clubs", spades: "Spades"}

  @doc """
  A card on the rules page: its rank and suit on a small card face. With
  `suit={false}` only the rank shows, for a row that is all one suit (the
  ace of hearts keeps its heart there, being the one card from elsewhere).
  `dim` greys a card that cannot be played, as the table does.
  """
  attr :card, Card, required: true
  attr :suit, :boolean, default: true
  attr :dim, :boolean, default: false
  attr :class, :string, default: nil

  def rule_card(assigns) do
    card = assigns.card
    rank = rank_letter(card.value)
    name = Map.get(@rank_names, card.value, rank)
    show_suit = assigns.suit or Card.ace_of_hearts?(card)

    assigns =
      assign(assigns,
        rank: rank,
        show_suit: show_suit,
        red: card.suit in [:hearts, :diamonds],
        label: if(show_suit, do: "#{name} of #{@suit_names[card.suit]}", else: name)
      )

    ~H"""
    <span class={["learn-card", @red && "learn-card-red", @dim && "learn-card-dim", @class]}>
      <span aria-hidden="true">{@rank}</span><.pip :if={@show_suit} suit={@card.suit} /><span class="sr-only">{@label}{if @dim,
        do: ", cannot be played"}</span>
    </span>
    """
  end

  defp rank_letter(value), do: Map.get(@rank_letters, value, Integer.to_string(value))

  @doc """
  The heading of one of a hand's five steps (`RulesGuide.steps/0`): its
  number, then its name.
  """
  attr :number, :integer, required: true
  attr :title, :string, required: true

  def step_heading(assigns) do
    ~H"""
    <h3 class="learn-stage">
      <span class="learn-stage-no" aria-hidden="true">{@number}</span>
      <span><span class="sr-only">Step {@number}:</span> {@title}</span>
    </h3>
    """
  end

  @doc """
  The three trumps that can renege (`RulesGuide.top_trumps/0`), highest
  first, each over the next.
  """
  attr :cards, :list, required: true

  def top_trumps(assigns) do
    ~H"""
    <p class="learn-order">
      <span class="learn-case-label">Top three trumps</span>
      <span class="learn-cards">
        <%= for {card, place} <- Enum.with_index(@cards) do %>
          <span :if={place > 0} class="learn-order-beats" aria-hidden="true">&gt;</span><span
            :if={place > 0}
            class="sr-only"
          >beats</span>
          <.rule_card card={card} suit={false} />
        <% end %>
      </span>
    </p>
    """
  end

  @doc """
  The reneging cases (`RulesGuide.renege_cases/0`), a row each: the card
  led and the hand, with the cards that cannot be played greyed; whether
  you can renege or what to play; and why.
  """
  attr :cases, :list, required: true

  def renege_cases(assigns) do
    ~H"""
    <figure class="learn-renege">
      <figcaption class="learn-case-label">With spades trump</figcaption>
      <ul class="learn-cases">
        <li :for={renege <- @cases}>
          <span class="learn-case-cards">
            <span class="learn-case-part">
              <span class="learn-case-label">Led</span>
              <.rule_card card={renege.led} />
            </span>
            <span class="learn-case-part">
              <span class="learn-case-label">You hold</span>
              <span class="learn-cards">
                <.rule_card
                  :for={card <- renege.hand}
                  card={card}
                  dim={renege.may_play != :any and card not in renege.may_play}
                />
              </span>
            </span>
          </span>
          <strong class={[
            "learn-verdict",
            if(renege.may_play == :any, do: "learn-verdict-any", else: "learn-verdict-trump")
          ]}>
            {renege.verdict}
          </strong>
          <span class="learn-case-says">{renege.says}</span>
        </li>
      </ul>
      <p class="learn-renege-key">Greyed cards cannot be played. Online they are greyed out too.</p>
    </figure>
    """
  end

  @doc """
  The tricks of the example hand (`RulesGuide.example/0`) as a table: a
  column a seat, a row a trick with who led and who won, and under each
  row the note on it.
  """
  attr :example, :map, required: true

  def trick_table(assigns) do
    ~H"""
    <div class="learn-table-wrap learn-tricks">
      <table class="learn-table">
        <caption class="sr-only">
          The five tricks: each player's card, who led and who won
        </caption>
        <thead>
          <tr>
            <th scope="col"><span class="learn-tricks-label">Trick</span></th>
            <th :for={player <- @example.players} scope="col">{player}</th>
          </tr>
        </thead>
        <tbody :for={{trick, number} <- Enum.with_index(@example.tricks, 1)}>
          <tr>
            <th scope="row">{number}</th>
            <td :for={player <- @example.players}>
              <span class={["learn-play", player == trick.winner && "learn-play-wins"]}>
                <.rule_card card={Map.new(trick.plays)[player]} />
                <span :if={player in [trick.leader, trick.winner]} class="learn-play-marks">
                  <span :if={player == trick.leader} class="learn-play-mark">Led</span>
                  <span :if={player == trick.winner} class="learn-play-mark learn-play-mark-win">
                    Wins
                  </span>
                </span>
              </span>
            </td>
          </tr>
          <tr class="learn-trick-note">
            <td colspan={length(@example.players) + 1}>{trick.note}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc "A suit symbol, drawn so that no platform swaps in an emoji."
  attr :suit, :atom, required: true

  def pip(assigns) do
    ~H"""
    <svg class="learn-pip" data-suit={@suit} viewBox="0 0 24 24" aria-hidden="true" focusable="false">
      <path
        :if={@suit == :hearts}
        d="M12 21.2C7.6 17.9 2.5 13.6 2.5 8.9c0-2.9 2.2-5.1 4.9-5.1 1.9 0 3.5 1 4.6 2.7 1.1-1.7 2.7-2.7 4.6-2.7 2.7 0 4.9 2.2 4.9 5.1 0 4.7-5.1 9-9.5 12.3z"
      />
      <path :if={@suit == :diamonds} d="M12 2.3 19.8 12 12 21.7 4.2 12z" />
      <path
        :if={@suit == :spades}
        d="M12 2.3c3.7 3.5 8.5 7.2 8.5 11.3 0 2.5-1.9 4.3-4.2 4.3-1.3 0-2.5-.6-3.3-1.6.2 2.2.9 4 2.2 5.4H8.8c1.3-1.4 2-3.2 2.2-5.4-.8 1-2 1.6-3.3 1.6-2.3 0-4.2-1.8-4.2-4.3 0-4.1 4.8-7.8 8.5-11.3z"
      />
      <g :if={@suit == :clubs}>
        <circle cx="12" cy="7" r="4.4" />
        <circle cx="6.5" cy="13.7" r="4.4" />
        <circle cx="17.5" cy="13.7" r="4.4" />
        <path d="M12 11.5c.2 4.3.9 7.2 2.6 10.2H9.4c1.7-3 2.4-5.9 2.6-10.2z" />
      </g>
    </svg>
    """
  end

  @doc "The top three trumps and the off-suit rank patterns, using the full orders."
  attr :top_trumps, :list, required: true
  attr :rows, :list, required: true

  def rank_summary(assigns) do
    assigns =
      assign(assigns,
        red_order: rank_sequence(assigns.rows, :diamonds),
        black_order: rank_sequence(assigns.rows, :spades)
      )

    ~H"""
    <div class="learn-rank-summary">
      <div class="learn-rank-summary-trump">
        <.top_trumps cards={@top_trumps} />
        <p>The 5 and Jack are of the trump suit. The Ace of Hearts is always trump.</p>
      </div>
      <h3>Off-suit ranks, highest first</h3>
      <p>Kings, Queens, and Jacks beat number cards.</p>
      <dl class="learn-rank-summary-suits">
        <div>
          <dt class="learn-rank-suit">
            <.pip suit={:hearts} /><.pip suit={:diamonds} /> Hearts and diamonds
          </dt>
          <dd>
            <span class="learn-rank-sequence">{@red_order}</span>
            Number cards rank from 10 down to 2. The Ace of Diamonds ranks last. The Ace of Hearts always counts as trump.
          </dd>
        </div>
        <div>
          <dt class="learn-rank-suit">
            <.pip suit={:clubs} /><.pip suit={:spades} /> Clubs and spades
          </dt>
          <dd>
            <span class="learn-rank-sequence">{@black_order}</span>
            Number cards rank from 2 up to 10. The Ace outranks the 2.
          </dd>
        </div>
      </dl>
    </div>
    """
  end

  defp rank_sequence(rows, suit) do
    {_suits, cards} = Enum.find(rows, fn {suits, _cards} -> suit in suits end)
    Enum.map_join(cards, " ", &rank_letter(&1.value))
  end

  @doc """
  The Trump card order (`RulesGuide.trump_rows/0`): a row a suit, highest
  first, the top three standing apart from the rest of the suit.
  """
  attr :rows, :list, required: true

  def trump_ranks(assigns) do
    ~H"""
    <div class="learn-ranks learn-ranks-trump">
      <div :for={{suits, cards} <- @rows} class="learn-rank">
        <p class="learn-rank-suit">
          <.pip :for={suit <- suits} suit={suit} />
          {suit_names(suits)}
        </p>
        <ol class="learn-cards">
          <li
            :for={{card, place} <- Enum.with_index(cards, 1)}
            class={place == 3 && "learn-cards-break"}
          >
            <.rule_card card={card} suit={false} />
          </li>
        </ol>
      </div>
    </div>
    """
  end

  # A panel of card orders is a grid as wide as its longest row.
  defp rank_cols(rows) do
    "--rank-cols: #{rows |> Enum.map(fn {_suits, cards} -> length(cards) end) |> Enum.max()}"
  end

  @doc """
  The Off suit card order (`RulesGuide.off_suit_rows/0`). The 5, the Jack
  and the Ace are marked: they are the cards that sit somewhere else when
  the suit is trump.
  """
  attr :rows, :list, required: true

  def off_suit_ranks(assigns) do
    ~H"""
    <div class="learn-ranks" style={rank_cols(@rows)}>
      <div :for={{suits, cards} <- @rows} class="learn-rank">
        <p class="learn-rank-suit">
          <.pip :for={suit <- suits} suit={suit} />
          {suit_names(suits)}
        </p>
        <ol class="learn-cards">
          <li :for={card <- cards}>
            <.rule_card
              card={card}
              suit={false}
              class={if card.value in [1, 5, 11], do: "learn-card-mark"}
            />
          </li>
        </ol>
        <p :if={Enum.all?(cards, &(&1.value != 1))} class="learn-rank-note">
          There is no ace here, because the Ace of Hearts is always trump.
        </p>
      </div>
    </div>
    """
  end

  @doc "Hands as they are scored (`RulesGuide.score_rows/0`), as a table."
  attr :rows, :list, required: true

  def score_table(assigns) do
    ~H"""
    <div class="learn-table-wrap">
      <table class="learn-table">
        <caption class="sr-only">How four hands are scored</caption>
        <thead>
          <tr>
            <th scope="col">Bid</th>
            <th scope="col">Bidders took</th>
            <th scope="col">Bidders score</th>
            <th scope="col">Others score</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td>{row.bid}</td>
            <td>{row.took}</td>
            <td>{signed(row.bidders)}</td>
            <td>{signed(row.others)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc "The Print button of the rules page."
  def print_button(assigns) do
    ~H"""
    <button type="button" class="learn-print" data-print>
      <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
        <path d="M7 9V4h10v5M7 17H5a2 2 0 0 1-2-2v-4a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2v4a2 2 0 0 1-2 2h-2M7 14h10v6H7z" />
      </svg>
      Print
    </button>
    """
  end

  @doc """
  The page's parts as links, for each of its contents lists: a part,
  then the sections inside it.
  """
  attr :sections, :list, required: true

  def section_links(assigns) do
    ~H"""
    <ol>
      <li :for={{id, title, children} <- @sections}>
        <a href={"##{id}"} data-section={id}>{title}</a>
        <ol :if={children != []}>
          <li :for={{child_id, child_title} <- children}>
            <a href={"##{child_id}"} data-section={child_id}>{child_title}</a>
          </li>
        </ol>
      </li>
    </ol>
    """
  end

  @doc """
  The replay of the example hand, with the reader at the bottom of the table.
  `HandReplay` keeps each caption beside its action and lets the reader jump
  to a phase. The print edition uses the seating diagram and the detailed
  steps that follow it.
  """
  attr :hand, :map, required: true
  attr :steps, :list, required: true

  def seats(assigns) do
    assigns =
      assign(
        assigns,
        :setup_caption,
        "Partners sit across from each other. Play moves clockwise."
      )

    ~H"""
    <div
      id="learn-player"
      class="learn-player"
      phx-hook="HandReplay"
      phx-update="ignore"
      data-hand={Jason.encode!(Map.take(@hand, [:seats, :dealer, :bidder, :bids, :kept, :tricks]))}
    >
      <div class="learn-player-stage">
        <figure class="learn-seats">
          <p class="learn-seats-title">Setup</p>
          <div class="learn-seats-table">
            <svg viewBox="0 0 300 212" aria-hidden="true" focusable="false">
              <defs>
                <marker
                  id="learn-seats-head"
                  viewBox="0 0 10 10"
                  refX="8"
                  refY="5"
                  markerWidth="10"
                  markerHeight="10"
                  markerUnits="userSpaceOnUse"
                  orient="auto"
                >
                  <path class="learn-seats-turn" d="M2.5 1.5 8 5 2.5 8.5" />
                </marker>
              </defs>
              <path
                :for={d <- seat_turns()}
                class="learn-seats-turn"
                marker-end="url(#learn-seats-head)"
                d={d}
              />
            </svg>
            <span class="learn-seat learn-seat-top learn-seat-us" data-seat="top">
              <.seat_head name="Partner" seat="top" hand={@hand} />
              <.seat_cards count={5} />
            </span>
            <span class="learn-seat learn-seat-left" data-seat="left">
              <.seat_head name="Opponent" seat="left" hand={@hand} />
              <.seat_cards count={5} />
            </span>
            <span class="learn-seat learn-seat-kitty" data-seat="kitty">
              <.seat_cards count={3} />
              <span class="learn-seat-label">Kitty</span>
            </span>
            <span class="learn-seat learn-seat-right" data-seat="right">
              <.seat_head name="Opponent" seat="right" hand={@hand} />
              <.seat_cards count={5} />
            </span>
            <span class="learn-seat learn-seat-you learn-seat-us" data-seat="you">
              <.seat_head name="You" seat="you" hand={@hand} />
              <.seat_cards count={5} />
            </span>
            <span class="learn-seats-trick">
              <span :for={seat <- @hand.seats} data-slot={seat}></span>
            </span>
            <span class="learn-seats-score" data-replay-score hidden>
              <span class="learn-seats-us">
                <span class="sr-only">You and Partner</span> {signed(@hand.scores.us)}
              </span>
              <span><span class="sr-only">Opponents</span> {signed(@hand.scores.them)}</span>
            </span>
          </div>
          <span hidden data-replay-faces>
            <%= for {plays, trick} <- Enum.with_index(@hand.faces), {seat, card} <- plays do %>
              <span data-face={"#{trick}-#{seat}"}><.rule_card card={card} /></span>
            <% end %>
          </span>
          <figcaption>{@setup_caption}</figcaption>
        </figure>
        <p class="learn-replay-caption learn-screen" data-replay-caption hidden>
          <strong>Setup.</strong> <span>{@setup_caption}</span>
        </p>
        <div class="learn-player-bar learn-screen">
          <button type="button" class="learn-player-skip" data-replay-back hidden disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
              <path d="m14.5 6-6 6 6 6" />
            </svg>
            <span class="learn-player-skip-label">Back</span>
          </button>
          <button type="button" class="learn-player-play" data-replay-button hidden>
            <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
              <path class="learn-player-icon-play" d="M8 5v14l11-7z" />
              <path class="learn-player-icon-pause" d="M7 5h4v14H7zM13 5h4v14h-4z" />
              <path class="learn-player-icon-again" d="M4.5 12a7.5 7.5 0 1 0 2.4-5.5M4.5 4v4.5H9" />
            </svg>
            <span data-replay-label>Watch a hand</span>
          </button>
          <button type="button" class="learn-player-skip" data-replay-next hidden>
            <span class="learn-player-skip-label">Next</span>
            <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
              <path d="m9.5 6 6 6-6 6" />
            </svg>
          </button>
          <button
            type="button"
            class="learn-player-speed"
            data-replay-speed
            aria-label="Speed"
            hidden
          >
            1×
          </button>
        </div>
      </div>
      <ol class="learn-steps learn-screen" aria-label="Replay phases" hidden>
        <li class="learn-step is-current" data-replay-step="0">
          <button type="button" class="learn-step-go">Setup</button>
          <span hidden>{@setup_caption}</span>
        </li>
        <li
          :for={{step, number} <- Enum.with_index(@steps, 1)}
          class="learn-step"
          data-replay-step={number}
        >
          <button type="button" class="learn-step-go">{step.title}</button>
          <span hidden>{step.brief}</span>
        </li>
      </ol>
      <p class="sr-only" aria-live="polite" data-replay-live></p>
    </div>
    """
  end

  # A seat's name, and beside it what the hand puts there as it is played:
  # what the player says when bidding, the bid that won with its trump, the
  # tricks taken, and the deck by the dealer.
  attr :name, :string, required: true
  attr :seat, :string, required: true
  attr :hand, :map, required: true

  defp seat_head(assigns) do
    bid = Enum.find_value(assigns.hand.bids, &(&1.seat == assigns.seat && &1.bid))
    assigns = assign(assigns, :said, if(bid > 0, do: "Bid #{bid}", else: "Pass"))

    ~H"""
    <span class="learn-seat-head">
      <span class="learn-seat-name">{@name}</span>
      <span class="learn-seat-aside">
        <span class="learn-seat-say" data-replay-say hidden>{@said}</span>
        <span
          :if={@seat == @hand.bidder}
          class={["learn-seat-say", @hand.trump in [:hearts, :diamonds] && "learn-card-red"]}
          data-replay-bid
          hidden
        >
          {@hand.bid} <.pip suit={@hand.trump} /><span class="sr-only">{suit_name(@hand.trump)}</span>
        </span>
        <span class="learn-seat-tricks" data-replay-tricks></span>
      </span>
      <span :if={@seat == @hand.dealer} class="learn-seat-dealer" data-replay-dealer hidden>
        <span class="learn-seat-deck" data-replay-deck></span> Dealer
      </span>
    </span>
    """
  end

  # A seat's cards, face down: drawn one by one, and counted for a reader
  # who cannot see them.
  attr :count, :integer, required: true

  defp seat_cards(assigns) do
    ~H"""
    <span class="learn-seat-cards">
      <span :for={_ <- 1..@count} class="learn-seat-card"></span>
      <span class="sr-only">{@count} cards</span>
    </span>
    """
  end

  # The turn passing from each seat to the one on its left: four arcs of one
  # ellipse about the middle of the table, in the corners between the seats.
  # Screen angles run clockwise (y points down), from the seat on the right.
  @turn_radii {118, 79}
  defp seat_turns do
    {rx, ry} = @turn_radii

    point = fn degrees ->
      rad = degrees * :math.pi() / 180
      "#{Float.round(150 + rx * :math.cos(rad), 1)} #{Float.round(106 + ry * :math.sin(rad), 1)}"
    end

    for from <- [28, 118, 208, 298] do
      "M#{point.(from)}A#{rx} #{ry} 0 0 1 #{point.(from + 36)}"
    end
  end

  @doc "The suit's name, e.g. for the caption of a row of cards."
  def suit_name(suit), do: Map.fetch!(@suit_names, suit)

  @doc "The suits of a row of the card orders, by name: \"Clubs or Spades\"."
  def suit_names(suits), do: Enum.map_join(suits, " or ", &suit_name/1)

  @doc "A score change as the table shows it: +25, −20 (a real minus), 0."
  def signed(points) when points > 0, do: "+#{points}"
  def signed(points) when points < 0, do: "−#{abs(points)}"
  def signed(0), do: "0"
end
