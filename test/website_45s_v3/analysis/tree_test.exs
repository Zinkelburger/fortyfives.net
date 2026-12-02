defmodule Website45sV3.Analysis.TreeTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Analysis.Tree

  # a1 a2 a3 is the game; b2 is played instead of a2, c3 instead of a3, and
  # d3 after b2.
  defp sample do
    tree = Tree.from_line([:a1, :a2, :a3])
    [a1, a2, _a3] = Tree.mainline(tree)
    {tree, b2} = Tree.add(tree, a1, :b2)
    {tree, c3} = Tree.add(tree, a2, :c3)
    {tree, d3} = Tree.add(tree, b2, :d3)
    {tree, %{b2: b2, c3: c3, d3: d3}}
  end

  defp acts(tree, ids), do: Enum.map(ids, &Tree.action(tree, &1))

  test "the first move from a position is the mainline, others are variations" do
    {tree, ids} = sample()
    assert acts(tree, Tree.mainline(tree)) == [:a1, :a2, :a3]
    assert Tree.actions(tree, ids.d3) == [:a1, :b2, :d3]
    refute Tree.mainline?(tree, ids.b2)
    assert Tree.mainline?(tree, hd(Tree.mainline(tree)))
    assert Tree.size(tree) == 6
  end

  test "playing a move that is already there goes to it" do
    {tree, _} = sample()
    [a1 | _] = Tree.mainline(tree)
    {same, id} = Tree.add(tree, a1, :b2)
    assert same == tree
    assert Tree.action(tree, id) == :b2
  end

  test "keeps of the same cards are one move" do
    {tree, id} = Tree.add(%Tree{}, 0, {:keep, 0, [9, 3, 5]})
    assert {^tree, ^id} = Tree.add(tree, 0, {:keep, 0, [5, 9, 3]})
  end

  test "a line is the way to a move and the first moves after it" do
    {tree, ids} = sample()
    assert acts(tree, Tree.line(tree, ids.b2)) == [:a1, :b2, :d3]
    assert acts(tree, Tree.line(tree, 0)) == [:a1, :a2, :a3]
  end

  test "promote moves a variation up one place; make mainline all the way" do
    {tree, ids} = sample()
    {tree, e2} = Tree.add(tree, hd(Tree.mainline(tree)), :e2)

    promoted = Tree.promote(tree, e2)
    assert acts(promoted, Tree.children(promoted, hd(Tree.mainline(tree)))) == [:a2, :e2, :b2]

    main = Tree.promote(tree, ids.d3, all: true)
    assert acts(main, Tree.mainline(main)) == [:a1, :b2, :d3]
    assert Tree.mainline?(main, ids.d3)
  end

  test "delete takes the move and everything after it" do
    {tree, ids} = sample()
    tree = Tree.delete(tree, ids.b2)
    refute Tree.has?(tree, ids.b2)
    refute Tree.has?(tree, ids.d3)
    assert Tree.size(tree) == 4
    assert Tree.delete(tree, 0) == tree
  end

  test "preorder lists each move before what follows it, first lines first" do
    {tree, _} = sample()
    assert acts(tree, tl(Tree.preorder(tree))) == [:a1, :a2, :a3, :c3, :b2, :d3]
  end
end
