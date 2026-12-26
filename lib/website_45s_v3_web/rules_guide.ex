defmodule Website45sV3Web.RulesGuide do
  @moduledoc """
  The rules as the site states them. `quick_rules/1` is the short form,
  shown on the rules page and in the Quick rules dialogs; the rest is what
  the rules page (`page_html/learn.html.heex`) shows that the game can
  check. The card orders are sorted by `Card`'s own ranking, the score rows
  are scored by `Rules.score_round/4`, and the example hand is the one
  `PlayAlong` plays, whose tricks `Rules.trick_winner/3` decides, so the
  page cannot say something the game does not do. `rules_guide_test.exs`
  and `play_along_test.exs` check the rest: that every play in the examples
  is one the game allows.
  """

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Rules

  @doc """
  The page's layout, one up whenever its sections move: the rules report
  compares how far readers get within one layout only. /rules page views
  and the page's section reads carry it (`LearnLive`, `rules_nav.mjs`).
  """
  def layout, do: 4

  # The five steps of a hand, as `{anchor, title}`. The same five words
  # name them wherever the page goes through a hand: At a glance, the
  # numbered steps and the example hand.
  @steps [
    {"deal", "Deal"},
    {"bid", "Bid"},
    {"keep", "Keep"},
    {"play", "Play"},
    {"score", "Score"}
  ]

  @deal_brief "Each player gets 5 cards, and 3 go face down in the kitty."
  @high_trump_bonus "The highest trump played earns 5 bonus points for its team."

  # The page's parts, each with the sections inside it, as
  # `{anchor, title, [{anchor, title}]}` for the contents links.
  @sections [
    {"hand", "How a hand works",
     Enum.flat_map(@steps, fn
       {"play", _title} = step -> [step, {"reneging", "Reneging"}]
       step -> [step]
     end)},
    {"cards", "Card ranks", [{"trump-order", "Trump"}, {"off-suit-order", "Off suit"}]},
    {"example", "Example hand", []},
    {"questions", "Questions", []},
    {"online", "Playing online", []}
  ]

  @questions [
    {"What is the highest card in 45s?",
     "The 5 of trump is the highest card. The Jack of trump is next, then the Ace of Hearts."},
    {"How many points win a game of 45s?",
     "The first team to 120 points wins. A hand is worth up to 30 points: 5 for each trick and 5 for the highest trump played."},
    {"Is the Ace of Hearts always trump?",
     "Yes. It is the third-highest trump in every hand, below the 5 and the Jack of the suit named. Leading it leads trump."},
    {"What does bagged mean?", "The other three players passed, so the dealer has to bid 15."},
    {"What does set mean?",
     "The bidding team took less than it bid. It loses the amount of the bid and scores nothing for the hand."},
    {"Do you have to trump if you cannot follow suit?",
     "No. If you have none of the suit led, you can play any card."},
    {"What does a bid of 30 take?", "A bid of 30 needs all five tricks and the highest trump."},
    {"What if both teams reach 120 in the same hand?", "The bidding team wins."},
    {"Is there a joker?", "No. The deck is 52 cards."},
    {"If no one plays a trump in all 5 tricks, who has the high card?",
     "No one scores the bonus. When no trump is played, only the five tricks score, for a total of 25 points."}
  ]

  @doc """
  The game in four lines (Bid, Keep, Play, Score), for every place that
  states the rules in short: At a glance on the rules page, and the Quick
  rules dialogs of the table and of the analysis board
  (`RulesComponents.quick_rules/1`). Each line has a `:brief`, enough to
  follow a hand, and a `:detail` with what the brief leaves out; the page
  shows the briefs and the dialogs show both. Rules wording that is wanted
  anywhere else belongs here, not written again where it is shown.

  The partners game is the default. The analysis board's other games pass
  `teams: false` (every player for themselves) and their `min_keep`.
  """
  def quick_rules(opts \\ []) do
    teams = Keyword.get(opts, :teams, true)
    min_keep = Keyword.get(opts, :min_keep, 1)
    {low_bids, [top_bid]} = Enum.split(Rules.bid_values(), -1)
    bids = "#{Enum.join(low_bids, ", ")} or #{top_bid}"
    least_bid = hd(low_bids)

    high_trump_bonus =
      if teams,
        do: high_trump_bonus(),
        else: "The highest trump played earns its player 5 bonus points."

    [
      %{
        title: "Bid",
        brief: "Each player bids #{bids}, or passes. The high bidder names trump.",
        detail: "If everyone else passes, the dealer is bagged at #{least_bid} and has to bid it."
      },
      %{
        title: "Keep",
        brief:
          "The high bidder picks up the 3-card kitty. Everyone keeps #{min_keep}–5 cards and is dealt back up to 5.",
        detail: nil
      },
      %{
        title: "Play",
        brief:
          "A hand is five tricks. Follow the suit led or play a trump. If you have none of that suit, you can play any card.",
        detail: "The 5, the Jack and the Ace of Hearts can renege when a lower trump is led."
      },
      %{
        title: "Score",
        brief: "Each trick is worth 5 points. #{high_trump_bonus} The first to 120 wins.",
        detail:
          "If the bidder takes less than the bid, they lose that many points. " <>
            several_reach_120(teams)
      }
    ]
  end

  defp several_reach_120(false), do: "If several get to 120, the bidder wins."
  defp several_reach_120(3), do: "If more than one team gets to 120, the bidders win."
  defp several_reach_120(_two), do: "If both teams get to 120, the bidders win."

  @doc """
  The page's parts in order, as `{anchor, title, sections}`; each of a
  part's sections is `{anchor, title}`.
  """
  def sections, do: @sections

  @doc "The five steps of a hand in order, as `{anchor, title}`."
  def steps, do: @steps

  @doc "The five-point bonus for the highest trump actually played in a partners hand."
  def high_trump_bonus, do: @high_trump_bonus

  @doc """
  At a glance on the rules page: the deal, then the Quick rules' briefs
  (`quick_rules/1`), one line for each of the five steps and in their order.
  """
  def glance do
    [
      %{title: "Deal", brief: @deal_brief}
      | Enum.map(quick_rules(), &Map.take(&1, [:title, :brief]))
    ]
  end

  @doc "The Questions section, as `{question, answer}`."
  def questions, do: @questions

  @doc """
  The questions as schema.org `FAQPage` data for the page's `<head>`, from
  the same list the page prints. The root layout encodes it.
  """
  def questions_json_ld do
    %{
      "@context" => "https://schema.org",
      "@type" => "FAQPage",
      "mainEntity" =>
        for {question, answer} <- @questions do
          %{
            "@type" => "Question",
            "name" => question,
            "acceptedAnswer" => %{"@type" => "Answer", "text" => answer}
          }
        end
    }
  end

  @doc """
  What scores what, as `{what, points}` rows to look up: the numbers of the
  Score rule (`quick_rules/1`), with the 30 there are to take in a hand.
  """
  def points do
    [
      {"Each trick", 5},
      {"Highest trump", 5},
      {"Available per hand", 30},
      {"To win", Rules.winning_score()}
    ]
  end

  @doc """
  The rows of the Trump card order, as `{suits, cards}`: clubs and spades
  rank alike and share a row.
  """
  def trump_rows do
    [
      {[:hearts], trump_order(:hearts)},
      {[:diamonds], trump_order(:diamonds)},
      {[:clubs, :spades], trump_order(:spades)}
    ]
  end

  @doc "The rows of the Off suit card order, as `{suits, cards}`."
  def off_suit_rows do
    [
      {[:hearts], off_suit_order(:hearts)},
      {[:diamonds], off_suit_order(:diamonds)},
      {[:clubs, :spades], off_suit_order(:spades)}
    ]
  end

  @doc "The trumps when `suit` is trump, highest first."
  def trump_order(suit) do
    ace_of_hearts = Card.new(1, :hearts)

    suit
    |> suit_cards()
    |> then(&if(suit == :hearts, do: &1, else: [ace_of_hearts | &1]))
    |> Enum.sort_by(&Card.eval_trump({&1.suit, &1.value}, suit), :desc)
  end

  @doc """
  The cards of `suit` when another suit is trump, highest first. The ace of
  hearts is never among them: it is always a trump.
  """
  def off_suit_order(suit) do
    suit
    |> suit_cards()
    |> Enum.reject(&Card.ace_of_hearts?/1)
    |> Enum.sort_by(&Card.eval_offsuite({&1.suit, &1.value}), :desc)
  end

  defp suit_cards(suit), do: for(value <- 1..13, do: Card.new(value, suit))

  @doc "The three trumps that can renege, highest first: 5, Jack, Ace of Hearts."
  def top_trumps, do: Enum.take(trump_order(:spades), 3)

  @doc """
  Reneging cases with spades trump: the card led, a hand, the cards the
  page shows as playable from it (`:any` for the whole hand), the verdict
  and why.
  """
  def renege_cases do
    [
      %{
        led: card(6, :spades),
        hand: [card(11, :spades), card(13, :diamonds), card(9, :hearts)],
        may_play: :any,
        verdict: "You can renege",
        says:
          "Spades were led. Normally you would have to follow with a spade. But the Jack is higher than the 6, so you can choose to renege: you can keep the Jack and play the King or the 9."
      },
      %{
        led: card(5, :spades),
        hand: [card(11, :spades), card(13, :diamonds), card(9, :hearts)],
        may_play: [card(11, :spades)],
        verdict: "You cannot renege",
        says: "The 5 is higher than the Jack, so the Jack has to follow (it cannot renege)."
      }
    ]
  end

  @doc """
  Hands as the scoring table shows them: the bid, the points each team took,
  and what `Rules.score_round/4` gives each team for it.
  """
  def score_rows do
    for {bid, bidders, others} <- [{20, 25, 5}, {25, 20, 10}, {30, 30, 0}, {15, 10, 20}] do
      seats = ["bidder", "left", "partner", "right"]

      %{changes: changes} =
        Rules.score_round(
          %{team1: bidders, team2: others},
          %{team1: 0, team2: 0},
          {bid, "bidder", :spades},
          seats
        )

      %{
        bid: bid,
        took: bidders,
        other_took: others,
        bidders: changes.team1,
        others: changes.team2
      }
    end
  end

  @doc """
  The hand the page plays through, as the Example hand section lists it:
  the play-along hand (`PlayAlong.script/0`) with each trick's plays, its
  winner and a note. "You" and Partner play against Opponent 1 and Opponent 2.
  """
  def example, do: Website45sV3Web.PlayAlong.script()

  # The seats of the Setup figure, clockwise from the reader, in the order
  # of the example hand's players.
  @replay_seats ~w(you left top right)

  @doc """
  The example hand as the Setup figure plays it back
  (`PageHTML.seats/1`, `assets/js/hand_replay.mjs`): who deals, bids,
  keeps how many, plays in what order and takes each trick, and the score.
  Cards in hand stay face down; `faces` holds the cards of each trick, as
  `{seat, card}` in the order played, which turn up as they reach the
  middle. Players are named by their seat in the figure.
  """
  def replay do
    hand = example()
    seat = Map.new(Enum.zip(hand.players, @replay_seats))

    %{
      seats: @replay_seats,
      dealer: seat[hand.dealer],
      bidder: seat[hand.bidder],
      bid: hand.bid,
      trump: hand.trump,
      bids: for({player, bid} <- hand.bids, do: %{seat: seat[player], bid: bid}),
      kept: Map.new(hand.kept, fn {player, kept} -> {seat[player], kept} end),
      tricks:
        for trick <- hand.tricks do
          %{
            plays: for({player, _card} <- trick.plays, do: seat[player]),
            winner: seat[trick.winner]
          }
        end,
      faces:
        for trick <- hand.tricks do
          for {player, card} <- trick.plays, do: {seat[player], card}
        end,
      scores: %{us: hand.changes.team1, them: hand.changes.team2}
    }
  end

  defp card(value, suit), do: Card.new(value, suit)
end
