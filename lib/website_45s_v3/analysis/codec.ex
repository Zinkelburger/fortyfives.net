defmodule Website45sV3.Analysis.Codec do
  @moduledoc """
  A whole analysis-board game in one URL parameter, so a game survives a
  reload and can be shared: the setup, the board's settings and every move,
  packed into bytes and Base64url-encoded (a 10-hand game is well under 1 KB).

  Layout (version 2):

      <<2, variant, dealer, mode_and_bots, seed::32, scores..., decks..., moves...>>

  Moves are one byte each and read against the replayed game: a bid is
  `0` for pass or `1 + 4 · (value / 5 - 3) + suit`, a play is the card id, a
  keep is the seat then a bit mask over the seat's cards as dealt, and 255
  starts the next hand.

  The moves are a tree (`Website45sV3.Analysis.Tree`), written as a game
  score writes variations: after a move, each other move from the same
  position as `254, move, what follows it..., 253`, then the line goes on.
  No move starts with 253 or 254, so they cannot be misread. Version 1 is
  the same without variations, and still opens.
  """
  import Bitwise
  alias Website45sV3.Analysis.Engine
  alias Website45sV3.Analysis.Engine.Setup
  alias Website45sV3.Analysis.Tree
  alias Website45sV3.Analysis.Variant

  @version 2
  # The longest code a link carries: nginx refuses a request line over 8 KB,
  # and `decode_tree/1` refuses longer codes.
  @max_length 8000
  # As many moves as a link may hold. A six-hand game has under 200; opening
  # a tree of thousands takes seconds of the server's time.
  @max_moves 1500
  @next 255
  @open 254
  @close 253

  defmodule Settings do
    @moduledoc "How the board is played: hints on or off, and how strong the bots are."
    defstruct mode: :analysis, opponents: :site, partner: :site

    @type t :: %__MODULE__{
            mode: :analysis | :play,
            opponents: :site | :strong,
            partner: :site | :strong
          }
  end

  @doc "The game as a link parameter; `moves` is a `Tree` or the list of a single line."
  def encode(%Setup{} = setup, %Settings{} = settings, moves) do
    tree = if is_list(moves), do: Tree.from_line(moves), else: moves
    variant_index = Enum.find_index(Variant.ids(), &(&1 == setup.variant.id))
    scores = setup.scores || List.duplicate(0, Variant.sides(setup.variant))

    flags =
      if(settings.mode == :play, do: 1, else: 0) |||
        if(settings.opponents == :strong, do: 2, else: 0) |||
        if(settings.partner == :strong, do: 4, else: 0)

    decks =
      setup.decks
      |> Enum.sort()
      |> Enum.map(fn {hand, deck} -> <<hand, :erlang.list_to_binary(deck)::binary>> end)

    moves = encode_node(tree, Tree.root(), Engine.new(setup))

    IO.iodata_to_binary([
      <<@version, variant_index, setup.dealer, flags, setup.seed::32, length(scores)>>,
      Enum.map(scores, &<<&1::signed-16>>),
      <<length(decks)>>,
      decks,
      moves
    ])
    |> Base.url_encode64(padding: false)
  end

  # The moves after `id` (whose position is `state`): the first child, the
  # other children as variations, then the first child's line. A move the
  # engine refuses is left out with what follows it.
  defp encode_node(tree, id, state) do
    states =
      for kid <- Tree.children(tree, id),
          {:ok, next} <- [Engine.apply_action(state, Tree.action(tree, kid))],
          do: {kid, next}

    case states do
      [] ->
        []

      [{main, main_state} | alts] ->
        [
          action_bytes(state, Tree.action(tree, main)),
          Enum.map(alts, fn {kid, next} ->
            [
              @open,
              action_bytes(state, Tree.action(tree, kid)),
              encode_node(tree, kid, next),
              @close
            ]
          end),
          encode_node(tree, main, main_state)
        ]
    end
  end

  defp action_bytes(_state, {:bid, _seat, {0, nil}}), do: <<0>>
  defp action_bytes(_state, {:bid, _seat, {v, s}}), do: <<1 + 4 * (div(v, 5) - 3) + s>>
  defp action_bytes(_state, {:play, _seat, card}), do: <<card>>
  defp action_bytes(_state, :next_hand), do: <<@next>>

  defp action_bytes(state, {:keep, seat, kept}) do
    mask =
      state.hands[seat]
      |> Enum.with_index()
      |> Enum.reduce(0, fn {c, i}, m -> if c in kept, do: m ||| 1 <<< i, else: m end)

    <<seat, mask>>
  end

  @doc "`{:ok, setup, settings, actions}` from an encoded game (its mainline), or `:error`."
  def decode(string) do
    with {:ok, setup, settings, tree} <- decode_tree(string),
         do: {:ok, setup, settings, Enum.map(Tree.mainline(tree), &Tree.action(tree, &1))}
  end

  @doc "The longest code that still opens as a link."
  def max_length, do: @max_length

  @doc "The most moves a tree that opens from a link may have."
  def max_moves, do: @max_moves

  @doc "`{:ok, setup, settings, tree}` from an encoded game, or `:error`."
  def decode_tree(string) when is_binary(string) and byte_size(string) < 8192 do
    with {:ok, bin} <- Base.url_decode64(string, padding: false),
         <<version, vi, dealer, flags, seed::32, ns, rest::binary>> when version in 1..@version <-
           bin,
         id when is_binary(id) <- Enum.at(Variant.ids(), vi),
         variant = Variant.get!(id),
         true <- dealer < variant.n and ns == Variant.sides(variant),
         {:ok, scores, rest} <- take_scores(rest, ns, []),
         <<nd, rest::binary>> <- rest,
         {:ok, decks, moves} <- take_decks(rest, nd, %{}) do
      setup = %Setup{variant: variant, seed: seed, dealer: dealer, scores: scores, decks: decks}

      settings = %Settings{
        mode: if(band(flags, 1) == 1, do: :play, else: :analysis),
        opponents: if(band(flags, 2) == 2, do: :strong, else: :site),
        partner: if(band(flags, 4) == 4, do: :strong, else: :site)
      }

      {tree, _rest} = decode_node(%Tree{}, Tree.root(), Engine.new(setup), moves)
      if Tree.size(tree) <= @max_moves, do: {:ok, setup, settings, tree}, else: :error
    else
      _ -> :error
    end
  end

  def decode_tree(_), do: :error

  defp take_scores(rest, 0, acc), do: {:ok, Enum.reverse(acc), rest}

  defp take_scores(<<s::signed-16, rest::binary>>, n, acc) when s in -999..999,
    do: take_scores(rest, n - 1, [s | acc])

  defp take_scores(_, _, _), do: :error

  defp take_decks(rest, 0, acc), do: {:ok, acc, rest}

  defp take_decks(<<hand, deck::binary-size(52), rest::binary>>, n, acc) do
    cards = :erlang.binary_to_list(deck)

    if hand >= 1 and Enum.sort(cards) == Enum.to_list(0..51),
      do: take_decks(rest, n - 1, Map.put(acc, hand, cards)),
      else: :error
  end

  defp take_decks(_, _, _), do: :error

  # Reads the moves after `id` (whose position is `state`) up to the end of
  # its line: the end of the bytes, or the 253 that closes its variation,
  # which is left for the caller. Moves that don't fit the replayed game end
  # the line, so a damaged link still opens as far as it goes.
  defp decode_node(tree, _id, _state, <<@close, _::binary>> = bin), do: {tree, bin}

  defp decode_node(tree, id, state, bin) do
    with {:ok, action, rest} <- read_action(state, bin),
         {:ok, next} <- Engine.apply_action(state, action) do
      {tree, main} = Tree.add(tree, id, action)
      {tree, rest} = decode_variations(tree, id, state, rest)
      decode_node(tree, main, next, rest)
    else
      _ -> {tree, bin}
    end
  end

  defp decode_variations(tree, id, state, <<@open, bin::binary>>) do
    with {:ok, action, rest} <- read_action(state, bin),
         {:ok, next} <- Engine.apply_action(state, action) do
      {tree, kid} = Tree.add(tree, id, action)

      case decode_node(tree, kid, next, rest) do
        {tree, <<@close, rest::binary>>} -> decode_variations(tree, id, state, rest)
        {tree, _damaged} -> {tree, <<>>}
      end
    else
      _ -> {tree, <<>>}
    end
  end

  defp decode_variations(tree, _id, _state, bin), do: {tree, bin}

  defp read_action(%{phase: :hand_over}, <<@next, rest::binary>>), do: {:ok, :next_hand, rest}

  defp read_action(%{phase: :bidding} = s, <<b, rest::binary>>) do
    [seat] = Engine.to_act(s)
    bid = if b == 0, do: {0, nil}, else: {(div(b - 1, 4) + 3) * 5, rem(b - 1, 4)}
    {:ok, {:bid, seat, bid}, rest}
  end

  defp read_action(%{phase: :discard} = s, <<seat, mask, rest::binary>>) do
    case s.hands[seat] do
      hand when is_list(hand) ->
        kept = for {c, i} <- Enum.with_index(hand), band(mask, 1 <<< i) != 0, do: c
        {:ok, {:keep, seat, kept}, rest}

      _ ->
        :error
    end
  end

  defp read_action(%{phase: :playing} = s, <<card, rest::binary>>) do
    [seat] = Engine.to_act(s)
    {:ok, {:play, seat, card}, rest}
  end

  defp read_action(_, _), do: :error
end
