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
  alias Website45sV3.Game.Deal
  alias Website45sV3.Game.Deck
  alias Website45sV3.Game.FinishedGame
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.GameSupervisor
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.Partners
  alias Website45sV3.Game.Phase
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.State
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.Variant
  alias Website45sV3.Load
  alias Website45sV3.Repo
  alias Website45sV3.Slot
  alias Website45sV3Web.Presence

  # Delays and timeouts (milliseconds). Overridable through the
  # :game_timings application env so tests can run a full game quickly.
  @default_timings %{
    idle_timeout: 30_000,
    discard_timeout: 30_000,
    # A turn or a keep of the only player at a table of bots: nobody is
    # waiting, and when it runs out the game pauses (see `idle_pause/2`).
    solo_turn_timeout: 120_000,
    bot_move_delay: 1_000,
    # How long the bids stay on the table after the last one, before
    # the keep.
    bid_display: 1_500,
    trick_transition: 2_000,
    # How long the deal after the keep holds the bidder's lead: `:planned`
    # for the deal's own length (`Website45sV3.Game.Deal`), or milliseconds.
    deal_display: :planned,
    scoring_display: 6_000,
    final_scoring_timeout: 60_000,
    # How long a finished private table waits for a player to start its
    # next game.
    next_game_timeout: 3_600_000,
    # How long a finished public game with more than one person in it waits
    # for them to tap Play again. (A person alone with bots waits for nobody:
    # theirs closes after `:final_scoring_timeout`, and the page starts
    # another game without it.)
    play_again_timeout: 300_000,
    game_max_lifetime: 7_200_000,
    all_bot_timeout: 300_000,
    unattended_timeout: 60_000,
    # How long a game its last player left for another table waits for
    # them to be back, refused there (see `leave/4`).
    move_grace: 5_000,
    no_show_check: 60_000,
    # How long a paused game waits for its player (see `pause/2`), and a
    # table everyone has left for one of them (`keep_empty_table/1`).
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
  # `schedule_transition/2`). The one who leads next goes by seat, not id:
  # a newcomer can take the seat before the message arrives (`sit/4`).
  defguardp is_transition(message)
            when message in [
                   :end_bidding,
                   :transition_to_scoring,
                   :transition_to_final_scoring,
                   :end_scoring
                 ] or
                   (is_tuple(message) and tuple_size(message) == 2 and
                      elem(message, 0) in [:transition_to_end_bid, :end_deal])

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

  # `opts`: `replacing:`, the game this one takes over from, with the same
  # players (see `ActiveGames.claim/4`), and `variant:`, the id of the game
  # played (`Website45sV3.Game.Variant`), four players in two teams without it.
  def start_link({game_name, player_tuples}), do: start_link({game_name, player_tuples, []})

  def start_link({_game_name, _player_tuples, _opts} = arg) do
    GenServer.start_link(__MODULE__, arg)
  end

  def child_spec(arg) do
    %{
      id: {__MODULE__, elem(arg, 0)},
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
  Gives the seats of `away` (players whose page was gone) and `held` (players
  the others started without) to a bot each until they are back: for the next
  game of a finished public one. A private table's comes with its `table`.
  """
  def bots_play(pid, away, held), do: GenServer.call(pid, {:bots_play, away, held})

  @doc """
  The player gives up their seat in `game_name` for good (see the
  `:abandon_game` message) and has done so when this returns.

  A finished game may have started its next one in the meantime, with this
  player in their seat, which they give up instead. `rematch_id`, which a
  private table keeps from game to game, finds it there; a public game's next
  one knows the game it took over from.

  `moving: true` is a player leaving to sit down at another table, which
  can still refuse them. A game ends at once when the last person at it
  leaves; one left this way waits `:move_grace` first, so the player can
  take the seat back (`take_seat/3`) and find their game as it was.
  """
  def leave(game_name, player_id, rematch_id \\ nil, opts \\ []) do
    moving = opts[:moving] == true

    with :gone <- leave_seat(game_name, player_id, nil, moving),
         next when is_binary(next) and next != game_name <- ActiveGames.find_game(player_id) do
      leave_seat(next, player_id, rematch_id || {:after, game_name}, moving)
    end

    :ok
  end

  defp leave_seat(game_name, player_id, rematch_id, moving) do
    case Registry.lookup(Website45sV3.Registry, game_name) do
      [{game_pid, _}] -> GenServer.call(game_pid, {:leave, player_id, rematch_id, moving})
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
  Whether `player_id` has been at this game and nobody has its page open
  now: a game its people walked away from, which waits for them a while
  and then ends by itself. Read from the full state.
  """
  def left_behind?(state, player_id),
    do: MapSet.member?(state.seen_players, player_id) and not anyone_here?(state)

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
  A private table as someone opening its link sees it: its `variant` and
  the seats in order, each `%{name:, open:}`. An `open` seat is played by a bot, or by
  nobody whose page is there, and can be taken (`take_seat/3`). Changes
  are announced as `:table_changed`, and the table closing as
  `:table_closed`, on `table_topic/1`.
  """
  def table(pid), do: GenServer.call(pid, :table)

  @doc """
  Sits a player from the table's link in an open seat (0 up) at once, in
  the middle of a hand if need be. A player who left the table gets their
  own seat back, whichever open seat they tapped. `{:ok, game_name}`.
  """
  def take_seat(pid, seat, {name, user_id}),
    do: GenServer.call(pid, {:take_seat, seat, {name, user_id}})

  @doc "The id of the lobby whose link opens this game's table, or nil."
  def table_id(pid), do: GenServer.call(pid, :table_id)

  @doc """
  At a finished private table, `player_id` trades places with whoever is
  at `position` (0 up) in the seat order of the table's next game, which
  is how its players change partners. Ignored from anyone not seated at
  the table, while a game is being played, and in a game without partners.
  """
  def swap_seat(game_name, player_id, position),
    do: dispatch(game_name, {:swap_seat, player_id, position})

  @doc """
  At a finished private table of six, the next split of `teams` in the seat
  order of its next game, as in the lobby (`Partners.next/3`). Ignored when
  `swap_seat/3` is.
  """
  def swap_partners(game_name, player_id, teams),
    do: dispatch(game_name, {:swap_partners, player_id, teams})

  def table_topic(id), do: "table:#{id}"

  @doc """
  The only human at a table of bots, or anyone playing at a private table,
  pauses the game: no clock runs, no bot moves and no trick or score screen
  moves on until `unpause/2` (by any player who may pause), or until
  `:pause_timeout` ends the game, whether or not their page stays open.
  Pausing takes the pauser's seat back from a bot playing it while they were
  idle.
  Allowed while the view's `can_pause` is true.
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

  @doc """
  The only human at a table of bots hands their seat to a bot to watch the
  bots play, a paused game going on again. Resume playing (`:resume_control`)
  or a move of their own takes it back. Allowed while the view's
  `can_watch` is true.
  """
  def watch(game_name, player_id), do: dispatch(game_name, {:watch, player_id})

  @doc """
  Renames every seat called `name` in the running games to `new_name`: a
  deleted account's seats, so a game still going does not write the name
  into its record when it ends.
  """
  def rename_everywhere(name, new_name) when is_binary(name) and is_binary(new_name) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(GameSupervisor), is_pid(pid) do
      send(pid, {:rename, name, new_name})
    end

    :ok
  end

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

  # Every bid names a suit, but at the table only the number is said: a
  # player knows their own suit, and the winner's once the bidding is over
  # (it is trump). Everyone else's stays unknown.
  defp seen_bids(state, player_id) do
    {_, winner, _} = state.winning_bid
    over = bidding_over?(state)

    Map.new(state.bids, fn
      {id, {bid, suit}} when bid == 0 or id == player_id or (over and id == winner) ->
        {id, {bid, suit}}

      {id, {bid, _suit}} ->
        {id, {bid, nil}}
    end)
  end

  defp seen_winning_bid(%{winning_bid: {bid, winner, suit}} = state, player_id) do
    if winner == player_id or bidding_over?(state),
      do: {bid, winner, suit},
      else: {bid, winner, nil}
  end

  defp bidding_over?(%{phase: :bidding, current_player_id: id}), do: id == nil
  defp bidding_over?(_state), do: true

  @doc """
  Builds the per-seat view broadcast to players: only their own hand and
  legal moves, card counts for everyone, and the shared table state.
  """
  @spec player_view(State.t(), State.player_id()) :: map()
  def player_view(state, player_id) do
    %{
      game_name: state.game_name,
      variant: state.variant,
      phase: state.phase,
      current_player_id: state.current_player_id,
      dealing_player_id: state.dealing_player_id,
      player_ids: state.player_ids,
      player_map: state.player_map,
      hand: Map.get(state.hands, player_id, []),
      hand_counts: Map.new(state.hands, fn {id, hand} -> {id, length(hand)} end),
      legal_moves: Map.get(state.legal_moves, player_id, []),
      actions: state.actions,
      winning_bid: seen_winning_bid(state, player_id),
      bids: seen_bids(state, player_id),
      bagged: state.bagged,
      suit_led: state.suit_led,
      trump: state.trump,
      played_cards: state.played_cards,
      received_discards_from: state.received_discards_from,
      team_scores: state.team_scores,
      history: state.history,
      tricks_won: Enum.frequencies_by(state.trick_winning_cards, & &1.player_id),
      trick_winner_id: trick_winner_id(state),
      bot_ids: MapSet.to_list(state.auto_play_players),
      deadline: idle_deadline(state, player_id),
      rematch_id: state.rematch_id,
      tally: state.tally,
      table_open: table_open?(state),
      seats_open: seats_open?(state),
      table_id: state.table_id,
      next_seats: next_seats(state, player_id),
      auto_playing: auto_playing?(state, player_id),
      abandoned: abandoned?(state, player_id),
      kept: state.kept,
      deal: deal_view(state, player_id),
      hand_points: hand_points(state),
      high_trump: high_trump(state),
      ready: MapSet.member?(state.ready, player_id),
      can_start: can_start?(state, player_id),
      partners_changed: state.partners_changed,
      can_pause: can_pause?(state, player_id),
      can_redeal: can_redeal?(state, player_id),
      can_watch: can_watch?(state, player_id),
      turn_total: turn_timeout(state, player_id, turn_key(state)),
      turn_ends: if(alone?(state, player_id), do: :pause, else: :bot),
      # Not when this player's page is all the table waits for: a page that
      # asks is one that is coming, and the game goes on once it is there.
      paused: paused?(state) and not waits_for?(state, player_id),
      idle_paused: match?(%{pause: %{by: :idle}}, state),
      # The friends a private table is paused for, by name.
      away: away_names(state),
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
  # high trump. On the results, the points the hand ended with; zero before
  # the play.
  defp hand_points(%{phase: phase} = state) when phase in [:scoring, :final_scoring],
    do: state.round_scores

  defp hand_points(state) do
    points = Variant.for_teams(state.variant, 0)

    if state.phase == :playing do
      [high_trump(state) | state.trick_winning_cards]
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(points, fn %{player_id: player_id}, points ->
        Map.update!(points, team_for(state, player_id), &(&1 + 5))
      end)
    else
      points
    end
  end

  defp team_for(state, player_id),
    do: Rules.team_for(state.player_ids, player_id, state.variant.sides)

  # Hands scored so far: every team's history has one entry for each.
  defp hands_scored(state), do: length(state.history.team1)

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
      player_id in state.received_discards_from ->
        nil

      match?(%{kind: :expired}, state.discard_timers[player_id]) ->
        state.discard_timers[player_id].deadline

      bot_controlled?(state, player_id) ->
        nil

      match?(%{kind: :idle}, state.discard_timers[player_id]) ->
        state.discard_timers[player_id].deadline

      true ->
        now_ms() + turn_timeout(state, player_id, :discard_timeout)
    end
  end

  defp idle_deadline(%{current_player_id: player_id, phase: phase} = state, player_id)
       when phase in [:bidding, :playing] do
    cond do
      match?(%{player_id: ^player_id, phase: ^phase, kind: :expired}, state.turn_timer) ->
        state.turn_timer.deadline

      bot_controlled?(state, player_id) ->
        nil

      match?(%{player_id: ^player_id, phase: ^phase, kind: :idle}, state.turn_timer) ->
        state.turn_timer.deadline

      true ->
        now_ms() + turn_timeout(state, player_id, :idle_timeout)
    end
  end

  defp idle_deadline(_state, _player_id), do: nil

  # How long `player_id` has for a turn (`:idle_timeout`) or a keep
  # (`:discard_timeout`): longer when nobody else is waiting on them.
  defp turn_timeout(state, player_id, key) do
    if alone?(state, player_id), do: timing(:solo_turn_timeout), else: timing(key)
  end

  defp turn_key(%{phase: :discard}), do: :discard_timeout
  defp turn_key(_state), do: :idle_timeout

  # The clock of the view's deadlines.
  defp now_ms, do: System.system_time(:millisecond)

  ## Server callbacks

  @impl true
  def init({game_name, player_tuples}), do: init({game_name, player_tuples, []})

  def init({game_name, player_tuples, opts}) do
    player_ids = Enum.map(player_tuples, fn {_name, id} -> id end)
    player_map = Map.new(player_tuples, fn {name, id} -> {id, name} end)
    variant = if opts[:variant], do: Variant.get(opts[:variant]), else: Variant.default()

    cond do
      variant == nil ->
        {:stop, {:unknown_variant, opts[:variant]}}

      length(player_ids) != variant.players or player_ids != Enum.uniq(player_ids) ->
        {:stop, {:invalid_players, player_ids}}

      match?({:error, _}, Registry.register(Website45sV3.Registry, game_name, [])) ->
        {:stop, {:already_registered, game_name}}

      true ->
        # Register before any player is redirected, so the lobby can always
        # answer "which game is this user in?". Cleaned up by ActiveGames'
        # monitor when this process exits. A player seated in another game
        # since the queue or lobby looked (a friend's table, from its link)
        # keeps that game: this one does not start, and the queue or lobby
        # drops them on its retry.
        case ActiveGames.claim(self(), game_name, player_ids, opts[:replacing]) do
          :ok -> start(game_name, variant, player_ids, player_map, opts[:replacing])
          {:error, reason} -> {:stop, reason}
        end
    end
  end

  defp start(game_name, variant, player_ids, player_map, replacing) do
    # A supervisor shutdown (deploy, restart) must still reach
    # terminate/2, so the game's log is written instead of lost.
    Process.flag(:trap_exit, true)
    # Every line this process logs says which game it is about.
    Logger.metadata(game: game_name)

    state =
      variant
      |> setup_game(player_ids, player_map, Enum.random(player_ids))
      |> Map.merge(%{
        variant: variant,
        team_scores: Variant.for_teams(variant, 0),
        # What each team scored, hand by hand (FinishedGame.history_entry/2).
        history: Variant.for_teams(variant, []),
        # The team that won, once the game is decided (see score_hand/1).
        winning_team: nil,
        # The lobby a private table's players are offered for another
        # game (see Matchmaking.start_game/2); nil for public games.
        rematch_id: nil,
        # Games each team has won at this table, this one included once
        # it is decided. A private table carries it into its next game.
        tally: Variant.for_teams(variant, 0),
        # Set once the players have been moved to the table's next game,
        # and in that game the name of the one it took over from.
        continued: false,
        follows: replacing,
        # The lobby id a private table's link opens.
        table_id: nil,
        # The next game's seat order, as this game's seats: its players
        # change partners by trading places in it.
        next_order: Variant.seats(variant),
        # The players at a finished private table who have tapped Next
        # game (`everyone_ready?/1`), and the last change of partners,
        # which every player sees: who made it, when, and a count.
        ready: MapSet.new(),
        # The players a table started without (`:start_now`): a bot plays
        # the seat until their first tap, their page here or not.
        held: MapSet.new(),
        partners_changed: nil,
        # When the lone player last asked for a new deal (`redeal/2`).
        redealt_at: nil,
        # The lone players who handed their seat to a bot to watch it
        # (`watch/2`): a reload or reconnect leaves the bot playing.
        watching: MapSet.new(),
        # Players of a private table whose page is gone and whom the others
        # went on without (see "Friends who leave"), until they are back.
        excused: MapSet.new(),
        # Newcomers from the table's link whose page is on its way
        # (`sit/4`): their seat is not open meanwhile.
        arriving: MapSet.new(),
        # Players who left for another table a moment ago, with the timer
        # ref of each (`await_move/2`).
        moving: %{},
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
        # Whether the table has one of the places empty tables wait in
        # (see "Empty tables").
        waiting_place: false,
        # The trick and score screens waiting to move on: [{ref, message}]
        # (see `schedule_transition/2`).
        transitions: []
      })
      |> Map.merge(GameEvents.init())
      |> State.new()
      |> log_deal()

    Phoenix.PubSub.subscribe(Website45sV3.PubSub, game_name)
    Phoenix.PubSub.subscribe(Website45sV3.PubSub, Slot.topic())
    Process.send_after(self(), :no_show_check, timing(:no_show_check))

    state
    |> schedule_termination_timer(timing(:game_max_lifetime))
    |> ensure_timers()
    |> reconcile_all_bot_controlled_timer()
    |> reconcile_unattended_timer()
    |> then(&{:ok, &1})
  end

  # The fields of `State` that every new hand starts over. `player_ids` keeps
  # the seat order, which says who plays with whom (`Variant.side/2`).
  defp setup_game(variant, player_ids, player_map, previous_dealer_id) do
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
      # The deal after the keep, while the table shows it.
      deal: nil,
      bagged: false,
      suit_led: nil,
      trump: nil,
      played_cards: [],
      trick_winning_cards: [],
      round_scores: Variant.for_teams(variant, 0),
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
  # A paused game is left to `:pause_timeout`, and one its only player is
  # watching (`watch/2`) pauses once their page is gone.
  defp left_to_bots?(state),
    do:
      all_bot_controlled?(state) and not awaiting_next_game?(state) and not paused?(state) and
        not watched?(state)

  defp watched?(state) do
    Enum.any?(state.active_players, fn player_id ->
      auto_playing?(state, player_id) and alone?(state, player_id)
    end)
  end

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
  # the game ends straight away. Once none is connected, a hand waits for
  # them (`keep_empty_table/1`); a game with no hand being played, one nobody
  # has come to yet, or one with no place to wait ends after
  # `:unattended_timeout`, long enough for a reload or a phone switching
  # apps. Games seated entirely by bots are left to the all-bot timeout.
  defp human_seats(state), do: Enum.reject(state.player_ids, &seat_bot?(state, &1))

  defp deserted?(state) do
    humans = human_seats(state)

    humans != [] and Enum.all?(humans, &abandoned?(state, &1)) and
      not Enum.any?(humans, &is_map_key(state.moving, &1))
  end

  # The player is leaving for another table and may be back within
  # `:move_grace` (see `leave/4`): until then the game is not deserted on
  # their account.
  defp await_move(state, player_id) do
    ref = make_ref()
    Process.send_after(self(), {:move_over, player_id, ref}, timing(:move_grace))
    %{state | moving: Map.put(state.moving, player_id, ref)}
  end

  defp unattended?(state),
    do: human_seats(state) != [] and not state.waiting_place and not anyone_here?(state)

  # A human with the table's page open who has not left the game for good.
  defp anyone_here?(state) do
    Enum.any?(
      human_seats(state),
      &(&1 in state.active_players and not abandoned?(state, &1))
    )
  end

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

  # A finished game whose players can start the next one with the same seats:
  # a private table's, and a public one's for as long as it stays open.
  defp awaiting_next_game?(state), do: state.phase == :final_scoring and not Slot.draining?()

  # How long a finished game waits for that.
  defp final_scoring_wait(state) do
    cond do
      table_open?(state) -> timing(:next_game_timeout)
      awaiting_next_game?(state) and length(human_seats(state)) > 1 -> timing(:play_again_timeout)
      true -> timing(:final_scoring_timeout)
    end
  end

  # A seat can be taken at a private table for as long as a game is played
  # at it, on a draining slot too: the table's link still brings a
  # latecomer there (`Website45sV3Web.SlotRouting`). Not once that game is
  # over on a draining slot: the table is about to move to the live one.
  defp seats_open?(state),
    do: state.queue == "private" and (state.phase != :final_scoring or not Slot.draining?())

  # Everyone on the table's page has tapped Next game, and somebody is on
  # it: a table nobody is at starts nothing. A player whose page is gone (a
  # locked phone, a closed tab) does not hold the others up, and their own
  # tap no longer counts: a bot plays their seat in the next game until
  # they are back.
  defp everyone_ready?(state) do
    here = Enum.filter(human_seats(state), &(seated?(state, &1) and &1 in state.active_players))
    here != [] and Enum.all?(here, &MapSet.member?(state.ready, &1))
  end

  # The players still at the table who have not tapped Next game.
  defp not_ready(state),
    do: Enum.filter(human_seats(state), &(seated?(state, &1) and &1 not in state.ready))

  # A ready player may start the next game without the others.
  defp can_start?(state, player_id) do
    awaiting_next_game?(state) and seated?(state, player_id) and
      MapSet.member?(state.ready, player_id) and not_ready(state) != []
  end

  # Who is at the table has changed: the last player the others were
  # waiting for has gone, or someone who tapped before going is back at a
  # table the rest have left.
  defp after_presence_change(state, []), do: {:noreply, state}

  defp after_presence_change(state, _changed_players) do
    if awaiting_next_game?(state) and everyone_ready?(state),
      do: start_next_game(state),
      else: {:noreply, state}
  end

  defp cancel_all_bot_controlled_timer(state) do
    with {ref, _token} <- state.all_bot_controlled_timer_ref, do: Process.cancel_timer(ref)
    %{state | all_bot_controlled_timer_ref: nil}
  end

  # `why` a bot plays the seat, for the game's log: "idle" (their clock ran
  # out), "held" (dealt in without them) or "away" (a friend whose page is
  # gone).
  defp enable_auto_play(state, player_id, why) do
    if bot_controlled?(state, player_id) do
      state
    else
      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{player_id}", :auto_playing)

      state
      |> Map.update!(:auto_play_players, &MapSet.put(&1, player_id))
      |> log("idle", %{
        p: GameEvents.seat(state, player_id),
        phase: Phase.label(state.phase),
        why: why
      })
      |> reconcile_all_bot_controlled_timer()
    end
  end

  defp disable_auto_play(state, player_id) do
    if auto_playing?(state, player_id) do
      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{player_id}", :auto_play_disabled)

      state
      |> Map.update!(:auto_play_players, &MapSet.delete(&1, player_id))
      |> Map.update!(:watching, &MapSet.delete(&1, player_id))
      |> Map.update!(:held, &MapSet.delete(&1, player_id))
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
  # player's clock. A timer record is `%{kind: :idle | :bot | :expired, ref: ref}`
  # plus, for the turn timer, the `player_id` and `phase` it was armed for.
  # Idle timers also carry the `deadline` shown to the player as a countdown.
  # An `:expired` timer is the bot's move for a player whose clock ran out:
  # it stands even if the player takes the seat back before it fires, so
  # tapping Resume (or reloading) cannot start their clock over.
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
      %{player_id: ^player_id, phase: ^phase, kind: timer_kind}
      when timer_kind in [kind, :expired] ->
        state

      _ ->
        state = cancel_turn_timer(state)
        left = turn_timeout(state, player_id, :idle_timeout)
        %{state | turn_timer: start_turn_timer(kind, player_id, phase, left)}
    end
  end

  # `left` is how long an idle clock runs: the player's full time, or what
  # it had left when the game was paused.
  defp start_turn_timer(:bot, player_id, phase, _left) do
    message = {:bot_execute, player_id, phase}
    ref = Process.send_after(self(), message, timing(:bot_move_delay))
    %{player_id: player_id, phase: phase, kind: :bot, ref: ref, deadline: nil}
  end

  defp start_turn_timer(:expired, player_id, phase, _left) do
    ms = timing(:bot_move_delay)
    ref = Process.send_after(self(), {:bot_execute, player_id, phase}, ms)
    %{player_id: player_id, phase: phase, kind: :expired, ref: ref, deadline: now_ms() + ms}
  end

  defp start_turn_timer(:idle, player_id, phase, ms) do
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
        if player_id in pending and timer.kind in [control_kind(state, player_id), :expired] do
          Map.put(acc, player_id, timer)
        else
          Process.cancel_timer(timer.ref)
          acc
        end
      end)

    timers =
      Enum.reduce(pending, kept, fn player_id, acc ->
        Map.put_new_lazy(acc, player_id, fn ->
          left = turn_timeout(state, player_id, :discard_timeout)
          start_discard_timer(control_kind(state, player_id), player_id, left)
        end)
      end)

    %{state | discard_timers: timers}
  end

  defp start_discard_timer(:bot, player_id, _left) do
    ref = Process.send_after(self(), {:bot_execute, player_id, :discard}, timing(:bot_move_delay))
    %{kind: :bot, ref: ref}
  end

  defp start_discard_timer(:expired, player_id, _left) do
    ms = timing(:bot_move_delay)
    ref = Process.send_after(self(), {:bot_execute, player_id, :discard}, ms)
    %{kind: :expired, ref: ref, deadline: now_ms() + ms}
  end

  defp start_discard_timer(:idle, player_id, ms) do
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

  # Clears the bot clock that just fired for `player_id`'s turn and says
  # whether the bot moves: it plays the seat, or the player's own clock ran
  # out on this move.
  defp take_bot_turn(state, player_id) do
    expired? = match?(%{player_id: ^player_id, kind: :expired}, state.turn_timer)

    state =
      state
      |> clear_fired_turn_timer(player_id, :bot)
      |> clear_fired_turn_timer(player_id, :expired)

    {state, expired? or bot_controlled?(state, player_id)}
  end

  defp expire_discard_clock(state, player_id) do
    with %{ref: ref} <- state.discard_timers[player_id], do: Process.cancel_timer(ref)
    timer = start_discard_timer(:expired, player_id, nil)
    %{state | discard_timers: Map.put(state.discard_timers, player_id, timer)}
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
  # The only human left at a table of bots, and anyone playing at a private
  # table, can pause the game (`pause/2`). While
  # `state.pause` is set, `ensure_timers/1` runs no clock and no bot, moves
  # are ignored, and the trick and score screens are held: a transition
  # that was waiting is cancelled and kept in `pause.held` (or kept there
  # when its message arrives), and sent again with its full delay on
  # `unpause/2`, so the player sees the table as they left it before it
  # moves on. Idle clocks keep the time they had left (`pause.clocks`).
  # Bots playing every seat does not end a paused game; `:pause_timeout`
  # does, also with nobody connected. A game pauses by itself when everyone's
  # page goes (`keep_empty_table/1`), and a private one when it comes to a
  # friend whose page is gone (`away_pause/2`).

  defp paused?(state), do: state.pause != nil

  # Whether `player_id` may pause and unpause the game now: they are the
  # only human still playing (a seat its player left for good is a bot's
  # from then on) or they play at a private table, where the people know
  # each other, and a hand is being played or scored.
  defp can_pause?(state, player_id) do
    state.phase in [:bidding, :discard, :playing, :scoring] and
      (alone?(state, player_id) or playing_at_private_table?(state, player_id))
  end

  defp playing_at_private_table?(state, player_id) do
    state.queue == "private" and player_id in human_seats(state) and
      not abandoned?(state, player_id)
  end

  # The only human still playing: every other seat is a bot's.
  defp alone?(state, player_id),
    do: Enum.reject(human_seats(state), &abandoned?(state, &1)) == [player_id]

  # A new deal for the only human at a table of bots, until they have bid.
  defp can_redeal?(state, player_id) do
    state.phase == :bidding and not paused?(state) and not Map.has_key?(state.bids, player_id) and
      alone?(state, player_id)
  end

  # Handing the seat to a bot to watch: the only human, in a hand, playing
  # it themselves.
  defp can_watch?(state, player_id) do
    state.phase in [:bidding, :discard, :playing, :scoring] and alone?(state, player_id) and
      not bot_controlled?(state, player_id)
  end

  @redeal_cooldown_ms 1_000

  defp redeal_cooling?(%{redealt_at: nil}), do: false
  defp redeal_cooling?(state), do: now_ms() - state.redealt_at < @redeal_cooldown_ms

  # The same dealer deals again: `setup_game/4` deals for the player after
  # the one it is given. Clocks and seats carry on as they were.
  defp redeal_hand(state) do
    {before, _} = Enum.split_while(state.player_ids, &(&1 != state.dealing_player_id))
    previous = List.last(before) || List.last(state.player_ids)

    state = state |> cancel_turn_timer() |> cancel_discard_timers()

    state
    |> Map.merge(setup_game(state.variant, state.player_ids, state.player_map, previous))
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

  # The clock of a player alone with bots ran out. No bot plays their cards:
  # the game pauses where it is, and they come back to a whole turn.
  defp idle_pause(state, player_id) do
    state
    |> pause_game(:idle)
    |> log("pause", %{
      p: GameEvents.seat(state, player_id),
      phase: Phase.label(state.phase),
      idle: true
    })
    |> reconcile_all_bot_controlled_timer()
  end

  # Empty tables
  #
  # Everyone's page has gone from a table in the middle of a hand: a phone
  # put down, a call taken. The game pauses there, so no bot plays
  # their cards, and goes on as soon as one of them is back
  # (`go_on_if_back/1`); `:pause_timeout` ends it. One a player paused
  # before leaving waits the same way, for their Resume.
  #
  # A waiting table is this process and little else, but anybody can start
  # games and leave them, so only so many wait at once:
  # `:max_waiting_tables` from the public queue and as many private ones, so
  # neither takes the other's places. With no place left the game ends after
  # `:unattended_timeout`. So does one that nobody has come to yet: it is
  # paused too, so the bots do not start without its player, but takes no
  # place.
  @default_max_waiting_tables 200

  defp keep_empty_table(state) do
    cond do
      not empty_table?(state) ->
        leave_waiting_place(state)

      not anyone_came?(state) ->
        pause_empty_table(state)

      state.waiting_place or waiting_place_free?(state) ->
        state |> take_waiting_place() |> pause_empty_table()

      true ->
        # Said once: from now on the game's last minute is running.
        if state.unattended_timer == nil,
          do: Logger.warning("Game #{state.game_name}: left empty, no place to wait")

        state
    end
  end

  defp empty_table?(state) do
    state.phase in [:bidding, :discard, :playing, :scoring] and
      MapSet.size(state.seen_players) > 0 and not anyone_here?(state)
  end

  # Bots are at the table from the deal on.
  defp anyone_came?(state),
    do: Enum.any?(human_seats(state), &MapSet.member?(state.seen_players, &1))

  # Tables that go empty in the same instant can each see the last place
  # free; a few over the cap do no harm.
  defp waiting_place_free?(state) do
    Registry.count_match(Website45sV3.WaitingTables, state.queue, :_) <
      Application.get_env(:website_45s_v3, :max_waiting_tables, @default_max_waiting_tables)
  end

  # The registry gives the place back by itself when the game ends.
  defp take_waiting_place(%{waiting_place: true} = state), do: state

  defp take_waiting_place(state) do
    {:ok, _} = Registry.register(Website45sV3.WaitingTables, state.queue, nil)
    %{state | waiting_place: true}
  end

  defp leave_waiting_place(%{waiting_place: false} = state), do: state

  defp leave_waiting_place(state) do
    Registry.unregister(Website45sV3.WaitingTables, state.queue)
    %{state | waiting_place: false}
  end

  defp pause_empty_table(%{pause: nil} = state) do
    state
    |> pause_game(:empty)
    |> log("pause", %{phase: Phase.label(state.phase), empty: true})
    |> reconcile_all_bot_controlled_timer()
  end

  defp pause_empty_table(state), do: state

  # Whoever is back has a whole turn: the clocks start over. `why` the game
  # goes on, for its log: "back", or "left" when the one it waited for gave
  # up the seat or never came to it.
  defp go_on_if_back(state, why \\ "back") do
    if back?(state) do
      state
      |> unpause_with_whole_turns()
      |> log("unpause", %{state.pause.by => true, why: why})
      |> reconcile_all_bot_controlled_timer()
    else
      state
    end
  end

  defp back?(%{pause: %{by: :empty}} = state), do: anyone_here?(state)

  defp back?(%{pause: %{by: :away}} = state),
    do: anyone_here?(state) and waited_for(state) == []

  defp back?(_state), do: false

  defp unpause_with_whole_turns(state),
    do: unpause_game(%{state | pause: %{state.pause | clocks: %{}}})

  # Friends who leave
  #
  # At a private table no bot plays for a friend whose page is gone: when
  # their turn runs out the game pauses. It goes on when they are back
  # (`go_on_if_back/1`), or when someone still at the table resumes it: a
  # bot then plays for everyone who is away (`excused`) until their page is
  # back. Only with somebody at the table: one with nobody waits as any
  # other does (see "Empty tables"). A friend who is at the table and lets
  # their turn run out still has a bot play for them.

  # The people whose page is gone and whom nobody has gone on without. Not
  # a newcomer on their way, nor a player the table started without.
  defp away(%{queue: "private"} = state) do
    Enum.filter(human_seats(state), fn id ->
      id not in state.active_players and not abandoned?(state, id) and
        not Enum.any?([state.excused, state.held, state.arriving], &MapSet.member?(&1, id))
    end)
  end

  defp away(_state), do: []

  # Those of them the hand cannot go on without.
  defp waited_for(state), do: Enum.filter(away(state), &to_move?(state, &1))

  defp to_move?(%{phase: :discard} = state, id), do: id not in state.received_discards_from

  defp to_move?(%{phase: phase} = state, id) when phase in [:bidding, :playing],
    do: id == state.current_player_id

  defp to_move?(_state, _id), do: false

  defp wait_for_friend?(state, id), do: anyone_here?(state) and id in waited_for(state)

  defp away_pause(state, player_id) do
    state
    |> pause_game(:away)
    |> log("pause", %{
      p: GameEvents.seat(state, player_id),
      phase: Phase.label(state.phase),
      away: true
    })
    |> reconcile_all_bot_controlled_timer()
  end

  # Resumed by someone at the table: bots play for everyone who is away.
  defp go_on_without(state) do
    state
    |> away()
    |> Enum.reduce(state, fn id, acc ->
      acc |> Map.update!(:excused, &MapSet.put(&1, id)) |> enable_auto_play(id, "away")
    end)
    |> unpause_with_whole_turns()
  end

  defp away_names(%{pause: %{by: :away}} = state),
    do: Enum.map(away(state), &state.player_map[&1])

  defp away_names(_state), do: []

  # Whether the game goes on as soon as `player_id`'s page is there.
  defp waits_for?(%{pause: %{by: :empty}}, _player_id), do: true

  defp waits_for?(%{pause: %{by: :away}} = state, player_id),
    do: waited_for(state) == [player_id]

  defp waits_for?(_state, _player_id), do: false

  defp pause_refusal(state, {action, player_id}) do
    cond do
      not can_pause?(state, player_id) -> :not_allowed
      action == :pause and paused?(state) -> :already_paused
      action == :unpause and not paused?(state) -> :not_paused
      true -> nil
    end
  end

  # `by` is `:player` (the Pause button), `:idle` (their clock ran out),
  # `:empty` (everyone left the table's page) or `:away` (a friend did).
  defp pause_game(state, by) do
    now = now_ms()
    limit = timing(:pause_timeout)
    token = make_ref()

    # Cancelled before it fired, or fired with its message still on the
    # way: either way it comes back once the game is unpaused.
    held = for {ref, message} <- state.transitions, Process.cancel_timer(ref), do: message

    pause = %{
      by: by,
      deadline: now + limit,
      timer: {Process.send_after(self(), {:pause_timeout, token}, limit), token},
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

  # A player resumes the game.
  defp resume_game(%{pause: %{by: :away}} = state), do: go_on_without(state)
  defp resume_game(state), do: unpause_game(state)

  defp unpause_to_watch(state, player_id),
    do: state |> unpause_game() |> log("unpause", %{p: GameEvents.seat(state, player_id)})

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
  # No delay (the deal in tests) puts the message straight in the mailbox,
  # ahead of anything sent after it.
  defp schedule_transition(state, message, delay \\ nil) do
    ref =
      case delay || transition_delay(message) do
        0 -> send(self(), message) && make_ref()
        ms -> Process.send_after(self(), message, ms)
      end

    %{state | transitions: [{ref, message} | state.transitions]}
  end

  defp transition_delay(:end_bidding), do: timing(:bid_display)
  defp transition_delay(:end_scoring), do: timing(:scoring_display)
  # Only after a pause: the deal is shown finished by then.
  defp transition_delay({:end_deal, _seat}), do: 0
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

  def handle_call({:bots_play, _away, _held} = message, _from, state),
    do: handle_as_call(message, state)

  # `rematch_id` (or `{:after, game_name}`) comes with a player leaving the
  # game before this one at the same table (see `leave/3`).
  def handle_call({:leave, player_id, rematch_id, moving}, _from, state)
      when is_nil(rematch_id) or rematch_id == state.rematch_id or
             rematch_id == {:after, state.follows} do
    state = if moving, do: await_move(state, player_id), else: state
    handle_as_call({:abandon_game, player_id}, state)
  end

  def handle_call({:leave, _player_id, _rematch_id, _moving}, _from, state),
    do: {:reply, :ok, state}

  def handle_call(:table_id, _from, state), do: {:reply, state.table_id, state}

  def handle_call({:take_seat, seat, {name, user_id}}, _from, state) do
    cond do
      not open_seat?(state, seat) ->
        {:reply, {:error, :seat_not_open}, state}

      seated?(state, user_id) or
          (ActiveGames.find_game(user_id) != nil and not abandoned?(state, user_id)) ->
        {:reply, {:error, :already_in_game}, state}

      adds_a_person?(state, seat, user_id) and Load.full?(1) ->
        {:reply, {:error, :server_full}, state}

      # The seat record is claimed in one step with the check that the
      # newcomer is in no other game: a queue or lobby dealing them in at
      # this moment cannot have them too.
      ActiveGames.claim(self(), state.game_name, [user_id]) != :ok ->
        {:reply, {:error, :already_in_game}, state}

      true ->
        {:reply, {:ok, state.game_name}, sit(state, seat, name, user_id)}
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
      variant: state.variant,
      playing: state.phase != :final_scoring,
      seats:
        for {id, seat} <- Enum.with_index(state.player_ids) do
          %{name: state.player_map[id], open: open_seat?(state, seat)}
        end
    }
  end

  # A seat at a private table that a newcomer can take: a bot's, one its
  # player left, or one whose player's page is not at the table (it dropped,
  # or never came to this game). Its player can take it back if it is still
  # open when they return.
  defp open_seat?(state, seat) when is_integer(seat) and seat >= 0 do
    id = Enum.at(state.player_ids, seat)

    id != nil and seats_open?(state) and not MapSet.member?(state.arriving, id) and
      (seat_bot?(state, id) or abandoned?(state, id) or dropped?(state, id) or
         no_show?(state, id))
  end

  defp open_seat?(_state, _seat), do: false

  defp no_show?(state, id),
    do: state.no_show_checked and not MapSet.member?(state.seen_players, id)

  defp dropped?(state, id),
    do: MapSet.member?(state.seen_players, id) and id not in state.active_players

  # A newcomer whose page never came: their seat opens again, and the bot
  # in it plays on.
  defp not_arrived(state, id) do
    %{
      state
      | arriving: MapSet.delete(state.arriving, id),
        excused: MapSet.put(state.excused, id)
    }
  end

  # Playing a seat here, as opposed to having left it.
  defp seated?(state, user_id),
    do: user_id in human_seats(state) and not abandoned?(state, user_id)

  # Whether `user_id` taking `seat` puts one more person in a game, which
  # the server has to have room for (`Load.full?/1`). Not when the seat is that of a player whose page is
  # gone: they are counted until the newcomer takes their place.
  defp adds_a_person?(state, seat, user_id) do
    abandoned?(state, user_id) or
      ActiveGames.find_game(Enum.at(state.player_ids, seat)) != state.game_name
  end

  # A newcomer from the table's link takes `seat` now, in the middle of a
  # hand if need be: its cards, its turn, its place in the next game. A
  # bot plays it until their page has connected. A player who left the
  # table takes their own seat back. New partners start the Games tally over.
  defp sit(state, seat, name, user_id) do
    {seat, old_id} =
      if abandoned?(state, user_id),
        do: {GameEvents.seat(state, user_id), user_id},
        else: {seat, Enum.at(state.player_ids, seat)}

    state = state |> cancel_turn_timer() |> cancel_discard_timers()
    # The log's list of players is made when the game ends: without this,
    # what the seat's last player did would read as the newcomer's.
    last = [
      old_id: old_id,
      old_name: Map.get(state.player_map, old_id),
      old_bot: seat_bot?(state, old_id)
    ]

    state =
      if old_id == user_id do
        Map.update!(state, :abandoned_players, &MapSet.delete(&1, user_id))
      else
        others = for {id, other} <- state.player_map, id != old_id, do: {other, id}
        name = Matchmaking.assign_display_name(name, others)
        unless seat_bot?(state, old_id), do: ActiveGames.remove_player(old_id, state.game_name)

        state
        |> replace_player(old_id, user_id)
        |> Map.update!(:player_map, &Map.put(&1, user_id, name))
        |> Map.update!(:seat_bots, &MapSet.delete(&1, user_id))
        |> Map.update!(:abandoned_players, &MapSet.delete(&1, user_id))
        |> Map.update!(:active_players, &List.delete(&1, user_id))
        |> Map.update!(:seen_players, &MapSet.delete(&1, user_id))
        |> Map.update!(:excused, &MapSet.delete(&1, user_id))
        |> Map.put(:tally, Variant.for_teams(state.variant, 0))
      end

    state =
      state
      |> Map.update!(:moving, &Map.drop(&1, [user_id, old_id]))
      # The seat starts over: what its last player had asked for, or was
      # owed, is not the newcomer's.
      |> Map.update!(:held, &MapSet.delete(&1, user_id))
      |> Map.update!(:watching, &MapSet.delete(&1, user_id))
      |> Map.update!(:ready, &MapSet.delete(&1, user_id))
      |> await_arrival(user_id)
      |> then(&log(&1, "sit", sit_log(&1, seat, user_id, last)))
      |> reconcile_all_bot_controlled_timer()
      |> ensure_timers()
      |> reconcile_unattended_timer()

    broadcast_state(state)
    announce_table(state)
  end

  defp sit_log(state, seat, user_id, last) do
    attrs = %{p: seat, id: user_id, name: Map.get(state.player_map, user_id)}
    if last[:old_id] == user_id, do: attrs, else: Map.merge(attrs, Map.new(last))
  end

  # A player whose page never left the table (another table refused them and
  # they are back) has nothing to wait for, and plays on.
  defp await_arrival(state, user_id) do
    if user_id in state.active_players do
      Map.update!(state, :auto_play_players, &MapSet.delete(&1, user_id))
    else
      Process.send_after(self(), {:arrival_check, user_id}, timing(:no_show_check))

      state
      |> Map.update!(:arriving, &MapSet.put(&1, user_id))
      |> Map.update!(:auto_play_players, &MapSet.put(&1, user_id))
    end
  end

  # Every mention of a seat's player id in the game, its hand, bids,
  # tricks, turn and timers' bookkeeping included, now names `new`.
  defp replace_player(state, old, new),
    do: struct!(State, swap_id(Map.from_struct(state), old, new))

  defp swap_id(id, old, new) when id == old, do: new
  defp swap_id(%MapSet{} = set, old, new), do: MapSet.new(set, &swap_id(&1, old, new))
  defp swap_id(%_{} = struct, _old, _new), do: struct

  defp swap_id(map, old, new) when is_map(map),
    do: Map.new(map, fn {k, v} -> {swap_id(k, old, new), swap_id(v, old, new)} end)

  defp swap_id(list, old, new) when is_list(list), do: Enum.map(list, &swap_id(&1, old, new))

  defp swap_id(tuple, old, new) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> swap_id(old, new) |> List.to_tuple()

  defp swap_id(other, _old, _new), do: other

  defp announce_table(%{table_id: nil} = state), do: state

  defp announce_table(state) do
    Phoenix.PubSub.broadcast(Website45sV3.PubSub, table_topic(state.table_id), :table_changed)
    state
  end

  # The next game's seats in order while the table waits for it, each
  # `%{seat:, name:, you:, bot:}`: `seat` is the seat it is in this game,
  # `name` who plays it now (or the bot that will).
  defp next_seats(state, player_id) do
    if awaiting_next_game?(state) do
      occupants = next_occupants(state)
      tapped? = MapSet.size(state.ready) > 0

      for seat <- state.next_order do
        id = Enum.at(state.player_ids, seat)
        next = next_seat(state, id, Enum.at(occupants, seat))

        # A bot is ready from the first tap on: the seats left without a
        # mark are the ones the table is waiting for.
        Map.merge(next, %{
          seat: seat,
          you: id == player_id,
          ready: MapSet.member?(state.ready, id) or (next.bot and tapped?),
          away: seated?(state, id) and id not in state.active_players
        })
      end
    end
  end

  defp next_seat(_state, _id, {:bot, name}), do: %{name: name, bot: true}

  defp next_seat(state, id, {:stays, {name, _id}}),
    do: %{name: name, bot: seat_bot?(state, id)}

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
        |> log("end", %{r: end_reason_label(state, termination_reason)})
        |> GameEvents.finalize(termination_reason)
        |> Map.put(:player_usernames, player_usernames)

      save_game_log(GameLog.changeset(%GameLog{}, attrs), state.game_name)
    end

    log_game_end(state, termination_reason)
    :ok
  end

  # This runs as the game process stops, so a database that does not answer
  # must not raise here: the log is tried again, twice, and a game whose log
  # still cannot be saved ends like any other. The waits fit inside the 5 s
  # a supervisor gives a stopping game.
  @game_log_retry_ms [250, 1_000]

  defp save_game_log(changeset, game_name, waits \\ @game_log_retry_ms) do
    Repo.insert(changeset)
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Exqlite.Error] ->
      case waits do
        [wait | rest] ->
          Process.sleep(wait)
          save_game_log(changeset, game_name, rest)

        [] ->
          Logger.error("Game #{game_name}: log not saved: #{Exception.message(error)}")
          :error
      end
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
        "#{hands_scored(state)} hand(s), #{div(GameEvents.elapsed_ms(state), 1000)}s, " <>
        "#{humans} human(s)#{no_shows}, reason=#{end_reason(state, termination_reason)}"
    )
  end

  # Seats of humans who have not connected to the table yet and have
  # not deliberately left it.
  defp no_show_seats(state) do
    for {id, seat} <- Enum.with_index(state.player_ids),
        not seat_bot?(state, id),
        not MapSet.member?(state.seen_players, id),
        not abandoned?(state, id),
        do: seat
  end

  # Why the game stopped, for its log. `GameEvents.ended/2` tells only
  # finished, abandoned and crashed games apart.
  defp end_reason_label(state, :normal), do: end_reason(state, :normal)
  defp end_reason_label(_state, {:error, reason}), do: "crash: " <> inspect(reason)

  # A deploy or restart stops the process from outside, which leaves no
  # `end_reason`; everyone gone from a table that does not wait is "deserted".
  defp end_reason(_state, {:error, _reason}), do: "crash"
  defp end_reason(state, :normal), do: Map.get(state, :end_reason, "shutdown")

  defp stop_game(state, why), do: {:stop, :normal, Map.put(state, :end_reason, why)}

  ## Event log (see GameEvents)

  # The changes in who is playing a running game, one line each as they
  # happen: its event log is written only when the game ends.
  @live_events ~w(pause unpause abandon idle watch resume sit)

  defp log(state, type, attrs) do
    if type in @live_events, do: log_live(state, type, attrs)
    GameEvents.log(state, type, attrs)
  end

  defp log_live(state, type, attrs) do
    fields = [
      event: type,
      reason: if(type in ["pause", "unpause"], do: pause_reason(attrs)),
      seat: attrs[:p],
      phase: attrs[:phase]
    ]

    Logger.info("Game #{state.game_name}: #{key_values(fields)}")
  end

  defp pause_reason(attrs) do
    Enum.find(~w(empty away idle)a, "player", &(attrs[&1] == true)) |> to_string()
  end

  # `key=value ...`, leaving out what is nil.
  defp key_values(fields) do
    fields
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map_join(" ", fn {key, value} ->
      value = to_string(value)
      "#{key}=#{if String.contains?(value, " "), do: inspect(value), else: value}"
    end)
  end

  defp log_deal(state) do
    log(state, "deal", %{
      hand: hands_scored(state) + 1,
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
    Logger.error(
      "Game #{state.game_name}: GameController crashed with reason: #{inspect(reason)}"
    )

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
          do: stop_game(new_state, "deserted"),
          else:
            {:noreply,
             new_state |> keep_empty_table() |> ensure_timers() |> reconcile_unattended_timer()}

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

    # Their seats can be taken from now on (`open_seat?/2`).
    {:noreply, announce_table(%{state | no_show_checked: true})}
  end

  # A newcomer whose page has not come by now: their seat opens again. The
  # table may be paused for the friend who had it: there is nobody left to
  # wait for.
  defp handle_message({:arrival_check, id}, state) do
    if MapSet.member?(state.arriving, id) do
      new_state = state |> not_arrived(id) |> go_on_if_back("left")
      if new_state.pause != state.pause, do: broadcast_state(new_state)
      {:noreply, announce_table(new_state)}
    else
      {:noreply, state}
    end
  end

  # The player who left for another table has not come back: the game no
  # longer waits for them, and ends if nobody else is at it
  # (`deserted?/1`). A ref that is not the mark's is an earlier move's.
  defp handle_message({:move_over, id, ref}, state) do
    case state.moving do
      %{^id => ^ref} -> {:noreply, %{state | moving: Map.delete(state.moving, id)}}
      _ -> {:noreply, state}
    end
  end

  defp handle_message(:terminate_game, state), do: stop_game(state, "lifetime")

  defp handle_message(
         {:all_bot_controlled_timeout, token},
         %{all_bot_controlled_timer_ref: {_ref, token}} = state
       ) do
    if left_to_bots?(state) do
      stop_game(state, "left_to_bots")
    else
      {:noreply, %{state | all_bot_controlled_timer_ref: nil}}
    end
  end

  defp handle_message({:all_bot_controlled_timeout, _stale_token}, state), do: {:noreply, state}

  defp handle_message({:unattended_timeout, token}, %{unattended_timer: {_ref, token}} = state),
    do: stop_game(state, "unattended")

  defp handle_message({:unattended_timeout, _stale_token}, state), do: {:noreply, state}

  defp handle_message(
         {:idle_timeout, player_id, phase},
         %{current_player_id: player_id, phase: phase} = state
       ) do
    state = clear_fired_turn_timer(state, player_id, :idle)

    new_state =
      cond do
        alone?(state, player_id) ->
          idle_pause(state, player_id)

        wait_for_friend?(state, player_id) ->
          away_pause(state, player_id)

        true ->
          state
          |> enable_auto_play(player_id, "idle")
          |> cancel_turn_timer()
          |> then(&%{&1 | turn_timer: start_turn_timer(:expired, player_id, phase, nil)})
      end

    broadcast_state(new_state)
    {:noreply, new_state}
  end

  defp handle_message({:idle_timeout, _player_id, _phase}, state), do: {:noreply, state}

  defp handle_message({:discard_idle_timeout, player_id}, %{phase: :discard} = state) do
    cleared = clear_fired_discard_timer(state, player_id, :idle)

    new_state =
      cond do
        # Its seat was taken since (`sit/4`).
        player_id not in cleared.player_ids -> cleared
        player_id in cleared.received_discards_from -> cleared
        alone?(cleared, player_id) -> idle_pause(cleared, player_id)
        wait_for_friend?(cleared, player_id) -> away_pause(cleared, player_id)
        true -> cleared |> enable_auto_play(player_id, "idle") |> expire_discard_clock(player_id)
      end

    if new_state.auto_play_players != state.auto_play_players or paused?(new_state),
      do: broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp handle_message({:discard_idle_timeout, _player_id}, state), do: {:noreply, state}

  # A bot had taken over from a friend who then left: the game waits for
  # them now, as it would have had they left first.
  defp handle_message({:bot_execute, player_id, phase} = message, %{phase: phase} = state)
       when phase in [:bidding, :discard, :playing] do
    if wait_for_friend?(state, player_id) do
      new_state = away_pause(state, player_id)
      broadcast_state(new_state)
      {:noreply, new_state}
    else
      bot_execute(message, state)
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

    state = %{
      state
      | seen_players: MapSet.union(seen_before, MapSet.new(joined_players)),
        arriving: MapSet.difference(state.arriving, MapSet.new(joined_players)),
        excused: MapSet.difference(state.excused, MapSet.new(joined_players))
    }

    new_state =
      joined_players
      |> Enum.reduce(%{state | active_players: updated_active_players}, fn player, acc ->
        # Abandoned seats stay bot-controlled even if the player somehow
        # shows up in presence again. A player watching the bots
        # (`watch/2`): a reload or reconnect leaves the bot playing, and
        # only Resume playing takes the seat back. A player the table
        # started without (`held`) likewise: only their tap does.
        if abandoned?(acc, player) or MapSet.member?(acc.watching, player) or
             MapSet.member?(acc.held, player),
           do: acc,
           else: disable_auto_play(acc, player)
      end)
      |> go_on_if_back()

    show_presence_change(state, new_state, joined_players)

    # A seat opens when its player's page drops, and stops being open
    # once it is back (`open_seat?/2`).
    if joined_players != [] or left_players != [], do: announce_table(new_state)

    after_presence_change(new_state, left_players ++ joined_players)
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
        |> go_on_if_back("left")

      # The other players see the bot in the seat (`bot_ids`) right away,
      # and a waiting table's players see it in the seat for the next game.
      broadcast_state(new_state)
      new_state = announce_table(new_state)

      # The others may have been waiting only for this player to tap Next game.
      cond do
        not awaiting_next_game?(new_state) -> {:noreply, new_state}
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
  # their page is back, and the ones it was started without (`held`),
  # whose seats a bot plays until they tap.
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

    Logger.metadata(lobby: lobby, code: if(TableCode.valid?(table[:id]), do: table[:id]))

    # The link now opens this game (see `table_game/1`).
    if state.table_id do
      Registry.register(Website45sV3.Registry, {:table, state.table_id}, [])
      announce_table(state)
    end

    handle_message({:bots_play, Map.get(table, :away, []), Map.get(table, :held, [])}, state)
  end

  defp handle_message({:bots_play, away, held}, state) do
    away = Enum.filter(away, &(&1 in human_seats(state)))
    held = Enum.filter(held, &(&1 in human_seats(state)))
    state = %{state | held: MapSet.new(held), excused: MapSet.new(away)}
    {:noreply, Enum.reduce(Enum.uniq(away ++ held), state, &enable_auto_play(&2, &1, "held"))}
  end

  # A player at a finished game taps Next game (Play again at a public one).
  # The next game starts once everyone at the table has (`everyone_ready?/1`):
  # the seats in the order its players chose (`:swap_seat`), a bot in the
  # seat of anyone who left, and in a bot's seat the player who claimed it.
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

  # A ready player starts the next game without the players who have not
  # tapped: they keep their seats, a bot playing each until its player
  # joins (`held`). Their pages stay on the final scores, which offer the
  # game in progress (`Matchmaking.start_game/2`).
  defp handle_message({:start_now, player_id}, state) do
    if can_start?(state, player_id),
      do: start_next_game(state, not_ready(state)),
      else: {:noreply, state}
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

    if can_swap?(state, player_id) and position in Variant.seats(state.variant) and
         position != from do
      order =
        state.next_order
        |> List.replace_at(from, Enum.at(state.next_order, position))
        |> List.replace_at(position, seat)

      reorder(state, player_id, order, position: position)
    else
      {:noreply, state}
    end
  end

  # The same for any two teams of three, the player's own or not.
  defp handle_message({:swap_partners, player_id, teams}, state) do
    with true <- can_swap?(state, player_id),
         places = state.next_order |> Enum.with_index() |> Map.new(),
         new_places when new_places != places <- Partners.next(places, state.variant, teams) do
      {a, b} = teams
      order = new_places |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
      reorder(state, player_id, order, teams: "#{a}-#{b}")
    else
      _ -> {:noreply, state}
    end
  end

  # The slot is being replaced: a waiting table can no longer start a game
  # here, so its players get the usual minute to move on.
  defp handle_message(:slot_draining, %{phase: :final_scoring} = state) do
    broadcast_state(state)
    announce_table(state)
    {:noreply, schedule_termination_timer(state, timing(:final_scoring_timeout))}
  end

  defp handle_message(:slot_draining, state), do: {:noreply, announce_table(state)}

  # The first tap of a player who is back: it takes their seat from the
  # bot, or starts a game again that paused when their clock ran out.
  defp handle_message({:resume_control, player_id}, %{pause: %{by: :idle}} = state),
    do: handle_message({:unpause, player_id}, state)

  defp handle_message({:resume_control, player_id}, state) do
    if auto_playing?(state, player_id) and not abandoned?(state, player_id) do
      new_state = disable_auto_play(state, player_id)
      broadcast_state(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  defp handle_message({:rename, name, new_name}, state) do
    case for({id, ^name} <- state.player_map, do: id) do
      [] ->
        {:noreply, state}

      ids ->
        new_state =
          Map.update!(state, :player_map, fn map ->
            Enum.reduce(ids, map, &Map.put(&2, &1, new_name))
          end)

        broadcast_state(new_state)
        {:noreply, new_state}
    end
  end

  defp handle_message({:watch, player_id}, state) do
    if can_watch?(state, player_id) do
      Phoenix.PubSub.broadcast(Website45sV3.PubSub, "user:#{player_id}", :auto_playing)

      new_state =
        state
        |> Map.update!(:auto_play_players, &MapSet.put(&1, player_id))
        |> Map.update!(:watching, &MapSet.put(&1, player_id))
        |> then(&if(paused?(&1), do: unpause_to_watch(&1, player_id), else: &1))
        |> log("watch", %{p: GameEvents.seat(state, player_id), phase: Phase.label(state.phase)})
        |> reconcile_all_bot_controlled_timer()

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
        |> pause_game(:player)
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
        |> disable_auto_play(player_id)
        |> resume_game()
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
          hand: hands_scored(state) + 1,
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
    do: stop_game(state, "pause_ran_out")

  defp handle_message({:pause_timeout, _stale_token}, state), do: {:noreply, state}

  defp handle_message(_msg, state), do: {:noreply, state}

  # A page fetches its first view before the game knows it is there, so a
  # move made in between was not sent to it. Everyone sees a seat change
  # hands, and a paused game go on or who it still waits for.
  defp show_presence_change(old, new, joined_players) do
    if new.auto_play_players != old.auto_play_players or match?(%{by: :away}, old.pause),
      do: broadcast_state(new),
      else: Enum.each(joined_players, &send_view(new, &1))
  end

  defp bot_execute({:bot_execute, player_id, :bidding}, %{phase: :bidding} = state) do
    {state, bot_move?} = take_bot_turn(state, player_id)

    if bot_move? and state.current_player_id == player_id do
      {bid, suit} = BotPlayer.pick_bid(state, player_id)
      maybe_player_bid(player_id, Integer.to_string(bid), suit, state, true)
    else
      {:noreply, state}
    end
  end

  defp bot_execute({:bot_execute, player_id, :discard}, %{phase: :discard} = state) do
    expired? = match?(%{kind: :expired}, state.discard_timers[player_id])

    state =
      state
      |> clear_fired_discard_timer(player_id, :bot)
      |> clear_fired_discard_timer(player_id, :expired)

    if (expired? or bot_controlled?(state, player_id)) and
         player_id not in state.received_discards_from do
      cards = BotPlayer.pick_discard(state, player_id, state.variant.min_keep)
      maybe_confirm_discard(player_id, cards, state, true)
    else
      {:noreply, state}
    end
  end

  defp bot_execute({:bot_execute, player_id, :playing}, %{phase: :playing} = state) do
    {state, bot_move?} = take_bot_turn(state, player_id)

    if bot_move? and state.current_player_id == player_id do
      card = BotPlayer.pick_card(state, player_id)
      maybe_play_card(player_id, card, state, true)
    else
      {:noreply, state}
    end
  end

  defp transition(:end_bidding, %{phase: :bidding, current_player_id: nil} = state) do
    new_state = start_discard(state)
    broadcast_state(new_state)
    {:noreply, new_state}
  end

  defp transition(:end_bidding, state), do: {:noreply, state}

  defp transition({:transition_to_end_bid, seat}, %{phase: :playing} = state) do
    new_state = %{
      state
      | current_player_id: Enum.at(state.player_ids, seat),
        played_cards: [],
        suit_led: nil
    }

    broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp transition({:transition_to_end_bid, _seat}, state), do: {:noreply, state}

  # The last card of the deal has landed: the bidder leads.
  defp transition({:end_deal, seat}, %{phase: :playing, deal: %{}} = state) do
    new_state = %{state | current_player_id: Enum.at(state.player_ids, seat), deal: nil}
    broadcast_state(new_state)
    {:noreply, new_state}
  end

  defp transition({:end_deal, _seat}, state), do: {:noreply, state}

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

    {:noreply,
     new_state
     |> schedule_termination_timer(final_scoring_wait(new_state))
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
      |> Map.merge(
        setup_game(state.variant, state.player_ids, state.player_map, state.dealing_player_id)
      )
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

  defp start_next_game(state, held \\ []) do
    occupants = next_occupants(state)
    players = next_game_players(state, occupants)

    away =
      for {_name, id} <- players,
          not String.starts_with?(id, "bot_"),
          id not in state.active_players,
          do: id

    release_link(state)

    Logger.info(
      "Game #{state.game_name}: " <>
        key_values(
          event: "next_game",
          queue: state.queue,
          ready: MapSet.size(state.ready),
          held: length(held),
          away: length(away)
        )
    )

    case Matchmaking.start_game(players,
           variant: state.variant.id,
           rematch_id: state.rematch_id,
           queue: state.queue,
           lobby: state.lobby,
           table: %{
             id: state.table_id,
             tally: next_tally(state, occupants),
             away: away,
             held: held
           },
           replacing: state.game_name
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

        stop_game(%{state | continued: true}, "next_game")

      {:error, reason} ->
        Logger.info(
          "Game #{state.game_name}: " <>
            key_values(event: "next_game_failed", reason: inspect(reason))
        )

        retake_link(state)

        # A next game that started and was then stopped took its players'
        # seat records with it: the ones still seated here get theirs back.
        # Not one seated in another game since.
        here =
          for {_name, id} <- players,
              seated?(state, id),
              ActiveGames.find_game(id) in [nil, state.game_name],
              do: id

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

  # The `{name, id}` seats of the next game, in the order its players
  # chose (`next_order`).
  defp next_game_players(state, occupants) do
    for seat <- state.next_order do
      case Enum.at(occupants, seat) do
        {:bot, name} -> {name, "bot_" <> Ecto.UUID.generate()}
        {:stays, player} -> player
      end
    end
  end

  # Who plays each of this game's seats in the next one: `{:stays, {name,
  # id}}` its player, or `{:bot, name}` a new bot for a player who left the
  # table or is seated in another game by now, or who closed a public game:
  # strangers do not wait for each other. A new bot follows its seat wherever
  # the next game's order puts it.
  defp next_occupants(state) do
    taken = Map.values(state.player_map)

    {occupants, _names} =
      Enum.map_reduce(state.player_ids, taken, fn id, names ->
        if abandoned?(state, id) or closed_public_game?(state, id) or
             ActiveGames.find_game(id) not in [nil, state.game_name] do
          name = Enum.find_value(Stream.iterate(1, &(&1 + 1)), &unused_bot_name(&1, names))
          {{:bot, name}, [name | names]}
        else
          {{:stays, {state.player_map[id], id}}, names}
        end
      end)

    occupants
  end

  defp closed_public_game?(state, id),
    do: state.queue != "private" and id in human_seats(state) and id not in state.active_players

  defp can_swap?(state, player_id) do
    awaiting_next_game?(state) and table_open?(state) and seated?(state, player_id) and
      Variant.partners?(state.variant)
  end

  # The next game's seats as `player_id` changed them. Taps on Next game
  # stand: a change of partners takes none back.
  defp reorder(state, player_id, order, details) do
    count = if state.partners_changed, do: state.partners_changed.n + 1, else: 1
    seat = Enum.find_index(state.player_ids, &(&1 == player_id))

    Logger.info(
      "Game #{state.game_name}: " <>
        key_values([event: "seat_swap", seat: seat] ++ details ++ [n: count])
    )

    new_state = %{
      state
      | next_order: order,
        partners_changed: %{
          by: player_id,
          name: state.player_map[player_id],
          at: now_ms(),
          n: count
        }
    }

    broadcast_state(new_state)
    {:noreply, new_state}
  end

  # The Games tally belongs to the players of a side: it goes with a pair
  # that trades sides, and starts over once the partners change, a newcomer
  # or a new bot included.
  defp next_tally(%{next_order: order, tally: tally, variant: variant}, occupants) do
    before =
      Map.new(variant |> Variant.seats() |> by_team(variant), fn {t, seats} -> {seats, t} end)

    after_swaps = by_team(order, variant)

    if Enum.all?(occupants, &match?({:stays, _}, &1)) and
         Enum.all?(after_swaps, fn {_team, seats} -> is_map_key(before, seats) end),
       do: Map.new(after_swaps, fn {team, seats} -> {team, tally[before[seats]]} end),
       else: Variant.for_teams(variant, 0)
  end

  # The seats of each team when they sit in this order.
  defp by_team(order, variant) do
    order
    |> Enum.with_index()
    |> Enum.group_by(
      fn {_seat, position} -> Variant.team(variant.sides, position) end,
      fn {seat, _position} -> seat end
    )
    |> Map.new(fn {team, seats} -> {team, Enum.sort(seats)} end)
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

  defp maybe_complete_trick(%{played_cards: played, player_ids: ids} = state)
       when length(played) < length(ids),
       do: state

  defp maybe_complete_trick(state) do
    winner = Rules.trick_winner(state.played_cards, state.suit_led, state.trump)
    tricks_won = [winner | state.trick_winning_cards]
    trick_number = length(tricks_won)

    # The winner leads the next trick once everyone has seen this one. After
    # the fifth trick the hand is scored instead, so no lead follows.
    state =
      if trick_number < 5,
        do:
          schedule_transition(
            state,
            {:transition_to_end_bid, GameEvents.seat(state, winner.player_id)}
          ),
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
    team = team_for(state, player_id)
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

    with {:ok, bid_value, bid_suit} <- Rules.parse_bid(bid, suit),
         true <- Rules.valid_bid?(bid_value, bid_suit, highest_bid, state.bagged) do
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
      |> maybe_hold_bids()

    broadcast_state(new_state)

    {:noreply, new_state}
  end

  defp record_bid(state, player_id, bid, suit) do
    name = state.player_map[player_id]

    {action, winning_bid} =
      if bid == 0,
        do: {"#{name} passed", state.winning_bid},
        else: {"#{name} bid #{bid}", {bid, player_id, suit}}

    %{
      state
      | actions: state.actions ++ [action],
        winning_bid: winning_bid,
        bids: Map.put(state.bids, player_id, {bid, suit}),
        bids_placed: state.bids_placed + 1,
        current_player_id: next_player(state.player_ids, player_id)
    }
  end

  # When everyone else has passed the dealer is bagged: they must bid.
  defp maybe_bag_dealer(%{bids_placed: placed, player_ids: ids, winning_bid: {0, _, _}} = state)
       when placed == length(ids) - 1,
       do: %{state | bagged: true}

  defp maybe_bag_dealer(state), do: state

  # Once everyone has bid, the bids stay on the table a moment, nobody's
  # turn, so the last one is seen before the keep.
  defp maybe_hold_bids(%{bids_placed: placed, player_ids: ids} = state)
       when placed == length(ids),
       do: schedule_transition(%{state | current_player_id: nil}, :end_bidding)

  defp maybe_hold_bids(state), do: state

  # Then the winner takes the kitty and names trump.
  defp start_discard(state) do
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

  ## Discarding

  # One discard a seat: a player's Confirm can cross with their bot's.
  defp maybe_confirm_discard(player, selected_cards, %{phase: :discard} = state, from_bot) do
    hand = Map.get(state.hands, player, [])

    with false <- player in state.received_discards_from,
         {:ok, kept_cards} <-
           Rules.validate_discard(selected_cards, hand, state.variant.min_keep) do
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

  # Once everyone has discarded, hands are refilled and the bidder leads,
  # once the table has shown the deal (`Website45sV3.Game.Deal`): until
  # then nobody is on turn.
  defp maybe_start_playing(state) do
    if length(state.received_discards_from) == length(state.player_ids) do
      order = from_dealers_left(state)
      {hands, deck} = deal_additional_cards(state, order)
      {_bid, winning_bid_player_id, _suit} = state.winning_bid
      plan = Deal.plan(order, state.kept)
      dealt = Map.new(order, &{&1, hands[&1] -- Map.get(state.hands, &1, [])})

      state = %{
        state
        | phase: :playing,
          received_discards_from: [],
          hands: hands,
          deck: deck,
          actions: [],
          current_player_id: nil,
          deal: Map.merge(plan, %{started_at: now_ms(), dealt: dealt})
      }

      state
      |> schedule_transition(
        {:end_deal, GameEvents.seat(state, winning_bid_player_id)},
        deal_delay(plan)
      )
      |> log("play_start", %{hands: GameEvents.hands(state)})
    else
      state
    end
  end

  defp deal_delay(plan) do
    case timing(:deal_display) do
      :planned -> plan.total
      ms -> ms
    end
  end

  # The deal as a page draws it: each throw, the time since it began and
  # the cards it gives this seat with when each is thrown. A paused
  # game shows it finished.
  defp deal_view(%{deal: %{} = deal} = state, player_id) do
    elapsed = if paused?(state), do: deal.total, else: now_ms() - deal.started_at

    %{
      throws: deal.throws,
      total: deal.total,
      elapsed: max(elapsed, 0),
      flight: Deal.flight(),
      dealt: Enum.zip(Map.get(deal.dealt, player_id, []), throw_times(deal, player_id))
    }
  end

  defp deal_view(_state, _player_id), do: nil

  defp throw_times(deal, player_id), do: for(%{to: ^player_id, at: at} <- deal.throws, do: at)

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
      |> log("score", score_log(state, result))

    %{
      state
      | current_player_id: nil,
        team_scores: result.team_scores,
        # round_scores keeps the hand's final points, the high trump's 5
        # included, for the results; the next deal zeroes them.
        history:
          Map.new(state.history, fn {team, entries} ->
            entry = FinishedGame.history_entry(result.team_scores[team], result.changes[team])
            {team, entries ++ [entry]}
          end),
        winning_team: result.winning_team,
        tally: count_win(state.tally, result.winning_team),
        actions: game_over_actions(state, result.winning_team)
    }
  end

  # Each team's change and total: `d1` and `t1` for team 1, and so on.
  defp score_log(state, result) do
    state.variant
    |> Variant.teams()
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {team, n} ->
      [{"d#{n}", result.changes[team]}, {"t#{n}", result.team_scores[team]}]
    end)
    |> Map.new()
    |> Map.merge(%{"hand" => hands_scored(state) + 1, "win" => result.winning_team})
  end

  defp count_win(tally, nil), do: tally
  defp count_win(tally, winning_team), do: Map.update!(tally, winning_team, &(&1 + 1))

  defp game_over_actions(_state, nil), do: []

  defp game_over_actions(state, winning_team) do
    names =
      state.player_ids
      |> Enum.filter(&(team_for(state, &1) == winning_team))
      |> Enum.map_join(", ", &state.player_map[&1])

    ["#{names} won the game!"]
  end
end
