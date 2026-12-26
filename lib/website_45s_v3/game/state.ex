defmodule Website45sV3.Game.State do
  @moduledoc """
  Everything `Website45sV3.Game.GameController` knows about one running game.

  Every field is required, so a state is always complete: `new/1` raises on a
  missing or misspelled key instead of letting the game run with a hole in
  it. The fields fall into four groups, in the order they are declared:

    * the hand being played (dealt again by every new hand),
    * who controls each seat and the timers the game process has running,
    * the game as a whole (scores, where it came from),
    * the event log (`Website45sV3.Game.GameEvents`).

  Players never see this struct: they get the per-seat map built by
  `GameController.player_view/2`.
  """

  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Deck
  alias Website45sV3.Game.Phase
  alias Website45sV3.Game.Suit
  alias Website45sV3.Game.Variant

  @typedoc "A seat's id: the visitor's anonymous id, or `\"bot_...\"` for a bot seat."
  @type player_id :: String.t()

  @type team :: Variant.team()

  @typedoc "A card on the table, with the seat that played it."
  @type played_card :: %{player_id: player_id(), card: Card.t()}

  @typedoc """
  A running turn or discard timer: who it plays for (`:bot` moves the seat,
  `:idle` hands an idle human's seat to a bot, `:expired` is the bot's move
  for a player whose clock ran out, even if they take the seat back) and,
  for idle and expired timers, the `deadline` shown to the player.
  """
  @type timer :: %{
          required(:kind) => :idle | :bot | :expired,
          required(:ref) => reference(),
          optional(:player_id) => player_id(),
          optional(:phase) => Phase.t(),
          optional(:deadline) => integer() | nil
        }

  @typedoc """
  The deal after the keep while the table shows it (`Website45sV3.Game.Deal`):
  when it began (system milliseconds), each card's throw, the time to the
  bidder's lead and the cards each seat is given, in the order thrown.
  """
  @type deal :: %{
          started_at: integer(),
          throws: [%{to: player_id(), at: non_neg_integer()}],
          total: non_neg_integer(),
          dealt: %{player_id() => [Card.t()]}
        }

  @typedoc """
  A pause (`GameController.pause/2`): when it runs out (`deadline`, system
  milliseconds, and the `timer` that ends the game then), the trick and
  score screens it holds back, and the time left on each idle clock. `by` is
  what paused it: a player, their clock, everyone's page being gone, or a
  friend's at a private table.
  """
  @type pause :: %{
          by: :player | :idle | :empty | :away,
          deadline: integer(),
          timer: {reference(), reference()},
          held: [term()],
          clocks: %{
            ({:turn, player_id(), Phase.t()} | {:discard, player_id()}) => non_neg_integer()
          }
        }

  @type t :: %__MODULE__{
          # The hand being played.
          phase: Phase.t(),
          current_player_id: player_id() | nil,
          dealing_player_id: player_id(),
          player_ids: [player_id()],
          player_map: %{player_id() => String.t()},
          hands: %{player_id() => [Card.t()]},
          legal_moves: %{player_id() => [Card.t()]},
          deck: Deck.t(),
          discard_pile: [Card.t()],
          actions: [String.t()],
          winning_bid: {non_neg_integer(), player_id() | nil, Suit.t() | nil},
          bids: %{player_id() => {non_neg_integer(), Suit.t() | :pass}},
          bids_placed: 0..6,
          received_discards_from: [player_id()],
          kept: %{player_id() => non_neg_integer()},
          deal: deal() | nil,
          bagged: boolean(),
          suit_led: Suit.t() | nil,
          trump: Suit.t() | nil,
          played_cards: [played_card()],
          trick_winning_cards: [played_card()],
          round_scores: %{team() => integer()},
          # Seat control and timers.
          active_players: [player_id()],
          seat_bots: MapSet.t(player_id()),
          auto_play_players: MapSet.t(player_id()),
          abandoned_players: MapSet.t(player_id()),
          seen_players: MapSet.t(player_id()),
          no_show_checked: boolean(),
          turn_timer: timer() | nil,
          discard_timers: %{player_id() => timer()},
          termination_timer_ref: reference() | nil,
          all_bot_controlled_timer_ref: {reference(), reference()} | nil,
          unattended_timer: {reference(), reference()} | nil,
          waiting_place: boolean(),
          pause: pause() | nil,
          transitions: [{reference(), term()}],
          # The game as a whole.
          game_name: String.t(),
          variant: Variant.t(),
          team_scores: %{team() => integer()},
          history: %{team() => [String.t()]},
          winning_team: team() | nil,
          rematch_id: String.t() | nil,
          tally: %{team() => non_neg_integer()},
          continued: boolean(),
          follows: String.t() | nil,
          table_id: String.t() | nil,
          next_order: [0..5],
          ready: MapSet.t(player_id()),
          held: MapSet.t(player_id()),
          redealt_at: integer() | nil,
          watching: MapSet.t(player_id()),
          partners_changed:
            %{by: player_id(), name: String.t(), at: integer(), n: pos_integer()} | nil,
          excused: MapSet.t(player_id()),
          arriving: MapSet.t(player_id()),
          moving: %{player_id() => reference()},
          queue: String.t(),
          lobby: String.t() | nil,
          # The event log.
          events: [map()],
          started_at: integer(),
          started_at_utc: DateTime.t()
        }

  @fields [
    :phase,
    :current_player_id,
    :dealing_player_id,
    :player_ids,
    :player_map,
    :hands,
    :legal_moves,
    :deck,
    :discard_pile,
    :actions,
    :winning_bid,
    :bids,
    :bids_placed,
    :received_discards_from,
    :kept,
    :deal,
    :bagged,
    :suit_led,
    :trump,
    :played_cards,
    :trick_winning_cards,
    :round_scores,
    :active_players,
    :seat_bots,
    :auto_play_players,
    :abandoned_players,
    :seen_players,
    :no_show_checked,
    :turn_timer,
    :discard_timers,
    :termination_timer_ref,
    :all_bot_controlled_timer_ref,
    :unattended_timer,
    :waiting_place,
    :pause,
    :transitions,
    :game_name,
    :variant,
    :team_scores,
    :history,
    :winning_team,
    :rematch_id,
    :tally,
    :continued,
    :follows,
    :table_id,
    :next_order,
    :ready,
    :held,
    :redealt_at,
    :watching,
    :partners_changed,
    :excused,
    :arriving,
    :moving,
    :queue,
    :lobby,
    :events,
    :started_at,
    :started_at_utc
  ]

  @enforce_keys @fields
  defstruct @fields

  @doc """
  Builds a state from a map holding every field. Raises `ArgumentError` when
  one is missing and `KeyError` when one is not a field.
  """
  @spec new(map()) :: t()
  def new(fields) when is_map(fields), do: struct!(__MODULE__, fields)
end
