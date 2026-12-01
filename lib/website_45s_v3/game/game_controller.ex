defmodule Website45sV3.Game.GameController do
  @moduledoc """
  GenServer shell around a running 45s game: timers, bot control, PubSub
  broadcasts and persistence. The rules themselves live in
  `Website45sV3.Game.Rules`, the shape of the game's state in
  `Website45sV3.Game.State` and the phases a hand goes through in
  `Website45sV3.Game.Phase`.

  Every player (human or bot) receives a per-seat view of the game built by
  `player_view/2`: their own hand and legal moves, the number of cards the
  other players hold, and the shared table state. The deck, the discard pile
  and other players' hands never leave this process.

  Bot seats and idle players are played by `Website45sV3.Game.BotPlayer`,
  driven from this process through the same timer bookkeeping as the human
  idle clocks (`ensure_timers/1`).
  """
  use GenServer
  require Logger

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotPlayer
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.Deck
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.Phase
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.State
  alias Website45sV3.Repo
  alias Website45sV3.Slot
  alias Website45sV3Web.Presence

  # Delays and timeouts (milliseconds). Overridable through the
  # :game_timings application env so tests can run a full game quickly.
  @default_timings %{
    idle_timeout: 30_000,
    discard_timeout: 30_000,
    bot_move_delay: 1_000,
    trick_transition: 2_000,
    scoring_display: 6_000,
    final_scoring_timeout: 60_000,
    # How long a finished private table waits for a player to start its
    # next game.
    next_game_timeout: 3_600_000,
    game_max_lifetime: 7_200_000,
    all_bot_timeout: 300_000,
    unattended_timeout: 60_000,
    # How long a seat claimed through the table's link is kept once its
    # player has left that page (closed it, or the phone dropped it).
    claim_grace: 30_000,
    no_show_check: 60_000,
    # How long a paused game waits for its player (see `pause/2`).
    pause_timeout: 1_800_000
  }

  @doc """
  A game timing in milliseconds, honouring the `:game_timings` config.
  """
  def timing(key) do
    :website_45s_v3
    |> Application.get_env(:game_timings, [])
    |> Keyword.get(key, Map.fetch!(@default_timings, key))
  end

  # The messages that move a trick or score screen on (see
  # `schedule_transition/2`).
  defguardp is_transition(message)
            when message in [:transition_to_scoring, :transition_to_final_scoring, :end_scoring] or
                   (is_tuple(message) and tuple_size(message) == 2 and
                      elem(message, 0) == :transition_to_end_bid)

  # Moves, and the clocks and bot timers that make them, which a paused
  # game ignores.
  defguardp is_held_move(message)
            when is_tuple(message) and tuple_size(message) >= 2 and
                   elem(message, 0) in [
                     :play_card,
                     :player_bid,
                     :confirm_discard,
                     :bot_execute,
                     :idle_timeout,
                     :discard_idle_timeout
                   ]

  ## Client API

  def start_game(game_name, player_tuples, opts \\ []) do
    GameSupervisor.start_game(game_name, player_tuples, opts)
  end

  def start_link({game_name, player_tuples}) do
    GenServer.start_link(__MODULE__, {game_name, player_tuples})
  end

  def child_spec({game_name, _player_tuples} = arg) do
    %{
      id: {__MODULE__, game_name},
      start: {__MODULE__, :start_link, [arg]},
      restart: :temporary
    }
  end

  def dispatch(game_name, message) do
    case Registry.lookup(Website45sV3.Registry, game_name) do
      [{game_pid, _}] ->
        send(game_pid, message)
        :ok

      [] ->
        {:error, :game_not_found}
    end
  end

  @doc """
  Tells a new game it is a private table's (see the `:private_table`
  message). A call, so the table's link opens this game by the time the
  players are sent to it.
  """
  def private_table(pid, rematch_id, lobby, table),
    do: GenServer.call(pid, {:private_table, rematch_id, lobby, table})

  @doc """
  The player gives up their seat in `game_name` for good (see the
  `:abandon_game` message) and has done so when this returns.

  A finished private table may have started its next game in the meantime,
  with this player in their seat: `rematch_id`, which a table keeps from
  game to game, finds that seat and gives it up instead.
  """
  def leave(game_name, player_id, rematch_id \\ nil) do
    with :gone <- leave_seat(game_name, player_id, nil),
         next when is_binary(next) and next != game_name and is_binary(rematch_id) <-
           ActiveGames.find_game(player_id) do
      leave_seat(next, player_id, rematch_id)
    end

    :ok
  end

  defp leave_seat(game_name, player_id, rematch_id) do
    case Registry.lookup(Website45sV3.Registry, game_name) do
      [{game_pid, _}] -> GenServer.call(game_pid, {:leave, player_id, rematch_id})
      [] -> :gone
    end
  catch
    :exit, _ -> :gone
  end

  @doc """
  The full internal state. For the lobby and tests; players get
  `get_player_view/2`.
  """
  @spec get_game_state(pid()) :: State.t()
  def get_game_state(pid), do: GenServer.call(pid, :get_game_state)

  @doc """
  The redacted view of the game for one seat. Returns `{:error, :not_seated}`
  if the player is not (or no longer) in the game.
  """
  def get_player_view(pid, player_id), do: GenServer.call(pid, {:get_player_view, player_id})

  @doc """
  The tag of the private lobby the game started from, or `nil` for a game
  from the public queue.
  """
  def lobby(pid), do: GenServer.call(pid, :lobby)

  @doc """
  The running game of the private table whose link is lobby `id`, or `nil`.
  """
  def table_game(id) do
    case Registry.lookup(Website45sV3.Registry, {:table, id}) do
      [{game_pid, _}] -> game_pid
      [] -> nil
    end
  end

  @doc """
  Whether the table whose link is lobby `id` is between two games: the last
  one has let go of the link and the next one is about to take it, so
  `table_game/1` may find neither for a moment.
  """
  def table_moving?(id), do: Registry.lookup(Website45sV3.Registry, {:table_moving, id}) != []

  @doc """
  A private table as someone opening its link sees it: the four seats in
  order, each `%{name:, open:, next:}`. An `open` seat is played by a bot
  and can be claimed for the table's next game; `next` is the `{name, id}`
  of the player who has claimed it. Changes are announced as
  `:table_changed`, and the table closing as `:table_closed`, on
  `table_topic/1`.
  """
  def table(pid), do: GenServer.call(pid, :table)

  @doc """
  Claims an open seat (0-3) for the table's next game, giving up any other
  seat the player had claimed.
  """
  def claim_seat(pid, seat, {name, user_id}),
    do: GenServer.call(pid, {:claim_seat, seat, {name, user_id}})

  def unclaim_seat(pid, user_id), do: GenServer.call(pid, {:unclaim_seat, user_id})

  @doc """
  At a finished private table, `player_id` trades places with whoever is
  at `position` (0-3) in the seat order of the table's next game, which
  is how its players change partners. Ignored from anyone not seated at
  the table and while a game is being played.
  """
  def swap_seat(game_name, player_id, position),
    do: dispatch(game_name, {:swap_seat, player_id, position})

  def table_topic(id), do: "table:#{id}"

  @doc """
  The only human at a table of bots pauses the game: no clock runs, no bot
  moves and no trick or score screen moves on until `unpause/2`, or until
  `:pause_timeout` ends the game. Nobody being connected does not end a
  paused game before that, and pausing takes the seat back from a bot
  playing it for an idle player. Allowed while the view's `can_pause` is
  true.
  """
  @spec pause(String.t(), State.player_id()) ::
          :ok | {:error, :game_not_found | :timeout | :not_allowed | :already_paused}
  def pause(game_name, player_id), do: call_game(game_name, {:pause, player_id})

  @doc """
  Ends a pause (`pause/2`). The player's turn clock goes on with the time it
  had left; a trick or the scores that were on the table when the game was
  paused stay there for their full delay again.
  """
  @spec unpause(String.t(), State.player_id()) ::
          :ok | {:error, :game_not_found | :timeout | :not_allowed | :not_paused}
  def unpause(game_name, player_id), do: call_game(game_name, {:unpause, player_id})

  @doc """
  The only human at a table of bots throws in their cards before they have
  bid: the same dealer deals the hand again from a new shuffle and the
  bidding starts over. At most once a second; allowed while the view's
  `can_redeal` is true.
  """
  def redeal(game_name, player_id), do: dispatch(game_name, {:redeal, player_id})

  defp call_game(game_name, message) do
    case Registry.lookup(Website45sV3.Registry, game_name) do
      [{game_pid, _}] -> GenServer.call(game_pid, message)
      [] -> {:error, :game_not_found}
    end
  catch
    # A game too busy to answer in time still has the request and will act
    # on it; only one that is gone is not found.
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :game_not_found}
  end

  @doc """
  Builds the per-seat view broadcast to players: only their own hand and
  legal moves, card counts for everyone, and the shared table state.
  """
  @spec player_view(State.t(), State.player_id()) :: map()
  def player_view(state, player_id) do
    %{
      game_name: state.game_name,
      phase: state.phase,
      current_player_id: state.current_player_id,
      dealing_player_id: state.dealing_player_id,
      player_ids: state.player_ids,
      player_map: state.player_map,
      hand: Map.get(state.hands, player_id, []),
      hand_counts: Map.new(state.hands, fn {id, hand} -> {id, length(hand)} end),
      legal_moves: Map.get(state.legal_moves, player_id, []),
      actions: state.actions,
      winning_bid: state.winning_bid,
      bids: state.bids,
      bagged: state.bagged,
      suit_led: state.suit_led,
      trump: state.trump,
      played_cards: state.played_cards,
      received_discards_from: state.received_discards_from,
      team_scores: state.team_scores,
      team_1_history: state.team_1_history,
      team_2_history: state.team_2_history,
      tricks_won: Enum.frequencies_by(state.trick_winning_cards, & &1.player_id),
      trick_winner_id: trick_winner_id(state),
      bot_ids: MapSet.to_list(state.auto_play_players),
      deadline: idle_deadline(state, player_id),
      rematch_id: state.rematch_id,
      tally: state.tally,
      table_open: table_open?(state),
      table_id: state.table_id,
      joining: joining(state),
      next_seats: next_seats(state, player_id),
      auto_playing: auto_playing?(state, player_id),
      abandoned: abandoned?(state, player_id),
      kept: state.kept,
      hand_points: hand_points(state),
      high_trump: high_trump(state),
      ready: MapSet.member?(state.ready, player_id),
      partners_changed: state.partners_changed,
      can_pause: can_pause?(state, player_id),
      can_redeal: can_redeal?(state, player_id),
      paused: paused?(state),
      pause_deadline: if(paused?(state), do: state.pause.deadline)
    }
  end

  # The highest trump played so far this hand, the cards on the table
  # included: `%{player_id:, card:}`, or nil. Only while the hand is played
  # (and in the moment after its last trick, before the scores are shown).
  # It is the card `award_best_trump/1` pays the bonus for once the hand
  # is over: the highest trump of a hand always wins its trick.
  defp high_trump(%{phase: :playing, trump: trump} = state) when trump != nil do
    Rules.best_trump(state.trick_winning_cards ++ state.played_cards, trump)
  end

  defp high_trump(_state), do: nil

  # This hand's points so far: 5 a trick won, and 5 for the team holding the
  # high trump. Zero outside the playing phase.
  defp hand_points(state) do
    points = %{team1: 0, team2: 0}

    if state.phase == :playing do
      [high_trump(state) | state.trick_winning_cards]
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(points, fn %{player_id: player_id}, points ->
        Map.update!(points, Rules.team_for(state.player_ids, player_id), &(&1 + 5))
      end)
    else
      points
    end
  end

  # Set while a finished trick is still on the table.
  defp trick_winner_id(%{
         phase: :playing,
         current_player_id: nil,
         trick_winning_cards: [%{player_id: winner} | _]
       }),
       do: winner

  defp trick_winner_id(_state), do: nil

  # When a bot takes over this seat if its player does nothing, as a system
  # time in milliseconds. A view can be built just before the timers are
  # reconciled (see handle_info/2); the clock about to be armed then runs
  # the full timeout from now. A paused game runs no clock.
  defp idle_deadline(%{pause: %{}}, _player_id), do: nil

  defp idle_deadline(%{phase: :discard} = state, player_id) do
    cond do
      player_id in state.received_discards_from or bot_controlled?(state, player_id) ->
        nil

      match?(%{kind: :idle}, state.discard_timers[player_id]) ->
        state.discard_timers[player_id].deadline

      true ->
        deadline_after(:discard_timeout)
    end
  end

  defp idle_deadline(%{current_player_id: player_id, phase: phase} = state, player_id)
       when phase in [:bidding, :playing] do
    cond do
      bot_controlled?(state, player_id) ->
        nil

      match?(%{player_id: ^player_id, phase: ^phase, kind: :idle}, state.turn_timer) ->
        state.turn_timer.deadline

      true ->
        deadline_after(:idle_timeout)
    end
  end

  defp idle_deadline(_state, _player_id), do: nil

  defp deadline_after(timing_key), do: now_ms() + timing(timing_key)

  # The clock of the view's deadlines.
  defp now_ms, do: System.system_time(:millisecond)

  ## Server callbacks

  @impl true
  def init({game_name, player_tuples}) do
    player_ids = Enum.map(player_tuples, fn {_name, id} -> id end)
    player_map = Map.new(player_tuples, fn {name, id} -> {id, name} end)

    cond do
      length(player_ids) != 4 or length(Enum.uniq(player_ids)) != 4 ->
        {:stop, {:invalid_players, player_ids}}

      match?({:error, _}, Registry.register(Website45sV3.Registry, game_name, [])) ->
        {:stop, {:already_registered, game_name}}

      true ->
        # A supervisor shutdown (deploy, restart) must still reach
        # terminate/2, so the game's log is written instead of lost.
        Process.flag(:trap_exit, true)

        state =
          player_ids
          |> setup_game(player_map, Enum.random(player_ids))
          |> Map.merge(%{
            team_scores: %{team1: 0, team2: 0},
            team_1_history: [],
            team_2_history: [],
            # :team1 | :team2 once the game is decided (see score_hand/1).
            winning_team: nil,
            # The lobby a private table's players are offered for another
            # game (see Matchmaking.start_game/2); nil for public games.
            rematch_id: nil,
            # Games each team has won at this table, this one included once
            # it is decided. A private table carries it into its next game.
            tally: %{team1: 0, team2: 0},
            # Set once the players have been moved to the table's next game.
            continued: false,
            # The lobby id a private table's link opens, and the seats
            # claimed through it for the next game: seat => {name, id}.
            table_id: nil,
            claims: %{},
            # user id => {ref, token} for each claimant away from the page
            # the link opens, whose claim lapses (`reconcile_claim_timers/1`).
            claim_timers: %{},
            # The next game's seat order, as this game's seats (0-3): its
            # players change partners by trading places in it.
            next_order: [0, 1, 2, 3],
            # The players at a finished private table who have tapped Next
            # game (`everyone_ready?/1`), and the last change of partners,
            # which every player sees: who made it, when, and a count.
            ready: MapSet.new(),
            partners_changed: nil,
            # When the lone player last asked for a new deal (`redeal/2`).
            redealt_at: nil,
            # "public" until a private lobby's start message says otherwise;
            # `lobby` is that lobby's tag (PrivateQueueManager.lobby_tag/1).
            queue: "public",
            lobby: nil,
            game_name: game_name,
            # Humans whose page has connected to this table at least once,
            # and whether the others have had their time to (`:no_show_check`).
            seen_players: MapSet.new(),
            no_show_checked: false,
            # Set while the game is paused (see `pause/2`).
            pause: nil,
            # The trick and score screens waiting to move on: [{ref, message}]
            # (see `schedule_transition/2`).
            transitions: []
          })
          |> Map.merge(GameEvents.init())
          |> State.new()
          |> log_deal()

        Phoenix.PubSub.subscribe(Website45sV3.PubSub, game_name)
        Phoenix.PubSub.subscribe(Website45sV3.PubSub, Slot.topic())
        # Register before any player is redirected, so the lobby can always
        # answer "which game is this user in?". Cleaned up by ActiveGames'
        # monitor when this process exits.
        ActiveGames.register_game(self(), game_name, player_ids)
        Process.send_after(self(), :no_show_check, timing(:no_show_check))

        state
        |> schedule_termination_timer(timing(:game_max_lifetime))
        |> ensure_timers()
        |> reconcile_all_bot_controlled_timer()
        |> reconcile_unattended_timer()
        |> then(&{:ok, &1})
    end
  end

  # The fields of `State` that every new hand starts over. `player_ids` keeps
  # the queue join order: players seated 1st and 3rd play against players
  # seated 2nd and 4th.
  defp setup_game(player_ids, player_map, previous_dealer_id) do
    deck = Deck.new() |> Deck.shuffle()
    {hands, deck} = deal_cards(player_ids, deck, 5)

    new_dealer_id = next_player(player_ids, previous_dealer_id)
    starting_player_id = next_player(player_ids, new_dealer_id)

    seat_bot_ids = Enum.filter(player_ids, &String.starts_with?(&1, "bot_"))

    %{
      phase: :bidding,
      current_player_id: starting_player_id,
      dealing_player_id: new_dealer_id,
      player_ids: player_ids,
      player_map: player_map,
      hands: hands,
      legal_moves: %{},
      deck: deck,
      discard_pile: [],
      actions: [],
      winning_bid: {0, nil, nil},
      # player id => {bid, suit}, with {0, :pass} for a pass.
      bids: %{},
      bids_placed: 0,
      active_players: [],
      received_discards_from: [],
      # How many cards each seat kept in the discard, once it has.
      kept: %{},
      bagged: false,
      suit_led: nil,
      trump: nil,
      played_cards: [],
      trick_winning_cards: [],
      round_scores: %{team1: 0, team2: 0},
      turn_timer: nil,
      discard_timers: %{},
      termination_timer_ref: nil,
      seat_bots: MapSet.new(seat_bot_ids),
      auto_play_players: MapSet.new(),
      abandoned_players: MapSet.new(),
      all_bot_controlled_timer_ref: nil,
      unattended_timer: nil
    }
  end

  defp next_player(player_ids, player_id) do
    index = Enum.find_index(player_ids, &(&1 == player_id)) || 0
    Enum.at(player_ids, rem(index + 1, length(player_ids)))
  end

  defp deal_cards(player_ids, deck, num_cards) do
    Enum.reduce(player_ids, {Map.new(), deck}, fn player_id, {hands, deck} ->
      {hand, deck} = draw_cards(deck, num_cards)
      {Map.put(hands, player_id, hand), deck}
    end)
  end

  defp draw_cards(deck, num_cards) do
    Enum.reduce(1..num_cards//1, {[], deck}, fn _, {hand, deck} ->
      {card, deck} = Deck.remove_card(deck)
      {[card | hand], deck}
    end)
  end

  ## Player control (bots, auto-play, abandonment)

  defp seat_bot?(state, player_id), do: MapSet.member?(state.seat_bots, player_id)

  defp auto_playing?(state, player_id), do: MapSet.member?(state.auto_play_players, player_id)

  defp abandoned?(state, player_id), do: MapSet.member?(state.abandoned_players, player_id)

  defp bot_controlled?(state, player_id),
    do: seat_bot?(state, player_id) or auto_playing?(state, player_id)

  defp all_bot_controlled?(state) do
    Enum.all?(state.player_ids, &bot_controlled?(state, &1))
  end

  # A finished table waits for its players (see `unattended?/1`), also for
  # ones whose seat a bot was playing when the game ended.
  # A paused game is left to `:pause_timeout`.
  defp left_to_bots?(state),
    do: all_bot_controlled?(state) and not awaiting_next_game?(state) and not paused?(state)

  # The timer record is `{ref, token}`, as for the unattended timer below.
  defp reconcile_all_bot_controlled_timer(state) do
    case {left_to_bots?(state), state.all_bot_controlled_timer_ref} do
      {true, nil} ->
        token = make_ref()
        message = {:all_bot_controlled_timeout, token}
        ref = Process.send_after(self(), message, timing(:all_bot_timeout))
        %{state | all_bot_controlled_timer_ref: {ref, token}}

      {false, {ref, _token}} ->
        Process.cancel_timer(ref)
        %{state | all_bot_controlled_timer_ref: nil}

      _ ->
        state
    end
  end

  # Nobody plays a game out for an empty table: bots only stand in for
  # people who are still around. Once every human has abandoned their seat
  # the game ends straight away; once none is connected, it ends after
  # `:unattended_timeout`, long enough for a reload or a phone switching
  # apps. Games seated entirely by bots are left to the all-bot timeout.
  defp human_seats(state), do: Enum.reject(state.player_ids, &seat_bot?(state, &1))

  defp deserted?(state) do
    humans = human_seats(state)
    humans != [] and Enum.all?(humans, &abandoned?(state, &1))
  end

  defp unattended?(state) do
    humans = human_seats(state)

    # A finished table also waits for whoever claimed a seat through its
    # link; `:next_game_timeout` bounds that wait. A paused game waits for
    # its player, who has likely put their phone down, for `:pause_timeout`.
    humans != [] and not paused?(state) and
      not Enum.any?(humans, &(&1 in state.active_players and not abandoned?(state, &1))) and
      not (awaiting_next_game?(state) and latecomer_waiting?(state))
  end

  # Someone whose claim still stands (`live_claims/1`) is on the page the
  # table's link opens. A page that lost its claim (the seat's own player
  # came after all, or its player sat down elsewhere) may still be open
  # there; it is not waiting for anything.
  defp latecomer_waiting?(state) do
    present = table_presence(state)
    Enum.any?(live_claims(state), fn {_seat, {_name, id}} -> Map.has_key?(present, id) end)
  end

  # Who waits on the page the table's link opens: the players who have
  # claimed a seat there (`claim_seat/3`).
  defp table_presence(%{table_id: nil}), do: %{}
  defp table_presence(state), do: Presence.list(table_topic(state.table_id))

  # The timer record is `{ref, token}`; the token lets the handler ignore a
  # message from a timer that was cancelled after it had already fired.
  defp reconcile_unattended_timer(state) do
    case {unattended?(state), state.unattended_timer} do
      {true, nil} ->
        token = make_ref()

        ref =
          Process.send_after(self(), {:unattended_timeout, token}, timing(:unattended_timeout))

        %{state | unattended_timer: {ref, token}}

      {false, {ref, _token}} ->
        Process.cancel_timer(ref)
        %{state | unattended_timer: nil}

      _ ->
        state
    end
  end

  # A private table plays game after game with the same seats, each one in
  # a game process of its own. A draining slot starts no new games, so its
  # tables fall back to the lobby they share on the live slot.
  defp table_open?(state), do: state.queue == "private" and not Slot.draining?()

  defp awaiting_next_game?(state), do: state.phase == :final_scoring and table_open?(state)

  # Someone has tapped Next game and nobody on the table's page has yet to.
  # A player whose page is gone (a locked phone, a closed tab) does not hold
  # the others up: a bot plays their seat in the next game until they are
  # back, as for anyone away when a table starts.
  defp everyone_ready?(state) do
    seated = Enum.filter(human_seats(state), &seated?(state, &1))
    {ready, not_ready} = Enum.split_with(seated, &MapSet.member?(state.ready, &1))
    ready != [] and not Enum.any?(not_ready, &(&1 in state.active_players))
  end

  # The last player the others were waiting for has gone from the table.
  defp after_departures(state, []), do: {:noreply, state}

  defp after_departures(state, _left_players) do
    if awaiting_next_game?(state) and everyone_ready?(state),
      do: start_next_game(state),
      else: {:noreply, state}
  end

  defp cancel_all_bot_controlled_timer(state) do
    with {ref, _token} <- state.all_bot_controlled_timer_ref, do: Process.cancel_timer(ref)
    %{state | all_bot_controlled_timer_ref: nil}
  end

  defp enable_auto_play(state, player_id) do
    if bot_controlled?(state, player_id) do
      state
    else
      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{player_id}", :auto_playing)

      state
      |> Map.update!(:auto_play_players, &MapSet.put(&1, player_id))
      |> log("idle", %{p: GameEvents.seat(state, player_id), phase: Phase.label(state.phase)})
      |> reconcile_all_bot_controlled_timer()
    end
  end

  defp disable_auto_play(state, player_id) do
    if auto_playing?(state, player_id) do
      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{player_id}", :auto_play_disabled)

      state
      |> Map.update!(:auto_play_players, &MapSet.delete(&1, player_id))
      |> log("resume", %{p: GameEvents.seat(state, player_id)})
      |> reconcile_all_bot_controlled_timer()
    else
      state
    end
  end

  # A human who acts for themselves takes back control from the idle bot.
  defp resume_manual_control(state, _player_id, true = _from_bot), do: state
  defp resume_manual_control(state, player_id, false), do: disable_auto_play(state, player_id)

  ## Timer management
  #
  # Timers are reconciled, not restarted: `ensure_timers/1` compares what is
  # running against what the phase needs and only starts or cancels timers
  # where they differ, so presence changes or repeated events never reset a
  # player's clock. A timer record is `%{kind: :idle | :bot, ref: ref}`
  # plus, for the turn timer, the `player_id` and `phase` it was armed for.
  # Idle timers also carry the `deadline` shown to the player as a countdown.
  # A paused game runs none (see "Pausing").

  defp ensure_timers(%{pause: %{}} = state) do
    state |> cancel_turn_timer() |> cancel_discard_timers()
  end

  defp ensure_timers(%{phase: :discard} = state) do
    state |> cancel_turn_timer() |> ensure_discard_timers()
  end

  defp ensure_timers(state) do
    state |> cancel_discard_timers() |> ensure_turn_timer()
  end

  defp ensure_turn_timer(%{current_player_id: nil} = state), do: cancel_turn_timer(state)

  defp ensure_turn_timer(%{current_player_id: player_id, phase: phase} = state) do
    kind = control_kind(state, player_id)

    case state.turn_timer do
      %{player_id: ^player_id, phase: ^phase, kind: ^kind} ->
        state

      _ ->
        state = cancel_turn_timer(state)
        %{state | turn_timer: start_turn_timer(kind, player_id, phase, nil)}
    end
  end

  # `left` is the time an idle clock had left when the game was paused;
  # nil runs the full timeout.
  defp start_turn_timer(:bot, player_id, phase, _left) do
    message = {:bot_execute, player_id, phase}
    ref = Process.send_after(self(), message, timing(:bot_move_delay))
    %{player_id: player_id, phase: phase, kind: :bot, ref: ref, deadline: nil}
  end

  defp start_turn_timer(:idle, player_id, phase, left) do
    ms = left || timing(:idle_timeout)
    ref = Process.send_after(self(), {:idle_timeout, player_id, phase}, ms)
    %{player_id: player_id, phase: phase, kind: :idle, ref: ref, deadline: now_ms() + ms}
  end

  defp cancel_turn_timer(%{turn_timer: nil} = state), do: state

  defp cancel_turn_timer(%{turn_timer: %{ref: ref}} = state) do
    Process.cancel_timer(ref)
    %{state | turn_timer: nil}
  end

  defp ensure_discard_timers(state) do
    pending = state.player_ids -- state.received_discards_from

    kept =
      Enum.reduce(state.discard_timers, %{}, fn {player_id, timer}, acc ->
        if player_id in pending and timer.kind == control_kind(state, player_id) do
          Map.put(acc, player_id, timer)
        else
          Process.cancel_timer(timer.ref)
          acc
        end
      end)

    timers =
      Enum.reduce(pending, kept, fn player_id, acc ->
        Map.put_new_lazy(acc, player_id, fn ->
          start_discard_timer(control_kind(state, player_id), player_id, nil)
        end)
      end)

    %{state | discard_timers: timers}
  end

  defp start_discard_timer(:bot, player_id, _left) do
    ref = Process.send_after(self(), {:bot_execute, player_id, :discard}, timing(:bot_move_delay))
    %{kind: :bot, ref: ref}
  end

  defp start_discard_timer(:idle, player_id, left) do
    ms = left || timing(:discard_timeout)
    ref = Process.send_after(self(), {:discard_idle_timeout, player_id}, ms)
    %{kind: :idle, ref: ref, deadline: now_ms() + ms}
  end

  defp cancel_discard_timers(state) do
    Enum.each(state.discard_timers, fn {_player_id, timer} -> Process.cancel_timer(timer.ref) end)
    %{state | discard_timers: %{}}
  end

  # Drops the record of a timer that has just fired (its message was
  # consumed) without cancelling anything. Only the record of the timer that
  # produced the message is dropped: a stale message from a timer that was
  # since replaced must not orphan the replacement.
  defp clear_fired_turn_timer(
         %{turn_timer: %{player_id: player_id, kind: kind}} = state,
         player_id,
         kind
       ),
       do: %{state | turn_timer: nil}

  defp clear_fired_turn_timer(state, _player_id, _kind), do: state

  defp clear_fired_discard_timer(state, player_id, kind) do
    case state.discard_timers do
      %{^player_id => %{kind: ^kind}} ->
        %{state | discard_timers: Map.delete(state.discard_timers, player_id)}

      _ ->
        state
    end
  end

  defp control_kind(state, player_id) do
    if bot_controlled?(state, player_id), do: :bot, else: :idle
  end

  defp cancel_termination_timer(state) do
    if state.termination_timer_ref, do: Process.cancel_timer(state.termination_timer_ref)
    %{state | termination_timer_ref: nil}
  end

  defp schedule_termination_timer(state, timeout_ms) do
    state = cancel_termination_timer(state)
    ref = Process.send_after(self(), :terminate_game, timeout_ms)
    %{state | termination_timer_ref: ref}
  end

  ## Pausing
  #
  # The only human left at a table of bots can pause the game (`pause/2`). While
  # `state.pause` is set, `ensure_timers/1` runs no clock and no bot, moves
  # are ignored, and the trick and score screens are held: a transition
  # that was waiting is cancelled and kept in `pause.held` (or kept there
  # when its message arrives), and sent again with its full delay on
  # `unpause/2`, so the player sees the table as they left it before it
  # moves on. Idle clocks keep the time they had left (`pause.clocks`).
  # Neither nobody being connected nor bots playing every seat ends a
  # paused game; `:pause_timeout` does.

  defp paused?(state), do: state.pause != nil

  # Whether `player_id` may pause and unpause the game now: they are the
  # only human still playing (a seat its player left for good is a bot's
  # from then on), and a hand is being played or scored.
  defp can_pause?(state, player_id) do
    Enum.reject(human_seats(state), &abandoned?(state, &1)) == [player_id] and
      state.phase in [:bidding, :discard, :playing, :scoring]
  end

  # A new deal for the only human at a table of bots, until they have bid.
  defp can_redeal?(state, player_id) do
    state.phase == :bidding and not paused?(state) and not Map.has_key?(state.bids, player_id) and
      can_pause?(state, player_id)
  end

  @redeal_cooldown_ms 1_000

  defp redeal_cooling?(%{redealt_at: nil}), do: false
  defp redeal_cooling?(state), do: now_ms() - state.redealt_at < @redeal_cooldown_ms

  # The same dealer deals again: `setup_game/3` deals for the player after
  # the one it is given. Clocks and seats carry on as they were.
  defp redeal_hand(state) do
    {before, _} = Enum.split_while(state.player_ids, &(&1 != state.dealing_player_id))
    previous = List.last(before) || List.last(state.player_ids)

    state = state |> cancel_turn_timer() |> cancel_discard_timers()

    state
    |> Map.merge(setup_game(state.player_ids, state.player_map, previous))
    |> Map.merge(
      Map.take(state, [
        :active_players,
        :seat_bots,
        :auto_play_players,
        :abandoned_players,
        :all_bot_controlled_timer_ref,
        :unattended_timer,
        :termination_timer_ref
      ])
    )
    |> Map.put(:redealt_at, now_ms())
  end

  defp pause_refusal(state, {action, player_id}) do
    cond do
      not can_pause?(state, player_id) -> :not_allowed
      action == :pause and paused?(state) -> :already_paused
      action == :unpause and not paused?(state) -> :not_paused
      true -> nil
    end
  end

  defp pause_game(state) do
    now = now_ms()
    token = make_ref()
    ref = Process.send_after(self(), {:pause_timeout, token}, timing(:pause_timeout))

    # Cancelled before it fired, or fired with its message still on the
    # way: either way it comes back once the game is unpaused.
    held = for {ref, message} <- state.transitions, Process.cancel_timer(ref), do: message

    pause = %{
      deadline: now + timing(:pause_timeout),
      timer: {ref, token},
      held: held,
      clocks: idle_clocks_left(state, now)
    }

    %{state | pause: pause, transitions: []}
    |> cancel_turn_timer()
    |> cancel_discard_timers()
  end

  # The time each running idle clock has left: `{:turn, player_id, phase}`
  # or `{:discard, player_id}` => milliseconds.
  defp idle_clocks_left(state, now) do
    turn =
      case state.turn_timer do
        %{kind: :idle, player_id: id, phase: phase, deadline: deadline} ->
          [{{:turn, id, phase}, max(deadline - now, 0)}]

        _ ->
          []
      end

    discard =
      for {id, %{kind: :idle, deadline: deadline}} <- state.discard_timers,
          do: {{:discard, id}, max(deadline - now, 0)}

    Map.new(turn ++ discard)
  end

  defp unpause_game(%{pause: pause} = state) do
    {ref, _token} = pause.timer
    Process.cancel_timer(ref)

    state =
      pause.held
      |> Enum.reverse()
      |> Enum.reduce(%{state | pause: nil}, &schedule_transition(&2, &1))

    state |> restore_turn_clock(pause.clocks) |> restore_discard_clocks(pause.clocks)
  end

  # Armed here rather than by `ensure_timers/1`, which would start them
  # over, so the view sent on unpausing has the right deadline.
  defp restore_turn_clock(%{current_player_id: id, phase: phase} = state, clocks) do
    with {:ok, left} <- Map.fetch(clocks, {:turn, id, phase}),
         :idle <- control_kind(state, id) do
      state = cancel_turn_timer(state)
      %{state | turn_timer: start_turn_timer(:idle, id, phase, left)}
    else
      _ -> state
    end
  end

  defp restore_discard_clocks(%{phase: :discard} = state, clocks) do
    timers =
      for {{:discard, id}, left} <- clocks,
          id not in state.received_discards_from,
          control_kind(state, id) == :idle,
          into: state.discard_timers,
          do: {id, start_discard_timer(:idle, id, left)}

    %{state | discard_timers: timers}
  end

  defp restore_discard_clocks(state, _clocks), do: state

  # The trick and score screens move on after a delay, kept track of so a
  # pause can hold them.
  defp schedule_transition(state, message) do
    ref = Process.send_after(self(), message, transition_delay(message))
    %{state | transitions: [{ref, message} | state.transitions]}
  end

  defp transition_delay(:end_scoring), do: timing(:scoring_display)
  defp transition_delay(_message), do: timing(:trick_transition)

  defp forget_transition(state, message) do
    case Enum.find(state.transitions, &match?({_ref, ^message}, &1)) do
      nil -> state
      entry -> %{state | transitions: List.delete(state.transitions, entry)}
    end
  end

  @impl true
  def handle_call(:get_game_state, _from, state), do: {:reply, state, state}

  def handle_call(:lobby, _from, state), do: {:reply, state.lobby, state}

  def handle_call(:table, _from, state), do: {:reply, table_view(state), state}

  def handle_call({:private_table, _rematch_id, _lobby, _table} = message, _from, state),
    do: handle_as_call(message, state)

  # `rematch_id` comes with a player leaving the game before this one at the
  # same table (see `leave/3`).
  def handle_call({:leave, player_id, rematch_id}, _from, state)
      when is_nil(rematch_id) or rematch_id == state.rematch_id,
      do: handle_as_call({:abandon_game, player_id}, state)

  def handle_call({:leave, _player_id, _rematch_id}, _from, state), do: {:reply, :ok, state}

  def handle_call({:claim_seat, seat, {name, user_id}}, _from, state) do
    cond do
      not open_seat?(state, seat) or claimed_by_another?(state, seat, user_id) ->
        {:reply, {:error, :seat_not_open}, state}

      seated?(state, user_id) or ActiveGames.find_game(user_id) != nil ->
        {:reply, {:error, :already_in_game}, state}

      true ->
        claims = drop_claim(state.claims, user_id)
        name = Matchmaking.assign_display_name(name, seated_names(state, claims))
        state = put_claims(state, Map.put(claims, seat, {name, user_id}))
        {:reply, :ok, reconcile_claim_timers(state)}
    end
  end

  def handle_call({:unclaim_seat, user_id}, _from, state) do
    # Without a claim there is nothing to tell the table.
    case drop_claim(state.claims, user_id) do
      claims when claims == state.claims -> {:reply, :ok, state}
      claims -> {:reply, :ok, state |> put_claims(claims) |> reconcile_claim_timers()}
    end
  end

  def handle_call({pause_or_unpause, _player_id} = message, _from, state)
      when pause_or_unpause in [:pause, :unpause] do
    case pause_refusal(state, message) do
      nil -> handle_as_call(message, state)
      reason -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:get_player_view, player_id}, _from, state) do
    if player_id in state.player_ids and not abandoned?(state, player_id) do
      {:reply, {:ok, player_view(state, player_id)}, state}
    else
      {:reply, {:error, :not_seated}, state}
    end
  end

  # A message the caller waits for the game to have acted on.
  defp handle_as_call(message, state) do
    case handle_info(message, state) do
      {:noreply, new_state} -> {:reply, :ok, new_state}
      {:stop, reason, new_state} -> {:stop, reason, :ok, new_state}
    end
  end

  ## The table's link (see `table/1`)

  defp table_view(state) do
    %{
      game: state.game_name,
      rematch: state.rematch_id,
      playing: state.phase != :final_scoring,
      seats:
        for {id, seat} <- Enum.with_index(state.player_ids) do
          %{name: state.player_map[id], open: open_seat?(state, seat), next: state.claims[seat]}
        end
    }
  end

  # A seat a bot is playing, at a table that will have a next game: a
  # bot's own, one its player left, or one whose player never came to this
  # game. That player keeps the seat unless someone claims it.
  defp open_seat?(state, seat) when seat in 0..3 do
    id = Enum.at(state.player_ids, seat)
    table_open?(state) and (seat_bot?(state, id) or abandoned?(state, id) or no_show?(state, id))
  end

  defp open_seat?(_state, _seat), do: false

  defp no_show?(state, id),
    do: state.no_show_checked and not MapSet.member?(state.seen_players, id)

  # Playing a seat here, as opposed to having left it.
  defp seated?(state, user_id),
    do: user_id in human_seats(state) and not abandoned?(state, user_id)

  defp claimed_by_another?(state, seat, user_id) do
    match?({_name, other} when other != user_id, state.claims[seat])
  end

  defp drop_claim(claims, user_id) do
    Map.reject(claims, fn {_seat, {_name, id}} -> id == user_id end)
  end

  defp seated_names(state, claims) do
    Enum.map(state.player_ids, &{state.player_map[&1], &1}) ++ Map.values(claims)
  end

  # A player who comes to the game after all keeps the seat someone was
  # about to take for the next one. A bot's process joining is not that.
  defp keep_seats(state, players) do
    seats =
      for id <- players,
          not seat_bot?(state, id),
          not abandoned?(state, id),
          do: Enum.find_index(state.player_ids, &(&1 == id))

    case Map.drop(state.claims, seats) do
      claims when claims == state.claims -> state
      claims -> put_claims(state, claims)
    end
  end

  # Each claimant away from the page the link opens has a `claim_grace`
  # timer; coming back cancels it (a reload, a phone switching apps).
  defp reconcile_claim_timers(state) do
    present = table_presence(state)
    claimants = for {_seat, {_name, id}} <- state.claims, do: id

    {keep, cancel} =
      Map.split_with(state.claim_timers, fn {id, _} ->
        id in claimants and not Map.has_key?(present, id)
      end)

    Enum.each(cancel, fn {_id, {ref, _token}} -> Process.cancel_timer(ref) end)

    timers =
      for id <- claimants,
          not Map.has_key?(present, id),
          not Map.has_key?(keep, id),
          into: keep do
        token = make_ref()
        ref = Process.send_after(self(), {:claim_lapsed, id, token}, timing(:claim_grace))
        {id, {ref, token}}
      end

    %{state | claim_timers: timers}
  end

  # The players at the table see who is coming in (`joining/1`).
  defp put_claims(state, claims) do
    state = %{state | claims: claims}
    broadcast_state(state)
    announce_table(state)
  end

  defp announce_table(%{table_id: nil} = state), do: state

  defp announce_table(state) do
    Phoenix.PubSub.broadcast(Website45sV3.PubSub, table_topic(state.table_id), :table_changed)
    state
  end

  # The next game's four seats in order while the table waits for it, each
  # `%{seat:, name:, you:, bot:, joining:}`: `seat` is the seat it is in
  # this game, `name` who plays it now (or the bot that will), and
  # `joining` the latecomer who has claimed it.
  defp next_seats(state, player_id) do
    if awaiting_next_game?(state) do
      occupants = next_occupants(state, live_claims(state))

      for seat <- state.next_order do
        id = Enum.at(state.player_ids, seat)

        state
        |> next_seat(id, Enum.at(occupants, seat))
        |> Map.merge(%{
          seat: seat,
          you: id == player_id,
          ready: MapSet.member?(state.ready, id),
          away: seated?(state, id) and id not in state.active_players
        })
      end
    end
  end

  defp next_seat(state, id, {:claimed, {name, _id}}),
    do: %{name: state.player_map[id], bot: false, joining: name}

  defp next_seat(_state, _id, {:bot, name}), do: %{name: name, bot: true, joining: nil}

  defp next_seat(state, id, {:stays, {name, _id}}),
    do: %{name: name, bot: seat_bot?(state, id), joining: nil}

  # Who sits down for the next game, and in whose seat.
  defp joining(state) do
    for {seat, {name, _id}} <- Enum.sort(live_claims(state)) do
      %{name: name, seat: state.player_map[Enum.at(state.player_ids, seat)]}
    end
  end

  ## Termination

  defp handle_game_end(state, termination_reason) do
    state =
      state
      |> cancel_turn_timer()
      |> cancel_discard_timers()
      |> cancel_all_bot_controlled_timer()
      |> cancel_termination_timer()

    message =
      case termination_reason do
        :normal -> {:game_end, state.game_name}
        {:error, reason} -> {:game_crash, state.game_name, reason}
      end

    # Notify all players about the game termination. The message names the
    # game: a player who left this table may be seated at another by now.
    # Players a table has already moved to its next game are not told.
    unless state.continued do
      for player_id <- state.player_ids do
        Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{player_id}", message)
      end

      if state.table_id do
        Phoenix.PubSub.broadcast(
          Website45sV3.PubSub,
          table_topic(state.table_id),
          :table_closed
        )
      end
    end

    players_are_all_bots? = MapSet.size(state.seat_bots) == length(state.player_ids)

    unless players_are_all_bots? do
      player_usernames =
        Enum.map(state.player_ids, fn id ->
          Map.get(state.player_map, id, "Anonymous")
        end)

      attrs =
        state
        |> log("end", %{r: end_reason_label(termination_reason)})
        |> GameEvents.finalize(termination_reason)
        |> Map.put(:player_usernames, player_usernames)

      %GameLog{}
      |> GameLog.changeset(attrs)
      |> Repo.insert()
    end

    log_game_end(state, termination_reason)
    :ok
  end

  defp log_game_end(state, termination_reason) do
    humans = length(state.player_ids) - MapSet.size(state.seat_bots)

    no_shows =
      case no_show_seats(state) do
        [] -> ""
        seats -> ", seat(s) #{Enum.join(seats, ", ")} never connected"
      end

    lobby = if state.lobby, do: " #{state.lobby}", else: ""

    Logger.info(
      "Game #{state.game_name} (#{GameEvents.queue(state)}#{lobby}) ended: " <>
        "#{GameEvents.ended(state, termination_reason)} after " <>
        "#{length(state.team_1_history)} hand(s), #{div(GameEvents.elapsed_ms(state), 1000)}s, " <>
        "#{humans} human(s)#{no_shows}"
    )
  end

  # Seats (0-3) of humans who have not connected to the table yet and have
  # not deliberately left it.
  defp no_show_seats(state) do
    for {id, seat} <- Enum.with_index(state.player_ids),
        not seat_bot?(state, id),
        not MapSet.member?(state.seen_players, id),
        not abandoned?(state, id),
        do: seat
  end

  defp end_reason_label(:normal), do: "normal"
  defp end_reason_label({:error, reason}), do: "crash: " <> inspect(reason)

  ## Event log (see GameEvents)

  defp log(state, type, attrs), do: GameEvents.log(state, type, attrs)

  defp log_deal(state) do
    log(state, "deal", %{
      hand: length(state.team_1_history) + 1,
      dealer: GameEvents.seat(state, state.dealing_player_id),
      hands: GameEvents.hands(state)
    })
  end

  # A single catch-all so that unexpected crash reasons (exceptions, kills
  # with reason tuples, ...) still notify players instead of leaving them on
  # a frozen game screen.
  @impl true
  def terminate(reason, state) when reason in [:normal, :shutdown] do
    handle_game_end(state, :normal)
  end

  def terminate({:shutdown, _}, state) do
    handle_game_end(state, :normal)
  end

  def terminate({:error, reason}, state) do
    handle_game_end(state, {:error, reason})
  end

  def terminate(reason, state) do
    Logger.error("GameController crashed with reason: #{inspect(reason)}")
    handle_game_end(state, {:error, reason})
  end

  ## Message handlers
  #
  # Every message goes through here so the timers are reconciled exactly
  # once per state change (see "Timer management"); the handlers themselves
  # never think about clocks.

  @impl true
  def handle_info(msg, state) do
    case handle_message(msg, state) do
      {:noreply, new_state} ->
        if deserted?(new_state),
          do: {:stop, :normal, new_state},
          else: {:noreply, new_state |> ensure_timers() |> reconcile_unattended_timer()}

      other ->
        other
    end
  end

  # While the game is paused nothing moves (see "Pausing"): its clocks and
  # bots' timers are cancelled, but a message they sent just before can
  # still arrive, and a page can still send a move.
  defp handle_message(message, %{pause: %{}} = state) when is_held_move(message),
    do: {:noreply, state}

  # A trick or score screen moving on (`schedule_transition/2`), held while
  # the game is paused.
  defp handle_message(message, state) when is_transition(message) do
    state = forget_transition(state, message)

    if paused?(state),
      do: {:noreply, update_in(state.pause.held, &[message | &1])},
      else: transition(message, state)
  end

  # A human who was seated but whose page never connected: matched from a
  # queue they had already left, or the redirect to the table never arrived.
  # Bots play the seat; the log line makes it visible.
  defp handle_message(:no_show_check, state) do
    case no_show_seats(state) do
      [] ->
        :ok

      seats ->
        Logger.warning(
          "Game #{state.game_name}: human seat(s) #{Enum.join(seats, ", ")} not connected " <>
            "#{div(timing(:no_show_check), 1000)}s after the start"
        )
    end

    # Their seats can be claimed from now on (`open_seat?/2`).
    {:noreply, announce_table(%{state | no_show_checked: true})}
  end

  defp handle_message(:terminate_game, state) do
    {:stop, :normal, state}
  end

  defp handle_message(
         {:all_bot_controlled_timeout, token},
         %{all_bot_controlled_timer_ref: {_ref, token}} = state
       ) do
    if left_to_bots?(state) do
      {:stop, :normal, state}
    else
      {:noreply, %{state | all_bot_controlled_timer_ref: nil}}
    end
  end

  defp handle_message({:all_bot_controlled_timeout, _stale_token}, state), do: {:noreply, state}

  defp handle_message({:unattended_timeout, token}, %{unattended_timer: {_ref, token}} = state) do
    {:stop, :normal, state}
  end

  defp handle_message({:unattended_timeout, _stale_token}, state), do: {:noreply, state}

  defp handle_message(
         {:idle_timeout, player_id, phase},
         %{current_player_id: player_id, phase: phase} = state
       ) do
    new_state =
      state
      |> clear_fired_turn_timer(player_id, :idle)
      |> enable_auto_play(player_id)

    broadcast_state(new_state)
    {:noreply, new_state}
  end

  defp handle_message({:idle_timeout, _player_id, _phase}, state), do: {:noreply, state}

  defp handle_message({:discard_idle_timeout, player_id}, %{phase: :discard} = state) do
    new_state =
      state
      |> clear_fired_discard_timer(player_id, :idle)
      |> then(fn state ->
        if player_id in state.received_discards_from,
          do: state,
          else: enable_auto_play(state, player_id)
      end)

    if new_state.auto_play_players != state.auto_play_players, do: broadcast_state(new_state)
    {:noreply, new_state}
  end

  defp handle_message({:discard_idle_timeout, _player_id}, state), do: {:noreply, state}

  defp handle_message({:bot_execute, player_id, :bidding}, %{phase: :bidding} = state) do
    state = clear_fired_turn_timer(state, player_id, :bot)

    if bot_controlled?(state, player_id) and state.current_player_id == player_id do
      {bid, suit} = BotPlayer.pick_bid(state, player_id)
      maybe_player_bid(player_id, Integer.to_string(bid), suit, state, true)
    else
      {:noreply, state}
    end
  end

  defp handle_message({:bot_execute, player_id, :discard}, %{phase: :discard} = state) do
    state = clear_fired_discard_timer(state, player_id, :bot)

    if bot_controlled?(state, player_id) and player_id not in state.received_discards_from do
      cards = BotPlayer.pick_discard(state, player_id)
      maybe_confirm_discard(player_id, cards, state, true)
    else
      {:noreply, state}
    end
  end

  defp handle_message({:bot_execute, player_id, :playing}, %{phase: :playing} = state) do
    state = clear_fired_turn_timer(state, player_id, :bot)

    if bot_controlled?(state, player_id) and state.current_player_id == player_id do
      card = BotPlayer.pick_card(state, player_id)
      maybe_play_card(player_id, card, state, true)
    else
      {:noreply, state}
    end
  end

  defp handle_message({:bot_execute, _player_id, _phase}, state), do: {:noreply, state}

  defp handle_message({:play_card, player_id, card}, state),
    do: from_player(state, player_id, &maybe_play_card(player_id, card, &1, false))

  defp handle_message({:play_card, player_id, card, :bot}, state),
    do: maybe_play_card(player_id, card, state, true)

  defp handle_message({:player_bid, player_id, bid, suit}, state),
    do: from_player(state, player_id, &maybe_player_bid(player_id, bid, suit, &1, false))

  defp handle_message({:player_bid, player_id, bid, suit, :bot}, state),
    do: maybe_player_bid(player_id, bid, suit, state, true)

  defp handle_message({:confirm_discard, player, selected_cards}, state),
    do: from_player(state, player, &maybe_confirm_discard(player, selected_cards, &1, false))

  defp handle_message({:confirm_discard, player, selected_cards, :bot}, state),
    do: maybe_confirm_discard(player, selected_cards, state, true)

  # Someone who claimed a seat came to or left the page the table's link
  # opens (`unattended?/1`, `reconcile_claim_timers/1`).
  defp handle_message(
         %Phoenix.Socket.Broadcast{event: "presence_diff", topic: "table:" <> _},
         state
       ),
       do: {:noreply, reconcile_claim_timers(state)}

  # A claimant who stayed away gives up the seat, as leaving a queue does.
  defp handle_message({:claim_lapsed, id, token}, state) do
    case state.claim_timers[id] do
      {_ref, ^token} ->
        state = %{state | claim_timers: Map.delete(state.claim_timers, id)}
        claims = drop_claim(state.claims, id)
        {:noreply, if(claims == state.claims, do: state, else: put_claims(state, claims))}

      _stale ->
        {:noreply, state}
    end
  end

  defp handle_message(
         %Phoenix.Socket.Broadcast{
           event: "presence_diff"
         },
         state
       ) do
    # A diff describes connections, not seats: one tab leaving must not
    # disconnect a player whose other tab is still watching the table.
    present = Presence.list(state.game_name)
    updated_active_players = Enum.filter(state.player_ids, &Map.has_key?(present, &1))
    joined_players = updated_active_players -- state.active_players
    left_players = state.active_players -- updated_active_players

    state =
      Enum.reduce(left_players, state, fn player, acc ->
        if player in acc.player_ids,
          do: log(acc, "leave", %{p: GameEvents.seat(acc, player)}),
          else: acc
      end)

    state =
      Enum.reduce(joined_players, state, fn player, acc ->
        if player in acc.player_ids,
          do: log(acc, "join", %{p: GameEvents.seat(acc, player)}),
          else: acc
      end)

    seen_before = state.seen_players
    state = %{state | seen_players: MapSet.union(seen_before, MapSet.new(joined_players))}

    new_state =
      joined_players
      |> Enum.reduce(%{state | active_players: updated_active_players}, fn player, acc ->
        # Abandoned seats stay bot-controlled even if the player somehow
        # shows up in presence again.
        if abandoned?(acc, player), do: acc, else: disable_auto_play(acc, player)
      end)
      |> keep_seats(joined_players)

    cond do
      # `keep_seats/2` has told everyone.
      new_state.claims != state.claims ->
        :ok

      new_state.auto_play_players != state.auto_play_players ->
        broadcast_state(new_state)

      # A page fetches its first view before the game knows it is there, so
      # a move made in between was not sent to it.
      true ->
        Enum.each(joined_players, &send_view(new_state, &1))
    end

    # A seat stops being open once its player has come (`open_seat?/2`).
    if new_state.seen_players != seen_before and new_state.claims == state.claims,
      do: announce_table(new_state)

    after_departures(new_state, left_players)
  end

  # A player permanently gives up their seat: their session is freed for new
  # games and a bot plays out the rest of this one. Unlike idle auto-play,
  # this is not reversible — an abandoned player can no longer rejoin.
  defp handle_message({:abandon_game, player_id}, state) do
    if player_id in state.player_ids and not seat_bot?(state, player_id) and
         not abandoned?(state, player_id) do
      ActiveGames.remove_player(player_id, state.game_name)

      # Take over the seat without enable_auto_play/2's :auto_playing
      # broadcast — that message ("a bot is playing for you") is for players
      # who idled out, not ones who deliberately left. The timer
      # reconciliation in handle_info/2 then nudges the bot right away if
      # the game is waiting on this seat.
      new_state =
        state
        |> Map.update!(:abandoned_players, &MapSet.put(&1, player_id))
        |> Map.update!(:auto_play_players, &MapSet.put(&1, player_id))
        |> log("abandon", %{p: GameEvents.seat(state, player_id), phase: Phase.label(state.phase)})
        |> reconcile_all_bot_controlled_timer()

      # The other players see the bot in the seat (`bot_ids`) right away,
      # and a waiting table's players see it in the seat for the next game.
      broadcast_state(new_state)
      new_state = announce_table(new_state)

      # Nobody is left to start the next game for a latecomer waiting on
      # the table's link: it starts now, with bots in the empty seats. If
      # it cannot, the table closes as any deserted one does.
      # The others may have been waiting only for this player to tap Next game.
      cond do
        not awaiting_next_game?(new_state) -> {:noreply, new_state}
        deserted?(new_state) and latecomer_waiting?(new_state) -> start_next_game(new_state)
        everyone_ready?(new_state) -> start_next_game(new_state)
        true -> {:noreply, new_state}
      end
    else
      {:noreply, state}
    end
  end

  defp handle_message({:private_table, rematch_id, lobby}, state),
    do: handle_message({:private_table, rematch_id, lobby, %{}}, state)

  # `table` holds the `id` the table's link opens and what its previous
  # game hands to this one: the `tally` so far and the players who were
  # `away` from the table when it started, whose seats a bot plays until
  # their page is back.
  defp handle_message({:private_table, rematch_id, lobby, table}, state)
       when is_binary(rematch_id) do
    state = %{
      state
      | rematch_id: rematch_id,
        queue: "private",
        lobby: lobby,
        table_id: table[:id],
        tally: Map.get(table, :tally, state.tally)
    }

    # The link now opens this game (see `table_game/1`). The game hears who
    # waits on the link's page (`table_presence/1`).
    if state.table_id do
      Registry.register(Website45sV3.Registry, {:table, state.table_id}, [])
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, table_topic(state.table_id))
      announce_table(state)
    end

    away = Enum.filter(Map.get(table, :away, []), &(&1 in human_seats(state)))
    {:noreply, Enum.reduce(away, state, &enable_auto_play(&2, &1))}
  end

  # A player at a finished private table taps Next game. The next game
  # starts once everyone at the table has (`everyone_ready?/1`): the seats
  # in the order its players chose (`:swap_seat`), a bot in the seat of
  # anyone who left, and in a bot's seat the player who claimed it.
  defp handle_message({:next_game, player_id}, state) do
    if awaiting_next_game?(state) and seated?(state, player_id) do
      state = %{state | ready: MapSet.put(state.ready, player_id)}

      if everyone_ready?(state) do
        start_next_game(state)
      else
        broadcast_state(state)
        {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  # A second tap takes it back.
  defp handle_message({:not_ready, player_id}, state) do
    if awaiting_next_game?(state) and MapSet.member?(state.ready, player_id) do
      new_state = %{state | ready: MapSet.delete(state.ready, player_id)}
      broadcast_state(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  # A player at a finished private table changes partners for its next
  # game by trading places in its seat order with whoever is at `position`.
  defp handle_message({:swap_seat, player_id, position}, state) do
    seat = Enum.find_index(state.player_ids, &(&1 == player_id))
    from = Enum.find_index(state.next_order, &(&1 == seat))

    if awaiting_next_game?(state) and seated?(state, player_id) and position in 0..3 and
         position != from do
      order =
        state.next_order
        |> List.replace_at(from, Enum.at(state.next_order, position))
        |> List.replace_at(position, seat)

      # Everyone taps Next game again for the new partners, and sees who
      # changed them.
      count = if state.partners_changed, do: state.partners_changed.n + 1, else: 1

      new_state = %{
        state
        | next_order: order,
          ready: MapSet.new(),
          partners_changed: %{
            by: player_id,
            name: state.player_map[player_id],
            at: now_ms(),
            n: count
          }
      }

      broadcast_state(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  # The slot is being replaced: a waiting table can no longer start a game
  # here, so its players get the usual minute to move on.
  defp handle_message(:slot_draining, %{phase: :final_scoring, queue: "private"} = state) do
    broadcast_state(state)
    announce_table(state)
    {:noreply, schedule_termination_timer(state, timing(:final_scoring_timeout))}
  end

  defp handle_message(:slot_draining, state), do: {:noreply, announce_table(state)}

  defp handle_message({:resume_control, player_id}, state) do
    if auto_playing?(state, player_id) and not abandoned?(state, player_id) do
      new_state = disable_auto_play(state, player_id)
      broadcast_state(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  defp handle_message({:pause, player_id} = message, state) do
    if pause_refusal(state, message) do
      {:noreply, state}
    else
      new_state =
        state
        |> disable_auto_play(player_id)
        |> pause_game()
        |> log("pause", %{p: GameEvents.seat(state, player_id), phase: Phase.label(state.phase)})
        |> reconcile_all_bot_controlled_timer()

      broadcast_state(new_state)
      {:noreply, new_state}
    end
  end

  defp handle_message({:unpause, player_id} = message, state) do
    if pause_refusal(state, message) do
      {:noreply, state}
    else
      new_state =
        state
        |> unpause_game()
        |> log("unpause", %{p: GameEvents.seat(state, player_id)})
        |> reconcile_all_bot_controlled_timer()

      broadcast_state(new_state)
      {:noreply, new_state}
    end
  end

  defp handle_message({:redeal, player_id}, state) do
    if can_redeal?(state, player_id) and not redeal_cooling?(state) do
      new_state = redeal_hand(state)

      new_state =
        log(new_state, "redeal", %{
          p: GameEvents.seat(state, player_id),
          hand: length(state.team_1_history) + 1,
          dealer: GameEvents.seat(state, state.dealing_player_id),
          hands: GameEvents.hands(new_state)
        })

      broadcast_state(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  # The player did not come back: the game ends as an unattended one does.
  defp handle_message({:pause_timeout, token}, %{pause: %{timer: {_ref, token}}} = state),
    do: {:stop, :normal, state}

  defp handle_message({:pause_timeout, _stale_token}, state), do: {:noreply, state}

  defp handle_message(_msg, state), do: {:noreply, state}

  defp transition({:transition_to_end_bid, winning_player_id}, %{phase: :playing} = state) do
    new_state = %{
      state
      | current_player_id: winning_player_id,
        played_cards: [],
        suit_led: nil
    }

    broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp transition({:transition_to_end_bid, _winning_player_id}, state), do: {:noreply, state}

  defp transition(:transition_to_scoring, state) do
    new_state = %{
      state
      | phase: :scoring,
        current_player_id: nil,
        suit_led: nil,
        trump: nil,
        played_cards: [],
        trick_winning_cards: [],
        legal_moves: %{}
    }

    broadcast_state(new_state)

    # Nobody is on the clock while scores are shown.
    {:noreply, schedule_transition(new_state, :end_scoring)}
  end

  defp transition(:transition_to_final_scoring, state) do
    new_state = %{
      state
      | phase: :final_scoring,
        current_player_id: nil,
        legal_moves: %{}
    }

    broadcast_state(new_state)
    announce_table(new_state)

    timeout = if table_open?(new_state), do: :next_game_timeout, else: :final_scoring_timeout

    {:noreply,
     new_state
     |> schedule_termination_timer(timing(timeout))
     |> reconcile_all_bot_controlled_timer()}
  end

  defp transition(:end_scoring, state) do
    # Cancel outstanding timers before the merge below overwrites their refs,
    # otherwise the old 2h termination timer keeps running and kills the game
    # mid-play.
    state =
      state
      |> cancel_turn_timer()
      |> cancel_discard_timers()
      |> cancel_termination_timer()

    new_state =
      state
      |> Map.merge(setup_game(state.player_ids, state.player_map, state.dealing_player_id))
      |> Map.put(:active_players, state.active_players)
      |> Map.put(:seat_bots, state.seat_bots)
      |> Map.put(:auto_play_players, state.auto_play_players)
      |> Map.put(:abandoned_players, state.abandoned_players)
      |> Map.put(:all_bot_controlled_timer_ref, state.all_bot_controlled_timer_ref)
      |> Map.put(:unattended_timer, state.unattended_timer)
      |> log_deal()

    broadcast_state(new_state)

    new_state =
      new_state
      |> schedule_termination_timer(timing(:game_max_lifetime))

    {:noreply, new_state}
  end

  # A player who left for good no longer plays the seat, whatever a page
  # they still have open sends.
  defp from_player(state, player_id, move) do
    if abandoned?(state, player_id), do: {:noreply, state}, else: move.(state)
  end

  defp start_next_game(state) do
    occupants = next_occupants(state, live_claims(state))
    players = next_game_players(state, occupants)

    # Players at the table are on its page; the ones coming in wait on the
    # page its link opens.
    here = state.active_players ++ Map.keys(table_presence(state))
    away = for {_name, id} <- players, not String.starts_with?(id, "bot_"), id not in here, do: id

    release_link(state)

    case Matchmaking.start_game(players,
           rematch_id: state.rematch_id,
           queue: "private",
           lobby: state.lobby,
           table: %{id: state.table_id, tally: next_tally(state, occupants), away: away},
           replacing: true
         ) do
      :ok ->
        # Players not moved to the next game hear that this one is over
        # (see `handle_game_end/2`).
        next_ids = Enum.map(players, &elem(&1, 1))

        for id <- state.player_ids -- next_ids,
            do:
              Phoenix.PubSub.broadcast(
                Website45sV3.PubSub,
                "user:#{id}",
                {:game_end, state.game_name}
              )

        {:stop, :normal, %{state | continued: true}}

      {:error, _reason} ->
        retake_link(state)

        # A next game that started and was then stopped took its players'
        # seat records with it: the ones still seated here get theirs back.
        here = for {_name, id} <- players, seated?(state, id), do: id
        if here != [], do: ActiveGames.register_game(self(), state.game_name, here)

        # The table stays as it was; its players are told their tap did
        # nothing (`Matchmaking.start_game/2` logged why).
        for id <- state.player_ids,
            seated?(state, id),
            do:
              Phoenix.PubSub.broadcast(
                Website45sV3.PubSub,
                "user:#{id}",
                {:next_game_failed, state.game_name}
              )

        new_state = %{state | ready: MapSet.new()}
        broadcast_state(new_state)
        {:noreply, new_state}
    end
  end

  # The link opens one game at a time: the next one takes it over. Until
  # it has, the link says so (`table_moving?/1`); the mark goes with this
  # game's process.
  defp release_link(%{table_id: nil}), do: :ok

  defp release_link(%{table_id: id}) do
    Registry.register(Website45sV3.Registry, {:table_moving, id}, [])
    Registry.unregister(Website45sV3.Registry, {:table, id})
  end

  # No next game took the link: it opens this one again.
  defp retake_link(%{table_id: nil}), do: :ok

  defp retake_link(%{table_id: id}) do
    Registry.register(Website45sV3.Registry, {:table, id}, [])
    Registry.unregister(Website45sV3.Registry, {:table_moving, id})
  end

  # A claim goes stale if its player has sat down since, at another table
  # or back in their own seat at this one.
  defp live_claims(state) do
    Map.reject(state.claims, fn {_seat, {_name, id}} ->
      seated?(state, id) or ActiveGames.find_game(id)
    end)
  end

  # The `{name, id}` seats of the next game, in the order its players
  # chose (`next_order`).
  defp next_game_players(state, occupants) do
    for seat <- state.next_order do
      case Enum.at(occupants, seat) do
        {:bot, name} -> {name, "bot_" <> Ecto.UUID.generate()}
        {_kept_or_claimed, player} -> player
      end
    end
  end

  # Who plays each of this game's seats in the next one: `{:stays, {name,
  # id}}` its player, `{:claimed, {name, id}}` the player who claimed it,
  # or `{:bot, name}` a new bot for a player who left the table or is
  # seated in another game by now. A claimed seat or a new bot follows its
  # seat wherever the next game's order puts it.
  defp next_occupants(state, claims) do
    taken = Map.values(state.player_map) ++ Enum.map(Map.values(claims), &elem(&1, 0))

    {occupants, _names} =
      state.player_ids
      |> Enum.with_index()
      |> Enum.map_reduce(taken, fn {id, seat}, names ->
        cond do
          claim = claims[seat] ->
            {{:claimed, claim}, names}

          abandoned?(state, id) or ActiveGames.find_game(id) not in [nil, state.game_name] ->
            name = Enum.find_value(Stream.iterate(1, &(&1 + 1)), &unused_bot_name(&1, names))
            {{:bot, name}, [name | names]}

          true ->
            {{:stays, {state.player_map[id], id}}, names}
        end
      end)

    occupants
  end

  # The Games tally belongs to a partnership: it goes with a pair that
  # trades sides, and starts over once the partners change, a newcomer or
  # a new bot included.
  defp next_tally(%{next_order: order, tally: tally}, occupants) do
    same_players? = Enum.all?(occupants, &match?({:stays, _}, &1))

    case {same_players?, Enum.sort([Enum.at(order, 0), Enum.at(order, 2)])} do
      {true, [0, 2]} -> tally
      {true, [1, 3]} -> %{team1: tally.team2, team2: tally.team1}
      _ -> %{team1: 0, team2: 0}
    end
  end

  defp unused_bot_name(number, names) do
    name = "Bot#{number}"
    if name in names, do: nil, else: name
  end

  defp broadcast_state(state) do
    for player <- state.active_players, player in state.player_ids, do: send_view(state, player)
  end

  defp send_view(state, player) do
    Phoenix.PubSub.broadcast(
      Website45sV3.PubSub,
      "user:#{player}",
      {:update_state, player_view(state, player)}
    )
  end

  ## Playing a card

  defp maybe_play_card(
         player_id,
         %Card{} = card,
         %{phase: :playing, current_player_id: player_id} = state,
         from_bot
       ) do
    current_hand = Map.get(state.hands, player_id, [])
    legal = Map.get(state.legal_moves, player_id, current_hand)

    if card in legal and card in current_hand do
      handle_play_card(player_id, card, state, from_bot)
    else
      {:noreply, state}
    end
  end

  defp maybe_play_card(_player_id, _card, state, _from_bot), do: {:noreply, state}

  defp handle_play_card(player_id, card, state, from_bot) do
    new_state =
      state
      |> resume_manual_control(player_id, from_bot)
      |> log("play", %{p: GameEvents.seat(state, player_id), c: Card.encode(card), b: from_bot})
      |> place_card(player_id, card)
      |> maybe_complete_trick()
      |> maybe_complete_hand()

    broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp place_card(state, player_id, card) do
    leading? = state.played_cards == []

    %{
      state
      | hands: Map.update!(state.hands, player_id, &List.delete(&1, card)),
        played_cards: [%{player_id: player_id, card: card} | state.played_cards],
        suit_led: if(leading?, do: Rules.suit_led(card, state.trump), else: state.suit_led),
        legal_moves:
          if(leading?, do: calculate_legal_moves(state, card), else: state.legal_moves),
        current_player_id: next_player(state.player_ids, player_id)
    }
  end

  defp maybe_complete_trick(%{played_cards: played} = state) when length(played) < 4, do: state

  defp maybe_complete_trick(state) do
    winner = Rules.trick_winner(state.played_cards, state.suit_led, state.trump)
    tricks_won = [winner | state.trick_winning_cards]
    trick_number = length(tricks_won)

    # The winner leads the next trick once everyone has seen this one. After
    # the fifth trick the hand is scored instead, so no lead follows.
    state =
      if trick_number < 5,
        do: schedule_transition(state, {:transition_to_end_bid, winner.player_id}),
        else: state

    state
    |> add_round_points(winner.player_id, 5)
    |> log("trick", %{
      n: trick_number,
      w: GameEvents.seat(state, winner.player_id),
      c: Card.encode(winner.card)
    })
    |> Map.merge(%{
      current_player_id: nil,
      trick_winning_cards: tricks_won,
      legal_moves: %{},
      actions:
        state.actions ++ ["#{state.player_map[winner.player_id]} won trick #{trick_number}"]
    })
  end

  defp maybe_complete_hand(%{trick_winning_cards: tricks} = state) when length(tricks) < 5,
    do: state

  defp maybe_complete_hand(state), do: score_hand(state)

  defp add_round_points(state, player_id, points) do
    team = Rules.team_for(state.player_ids, player_id)
    update_in(state.round_scores[team], &(&1 + points))
  end

  defp calculate_legal_moves(state, played_card) do
    Map.new(state.player_ids, fn player ->
      hand = Map.get(state.hands, player, [])
      {player, Rules.legal_moves(hand, played_card, state.trump)}
    end)
  end

  ## Bidding

  defp maybe_player_bid(
         player_id,
         bid,
         suit,
         %{phase: :bidding, current_player_id: player_id} = state,
         from_bot
       ) do
    {highest_bid, _player, _suit} = state.winning_bid
    dealer? = player_id == state.dealing_player_id

    with {:ok, bid_value, bid_suit} <- Rules.parse_bid(bid, suit),
         true <- Rules.valid_bid?(bid_value, bid_suit, highest_bid, state.bagged, dealer?) do
      handle_player_bid(player_id, bid_value, bid_suit, state, from_bot)
    else
      _ -> {:noreply, state}
    end
  end

  defp maybe_player_bid(_player_id, _bid, _suit, state, _from_bot),
    do: {:noreply, state}

  defp handle_player_bid(player_id, bid, suit, state, from_bot) do
    new_state =
      state
      |> resume_manual_control(player_id, from_bot)
      |> log("bid", %{p: GameEvents.seat(state, player_id), v: bid, s: suit, b: from_bot})
      |> record_bid(player_id, bid, suit)
      |> maybe_bag_dealer()
      |> maybe_start_discard()

    broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp record_bid(state, player_id, bid, suit) do
    name = state.player_map[player_id]
    {highest_bid, _player, _suit} = state.winning_bid
    dealer? = player_id == state.dealing_player_id

    {action, winning_bid} =
      cond do
        bid == 0 ->
          {"#{name} passed", state.winning_bid}

        Rules.hold?(bid, highest_bid, dealer?) ->
          {"#{name} held at #{bid}", {bid, player_id, suit}}

        true ->
          {"#{name} bid #{bid}", {bid, player_id, suit}}
      end

    %{
      state
      | actions: state.actions ++ [action],
        winning_bid: winning_bid,
        bids: Map.put(state.bids, player_id, {bid, suit}),
        bids_placed: state.bids_placed + 1,
        current_player_id: next_player(state.player_ids, player_id)
    }
  end

  # Three passes leave the dealer bagged: they must bid.
  defp maybe_bag_dealer(%{bids_placed: 3, winning_bid: {0, _, _}} = state),
    do: %{state | bagged: true}

  defp maybe_bag_dealer(state), do: state

  # Once all four have bid, the winner takes the kitty and names trump.
  defp maybe_start_discard(%{bids_placed: 4} = state) do
    {bid, winner, suit} = state.winning_bid
    {kitty, deck} = draw_cards(state.deck, 3)

    state =
      log(state, "kitty", %{
        p: GameEvents.seat(state, winner),
        v: bid,
        s: suit,
        c: GameEvents.cards(kitty)
      })

    %{
      state
      | phase: :discard,
        trump: suit,
        deck: deck,
        hands: Map.update!(state.hands, winner, &(&1 ++ kitty)),
        actions: ["#{state.player_map[winner]} won with #{bid} #{suit}"]
    }
  end

  defp maybe_start_discard(state), do: state

  ## Discarding

  # One discard a seat: a player's Confirm can cross with their bot's.
  defp maybe_confirm_discard(player, selected_cards, %{phase: :discard} = state, from_bot) do
    hand = Map.get(state.hands, player, [])

    with false <- player in state.received_discards_from,
         {:ok, kept_cards} <- Rules.validate_discard(selected_cards, hand) do
      do_confirm_discard(player, kept_cards, state, from_bot)
    else
      _ -> {:noreply, state}
    end
  end

  defp maybe_confirm_discard(_player, _selected_cards, state, _from_bot),
    do: {:noreply, state}

  defp do_confirm_discard(player, kept_cards, state, from_bot) do
    new_state =
      state
      |> resume_manual_control(player, from_bot)
      |> log("discard", %{
        p: GameEvents.seat(state, player),
        keep: GameEvents.cards(kept_cards),
        b: from_bot
      })
      |> keep_cards(player, kept_cards)
      |> maybe_start_playing()

    broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp keep_cards(state, player, kept_cards) do
    current_hand = Map.get(state.hands, player, [])
    {kept, discarded} = Enum.split_with(current_hand, &(&1 in kept_cards))

    %{
      state
      | hands: Map.put(state.hands, player, kept),
        discard_pile: state.discard_pile ++ discarded,
        received_discards_from: Enum.uniq([player | state.received_discards_from]),
        kept: Map.put(state.kept, player, length(kept))
    }
  end

  # Once everyone has discarded, hands are refilled and the bidder leads.
  defp maybe_start_playing(state) do
    if length(state.received_discards_from) == length(state.player_ids) do
      {hands, deck} = deal_additional_cards(state, from_dealers_left(state))
      {_bid, winning_bid_player_id, _suit} = state.winning_bid

      state = %{
        state
        | phase: :playing,
          received_discards_from: [],
          hands: hands,
          deck: deck,
          actions: [],
          current_player_id: winning_bid_player_id
      }

      log(state, "play_start", %{hands: GameEvents.hands(state)})
    else
      state
    end
  end

  # The seats in the order the dealer fills their hands: the player to the
  # dealer's left first, the dealer last.
  defp from_dealers_left(%{player_ids: player_ids, dealing_player_id: dealer}) do
    {before, [^dealer | rest]} = Enum.split_while(player_ids, &(&1 != dealer))
    rest ++ before ++ [dealer]
  end

  defp deal_additional_cards(state, player_ids) do
    Enum.reduce(player_ids, {state.hands, state.deck}, fn player, {hands, deck} ->
      current_hand = Map.get(hands, player, [])
      cards_needed = 5 - length(current_hand)
      {new_cards, deck} = draw_cards(deck, cards_needed)
      {Map.put(hands, player, current_hand ++ new_cards), deck}
    end)
  end

  ## Scoring

  defp history_string(current_score, score_change) do
    if score_change == 0 do
      "#{current_score} 0"
    else
      "#{current_score + score_change} #{if score_change > 0, do: "+", else: ""}#{score_change}"
    end
  end

  # The highest trump played in the hand earns its team a 5 point bonus.
  # Only trumps qualify, whatever suit was led in the trick that won it.
  defp award_best_trump(state) do
    case Rules.best_trump(state.trick_winning_cards, state.trump) do
      nil -> state
      %{player_id: player_id} -> add_round_points(state, player_id, 5)
    end
  end

  defp score_hand(new_state) do
    state = award_best_trump(new_state)

    result =
      Rules.score_round(
        state.round_scores,
        state.team_scores,
        state.winning_bid,
        state.player_ids
      )

    transition =
      if result.winning_team == nil,
        do: :transition_to_scoring,
        else: :transition_to_final_scoring

    state =
      state
      |> schedule_transition(transition)
      |> log("score", %{
        hand: length(state.team_1_history) + 1,
        d1: result.changes.team1,
        d2: result.changes.team2,
        t1: result.team_scores.team1,
        t2: result.team_scores.team2,
        win: result.winning_team
      })

    %{
      state
      | current_player_id: nil,
        team_scores: result.team_scores,
        round_scores: %{team1: 0, team2: 0},
        team_1_history:
          state.team_1_history ++
            [history_string(state.team_scores.team1, result.changes.team1)],
        team_2_history:
          state.team_2_history ++
            [history_string(state.team_scores.team2, result.changes.team2)],
        winning_team: result.winning_team,
        tally: count_win(state.tally, result.winning_team),
        actions: game_over_actions(state, result.winning_team)
    }
  end

  defp count_win(tally, nil), do: tally
  defp count_win(tally, winning_team), do: Map.update!(tally, winning_team, &(&1 + 1))

  defp game_over_actions(_state, nil), do: []

  defp game_over_actions(state, winning_team) do
    seats = if winning_team == :team1, do: [0, 2], else: [1, 3]

    names =
      Enum.map_join(seats, ", ", fn i -> state.player_map[Enum.at(state.player_ids, i)] end)

    ["#{names} won the game!"]
  end
end
