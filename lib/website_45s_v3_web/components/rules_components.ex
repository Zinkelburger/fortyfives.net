defmodule Website45sV3Web.RulesComponents do
  @moduledoc """
  The rules in short, wherever the app shows them outside the rules page.
  The wording is `RulesGuide.quick_rules/1`, the same lines the rules page
  opens with, so a rule is written once.
  """
  use Phoenix.Component

  alias Website45sV3Web.RulesGuide

  @doc """
  The Quick rules of a dialog: the four lines in full and a link to the
  rules page. `lead` goes before the lines and the inner block after them,
  for what only one board has to say.
  """
  attr :teams, :boolean, default: true
  attr :min_keep, :integer, default: 1
  slot :lead
  slot :inner_block

  def quick_rules(assigns) do
    assigns =
      assign(assigns,
        rules: RulesGuide.quick_rules(teams: assigns.teams, min_keep: assigns.min_keep)
      )

    ~H"""
    <div class="quick-rules">
      {render_slot(@lead)}
      <p :for={rule <- @rules}>
        <strong>{rule.title}</strong>
        {rule.brief} {rule.detail}
      </p>
      {render_slot(@inner_block)}
      <a href="/rules" target="_blank" rel="noopener">Full rules ↗</a>
    </div>
    """
  end
end
