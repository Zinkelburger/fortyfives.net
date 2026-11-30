defmodule Website45sV3Web.RulesGuide do
  @moduledoc """
  The rules as the site states them. `quick_rules/1` is the short form,
  shown on the rules page and in the Quick rules dialogs; the rest is what
  the rules page (`page_html/learn.html.heex`) and the cheat sheet
  (`page_html/cheat_sheet.html.heex`) show that the game can check. The card orders are sorted by `Card`'s own ranking, the score rows
  are scored by `Rules.score_round/4`, and the example hand is the one
  `PlayAlong` plays, whose tricks `Rules.trick_winner/3` decides, so the
  page cannot say something the game does not do. `rules_guide_test.exs`
  and `play_along_test.exs` check the rest: that every play in the examples
  is one the game allows.
  """

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Rules

  # The page's parts, each with the sections inside it, as
  # `{anchor, title, [{anchor, title}]}`.
  @sections [
    {"glance", "At a glance", []},
    {"try", "Try a trick", []},
    {"cards", "Card ranks", [{"trump-order", "Trump"}, {"off-suit-order", "Off suit"}]},
    {"more", "More tricks", []},
    {"game", "The game",
     [
       {"deal", "The deal"},
       {"bidding", "Bidding"},
       {"discarding", "Discarding"},
       {"playing", "Playing"},
       {"reneging", "Reneging"},
       {"scoring", "Scoring"},
       {"winning", "Winning"}
     ]},
    {"example", "Example hand", []},
    {"questions", "Questions", []},
    {"online", "Playing online", []}
  ]

  @questions [
    {"What is the highest card in 45s?",
     "The 5 of trump. The Jack of trump is next, then the Ace of Hearts."},
    {"How many points win a game of 45s?",
     "120. A hand is worth 30: 5 a trick and 5 for the highest trump."},
    {"Is the Ace of Hearts always trump?",
     "Yes. It is the third-highest trump in every hand, below the 5 and the Jack of the suit named. Leading it leads trump."},
    {"What does bagged mean?", "The other three players passed, so the dealer has to bid 15."},
    {"What does set mean?",
     "The bidding team took less than it bid. It loses the amount of the bid and scores nothing for the hand."},
    {"What is holding?",
     "The dealer taking the bid at the amount already bid. Only the dealer can."},
    {"Do you have to trump if you cannot follow suit?",
     "No. With none of the suit led, you can play any card."},
    {"What does a bid of 30 take?",
     "All five tricks. The team that takes them all has also played the highest trump."},
    {"What if both teams reach 120 in the same hand?", "The bidding team wins."},
    {"Is there a joker?", "No. The deck is 52 cards."}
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

    [
      %{
        title: "Bid",
        brief: "#{bids}, or pass. The high bidder names trump.",
        detail:
          "The dealer may hold the high bid. If everyone passes, the dealer is bagged at #{least_bid}."
      },
      %{
        title: "Keep",
        brief:
          "The high bidder picks up the 3-card kitty. Everyone keeps #{min_keep}–5 cards and is dealt back up to 5.",
        detail: nil
      },
      %{
        title: "Play",
        brief: "Five tricks. Follow suit or play trump.",
        detail: "The 5, J and A♥ may renege when a lower trump is led."
      },
      %{
        title: "Score",
        brief: "5 a trick, 5 for the highest trump. First to 120.",
        detail:
          "Miss your bid and lose it. " <>
            if(teams,
              do: "If both teams get to 120, the bidders win.",
              else: "If several get to 120, the bidder wins."
            )
      }
    ]
  end

  @doc """
  The page's parts in order, as `{anchor, title, sections}`; each of a
  part's sections is `{anchor, title}`.
  """
  def sections, do: @sections

  @doc "The Questions section, as `{question, answer}`."
  def questions, do: @questions

  @doc """
  The questions as schema.org `FAQPage` JSON for the page's `<head>`, from
  the same list the page prints.
  """
  def questions_json_ld do
    Jason.encode!(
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
      },
      escape: :html_safe
    )
  end

  @doc """
  The cheat sheet as schema.org `BreadcrumbList` JSON: the sheet under the
  rules page, so a search result can show where it sits.
  """
  def cheat_sheet_json_ld do
    crumb = fn position, name, path ->
      %{
        "@type" => "ListItem",
        "position" => position,
        "name" => name,
        "item" => "https://fortyfives.net" <> path
      }
    end

    Jason.encode!(
      %{
        "@context" => "https://schema.org",
        "@type" => "BreadcrumbList",
        "itemListElement" => [
          crumb.(1, "Forty Fives", "/"),
          crumb.(2, "45s Rules", "/rules"),
          crumb.(3, "45s Cheat Sheet", "/rules/cheat-sheet")
        ]
      },
      escape: :html_safe
    )
  end

  @doc """
  A hand on the cheat sheet (`page_html/cheat_sheet.html.heex`), one line a
  term, as `{term, line}`: what the rules page says at length. The bids are
  the game's own.
  """
  def hand_facts do
    {low_bids, [top_bid]} = Enum.split(Rules.bid_values(), -1)

    [
      {"Deal", "5 cards each, 3 in the kitty."},
      {"Bid",
       "#{Enum.join(low_bids, ", ")} or #{top_bid}, or pass. Once around, from the dealer's left. The high bidder names trump."},
      {"Hold", "The dealer can take the bid at the amount already bid."},
      {"Bagged", "The other three pass: the dealer has to bid #{hd(low_bids)}."},
      {"Keep",
       "The high bidder picks up the kitty. Everyone keeps 1–5 cards and is dealt back up to 5."},
      {"Play",
       "The high bidder leads. Follow suit or play a trump. With none of the suit led, play any card."},
      {"Trump led", "Play a trump if you have one."},
      {"Renege",
       "The 5 of trump, the Jack of trump and the Ace of Hearts do not have to follow a lower trump. A higher one forces them out."},
      {"Score", "5 a trick and 5 for the highest trump played: 30 a hand."},
      {"Set", "A team that takes less than it bid loses the bid and scores nothing."},
      {"Game", "120. If both teams get there in the same hand, the bidders win."}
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

  @doc """
  Reneging cases with spades trump: the card led, a hand, and what the page
  says may be played from it (`:any` for the whole hand).
  """
  def renege_cases do
    [
      %{
        led: card(6, :spades),
        hand: [card(11, :spades), card(13, :diamonds), card(9, :hearts)],
        may_play: :any,
        says: "The Jack is your only trump and a lower trump is led. Play any card."
      },
      %{
        led: card(6, :spades),
        hand: [card(11, :spades), card(7, :spades), card(13, :diamonds)],
        may_play: [card(11, :spades), card(7, :spades)],
        says: "You also hold a lower trump. Play a trump: the 7 or the Jack."
      },
      %{
        led: card(5, :spades),
        hand: [card(11, :spades), card(13, :diamonds), card(9, :hearts)],
        may_play: [card(11, :spades)],
        says: "The 5 beats the Jack. Play the Jack."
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

  defp card(value, suit), do: Card.new(value, suit)
end
