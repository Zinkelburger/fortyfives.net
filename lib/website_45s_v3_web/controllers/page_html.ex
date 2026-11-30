defmodule Website45sV3Web.PageHTML do
  use Website45sV3Web, :html

  import Website45sV3Web.PlayAlongComponents, only: [play_along: 1, try_trick: 1]

  alias Website45sV3.Game.Card

  embed_templates "page_html/*"

  @rank_letters %{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}
  @rank_names %{1 => "Ace", 11 => "Jack", 12 => "Queen", 13 => "King"}
  @suit_names %{hearts: "Hearts", diamonds: "Diamonds", clubs: "Clubs", spades: "Spades"}

  @doc """
  A card on the rules page: its rank and suit on a small card face. With
  `suit={false}` only the rank shows, for a row that is all one suit (the
  ace of hearts keeps its heart there, being the one card from elsewhere).
  """
  attr :card, Card, required: true
  attr :suit, :boolean, default: true
  attr :class, :string, default: nil

  def rule_card(assigns) do
    card = assigns.card
    rank = Map.get(@rank_letters, card.value, Integer.to_string(card.value))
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
    <span class={["learn-card", @red && "learn-card-red", @class]}>
      <span aria-hidden="true">{@rank}</span><.pip :if={@show_suit} suit={@card.suit} /><span class="sr-only">{@label}</span>
    </span>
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

  @doc """
  The Trump card order (`RulesGuide.trump_rows/0`): a row a suit, highest
  first, the top three standing apart from the rest of the suit.
  """
  attr :rows, :list, required: true

  def trump_ranks(assigns) do
    ~H"""
    <div class="learn-ranks">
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

  @doc """
  The Off suit card order (`RulesGuide.off_suit_rows/0`). The 5, the Jack
  and the Ace are marked: they are the cards that sit somewhere else when
  the suit is trump.
  """
  attr :rows, :list, required: true

  def off_suit_ranks(assigns) do
    ~H"""
    <div class="learn-ranks">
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
          No ace: the Ace of Hearts is always a trump.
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

  @doc "The Print button of a page that prints well: the rules, the cheat sheet."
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
  The four seats of a partners game, the reader at the bottom: each pair of
  partners joined across the table, and the way the deal and play go round.
  """
  def seats(assigns) do
    ~H"""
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
        <span class="learn-seat learn-seat-top learn-seat-us">
          <span class="learn-seat-name">Partner</span>
          <.seat_cards count={5} />
        </span>
        <span class="learn-seat learn-seat-left">
          <span class="learn-seat-name">Opponent</span>
          <.seat_cards count={5} />
        </span>
        <span class="learn-seat learn-seat-kitty">
          <.seat_cards count={3} />
          <span class="learn-seat-label">Kitty</span>
        </span>
        <span class="learn-seat learn-seat-right">
          <span class="learn-seat-name">Opponent</span>
          <.seat_cards count={5} />
        </span>
        <span class="learn-seat learn-seat-you learn-seat-us">
          <span class="learn-seat-name">You</span>
          <.seat_cards count={5} />
        </span>
      </div>
      <figcaption>
        Partners sit across from each other. <br /> The game moves clockwise (to the left). <br />
        Each player is dealt 5 cards, and 3 cards are dealt to the Kitty.
      </figcaption>
    </figure>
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
