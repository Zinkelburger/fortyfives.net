defmodule Website45sV3Web.CheatSheetLive do
  @moduledoc """
  The cheat sheet (`/rules/cheat-sheet`): the card orders, a hand line by
  line and the scoring on one page, for a table to print. What it shows is
  `RulesGuide`'s, like the rules page's.
  """
  use Website45sV3Web, :live_view

  alias Website45sV3Web.PageHTML
  alias Website45sV3Web.RulesGuide

  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "45s Cheat Sheet: Trump Order, Card Ranks and Scoring (Forty Fives)",
       meta_description:
         "Printable 45s cheat sheet (Forty Fives): trump order, off-suit card ranks, bids and scoring for the partners game to 120, on one page.",
       json_ld: RulesGuide.cheat_sheet_json_ld(),
       trump_rows: RulesGuide.trump_rows(),
       off_suit_rows: RulesGuide.off_suit_rows(),
       hand_facts: RulesGuide.hand_facts(),
       score_rows: RulesGuide.score_rows()
     )}
  end

  def render(assigns), do: PageHTML.cheat_sheet(assigns)
end
