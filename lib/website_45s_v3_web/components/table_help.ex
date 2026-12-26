defmodule Website45sV3Web.TableHelp do
  @moduledoc """
  Help at the game table: the numbered marks that point a new player at
  what to tap (`step_mark/1`) and the `?` dialog (`help_panel/1`): the four
  parts of a hand, then Cards and Table to look things up, in a list beside
  the one that is open, and for a player alone with bots, Watch bots. The rules it prints are `RulesGuide`'s, so a rule is
  still written once.
  """
  use Phoenix.Component

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.Variant
  alias Website45sV3Web.RulesGuide

  @tabs [bid: "Bid", keep: "Keep", play: "Play", score: "Score", cards: "Cards", table: "Table"]
  @symbols %{hearts: "♥", diamonds: "♦", clubs: "♣", spades: "♠"}
  @ranks %{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}

  # What to tap, in order, for each thing a player does at the table. The
  # marks on the table and the steps in the dialog are these same words.
  @steps %{
    bid: [bid: "Tap a bid amount", trump: "Tap a trump suit", confirm: "Tap Confirm Bid"],
    bagged: [trump: "Tap a trump suit", confirm: "Tap Confirm Bid"],
    pass: [pass: "Tap Pass", confirm: "Tap Confirm Pass"],
    keep: [cards: "Tap cards to keep", confirm: "Tap Keep"],
    play: [cards: "Tap a card to play", confirm: "Tap Play Card"]
  }

  @doc "The dialog's parts, as `{key, title}`."
  def tabs, do: @tabs

  @doc "The dialog's part for a phase of the game."
  def tab_for(:bidding), do: :bid
  def tab_for(:discard), do: :keep
  def tab_for(:playing), do: :play
  def tab_for(_phase), do: :score

  @doc """
  The number and words of a step: `step(:bid, :trump)` is `{2, "Tap a trump suit"}`.
  `flow` is `:bid`, `:bagged` (the bid is 15 already), `:pass`, `:keep` or
  `:play`.
  """
  def step(flow, key) do
    steps = Map.fetch!(@steps, flow)
    {Enum.find_index(steps, &(elem(&1, 0) == key)) + 1, Keyword.fetch!(steps, key)}
  end

  @doc """
  A numbered mark beside the thing to tap next, with an arrow at it. It
  takes no taps and no room: it hangs off the row it is put in.
  """
  attr :id, :string, required: true
  attr :flow, :atom, required: true
  attr :step, :atom, required: true
  attr :point, :string, default: "down", values: ~w(down up)
  attr :class, :any, default: nil

  def step_mark(assigns) do
    {number, label} = step(assigns.flow, assigns.step)
    assigns = assign(assigns, number: number, label: label)

    ~H"""
    <span id={@id} class={["step-mark", "step-mark-#{@point}", @class]} role="status">
      <span class="step-num">{@number}<span class="sr-only">.</span></span>
      <span class="step-label">{@label}</span>
      <.arrow />
    </span>
    """
  end

  # Drawn pointing right; the mark turns it.
  defp arrow(assigns) do
    ~H"""
    <svg
      class="help-arrow"
      aria-hidden="true"
      xmlns="http://www.w3.org/2000/svg"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2.5"
      stroke-linecap="round"
      stroke-linejoin="round"
    >
      <path d="M4 12h15" /><path d="M13 6l6 6-6 6" />
    </svg>
    """
  end

  @doc "The link to the rules page, for the dialog's header: it is every part's."
  def rules_link(assigns) do
    ~H"""
    <a id="help-rules" class="help-more" href="/rules" target="_blank" rel="noopener">Full rules ↗</a>
    """
  end

  @doc """
  The `?` dialog: the parts of a hand down the left, the open one beside
  them. `now` is the part the game is in. `can_watch` adds Watch bots,
  which hands the seat to a bot (`GameController.watch/2`).
  """
  attr :tab, :atom, required: true
  attr :now, :atom, default: nil
  attr :game, :map, required: true
  attr :can_watch, :boolean, default: false

  def help_panel(assigns) do
    assigns =
      assign(assigns,
        tabs: @tabs,
        title: Keyword.fetch!(@tabs, assigns.tab),
        rule: rule(Keyword.fetch!(@tabs, assigns.tab), assigns.game[:variant])
      )

    ~H"""
    <div class="quick-rules help">
      <div class="help-rail" role="tablist" aria-label="Help" aria-orientation="vertical">
        <button
          :for={{key, title} <- @tabs}
          id={"help-tab-#{key}"}
          type="button"
          role="tab"
          class={[
            "help-tab",
            key in [:cards, :table] && "help-tab-ref",
            key == @now && "help-tab-now"
          ]}
          aria-selected={to_string(key == @tab)}
          aria-current={key == @now && "step"}
          aria-controls="help-pane"
          phx-click="help_tab"
          phx-value-tab={key}
        >
          <span :if={key == @now} class="help-now">Current</span>
          <span class="help-tab-title">{title}</span>
        </button>
        <button
          :if={@can_watch}
          id="help-watch"
          type="button"
          class="help-tab help-tab-ref help-watch"
          phx-click="watch"
        >Watch bots</button>
      </div>
      <div id="help-pane" class="help-pane" role="tabpanel" aria-labelledby={"help-tab-#{@tab}"}>
        <div class="help-head">
          <h3>{@title}</h3>
          <span :if={@tab == @now} class="help-now-pill">Current phase</span>
        </div>
        <p :if={@rule} class="help-rule">{@rule.brief} {@rule.detail}</p>
        <.pane tab={@tab} game={@game} />
      </div>
    </div>
    """
  end

  # The rule as it is in the game being played (`Website45sV3.Game.Variant`).
  defp rule(title, variant) do
    variant = variant || Variant.default()

    [teams: Variant.partners?(variant) && variant.sides, min_keep: variant.min_keep]
    |> RulesGuide.quick_rules()
    |> Enum.find(&(&1.title == title))
  end

  attr :tab, :atom, required: true
  attr :game, :map, required: true

  defp pane(%{tab: :bid} = assigns) do
    ~H"""
    <.steps flow={:bid} />
    <p class="help-note">Or tap Pass, then Confirm Pass.</p>
    """
  end

  defp pane(%{tab: :keep} = assigns) do
    ~H"""
    <.steps flow={:keep} />
    """
  end

  defp pane(%{tab: :play} = assigns) do
    assigns = assign(assigns, :trump, assigns.game[:trump])

    ~H"""
    <.steps flow={:play} />
    <p class="help-note">A dimmed card can't be played on this trick.</p>
    <div :if={@trump} class="help-ranks">
      <h4>Trump this hand, high to low</h4>
      <.rank_row suits={[@trump]} cards={RulesGuide.trump_order(@trump)} />
    </div>
    """
  end

  defp pane(%{tab: :score} = assigns) do
    ~H"""
    <dl class="help-points">
      <div :for={{what, points} <- RulesGuide.points()}>
        <dt>{what}</dt>
        <dd>{points}</dd>
      </div>
    </dl>
    <p class="help-note">Scores shows every hand.</p>
    """
  end

  defp pane(%{tab: :cards} = assigns) do
    assigns =
      assign(assigns, trump: RulesGuide.trump_rows(), off_suit: RulesGuide.off_suit_rows())

    ~H"""
    <div class="help-ranks">
      <h4>Trump, high to low</h4>
      <.rank_row :for={{suits, cards} <- @trump} suits={suits} cards={cards} />
      <h4>Off suit, high to low</h4>
      <.rank_row :for={{suits, cards} <- @off_suit} suits={suits} cards={cards} />
    </div>
    """
  end

  defp pane(%{tab: :table} = assigns) do
    solo = assigns.game[:turn_ends] == :pause

    assigns =
      assign(assigns,
        solo: solo,
        pausable: solo or assigns.game[:can_pause] == true,
        turn: duration(turn_ms(solo)),
        pause: duration(GameController.timing(:pause_timeout)),
        code: Website45sV3Web.TableLink.code(assigns.game)
      )

    ~H"""
    <dl class="help-facts">
      <div :if={!@solo}>
        <dt>Turn</dt>
        <dd>{@turn}. Then a bot plays your seat. Resume playing takes it back.</dd>
      </div>
      <div :if={@solo}>
        <dt>Turn</dt>
        <dd>{@turn}. Then the game pauses. Resume game starts it again.</dd>
      </div>
      <div :if={@solo}>
        <dt>Watch bots</dt>
        <dd>A bot plays your seat. Resume playing takes it back.</dd>
      </div>
      <div :if={@pausable}>
        <dt>Pause</dt>
        <dd>Holds the game for up to {@pause}.</dd>
      </div>
      <div :if={@pausable and !@solo}>
        <dt>A friend leaves</dt>
        <dd>The game pauses on their turn. Resume with bot goes on until they are back.</dd>
      </div>
      <div :if={@solo}>
        <dt>Redeal</dt>
        <dd>A new deal, until you bid.</dd>
      </div>
      <div>
        <dt>Left the page</dt>
        <dd>Rejoin Game, in the lobby.</dd>
      </div>
      <div :if={@code}>
        <dt>Invite</dt>
        <dd>Code {@code}.</dd>
      </div>
    </dl>
    """
  end

  defp turn_ms(true), do: GameController.timing(:solo_turn_timeout)
  defp turn_ms(false), do: GameController.timing(:idle_timeout)

  defp duration(ms) when ms >= 60_000 and rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)} min"
  defp duration(ms), do: "#{div(ms, 1000)} s"

  # What to tap, numbered and worded as on the table.
  attr :flow, :atom, required: true

  defp steps(assigns) do
    assigns = assign(assigns, :labels, @steps |> Map.fetch!(assigns.flow) |> Keyword.values())

    ~H"""
    <ol class="help-steps">
      <li :for={{label, number} <- Enum.with_index(@labels, 1)}>
        <span class="step-num" aria-hidden="true">{number}</span>{label}
      </li>
    </ol>
    """
  end

  attr :suits, :list, required: true
  attr :cards, :list, required: true

  defp rank_row(assigns) do
    assigns =
      assign(assigns,
        red: Enum.all?(assigns.suits, &(&1 in [:hearts, :diamonds])),
        symbols: Enum.map_join(assigns.suits, " ", &@symbols[&1]),
        names: Enum.map_join(assigns.suits, " and ", &Atom.to_string/1),
        ranks: Enum.map(assigns.cards, &rank(&1, assigns.suits))
      )

    ~H"""
    <p class="help-rank">
      <span class={["help-rank-suit", @red && "suit-red"]} aria-hidden="true">{@symbols}</span>
      <span class="sr-only">{@names}:</span>
      <span class="help-rank-cards">{Enum.join(@ranks, " ")}</span>
    </p>
    """
  end

  # A card of another suit in the row is the ace of hearts among the trumps.
  defp rank(%Card{value: value, suit: suit}, suits) do
    letter = Map.get(@ranks, value, Integer.to_string(value))
    if suit in suits, do: letter, else: letter <> @symbols[suit]
  end
end
