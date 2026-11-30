defmodule Website45sV3Web.PlayAlong do
  @moduledoc """
  The hand a reader plays along with on the rules page: one scripted hand,
  cut into a scene under each section it teaches (bid, keep, the tricks,
  the score). The reader is "You", with a Partner across the table and an
  Opponent on each side, named as the seats are in the page's first figure.
  Apart from the hand there are single tricks to try: one before the card
  orders (`:first`) and harder ones after them (`:more`).

  The script says which card each player plays; the game's own `Rules`
  decides what is legal, who wins each trick and what the hand scores, so a
  scene cannot teach something the table would refuse.
  `play_along_test.exs` replays the whole script through `Rules`.

  A scene's state is a small map kept by `LearnLive`. Every scene starts
  from its own place in the hand, so a reader can open the page at any
  section and play that part.
  """

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Rules

  # Clockwise from the reader. Seats 1 and 3 are partners, as at a table.
  @players ["You", "Opponent 1", "Partner", "Opponent 2"]
  @dealer "Partner"
  @trump :spades
  @bids [{"Opponent 2", 15}, {"You", 20}, {"Opponent 1", 0}, {"Partner", 0}]

  @dealt [{5, :spades}, {1, :hearts}, {13, :diamonds}, {7, :clubs}, {6, :diamonds}]
  @kitty [{2, :diamonds}, {8, :clubs}, {7, :hearts}]
  @keep [{5, :spades}, {1, :hearts}, {13, :diamonds}]
  @drawn [{4, :clubs}, {9, :hearts}]

  @hands %{
    "You" => [{5, :spades}, {1, :hearts}, {13, :diamonds}, {4, :clubs}, {9, :hearts}],
    "Opponent 1" => [{6, :spades}, {3, :diamonds}, {11, :clubs}, {2, :hearts}, {4, :hearts}],
    "Partner" => [{7, :spades}, {12, :diamonds}, {13, :spades}, {10, :hearts}, {3, :clubs}],
    "Opponent 2" => [{10, :spades}, {9, :spades}, {8, :spades}, {11, :hearts}, {12, :hearts}]
  }

  @tricks [
    %{
      plays: [
        {"You", {5, :spades}},
        {"Opponent 1", {6, :spades}},
        {"Partner", {7, :spades}},
        {"Opponent 2", {10, :spades}}
      ],
      prompt: "You won the bid, so you lead. Tap the 5 of Spades, then Play Card.",
      nudge: "Lead the 5 of Spades. It is the highest trump.",
      note: "The 5 is the highest trump. Trump is led, so everyone has to play one."
    },
    %{
      plays: [
        {"You", {13, :diamonds}},
        {"Opponent 1", {3, :diamonds}},
        {"Partner", {12, :diamonds}},
        {"Opponent 2", {9, :spades}}
      ],
      prompt: "You won the trick, so you lead again. Play the King of Diamonds.",
      nudge: "Lead the King of Diamonds, the highest diamond.",
      note:
        "Opponent 2 has no diamond and can play any card. Any trump beats a card that is not a trump."
    },
    %{
      plays: [
        {"Opponent 2", {11, :hearts}},
        {"You", {9, :hearts}},
        {"Opponent 1", {2, :hearts}},
        {"Partner", {10, :hearts}}
      ],
      prompt:
        "Opponent 2 leads a heart. You hold one, so you have to play a heart or a trump. Play the 9 of Hearts and keep the Ace.",
      nudge: "Keep the Ace of Hearts for later. Play the 9 of Hearts.",
      note: "Everyone followed suit. Opponent 2's Jack beats the 10 and the 9."
    },
    %{
      plays: [
        {"Opponent 2", {8, :spades}},
        {"You", {4, :clubs}},
        {"Opponent 1", {11, :clubs}},
        {"Partner", {13, :spades}}
      ],
      prompt:
        "Opponent 2 leads a trump. The Ace of Hearts is your only trump and it is higher, so you can keep it. Play the 4 of Clubs.",
      nudge: "Keep the Ace of Hearts. Play the 4 of Clubs.",
      note:
        "You reneged: a lower trump was led and you kept the Ace of Hearts. Your partner's King takes the trick."
    },
    %{
      plays: [
        {"Partner", {3, :clubs}},
        {"Opponent 2", {12, :hearts}},
        {"You", {1, :hearts}},
        {"Opponent 1", {4, :hearts}}
      ],
      prompt: "Your partner leads a club. Play your last card.",
      nudge: "Play your last card.",
      note: "The Ace of Hearts was worth keeping. It is the only trump in the trick."
    }
  ]

  # Tricks to try, apart from the hand. Opponent 1 leads each and the reader
  # plays last, with any card the game allows; `notes` says what came of the
  # card played. Under the cards a note says what was `led` and `why` that
  # leaves the reader the cards it does: what the table does not show.
  @tries [
    # Trump is led: a trump has to be played.
    %{
      plays: [
        {"Opponent 1", {12, :spades}},
        {"Partner", {6, :spades}},
        {"Opponent 2", {9, :spades}}
      ],
      hand: [{13, :spades}, {10, :diamonds}, {8, :hearts}],
      led: "Opponent 1 led the Queen of Spades, a trump.",
      why:
        "When trump is led you have to play a trump if you hold one, so the King of Spades is your only play.",
      notes: %{{13, :spades} => "The King is the highest trump in the trick."}
    },
    # Another suit is led: that suit or a trump.
    %{
      plays: [
        {"Opponent 1", {13, :diamonds}},
        {"Partner", {4, :clubs}},
        {"Opponent 2", {7, :diamonds}}
      ],
      hand: [{12, :diamonds}, {2, :spades}, {9, :hearts}],
      led: "Opponent 1 led the King of Diamonds.",
      why:
        "You hold a diamond, so on this trick you have to follow suit with the Queen of Diamonds or play a trump, the 2 of Spades. The 9 of Hearts is neither a diamond nor a trump, so you cannot play it on this trick.",
      notes: %{
        {12, :diamonds} => "You followed suit, and the King beats the Queen.",
        {2, :spades} => "Any trump beats any card that is not a trump."
      }
    },
    # None of the suit led: any card, and the order of the trumps decides.
    %{
      plays: [
        {"Opponent 1", {13, :clubs}},
        {"Partner", {7, :clubs}},
        {"Opponent 2", {6, :spades}}
      ],
      hand: [{3, :spades}, {1, :hearts}, {10, :diamonds}],
      led: "Opponent 1 led the King of Clubs and Opponent 2 trumped it.",
      why: "You have no club, so you can play any card. You never have to trump.",
      notes: %{
        {3, :spades} => "Low wins in black: the 3 of Spades beats the 6.",
        {1, :hearts} =>
          "The Ace of Hearts is always a trump. Only the 5 and the Jack of trump beat it.",
        {10, :diamonds} => "The 6 of Spades is the only trump in the trick."
      }
    }
  ]

  # Where they are tried: one before the card orders, the rest after them.
  @try_scenes [first: [1], more: [2, 3]]

  # The scenes in page order: the section each sits under and the tricks
  # (numbered from 1) it plays.
  @scenes [
    bidding: [],
    discarding: [],
    playing: [1, 2, 3],
    reneging: [4],
    scoring: [5]
  ]

  @doc """
  A player as a sentence names them: the Partner is "Your partner", and the
  others go by their seats.
  """
  def in_words("Partner"), do: "Your partner"
  def in_words(player), do: player

  @doc "The scenes in page order."
  def scenes, do: Keyword.keys(@scenes)

  @doc "The scene after `scene` in the hand, or nil after the last."
  def next_scene(scene) do
    scenes() |> Enum.drop_while(&(&1 != scene)) |> Enum.at(1)
  end

  @doc """
  The whole hand, with what the game makes of it: each trick's winner, the
  points each pair took (team1 is You and Partner) and the score.
  """
  def script do
    tricks =
      for trick <- @tricks do
        plays = for {player, pair} <- trick.plays, do: {player, card(pair)}
        [{leader, led} | _] = plays
        entries = for {player, played} <- plays, do: %{player_id: player, card: played}
        suit_led = Rules.suit_led(led, @trump)
        winner = Rules.trick_winner(entries, suit_led, @trump)

        %{trick | plays: plays}
        |> Map.merge(%{
          leader: leader,
          led: led,
          winner: winner.player_id,
          best: winner.card,
          beaten: beaten(plays, winner.card, suit_led, @trump)
        })
      end

    entries =
      for trick <- tricks, {player, played} <- trick.plays, do: %{player_id: player, card: played}

    best = Rules.best_trump(entries, @trump)
    tricks_taken = Enum.frequencies_by(tricks, &Rules.team_for(@players, &1.winner))

    points =
      Map.new([:team1, :team2], fn team ->
        bonus = if Rules.team_for(@players, best.player_id) == team, do: 5, else: 0
        {team, Map.get(tricks_taken, team, 0) * 5 + bonus}
      end)

    {bidder, bid} = Enum.max_by(@bids, fn {_player, bid} -> bid end)
    scored = Rules.score_round(points, %{team1: 0, team2: 0}, {bid, bidder, @trump}, @players)

    %{
      players: @players,
      dealer: @dealer,
      trump: @trump,
      bids: @bids,
      bid: bid,
      bidder: bidder,
      dealt: cards(@dealt),
      kitty: cards(@kitty),
      keep: cards(@keep),
      drawn: cards(@drawn),
      hands: Map.new(@hands, fn {player, pairs} -> {player, cards(pairs)} end),
      tricks: tricks,
      tricks_taken: tricks_taken,
      best_trump: best,
      points: points,
      changes: scored.changes
    }
  end

  @doc "Every scene at its start, and the first trick (`:first`) at its own."
  def new do
    @scenes
    |> Map.new(fn
      {:bidding, _} -> {:bidding, %{stage: :turn, bid: nil, suit: nil, hint: nil}}
      {:discarding, _} -> {:discarding, %{stage: :turn, selected: [], hint: nil}}
      {scene, _tricks} -> {scene, %{stage: :turn, index: 0, selected: nil, hint: nil}}
    end)
    |> Map.merge(
      Map.new(@try_scenes, fn {scene, _tricks} ->
        {scene, %{stage: :turn, index: 0, selected: nil, played: nil, hint: nil}}
      end)
    )
  end

  @doc "The scenes of tricks to try, in page order: `:first` and `:more`."
  def try_scenes, do: Keyword.keys(@try_scenes)

  @doc """
  The trick a try scene is on, as the reader finds it: trump, who led what,
  the three cards already played, the reader's hand, and why some of it may
  be played and some not.
  """
  def try_trick(scene, index) do
    number = @try_scenes |> Keyword.fetch!(scene) |> Enum.at(index)
    trick = Enum.at(@tries, number - 1)
    plays = for {player, pair} <- trick.plays, do: {player, card(pair)}
    [{leader, led} | _] = plays

    %{
      number: number,
      trump: @trump,
      leader: leader,
      led: led,
      plays: plays,
      hand: cards(trick.hand),
      led_note: trick.led,
      why: trick.why,
      notes: trick.notes
    }
  end

  @doc "The cards of a try trick's hand the game lets the reader play."
  def try_legal(trick), do: Rules.legal_moves(trick.hand, trick.led, trick.trump)

  @doc """
  A try trick once the reader has played `card`: every play, the winner the
  game names, the winning card (`:best`) and the three it beat in the
  game's own order (`:beaten`), and the note on it.
  """
  def try_result(trick, %Card{} = card) do
    plays = trick.plays ++ [{"You", card}]
    entries = for {player, played} <- plays, do: %{player_id: player, card: played}
    suit_led = Rules.suit_led(trick.led, trick.trump)
    winner = Rules.trick_winner(entries, suit_led, trick.trump)

    %{
      plays: plays,
      winner: winner.player_id,
      best: winner.card,
      beaten: beaten(plays, winner.card, suit_led, trick.trump),
      note: trick.notes[{card.value, card.suit}]
    }
  end

  @doc "Whether a try scene has a trick after the one at `index`."
  def try_more?(scene, index), do: index + 1 < length(Keyword.fetch!(@try_scenes, scene))

  @doc """
  Applies a tap (`"do"` in the event's params, with its `"arg"`) to one
  scene and returns all the scenes. Anything unexpected changes nothing.
  """
  def handle(scenes, %{"scene" => scene} = params) do
    case Enum.find(try_scenes() ++ scenes(), &(Atom.to_string(&1) == scene)) do
      nil -> scenes
      key -> Map.update!(scenes, key, &act(key, &1, params["do"], params["arg"]))
    end
  end

  def handle(scenes, _params), do: scenes

  defp act(key, _state, "reset", _arg), do: Map.fetch!(new(), key)

  # A trick to try: tap a card, then Play Card. Any card the game allows;
  # Next trick deals the scene's next, if it has one.
  defp act(scene, %{stage: :turn} = state, "select", arg) when scene in [:first, :more] do
    trick = try_trick(scene, state.index)

    with {:ok, card} <- Card.parse(arg || ""),
         true <- card in trick.hand do
      if card in try_legal(trick),
        do: %{state | selected: card, hint: nil},
        else: %{state | selected: nil, hint: must_follow(trick)}
    else
      _ -> state
    end
  end

  defp act(scene, %{stage: :turn, selected: %Card{} = card} = state, "confirm", _arg)
       when scene in [:first, :more] do
    stage = if try_more?(scene, state.index), do: :played, else: :done
    %{state | stage: stage, played: card, selected: nil, hint: nil}
  end

  defp act(scene, %{stage: :played, index: index} = state, "next", _arg)
       when scene in [:first, :more] do
    %{state | stage: :turn, index: index + 1, played: nil}
  end

  defp act(scene, state, _action, _arg) when scene in [:first, :more], do: state

  # Bidding: a number (or Pass) and a suit, then Confirm Bid.
  defp act(:bidding, %{stage: :turn} = state, "bid", arg) do
    case Integer.parse(arg || "") do
      {0, ""} -> %{state | bid: 0, suit: nil, hint: nil}
      {bid, ""} -> if bid_allowed?(bid), do: %{state | bid: bid, hint: nil}, else: state
      _ -> state
    end
  end

  # The suit can be picked before the number; picking one takes back a pass.
  defp act(:bidding, %{stage: :turn, bid: bid} = state, "suit", arg) do
    case Enum.find(Rules.suits(), &(Atom.to_string(&1) == arg)) do
      nil -> state
      suit -> %{state | suit: suit, bid: if(bid == 0, do: nil, else: bid), hint: nil}
    end
  end

  defp act(:bidding, %{stage: :turn} = state, "confirm", _arg) do
    script = script()

    cond do
      state.bid == 0 ->
        %{
          state
          | hint:
              "You may pass. In this hand, bid 20 in spades: you hold the 5 and the Ace of Hearts."
        }

      state.bid == nil or state.suit == nil ->
        state

      {state.bid, state.suit} == {script.bid, script.trump} ->
        %{state | stage: :done, hint: nil}

      true ->
        %{state | hint: "That bid is allowed. In this hand, bid 20 in spades."}
    end
  end

  # Discarding: tap the cards to keep (1 to 5), then Confirm Keep.
  defp act(:discarding, %{stage: :turn} = state, "toggle", arg) do
    script = script()

    with {:ok, card} <- Card.parse(arg || ""),
         true <- card in (script.dealt ++ script.kitty) do
      selected =
        cond do
          card in state.selected -> state.selected -- [card]
          length(state.selected) < 5 -> state.selected ++ [card]
          true -> state.selected
        end

      %{state | selected: selected, hint: nil}
    else
      _ -> state
    end
  end

  defp act(:discarding, %{stage: :turn, selected: [_ | _] = selected} = state, "confirm", _arg) do
    if Enum.sort(selected) == Enum.sort(script().keep) do
      %{state | stage: :done, hint: nil}
    else
      %{
        state
        | hint:
            "You may keep any 1 to 5. In this hand, keep the 5 of Spades, the Ace of Hearts and the King of Diamonds."
      }
    end
  end

  # A trick scene: tap a card, then Play Card; Next after each trick.
  defp act(scene, %{stage: :turn, index: _} = state, "select", arg) do
    trick = trick_at(scene, state.index)
    hand = hand_before(trick)

    with {:ok, card} <- Card.parse(arg || ""),
         true <- card in hand do
      if card in legal(trick, hand) do
        %{state | selected: card, hint: nil}
      else
        %{state | selected: nil, hint: must_follow(trick)}
      end
    else
      _ -> state
    end
  end

  defp act(scene, %{stage: :turn, index: _, selected: %Card{} = card} = state, "confirm", _arg) do
    trick = trick_at(scene, state.index)

    if {"You", card} in trick.plays do
      # The scene's last trick ends it; before that, Next deals the next one.
      stage = if last_trick?(scene, state.index), do: :done, else: :played
      %{state | stage: stage, selected: nil, hint: nil}
    else
      %{state | hint: "That card is allowed. " <> trick.nudge}
    end
  end

  defp act(_scene, %{stage: :played, index: index} = state, "next", _arg) do
    %{state | stage: :turn, index: index + 1}
  end

  defp act(_scene, state, _action, _arg), do: state

  defp last_trick?(scene, index), do: index + 1 == length(Keyword.fetch!(@scenes, scene))

  defp bid_allowed?(bid) do
    {_player, before} = hd(@bids)
    bid in Rules.bid_values() and Rules.bid_allowed?(bid, before, false)
  end

  @doc "The bids a reader may pick in the bidding scene, as `{bid, allowed?}`."
  def bid_options, do: for(bid <- Rules.bid_values(), do: {bid, bid_allowed?(bid)})

  @doc "The trick (numbered from 1 in `:number`) a trick scene is on."
  def trick_at(scene, index) do
    number = @scenes |> Keyword.fetch!(scene) |> Enum.at(index)
    script().tricks |> Enum.at(number - 1) |> Map.put(:number, number)
  end

  @doc "The reader's cards as the trick begins, in the order they are held."
  def hand_before(%{number: number}) do
    script = script()

    played =
      for trick <- Enum.take(script.tricks, number - 1), {"You", card} <- trick.plays, do: card

    script.hands["You"] -- played
  end

  @doc "The cards of `hand` the game lets the reader play on this trick."
  def legal(%{leader: "You"}, hand), do: hand
  def legal(%{led: led}, hand), do: Rules.legal_moves(hand, led, @trump)

  @doc "The plays made before the reader's in this trick."
  def plays_before(trick),
    do: Enum.take_while(trick.plays, fn {player, _card} -> player != "You" end)

  defp must_follow(%{led: led}) do
    if Rules.suit_led(led, @trump) == @trump do
      "Trump is led. You have to play a trump."
    else
      suit = led.suit |> Atom.to_string() |> String.trim_trailing("s")
      "A #{suit} is led and you hold one. Play a #{suit} or a trump."
    end
  end

  # The cards of a trick that lost to `best`, the strongest first, as the
  # game ranks them with this suit led.
  defp beaten(plays, best, suit_led, trump) do
    others = for {_player, played} <- plays, played != best, do: played
    Enum.sort(others, &Card.less_than(&2, &1, suit_led, trump))
  end

  defp card({value, suit}), do: Card.new(value, suit)
  defp cards(pairs), do: Enum.map(pairs, &card/1)
end
