defmodule Website45sV3.Analysis.CodecTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Codec
  alias Website45sV3.Analysis.Codec.Settings
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Engine.Setup
  alias Website45sV3.Analysis.Tree
  alias Website45sV3.Analysis.Variant

  # A whole game between site bots: every seat's move until someone wins.
  defp bot_game(setup, limit \\ 2000) do
    Stream.iterate({Engine.new(setup), []}, fn {state, actions} ->
      action =
        case Engine.to_act(state) do
          [seat | _] -> Advisor.move(state, seat, :site)
          [] -> :next_hand
        end

      {:ok, next} = Engine.apply_action(state, action)
      {next, [action | actions]}
    end)
    |> Enum.find(fn {state, actions} -> state.phase == :game_over or length(actions) > limit end)
    |> then(fn {state, actions} -> {state, Enum.reverse(actions)} end)
  end

  for id <- Variant.ids() do
    @id id
    test "#{id}: a whole game survives encoding" do
      setup = %Setup{variant: Variant.get!(@id), seed: 4242, dealer: 1}
      {final, actions} = bot_game(setup)
      assert final.phase == :game_over

      settings = %Settings{mode: :play, opponents: :strong, partner: :site}
      code = Codec.encode(setup, settings, actions)
      assert byte_size(code) < 2000

      assert {:ok, decoded, ^settings, ^actions} = Codec.decode(code)
      assert decoded.variant == setup.variant
      assert {:ok, %{phase: :game_over, scores: scores}} = Engine.replay(decoded, actions)
      assert scores == final.scores
    end
  end

  test "chosen deals, scores and dealer are kept" do
    variant = Variant.get!("ct6")
    deck = Enum.shuffle(0..51)

    setup = %Setup{
      variant: variant,
      seed: 7,
      dealer: 4,
      scores: [100, -20, 5, 0, 115, 30],
      decks: %{1 => deck}
    }

    code = Codec.encode(setup, %Settings{}, [])
    assert {:ok, ^setup, %Settings{mode: :analysis}, []} = Codec.decode(code)
    assert Engine.new(setup).dealt[0] == Enum.take(deck, 5)
  end

  test "the same seed always deals the same cards" do
    assert Engine.shuffle(99, 3) == Engine.shuffle(99, 3)
    refute Engine.shuffle(99, 3) == Engine.shuffle(99, 4)
    assert Enum.sort(Engine.shuffle(1, 1)) == Enum.to_list(0..51)
  end

  test "a damaged link opens as far as it is good, or not at all" do
    setup = %Setup{variant: Variant.get!("team4"), seed: 11, dealer: 0}
    {_, actions} = bot_game(setup)
    code = Codec.encode(setup, %Settings{}, actions)
    {:ok, bin} = Base.url_decode64(code, padding: false)

    # Cut off mid-game: the moves up to the cut are kept.
    cut = Base.url_encode64(binary_part(bin, 0, byte_size(bin) - 7), padding: false)
    assert {:ok, _, _, partial} = Codec.decode(cut)
    assert partial == Enum.take(actions, length(partial))

    assert Codec.decode("not a game") == :error
    assert Codec.decode(Base.url_encode64(<<9, 0, 0, 0>>, padding: false)) == :error

    assert Codec.decode(Base.url_encode64(<<1, 77, 0, 0, 0, 0, 0, 0, 2>>, padding: false)) ==
             :error
  end

  # Another legal move at `state` than `action`, if there is one.
  defp other_move(state, action) do
    candidates =
      case Engine.to_act(state) do
        [seat | _] ->
          case Engine.decision(state, seat) do
            {:bid, bids} -> Enum.map(bids, &{:bid, seat, &1})
            {:play, cards} -> Enum.map(cards, &{:play, seat, &1})
            {:keep, cards, _} -> [{:keep, seat, Enum.take(cards, 1)}, {:keep, seat, []}]
            _ -> []
          end

        [] ->
          []
      end

    Enum.find(candidates, &(Tree.normalize(&1) != Tree.normalize(action)))
  end

  # Adds another move beside `id`, if there is one.
  defp branch(tree, setup, id) do
    parent = Tree.parent(tree, id)
    {:ok, state} = Engine.replay(setup, Tree.actions(tree, parent))

    case other_move(state, Tree.action(tree, id)) do
      nil -> {tree, nil}
      move -> Tree.add(tree, parent, move)
    end
  end

  test "variations survive encoding, nested ones too, and the mainline stays first" do
    setup = %Setup{variant: Variant.get!("team4"), seed: 4242, dealer: 1}
    {_, actions} = bot_game(setup)
    tree = Tree.from_line(actions)

    # A variation every 9 moves.
    {tree, kids} =
      tree
      |> Tree.mainline()
      |> Enum.take_every(9)
      |> Enum.reduce({tree, []}, fn id, {tree, kids} ->
        {tree, kid} = branch(tree, setup, id)
        {tree, if(kid, do: [kid | kids], else: kids)}
      end)

    assert length(kids) > 10

    # Inside the first: two moves after it, then another beside the second.
    first = List.last(kids)
    {:ok, state} = Engine.replay(setup, Tree.actions(tree, first))
    [seat | _] = Engine.to_act(state)
    {tree, next} = Tree.add(tree, first, Advisor.move(state, seat, []))
    {tree, nested} = branch(tree, setup, next)
    assert nested

    code = Codec.encode(setup, %Settings{}, tree)
    assert {:ok, _setup, %Settings{}, decoded} = Codec.decode_tree(code)

    lines = fn t -> for id <- tl(Tree.preorder(t)), do: Tree.actions(t, id) end
    assert lines.(decoded) == lines.(tree)
    assert Tree.size(decoded) == Tree.size(tree)

    # The plain decode is the game as played.
    assert {:ok, _, _, ^actions} = Codec.decode(code)
  end

  test "a version 1 link still opens" do
    setup = %Setup{variant: Variant.get!("ct3"), seed: 5, dealer: 0}
    {_, actions} = bot_game(setup)
    {:ok, bin} = setup |> Codec.encode(%Settings{}, actions) |> Base.url_decode64(padding: false)
    <<2, rest::binary>> = bin
    v1 = Base.url_encode64(<<1, rest::binary>>, padding: false)
    assert {:ok, _, _, ^actions} = Codec.decode(v1)
  end

  test "a variation that never closes keeps what came before it" do
    setup = %Setup{variant: Variant.get!("team4"), seed: 8, dealer: 0}
    {_, actions} = bot_game(setup)
    tree = Tree.from_line(Enum.take(actions, 3))

    {tree, _} =
      Tree.add(tree, 0, {:bid, Tree.action(tree, hd(Tree.mainline(tree))) |> elem(1), {0, nil}})

    {:ok, bin} = setup |> Codec.encode(%Settings{}, tree) |> Base.url_decode64(padding: false)
    cut = Base.url_encode64(binary_part(bin, 0, byte_size(bin) - 1), padding: false)
    assert {:ok, _, _, decoded} = Codec.decode_tree(cut)
    assert Tree.size(decoded) >= 1
  end

  test "a link holds no more moves than the server can open quickly" do
    setup = %Setup{variant: Variant.get!("team4"), seed: 9, dealer: 3}

    for {size, opens?} <- [{Codec.max_moves() - 100, true}, {Codec.max_moves() + 1, false}] do
      code = Codec.encode(setup, %Settings{}, wide_tree(setup, size))
      assert byte_size(code) <= Codec.max_length()
      assert match?({:ok, _, _, _}, Codec.decode_tree(code)) == opens?
    end
  end

  # A tree of `size` moves or a few more: every bid by every seat.
  defp wide_tree(setup, size), do: widen(%Tree{}, [{Tree.root(), Engine.new(setup)}], size)

  defp widen(tree, [{id, state} | rest], size) do
    if Tree.size(tree) >= size do
      tree
    else
      [seat | _] = Engine.to_act(state)
      {:bid, options} = Engine.decision(state, seat)

      {tree, kids} =
        Enum.reduce(options, {tree, []}, fn option, {tree, kids} ->
          action = {:bid, seat, option}
          {:ok, next} = Engine.apply_action(state, action)
          {tree, kid} = Tree.add(tree, id, action)
          {tree, [{kid, next} | kids]}
        end)

      widen(tree, rest ++ Enum.filter(kids, fn {_, s} -> s.phase == :bidding end), size)
    end
  end
end
