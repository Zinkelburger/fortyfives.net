defmodule Website45sV3.Analysis.Advisor do
  @moduledoc """
  The bots and the analysis behind the board.

  The trained network for the variant values every legal choice for a seat,
  from what that seat may know: expected points for the hand, as the seat's
  result against the table (in partners, its team's score change minus the
  opponents'; in cutthroat, its own change minus the average of the
  others').

  The board does not run the networks on the server. `plan/2` works out the
  inputs for every choice, `query/1` is what the browser evaluates
  (assets/js/analysis_net.mjs, with the weight file from `weights_path/1`),
  and `options_from/2` reads its answer back. `options/2` does the same on
  the server, for tests and tools. `move/3` picks a bot move from the
  options, or the site's own bot's move when there are none.
  """
  alias Website45sV3.Analysis.CtPolicy
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Equivalent
  alias Website45sV3.Analysis.Heuristic
  alias Website45sV3.Analysis.Net
  alias Website45sV3.Analysis.TeamPolicy

  # The networks are trained on points / 30.
  @scale 30

  @typedoc "An action with its value in points."
  @type option :: %{action: Engine.action(), points: float()}

  @typedoc """
  The network inputs for every legal choice of one seat (see `Net.values/2`),
  and the groups of equivalent cards for a play (see `Equivalent`).
  """
  @type plan :: %{variant: String.t(), groups: [map()], same: [[Engine.action()]]}

  @doc "Whether a trained network exists for the variant."
  def available?(variant), do: policy(variant) != nil

  defp policy(variant) do
    case Net.policy(variant.id) do
      %{} = policy -> policy
      _ -> nil
    end
  end

  @doc "Where the browser fetches the weights the bots play with, or nil when the variant has none."
  def weights_path(variant), do: path(variant.id)

  @doc """
  Where the browser fetches the weights for the board's own values (hints and
  review): the variant's display nets (`<variant>_values.bin`, see `Net`) when
  there are some, else the bots' weights. Both take the same plans.
  """
  def values_path(variant), do: path(variant.id <> "_values") || weights_path(variant)

  defp path(name) do
    case Net.weights_file(name) do
      %{name: file} -> "/analysis/weights/" <> file
      nil -> nil
    end
  end

  @doc "The policy behind `values_path/1`, for valuing on the server."
  def values_policy(variant), do: Net.policy(variant.id <> "_values") || policy(variant)

  @doc """
  The network inputs for every legal choice of `seat`, keyed by action, or
  nil when the seat has no decision or no network is available.
  """
  @spec plan(Engine.t(), non_neg_integer()) :: plan() | nil
  def plan(%Engine{} = state, seat) do
    with policy when policy != nil <- policy(state.variant),
         decision when decision != nil <- Engine.decision(state, seat) do
      %{
        variant: state.variant.id,
        groups: groups(state, policy, seat, decision),
        same: same(state, seat, decision)
      }
    else
      _ -> nil
    end
  end

  defp groups(state, policy, seat, {:bid, legal}) do
    view = Engine.bid_view(state, seat)
    legal = MapSet.new(legal)

    plan =
      if policy.kind == :team,
        do: TeamPolicy.bid_plan(policy, team_view(view)),
        else: CtPolicy.bid_plan(policy, view)

    keyed(plan, fn bid -> if MapSet.member?(legal, bid), do: {:bid, seat, bid} end)
  end

  defp groups(state, policy, seat, {:keep, _cards, _min}) do
    view = Engine.keep_view(state, seat)

    plan =
      if policy.kind == :team,
        do: TeamPolicy.keep_plan(policy, team_view(view)),
        else: CtPolicy.keep_plan(policy, view)

    keyed(plan, &{:keep, seat, &1})
  end

  defp groups(state, policy, seat, {:play, _legal}) do
    view = Engine.play_view(state, seat)

    plan =
      if policy.kind == :team,
        do: TeamPolicy.card_plan(policy, team_view(view)),
        else: CtPolicy.card_plan(policy, view)

    keyed(plan, &{:play, seat, &1})
  end

  # Equivalent plays, judged from what the seat can see.
  defp same(state, seat, {:play, legal}) do
    out =
      Enum.map(state.hist, &elem(&1, 1)) ++ state.hands[seat] ++ Map.get(state.discards, seat, [])

    for group <- Equivalent.groups(legal, out, state.trump),
        do: Enum.map(group, &{:play, seat, &1})
  end

  defp same(_state, _seat, _decision), do: []

  # Keys each candidate by its action, dropping those `to_action` returns nil
  # for, and groups left with no candidate.
  defp keyed(plan, to_action) do
    for group <- plan,
        cands = for({key, inputs} <- group.cands, a = to_action.(key), do: {a, inputs}),
        cands != [],
        do: %{group | cands: cands}
  end

  @doc "What the browser evaluates for a plan: per group, its net, base inputs and candidates' inputs."
  def query(%{groups: groups}) do
    Enum.map(groups, fn g ->
      %{net: Atom.to_string(g.net), base: g.base, cands: Enum.map(g.cands, &elem(&1, 1))}
    end)
  end

  @doc """
  The options from the browser's values for a plan's query (a list of
  numbers per group), best first; `:error` when they do not fit the plan.
  """
  @spec options_from(plan(), term()) :: {:ok, [option()]} | :error
  def options_from(%{groups: groups} = plan, values)
      when is_list(values) and length(values) == length(groups) do
    groups
    |> Enum.zip(values)
    |> Enum.reduce_while([], fn
      {%{cands: cands}, vals}, acc when is_list(vals) and length(vals) == length(cands) ->
        if Enum.all?(vals, &is_number/1),
          do: {:cont, [Enum.zip_with(cands, vals, fn {a, _}, q -> {a, q * 1.0} end) | acc]},
          else: {:halt, :error}

      _, _acc ->
        {:halt, :error}
    end)
    |> case do
      :error -> :error
      valued -> {:ok, valued |> Enum.reverse() |> Enum.concat() |> ranked(plan)}
    end
  end

  def options_from(_plan, _values), do: :error

  @doc """
  Every legal choice for `seat`, best first, valued on the server; `[]` when
  the seat has no decision or no network is available. The board asks the
  browser instead; this is for tests and tools.
  """
  def options(%Engine{} = state, seat) do
    case plan(state, seat) do
      nil -> []
      plan -> state.variant |> values_policy() |> Net.values(plan.groups) |> ranked(plan)
    end
  end

  # Best first. Equivalent cards all take the best value among them; the
  # network's own value breaks the tie, so a bot still plays its own pick.
  defp ranked(valued, plan) do
    best =
      for group <- Map.get(plan, :same, []),
          q = valued |> Enum.filter(&(elem(&1, 0) in group)) |> Enum.map(&elem(&1, 1)),
          q != [],
          top = Enum.max(q),
          action <- group,
          into: %{},
          do: {action, top}

    valued
    |> Enum.map(fn {action, q} ->
      {%{action: action, points: Map.get(best, action, q) * @scale}, q}
    end)
    |> Enum.sort_by(fn {o, q} -> {o.points, q} end, :desc)
    |> Enum.map(&elem(&1, 0))
  end

  # The partnership network reads team totals.
  defp team_view(view) do
    view =
      if Map.has_key?(view, :tricks) do
        t = view.tricks
        %{view | tricks: {elem(t, 0) + elem(t, 2), elem(t, 1) + elem(t, 3)}}
      else
        view
      end

    %{view | score: {elem(view.score, 0), elem(view.score, 1)}}
  end

  @doc """
  A bot's move for `seat`: the best of `options` (the network's values for
  the seat, for a strong bot), else the site bot's move.
  """
  def move(%Engine{} = state, seat, options \\ []) do
    case options do
      [%{action: action} | _] -> action
      _ -> site_move(state, seat)
    end
  end

  defp site_move(state, seat) do
    case Engine.decision(state, seat) do
      {:bid, _} -> {:bid, seat, Heuristic.bid(Engine.bid_view(state, seat))}
      {:keep, _, _} -> {:keep, seat, Heuristic.keep(Engine.keep_view(state, seat))}
      {:play, _} -> {:play, seat, Heuristic.play(Engine.play_view(state, seat))}
      nil -> nil
    end
  end

  ## Judging a move

  @doc """
  How much a move gave away against the best choice, in points, and its
  class: `:best`, `:good`, `:inaccuracy`, `:mistake` or `:blunder`.
  """
  def judge([], _action), do: nil

  def judge([best | _] = options, action) do
    chosen = Enum.find(options, &same?(&1.action, action))

    if chosen do
      loss = max(best.points - chosen.points, 0.0)
      best? = chosen == best or chosen.points >= best.points
      %{best: best, chosen: chosen, loss: loss, class: class(loss, best?)}
    end
  end

  defp same?({:keep, s, a}, {:keep, s, b}), do: Enum.sort(a) == Enum.sort(b)
  defp same?(a, b), do: a == b

  # A trick is worth 5 and a set bid usually 20 or more, so these are points
  # a player at the table would notice.
  def class(_loss, true), do: :best
  def class(loss, _) when loss < 1.5, do: :good
  def class(loss, _) when loss < 4, do: :inaccuracy
  def class(loss, _) when loss < 8, do: :mistake
  def class(_loss, _), do: :blunder

  @doc "Accuracy of a list of judged moves, 0–100: each move scores 100·e^(−loss/8)."
  def accuracy([]), do: nil

  def accuracy(judged) do
    total = Enum.reduce(judged, 0.0, fn j, acc -> acc + 100 * :math.exp(-j.loss / 8) end)
    round(total / length(judged))
  end
end
