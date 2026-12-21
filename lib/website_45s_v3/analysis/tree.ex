defmodule Website45sV3.Analysis.Tree do
  @moduledoc """
  The analysis board's moves as a tree, like a chess analysis board: the game
  as played is the mainline (every node's first child), and a different move
  from any position is a variation beside it.

  Nodes have integer ids that stay put while the tree changes; the root, id
  0, is the deal before any move. A node is `%{action:, parent:, children:}`
  with its children in order, the first being the line that continues it.
  Two keeps of the same cards are the same move, in whatever order.

  The tree only holds moves; `Website45sV3.Analysis.Engine` replays them.
  """

  @root 0

  defstruct nodes: %{0 => %{action: nil, parent: nil, children: []}}, next: 1

  @type id :: non_neg_integer()
  @type t :: %__MODULE__{nodes: %{id() => map()}, next: pos_integer()}

  def root, do: @root

  @doc "A tree whose mainline is `actions`."
  def from_line(actions) do
    {tree, _} = Enum.reduce(actions, {%__MODULE__{}, @root}, fn a, {t, id} -> add(t, id, a) end)
    tree
  end

  @doc "A keep's cards in order, so two keeps of the same cards are the same move."
  def normalize({:keep, seat, cards}), do: {:keep, seat, Enum.sort(cards)}
  def normalize(action), do: action

  def action(%__MODULE__{nodes: nodes}, id), do: nodes[id].action
  def parent(%__MODULE__{nodes: nodes}, id), do: nodes[id].parent
  def children(%__MODULE__{nodes: nodes}, id), do: nodes[id].children
  def has?(%__MODULE__{nodes: nodes}, id), do: Map.has_key?(nodes, id)

  @doc "The child of `parent` that plays `action`, or nil."
  def child(%__MODULE__{} = tree, parent, action) do
    action = normalize(action)
    Enum.find(children(tree, parent), &(normalize(action(tree, &1)) == action))
  end

  @doc """
  `{tree, id}` for `action` played at `parent`: the child that already plays
  it, or a new one after the others (the first child is the mainline).
  """
  def add(%__MODULE__{nodes: nodes, next: next} = tree, parent, action) do
    case child(tree, parent, action) do
      nil ->
        node = %{action: action, parent: parent, children: []}

        nodes =
          nodes
          |> Map.put(next, node)
          |> Map.update!(parent, &%{&1 | children: &1.children ++ [next]})

        {%{tree | nodes: nodes, next: next + 1}, next}

      id ->
        {tree, id}
    end
  end

  @doc "The ids from the first move to `id` (the root's path is empty)."
  def path(_tree, @root), do: []
  def path(tree, id), do: path(tree, parent(tree, id), [id])

  defp path(_tree, @root, acc), do: acc
  defp path(tree, id, acc), do: path(tree, parent(tree, id), [id | acc])

  @doc "The moves that lead to `id`."
  def actions(tree, id), do: Enum.map(path(tree, id), &action(tree, &1))

  @doc "The ids that continue `id` along first children."
  def continuation(tree, id) do
    case children(tree, id) do
      [first | _] -> [first | continuation(tree, first)]
      [] -> []
    end
  end

  @doc "The line through `id`: its path and then its continuation."
  def line(tree, id), do: path(tree, id) ++ continuation(tree, id)

  @doc "The game as played: the root's continuation."
  def mainline(tree), do: continuation(tree, @root)

  @doc "Whether `id` is on the mainline."
  def mainline?(_tree, @root), do: true

  def mainline?(tree, id) do
    p = parent(tree, id)
    hd(children(tree, p)) == id and mainline?(tree, p)
  end

  @doc """
  Moves the variation holding `id` one place up among its siblings, at the
  nearest position where it is not already first; with `all: true`, up to
  first at every position, which makes it the mainline.
  """
  def promote(tree, id, opts \\ [])
  def promote(tree, @root, _opts), do: tree

  def promote(tree, id, opts) do
    p = parent(tree, id)

    case children(tree, p) do
      [^id | _] ->
        promote(tree, p, opts)

      kids ->
        i = Enum.find_index(kids, &(&1 == id))
        kids = kids |> List.delete_at(i) |> List.insert_at(if(opts[:all], do: 0, else: i - 1), id)
        tree = put_children(tree, p, kids)
        if opts[:all], do: promote(tree, p, opts), else: tree
    end
  end

  @doc "Removes `id` and everything after it. The root stays."
  def delete(tree, @root), do: tree

  def delete(%__MODULE__{} = tree, id) do
    p = parent(tree, id)
    tree = put_children(tree, p, List.delete(children(tree, p), id))
    %{tree | nodes: Map.drop(tree.nodes, subtree(tree, id))}
  end

  defp subtree(tree, id), do: [id | Enum.flat_map(children(tree, id), &subtree(tree, &1))]

  defp put_children(tree, id, kids),
    do: %{tree | nodes: Map.update!(tree.nodes, id, &%{&1 | children: kids})}

  @doc "Every node id in order: each node before its children, first child first."
  def preorder(tree, id \\ @root),
    do: [id | Enum.flat_map(children(tree, id), &preorder(tree, &1))]

  @doc "How many moves the tree holds."
  def size(%__MODULE__{nodes: nodes}), do: map_size(nodes) - 1
end
