defmodule Website45sV3Web.GameLive do
  @moduledoc """
  The table view of a running 45s game for one seated player.

  The view only ever holds the per-seat state built by
  `GameController.player_view/2` (own hand, card counts, shared table);
  every action is forwarded to the game process, which validates it.

  A game from the public queue closes a minute after it is over (a few
  minutes when there was more than one person in it). Its final scores stay
  on the page (`closed`), and its players who open its address again get
  them from the saved log (`Website45sV3.Game.FinishedGame`). Play again
  starts another game with the same people and bots: from the game itself
  while it is open, and after that, for a player who was alone with bots,
  from `/play?start=again`.
  """
  use Website45sV3Web, :live_view

  alias Phoenix.LiveView.JS
  alias Website45sV3.Analytics
  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.Card
  alias Website45sV3.Game.FinishedGame
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.Phase
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueHolders
  alias Website45sV3.Game.Rules
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Game.Variant
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Slot
  alias Website45sV3.Turnstile
  alias Website45sV3Web.EventRate
  alias Website45sV3Web.Presence
  alias Website45sV3Web.QueueLive
  alias Website45sV3Web.SiteTracking
  alias Website45sV3Web.TableHelp
  alias Website45sV3Web.TableLink

  require Logger

  @bid_values Rules.bid_values()
  @suit_symbols [
    {"hearts", "♥", "red"},
    {"diamonds", "♦", "red"},
    {"clubs", "♣", "black"},
    {"spades", "♠", "black"}
  ]
  @symbols %{hearts: "♥", diamonds: "♦", clubs: "♣", spades: "♠"}
  # A card's rank where room is short (the high card in the top bar).
  @rank_letters %{1 => "A", 11 => "J", 12 => "Q", 13 => "K"}
  # Longer than the gap in a double tap, shorter than anyone takes to pause
  # and then mean to resume.
  @double_tap_ms 300

  # Hands are shown trump first, then the other suits alternating colour.
  @suit_display_order %{
    nil => [:hearts, :clubs, :diamonds, :spades],
    hearts: [:hearts, :clubs, :diamonds, :spades],
    diamonds: [:diamonds, :clubs, :hearts, :spades],
    clubs: [:clubs, :hearts, :spades, :diamonds],
    spades: [:spades, :hearts, :clubs, :diamonds]
  }

  @impl true
  def mount(%{"id" => game_id} = params, session, socket) do
    user_id =
      session["user_id"] ||
        raise "User ID not found in session and no current user assigned."

    # The page's log lines say whose table it is (short ids, as site events
    # and the game's own lines have them).
    Logger.metadata(game: game_id, player: QueueHolders.short_id(user_id))

    with [{game_pid, _}] <- Registry.lookup(Website45sV3.Registry, game_id),
         {:ok, game_state} <- fetch_view(game_pid, game_id, user_id, socket) do
      SiteTracking.track(socket, "game_view", %{game_name: game_id})
      socket = socket |> EventRate.attach() |> assign(tutorial_asked: params["tutorial"] == "1")
      {:ok, seat(socket, game_id, user_id, game_state)}
    else
      # Not seated (or abandoned), or the game is gone: back to the lobby,
      # unless their table has moved on to its next game without this page.
      # A private table's own link shows its open seats instead: someone
      # may have taken theirs while their page was away. A table that has
      # closed opens again from its link (`TableCodes`). Any other game that
      # was played to the end shows its final scores.
      _ ->
        case {ActiveGames.find_game(user_id), table_link(game_id)} do
          {game, _table_id} when is_binary(game) and game != game_id ->
            {:ok, redirect(socket, to: ~p"/game/#{game}")}

          {_game, table_id} when is_binary(table_id) ->
            {:ok, redirect(socket, to: TableLink.path(table_id))}

          _ ->
            {:ok, final_scores_or_lobby(socket, game_id, user_id)}
        end
    end
  end

  defp final_scores_or_lobby(socket, game_id, user_id) do
    case FinishedGame.view(game_id, user_id) do
      {:ok, view} ->
        if connected?(socket),
          do: Logger.info("User #{user_id} reopened finished game #{game_id}")

        socket |> seat(game_id, user_id, view) |> assign(closed: true, log_taps: false)

      :error ->
        Logger.info("User #{user_id} cannot join game #{game_id}, redirecting to /play")
        redirect(socket, to: ~p"/play")
    end
  end

  defp table_link(game_id) do
    case Registry.lookup(Website45sV3.Registry, game_id) do
      [{pid, _}] -> GameController.table_id(pid)
      _ -> TableCodes.of_game(game_id)
    end
  catch
    :exit, _ -> TableCodes.of_game(game_id)
  end

  # Subscribes (and tracks presence) before the state used for the first
  # render is fetched, so an update broadcast in between can't leave the
  # view one state behind.
  defp fetch_view(game_pid, game_id, user_id, socket) do
    with {:ok, _view} <- player_view(game_pid, user_id) do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user_id}")
        Presence.track(self(), game_id, user_id, %{})
        player_view(game_pid, user_id)
      else
        player_view(game_pid, user_id)
      end
    end
  end

  # A tap that may start the table's next game, which another player's tap
  # can have started already.
  defp to_next_game(socket, message) do
    %{game_id: game_id, user_id: user_id} = socket.assigns

    case GameController.dispatch(game_id, message) do
      :ok ->
        socket

      {:error, :game_not_found} ->
        case ActiveGames.find_game(user_id) do
          next when is_binary(next) and next != game_id ->
            push_navigate(socket, to: ~p"/game/#{next}")

          _ ->
            play_without_game(socket, alone_with_bots?(socket.assigns))
        end
    end
  end

  # The finished game has closed: alone with bots, the lobby starts another.
  defp play_without_game(socket, true), do: redirect(socket, to: ~p"/play?start=again")
  defp play_without_game(socket, false), do: game_gone(socket)

  # A public game nobody but this player was in: there is no one to wait for
  # or to ask, so it can be played again whenever they like.
  defp alone_with_bots?(%{game_state: state, user_id: user_id}) do
    state[:rematch_id] == nil and
      Enum.all?(state.player_ids, &(&1 == user_id or String.starts_with?(&1, "bot_")))
  end

  # A game can end between finding its process and asking it.
  defp player_view(game_pid, user_id) do
    GameController.get_player_view(game_pid, user_id)
  catch
    :exit, _ -> {:error, :game_gone}
  end

  defp seat(socket, game_id, user_id, game_state) do
    tap_network = tap_network(socket, user_id)

    socket
    |> assign(
      game_id: game_id,
      user_id: user_id,
      display_name: game_state.player_map[user_id] || "Anonymous",
      selected_suit: nil,
      selected_bid: nil,
      bid_error: nil,
      started_without: false,
      # When each button that ignores a double tap was last tapped (`once/3`).
      tapped: %{},
      # The game's process is gone and its final scores are still up.
      closed: false,
      overlay_visible: false,
      rules_visible: false,
      help_tab: :bid,
      # The steps shown to a player who is new here (see "Steps").
      act: nil,
      coach: nil,
      coach_asked: false,
      coach_seen: MapSet.new(),
      coach_due: MapSet.new(),
      coach_ready: false,
      coach_timer: nil,
      # The first hand of a browser's first game shows every step at once
      # ("Tutorial" under "Steps").
      tutorial: false,
      played_before: connected?(socket) and played_before?(socket, game_id),
      # The tap log (see Website45sV3.Analytics). Only a connected socket
      # can receive taps; the log is opened on the first batch. A network
      # that has used its budget for the day is not logged
      # (`RateLimiter.check_recording/2`), nor is a visitor whom the site
      # does not track (`Website45sV3Web.TrackingRegion`).
      log_taps:
        connected?(socket) and Analytics.log_taps?() and
          not socket.assigns[:site_untracked] and
          not RateLimiter.recording_spent?(tap_network),
      tap_network: tap_network,
      tap_log: nil
    )
    |> assign_game_state(game_state)
  end

  # Everything derived from the game state lives here so a refresh and a
  # broadcast render identically (e.g. an already-confirmed discard stays
  # confirmed across a reload).
  defp assign_game_state(socket, game_state) do
    user_id = socket.assigns.user_id

    socket
    |> assign(
      scores_fresh: scores_fresh?(socket.assigns, game_state),
      game_state: game_state,
      current_player_id: game_state.current_player_id,
      confirm_discard_clicked:
        game_state.phase == :discard and user_id in game_state.received_discards_from,
      # Once the game is over there is no seat to take back from a bot, and
      # the first tap must reach the buttons. Nor while the game is paused:
      # resuming it takes the seat back too.
      auto_playing:
        game_state.auto_playing and game_state.phase != :final_scoring and
          game_state[:paused] != true,
      # Alone with bots, a bot has the seat only because they asked to
      # watch (Help), so only Resume playing takes it back.
      watching:
        game_state.auto_playing and game_state.phase != :final_scoring and
          game_state[:turn_ends] == :pause,
      can_watch: game_state[:can_watch] == true,
      dealer: game_state.dealing_player_id == user_id,
      turn_ms_left: turn_ms_left(game_state),
      paused: game_state[:paused] == true,
      can_pause: game_state[:can_pause] == true,
      can_redeal: game_state[:can_redeal] == true,
      idle_paused: game_state[:idle_paused] == true,
      away: game_state[:away] || [],
      pause_ms_left: pause_ms_left(game_state)
    )
    |> assign_table()
    |> forget_stale_bid()
    |> end_tutorial()
    |> sync_coach()
  end

  # What the top of the table shows, worked out from the game's view and
  # whether a bot has the seat. These are kept on the socket, not worked
  # out in `render/1`: an assign made there is new to every render, so
  # whatever reads it (the top bar's score, the turn line) was sent to the
  # browser again with every update, changed or not
  # (docs/table-redraw.md).
  defp assign_table(socket) do
    assigns = socket.assigns
    state = assigns.game_state
    teams = team_summary(assigns)

    assign(socket,
      teams: teams,
      score: header_score(%{game_state: state, teams: teams}),
      in_hand: state.phase in [:bidding, :discard, :playing],
      turn_message: turn_message(assigns),
      your_turn: your_turn?(assigns),
      turn_ms_total: turn_ms_total(state)
    )
  end

  # Whether this view was at the table when the scores came up. A win is
  # celebrated only then: never on a mount or reconnect straight into them.
  defp scores_fresh?(%{game_state: %{phase: phase}, scores_fresh: fresh}, %{phase: phase}),
    do: fresh

  defp scores_fresh?(%{game_state: _}, %{phase: phase}),
    do: phase in [:scoring, :final_scoring]

  defp scores_fresh?(_assigns, _game_state), do: false

  # A selection on the bid keys belongs to the turn it was made on.
  defp forget_stale_bid(socket) do
    if my_bid?(socket.assigns),
      do: socket,
      else: assign(socket, selected_bid: nil, selected_suit: nil, bid_error: nil)
  end

  defp my_bid?(%{game_state: state, user_id: user_id}),
    do: state.phase == :bidding and state.current_player_id == user_id

  # Time left before a bot takes this seat over, for the countdown. The game
  # process owns the clock; this is only a reading of it at render time.
  defp turn_ms_left(%{deadline: deadline}) when is_integer(deadline),
    do: max(deadline - System.system_time(:millisecond), 0)

  defp turn_ms_left(_state), do: nil

  # Time left before a paused game ends, for the clock on the pause bar.
  defp pause_ms_left(%{paused: true, pause_deadline: deadline}) when is_integer(deadline),
    do: max(deadline - System.system_time(:millisecond), 0)

  defp pause_ms_left(_state), do: nil

  # The whole of that clock, so the turn line's edge never overdraws.
  defp turn_ms_total(%{turn_total: total}) when is_integer(total), do: total
  defp turn_ms_total(%{phase: :discard}), do: GameController.timing(:discard_timeout)
  defp turn_ms_total(_state), do: GameController.timing(:idle_timeout)

  ## Steps
  #
  # A player who sits on their bid, keep or card without finishing it is
  # shown what to tap, as numbered marks on the table (`TableHelp.step_mark/1`):
  # once for each of the three in a browser, which remembers them (the
  # CoachMemory hook), and again whenever they open Help. `act` is what the
  # table is waiting on from this player, `coach` the one whose marks show.
  #
  # If a bot takes the seat first, or the game pauses on their clock, the
  # marks stay: every step at once, as what they would have tapped
  # (`review_kind/1`). Back at the table they get them again straight away
  # (`coach_due`). Marks that are up, or that Help was opened for, stay up
  # through a pause of any kind in the same way: they never wait for Resume.
  #
  # Tutorial: in the first hand of the first game a browser plays, or of a
  # game started from the rules page's Play vs bots (`?tutorial=1`), every
  # move's steps show as soon as it is the player's turn, each time, without
  # the wait. The browser remembers that it has played a hand (`"hand"`,
  # CoachMemory), and a visitor who opened another game before (site
  # events) or has been shown any step is not new.

  # Milliseconds before the marks appear: on the first hand, and after it.
  @coach_delays %{solo: {20_000, 60_000}, shared: {10_000, 20_000}}

  defp pending_act(assigns) do
    if your_turn?(assigns), do: act_for(assigns.game_state.phase)
  end

  defp act_for(:bidding), do: :bid
  defp act_for(:discard), do: :keep
  defp act_for(:playing), do: :play

  defp review_kind(%{watching: true}), do: nil

  defp review_kind(%{coach_ready: true, auto_playing: bot, paused: paused} = assigns)
       when bot or paused do
    kind = review_act(assigns)
    if kind && review_wanted?(assigns, kind), do: kind
  end

  defp review_kind(_assigns), do: nil

  # A bot in the seat shows the phase's steps whoever's turn it is; a pause
  # only those of a move that is this player's to make.
  defp review_act(%{game_state: %{phase: :discard}, confirm_discard_clicked: false}), do: :keep
  defp review_act(%{game_state: %{phase: :discard}}), do: nil

  defp review_act(%{auto_playing: false, game_state: %{current_player_id: mover}, user_id: me})
       when mover != me,
       do: nil

  defp review_act(%{game_state: %{phase: :bidding}}), do: :bid
  defp review_act(%{game_state: %{phase: :playing, hand: [_ | _]}}), do: :play
  defp review_act(_assigns), do: nil

  # Steps the browser has not shown yet come up when a bot or the clock
  # takes the move. Ones that were up, are owed or were asked for in Help
  # stay through any pause.
  defp review_wanted?(assigns, kind) do
    tutorial_on?(assigns) or assigns.coach_asked or assigns.coach == kind or
      kind in assigns.coach_due or
      ((assigns.auto_playing or assigns.idle_paused) and kind not in assigns.coach_seen)
  end

  defp note_review(socket) do
    case review_kind(socket.assigns) do
      nil -> socket
      kind -> assign(socket, coach_due: MapSet.put(socket.assigns.coach_due, kind))
    end
  end

  defp sync_coach(socket) do
    socket = note_review(socket)
    was = socket.assigns.act

    case pending_act(socket.assigns) do
      ^was ->
        socket

      act ->
        socket
        |> finish_coach(was)
        |> cancel_coach_timer()
        |> assign(act: act, coach: nil)
        |> start_coach(act)
    end
  end

  # The player made the move the marks were showing: not again. A bot
  # making it for them, or a pause, leaves the marks for when they are back.
  # In the tutorial hand nothing is stored until the hand is scored
  # (`end_tutorial/1`), so a page that reconnects mid-hand is still new.
  defp finish_coach(%{assigns: %{coach: coach}} = socket, coach) when coach != nil do
    cond do
      socket.assigns.auto_playing or socket.assigns.paused ->
        socket

      tutorial_on?(socket.assigns) ->
        assign(socket, coach_asked: false)

      true ->
        socket
        |> assign(
          coach_asked: false,
          coach_seen: MapSet.put(socket.assigns.coach_seen, coach),
          coach_due: MapSet.delete(socket.assigns.coach_due, coach)
        )
        |> push_event("coach_done", %{kind: Atom.to_string(coach)})
    end
  end

  defp finish_coach(socket, _was), do: socket

  defp start_coach(socket, nil), do: socket

  defp start_coach(socket, act) do
    cond do
      socket.assigns.coach_asked or act in socket.assigns.coach_due or
          tutorial_on?(socket.assigns) ->
        assign(socket, coach: act)

      not connected?(socket) or act in socket.assigns.coach_seen ->
        socket

      true ->
        assign(socket,
          coach_timer: Process.send_after(self(), {:coach, act}, coach_delay(socket))
        )
    end
  end

  defp cancel_coach_timer(socket) do
    if timer = socket.assigns.coach_timer, do: Process.cancel_timer(timer)
    assign(socket, coach_timer: nil)
  end

  defp coach_delay(%{assigns: %{game_state: state}}) do
    delays = Application.get_env(:website_45s_v3, :coach_delays, @coach_delays)
    {first, later} = if state[:turn_ends] == :pause, do: delays.solo, else: delays.shared
    if state.history.team1 == [], do: first, else: later
  end

  defp tutorial_on?(%{tutorial: true, game_state: %{history: %{team1: []}}}), do: true
  defp tutorial_on?(_assigns), do: false

  # The first hand is scored: the browser has played one and been shown
  # every step, and the steps go back to waiting for a player who sits on a
  # move (`sync_coach/1` starts the move over).
  defp end_tutorial(
         %{assigns: %{tutorial: true, game_state: %{history: %{team1: [_ | _]}}}} = socket
       ) do
    socket
    |> cancel_coach_timer()
    |> assign(
      tutorial: false,
      act: nil,
      coach: nil,
      coach_seen: MapSet.new([:bid, :keep, :play]),
      coach_due: MapSet.new()
    )
    |> push_event("coach_done", %{kinds: ~w(bid keep play hand)})
  end

  defp end_tutorial(socket), do: socket

  defp played_before?(%{assigns: %{site_untracked: true}}, _game_id), do: false

  defp played_before?(%{assigns: %{site_tracking: %{visitor_id: visitor_id}}}, game_id),
    do: Analytics.played_before?(visitor_id, game_id)

  defp played_before?(_socket, _game_id), do: false

  # Help was opened: the marks are on the table when it closes, now (paused
  # or not, `review_kind/1`) or on this player's next move.
  defp ask_coach(socket), do: assign(socket, coach_asked: true, coach: socket.assigns.act)

  # Whether this game's first hand is the tutorial (see "Steps"): asked for
  # by the rules page's Play vs bots, or a browser that is new here.
  defp tutorial?(%{game_state: %{history: %{team1: [_ | _]}}}, _reported), do: false
  defp tutorial?(%{tutorial_asked: true}, _reported), do: true
  defp tutorial?(assigns, reported), do: reported == [] and not assigns.played_before

  defp show_reported_steps(socket, seen) do
    cond do
      tutorial_on?(socket.assigns) and socket.assigns.act ->
        socket |> cancel_coach_timer() |> assign(coach: socket.assigns.act)

      socket.assigns.act in seen and not socket.assigns.coach_asked ->
        socket |> cancel_coach_timer() |> assign(coach: nil)

      true ->
        socket
    end
  end

  # A browser that has played (a hand before, or another game) is told so
  # once, unless it is about to play its tutorial hand.
  defp remember_played(socket, true), do: socket
  defp remember_played(%{assigns: %{tutorial: true}} = socket, false), do: socket
  defp remember_played(socket, false), do: push_event(socket, "coach_done", %{kind: "hand"})

  @impl true
  # Views are sent to the player, not the page: one of another game (a
  # table left with a page still open) is not this table's.
  #
  # They gave up their seat in another tab: the table is not theirs any more,
  # and would take none of their taps.
  def handle_info(
        {:update_state, %{game_name: game, abandoned: true}},
        %{assigns: %{game_id: game}} = socket
      ),
      do: {:noreply, redirect(socket, to: ~p"/play")}

  def handle_info({:update_state, %{game_name: game} = new_state}, socket)
      when game == socket.assigns.game_id do
    {:noreply, assign_game_state(socket, new_state)}
  end

  def handle_info({:update_state, _other_game}, socket), do: {:noreply, socket}

  def handle_info({:game_crash, game, _reason}, %{assigns: %{game_id: game}} = socket),
    do: game_crashed(socket)

  def handle_info({:game_end, game}, %{assigns: %{game_id: game}} = socket) do
    # On a draining slot the next page must go to the live one, and the
    # routing (Website45sV3Web.SlotRouting) keeps anyone still seated here.
    # The game is over; do not wait for it to exit to free the seat.
    if Slot.draining?(), do: ActiveGames.remove_player(socket.assigns.user_id, game)

    if scores_stay?(socket.assigns.game_state),
      do: {:noreply, close_table(socket)},
      else: {:noreply, redirect(socket, to: after_game_path(socket))}
  end

  # The table's own status line says a bot has the seat; no toast.
  def handle_info({:next_game_failed, game}, %{assigns: %{game_id: game}} = socket),
    do: {:noreply, put_flash(socket, :error, "Could not start the next game. Try again.")}

  # Not on a table's final scores: there it is the next game, started
  # without this player, that has given their seat to a bot.
  def handle_info(:auto_playing, socket) do
    playing = socket.assigns.game_state.phase != :final_scoring
    {:noreply, socket |> assign(:auto_playing, playing) |> assign_table() |> sync_coach()}
  end

  def handle_info(:auto_play_disabled, socket),
    do: {:noreply, socket |> assign(:auto_playing, false) |> assign_table() |> sync_coach()}

  # The player has sat on this move long enough (see "Steps").
  def handle_info({:coach, act}, %{assigns: %{act: act}} = socket) do
    if act in socket.assigns.coach_seen,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, coach: act, coach_timer: nil)}
  end

  def handle_info({:coach, _act}, socket), do: {:noreply, socket}

  # Lobby notices can still arrive on "user:<id>" after the player moved to
  # the table (a private lobby they were in expiring, a late redirect).
  def handle_info(:queue_closed, socket), do: {:noreply, socket}

  # The game started without this player is over and its table is on the one
  # after: the final scores stay until they tap Join game.
  def handle_info({:redirect, _url}, %{assigns: %{started_without: true}} = socket),
    do: {:noreply, socket}

  # A finished private table sends its players on to its next game.
  def handle_info({:redirect, "/game/" <> _ = url}, socket) do
    if socket.assigns.game_state.phase == :final_scoring,
      do: {:noreply, push_navigate(socket, to: url)},
      else: {:noreply, socket}
  end

  def handle_info({:redirect, _url}, socket), do: {:noreply, socket}

  # The table's ready players started its next game without this one: the
  # final scores stay, with the game in progress to join (`join_game`).
  def handle_info({:started_without, "/game/" <> _}, socket),
    do: {:noreply, assign(socket, :started_without, true)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # A friend table's players go back to their table instead.
  defp scores_stay?(state),
    do: state.phase == :final_scoring and state[:rematch_id] == nil and state[:table_id] == nil

  # The page is at no game any more: it must not follow the player to the
  # next one they start in another tab, nor count as somebody at a table.
  defp close_table(socket) do
    %{user_id: user_id, game_id: game_id} = socket.assigns
    Phoenix.PubSub.unsubscribe(Website45sV3.PubSub, "user:#{user_id}")
    Presence.untrack(self(), game_id, user_id)
    assign(socket, closed: true, log_taps: false)
  end

  defp game_crashed(socket) do
    {:noreply,
     socket
     |> put_flash(:error, "Game ended unexpectedly")
     |> redirect(to: ~p"/play")}
  end

  # Called when the client requests to play a card. The payload contains a
  # single card value in the form of `"10_hearts"`; anything else is ignored.
  @impl true
  def handle_event("play-card", %{"cards" => [card_value]}, socket) do
    case Card.parse(card_value) do
      {:ok, card} ->
        {:noreply, dispatch_game(socket, {:play_card, socket.assigns.user_id, card})}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("play-card", _params, socket), do: {:noreply, socket}

  def handle_event("confirm_discard", %{"cards" => cards_to_keep}, socket)
      when is_list(cards_to_keep) do
    # Only forward well-formed payloads; a malformed card string must never
    # reach (let alone crash) the game process.
    if length(cards_to_keep) in 1..5 and Enum.all?(cards_to_keep, &card_string?/1) do
      socket = dispatch_game(socket, {:confirm_discard, socket.assigns.user_id, cards_to_keep})
      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("confirm_discard", _params, socket), do: {:noreply, socket}

  def handle_event("confirm_bid", _params, socket) do
    case selected_bid(socket.assigns) do
      {:ok, bid, suit_atom} ->
        socket =
          socket
          |> dispatch_game({:player_bid, socket.assigns.user_id, bid, suit_atom})
          |> assign(selected_suit: nil, selected_bid: nil, bid_error: nil)

        {:noreply, socket}

      {:error, message} ->
        {:noreply, assign(socket, bid_error: message)}
    end
  end

  # Choosing a bid or a suit replaces a selected pass, and the other way
  # round. Like a bid, a pass only goes in on Confirm.
  def handle_event("set_bid_number", %{"bid-number" => bid_number}, socket)
      when bid_number in ["15", "20", "25", "30"] do
    suit = if socket.assigns.selected_suit == "pass", do: nil, else: socket.assigns.selected_suit
    {:noreply, assign(socket, selected_bid: bid_number, selected_suit: suit, bid_error: nil)}
  end

  def handle_event("set_bid_number", _params, socket), do: {:noreply, socket}

  def handle_event("set_bid_suit", %{"bid-suit" => bid_suit}, socket)
      when bid_suit in ["hearts", "diamonds", "clubs", "spades"] do
    bid = if socket.assigns.selected_bid == "0", do: nil, else: socket.assigns.selected_bid
    {:noreply, assign(socket, selected_bid: bid, selected_suit: bid_suit, bid_error: nil)}
  end

  def handle_event("set_bid_suit", _params, socket), do: {:noreply, socket}

  def handle_event("set_bid_pass", _params, socket) do
    {:noreply, assign(socket, selected_bid: "0", selected_suit: "pass", bid_error: nil)}
  end

  def handle_event("toggle_score_overlay", _params, socket) do
    {:noreply, once(socket, :scores, &show_dialog(&1, :overlay_visible))}
  end

  # Help opens on the part of the hand being played.
  def handle_event("toggle_rules_overlay", _params, socket) do
    {:noreply,
     once(socket, :help, fn socket ->
       socket = show_dialog(socket, :rules_visible)

       if socket.assigns.rules_visible do
         tab = TableHelp.tab_for(socket.assigns.game_state.phase)
         socket |> assign(help_tab: tab) |> ask_coach()
       else
         socket
       end
     end)}
  end

  # Help's own way back to the table: what closing it does, said on a button.
  def handle_event("help_show", _params, socket) do
    {:noreply, socket |> assign(rules_visible: false) |> ask_coach()}
  end

  def handle_event("help_tab", %{"tab" => tab}, socket) do
    case Enum.find(TableHelp.tabs(), fn {key, _title} -> Atom.to_string(key) == tab end) do
      {key, _title} -> {:noreply, assign(socket, help_tab: key)}
      nil -> {:noreply, socket}
    end
  end

  # The steps this browser has already shown (the CoachMemory hook).
  def handle_event("coach_seen", %{"seen" => reported}, socket) when is_list(reported) do
    seen =
      for act <- [:bid, :keep, :play],
          Atom.to_string(act) in reported,
          into: MapSet.new(),
          do: act

    socket =
      socket
      |> assign(
        coach_ready: true,
        coach_seen: MapSet.union(socket.assigns.coach_seen, seen),
        coach_due: MapSet.difference(socket.assigns.coach_due, seen),
        tutorial: tutorial?(socket.assigns, reported)
      )
      |> remember_played("hand" in reported)
      |> note_review()

    {:noreply, show_reported_steps(socket, seen)}
  end

  # The second half of a double tap on Scores or Help lands beside the dialog
  # the first half opened, which is a tap to close it.
  def handle_event("close_game_dialog", _params, socket) do
    if just_tapped?(socket, :scores) or just_tapped?(socket, :help),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, overlay_visible: false, rules_visible: false)}
  end

  # Trades places with whoever is at `position` in the next game's seats.
  # `overwrote`: another player had changed them in the last 3 seconds.
  def handle_event("swap_seat", %{"position" => position}, socket)
      when position in ["0", "1", "2", "3", "4", "5"],
      do: {:noreply, once(socket, :swap, &swap_seat(&1, String.to_integer(position)))}

  def handle_event("swap_seat", _params, socket), do: {:noreply, socket}

  # With three teams, the next split of the two on either side of the button.
  def handle_event("swap_partners", params, socket) do
    case QueueLive.swap_teams(params) do
      nil -> {:noreply, socket}
      teams -> {:noreply, once(socket, {:swap, teams}, &swap_partners(&1, teams))}
    end
  end

  def handle_event("refresh_hand", _params, %{assigns: %{closed: true}} = socket),
    do: {:noreply, socket}

  # A submit is dispatched asynchronously. Fetching from the same process
  # after it gives the browser the authoritative result, including rejection.
  def handle_event("refresh_hand", _params, socket) do
    with [{pid, _}] <- Registry.lookup(Website45sV3.Registry, socket.assigns.game_id),
         {:ok, state} <- player_view(pid, socket.assigns.user_id) do
      {:noreply, assign_game_state(socket, state)}
    else
      _ -> {:noreply, redirect(socket, to: ~p"/play")}
    end
  end

  # No seat to give up, and a friend table they are at now is not this game's.
  def handle_event("exit_game", _params, %{assigns: %{closed: true}} = socket),
    do: {:noreply, redirect(socket, to: ~p"/play")}

  # Out for good: `/play` must not lead back to the table.
  def handle_event("exit_game", _params, socket) do
    PrivateQueueManager.forget_table(socket.assigns.user_id)
    {:noreply, leave_table(socket, ~p"/play", "game")}
  end

  # A private table's players go back to one shared lobby for another game.
  def handle_event("play_again", _params, socket) do
    {:noreply, leave_table(socket, rematch_path(socket) || ~p"/play", "play_again")}
  end

  # The game allows one a second; a double tap is just ignored there.
  def handle_event("redeal", _params, socket) do
    GameController.redeal(socket.assigns.game_id, socket.assigns.user_id)
    {:noreply, assign(socket, selected_bid: nil, selected_suit: nil, bid_error: nil)}
  end

  def handle_event("not_ready", _params, socket) do
    {:noreply,
     once(socket, :ready, fn socket ->
       %{game_id: game_id, user_id: user_id} = socket.assigns
       GameController.dispatch(game_id, {:not_ready, user_id})
       socket
     end)}
  end

  # Another player's tap can start the next game first: this page's
  # redirect to it may still be on its way when the old game is gone.
  def handle_event("next_game", _params, socket),
    do: {:noreply, once(socket, :ready, &next_game/1)}

  # The table's next game was started without this player, who takes the
  # seat back from its bot on the way in.
  def handle_event("join_game", _params, socket) do
    %{game_id: game_id, user_id: user_id} = socket.assigns

    case ActiveGames.find_game(user_id) do
      next when is_binary(next) and next != game_id ->
        GameController.dispatch(next, {:resume_control, user_id})
        {:noreply, push_navigate(socket, to: ~p"/game/#{next}")}

      _ ->
        {:noreply, game_gone(socket)}
    end
  end

  # A ready player starts the next game with a bot in the seat of each
  # player who has not tapped (`data.bots`: how many).
  def handle_event("start_now", _params, socket) do
    %{game_id: game_id, user_id: user_id} = socket.assigns
    waited_for = Enum.count(next_seats(socket.assigns) || [], &(not &1.bot and not &1.ready))
    SiteTracking.track(socket, "start_now", %{game_name: game_id, data: %{bots: waited_for}})
    {:noreply, to_next_game(socket, {:start_now, user_id})}
  end

  # Help's Watch bots: a bot plays the seat until Resume playing.
  def handle_event("watch", _params, socket) do
    if socket.assigns.can_watch do
      {:noreply,
       socket
       |> assign(rules_visible: false)
       |> dispatch_game({:watch, socket.assigns.user_id})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("resume_control", _params, socket) do
    {:noreply, dispatch_game(socket, {:resume_control, socket.assigns.user_id})}
  end

  # The game broadcasts the paused (or running) table to every view. A
  # refusal (not allowed, already paused, game gone) changes
  # nothing here: the next state to arrive is what the table shows.
  #
  # Pause and Resume are one button. A tap that lands on it again straight
  # after it changed is ignored: a double tap would pause and resume at
  # once. It also keeps a client from toggling, and logging, without limit.
  def handle_event(event, _params, socket) when event in ["pause", "unpause"] do
    {:noreply,
     once(socket, :pause, fn socket ->
       %{game_id: game_id, user_id: user_id} = socket.assigns

       _ =
         if event == "pause",
           do: GameController.pause(game_id, user_id),
           else: GameController.unpause(game_id, user_id)

       socket
     end)}
  end

  # The taps of the last few seconds from the TapLog hook, for the admin
  # timeline. (A page still open from before a release may send
  # "replay_chunk" instead, which nothing takes any more.)
  def handle_event("taps", %{"taps" => taps} = params, socket) when is_list(taps) do
    if socket.assigns.log_taps do
      {:noreply, store_taps(socket, taps, params)}
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # What a button's second tap does undoes the first, or does it twice:
  # Scores closes, Ready is taken back, partners change again. A tap on
  # `button` that comes straight after another is half of a double tap, and
  # is ignored.
  defp once(socket, button, act) do
    if just_tapped?(socket, button) do
      socket
    else
      tapped = Map.put(socket.assigns.tapped, button, System.monotonic_time(:millisecond))
      socket |> assign(tapped: tapped) |> act.()
    end
  end

  defp just_tapped?(%{assigns: %{tapped: tapped}}, button) do
    window = Application.get_env(:website_45s_v3, :double_tap_ms, @double_tap_ms)
    at = tapped[button]
    at != nil and System.monotonic_time(:millisecond) - at < window
  end

  defp swap_seat(socket, position),
    do: change_partners(socket, &GameController.swap_seat(&1, &2, position))

  defp swap_partners(socket, teams),
    do: change_partners(socket, &GameController.swap_partners(&1, &2, teams))

  defp change_partners(socket, change) do
    %{game_id: game_id, user_id: user_id} = socket.assigns

    if RateLimiter.check_seat_move(user_id) == :ok do
      change.(game_id, user_id)

      overwrote =
        case socket.assigns.game_state[:partners_changed] do
          %{by: by, at: at} when by != user_id -> System.system_time(:millisecond) - at < 3_000
          _ -> false
        end

      SiteTracking.track(socket, "partners_changed", %{
        game_name: game_id,
        data: %{overwrote: overwrote}
      })
    end

    socket
  end

  defp next_game(socket) do
    %{game_id: game_id, user_id: user_id, game_state: state} = socket.assigns

    SiteTracking.track(socket, "next_game", %{
      game_name: game_id,
      data: %{
        partners_changed: state[:partners_changed] != nil,
        queue: if(state[:rematch_id], do: "private", else: "public")
      }
    })

    # A slot being replaced starts no games: the live one does.
    if Slot.draining?() and not socket.assigns.closed and alone_with_bots?(socket.assigns),
      do: leave_table(socket, ~p"/play?start=again", "play_again"),
      else: to_next_game(socket, {:next_game, user_id})
  end

  # One dialog at a time; its own button closes it again.
  defp show_dialog(socket, key) do
    shown = !socket.assigns[key]

    assign(socket,
      overlay_visible: key == :overlay_visible and shown,
      rules_visible: key == :rules_visible and shown
    )
  end

  # No longer than the longest card, `"13_diamonds"`.
  defp card_string?(value), do: is_binary(value) and byte_size(value) <= 11

  # The lobby pages are in another live_session, so every way back from the
  # table is a full `redirect`: `push_navigate` would log a warning and fall
  # back to the same page reload.
  #
  # Leaving for good: free this session for new games. If the game process
  # is still running (final scoring screen), a bot owns the seat from here.
  # The seat is given up before the redirect: the lobby we're navigating to
  # must not show a rejoin banner, and a table that started its next game
  # at this moment must not keep the player in it.
  defp leave_table(socket, path, from) do
    %{game_id: game_id, user_id: user_id, game_state: game_state} = socket.assigns
    GameController.leave(game_id, user_id, game_state[:rematch_id])
    ActiveGames.remove_player(user_id, game_id)

    SiteTracking.track(socket, "abandon", %{
      game_name: socket.assigns.game_id,
      data: %{from: from, phase: Phase.label(socket.assigns.game_state.phase)}
    })

    redirect(socket, to: path)
  end

  # A player who left the table (a page of theirs is still open on it) is
  # not one of those gathering again: opening the lobby would put an empty
  # one under a table that plays on.
  defp after_game_path(socket) do
    state = socket.assigns.game_state
    gathering = state.phase == :final_scoring and not state.abandoned
    (gathering && rematch_path(socket)) || ~p"/play"
  end

  # The lobby is the table's own: its link and its code go on being the
  # way to it, for the players and for anyone they invite. (A table with no
  # link of its own gathers under its `rematch_id`.) It is opened on demand
  # by whichever player gets there first. A draining slot leaves that to the
  # live slot, where the players are going.
  defp rematch_path(socket) do
    state = socket.assigns.game_state
    id = state[:table_id] || state[:rematch_id]

    cond do
      not is_binary(id) ->
        nil

      Slot.draining?() ->
        TableLink.path(id, r: Slot.rematch_token(id))

      PrivateQueueManager.reopen_queue(id, socket.assigns.user_id, state.variant) == :ok ->
        TableLink.path(id)

      true ->
        nil
    end
  end

  # Charged for the taps this page logs: its address, or, when that cannot
  # be known, its player (as the lobby does for its own limits).
  defp tap_network(socket, user_id) do
    if connected?(socket) do
      Turnstile.client_ip(
        get_connect_info(socket, :x_headers),
        get_connect_info(socket, :peer_data)
      ) || "session:#{user_id}"
    end
  end

  # Rejections that mean no later batch can succeed either.
  @tap_stoppers [:replay_too_large, :replay_budget_spent, :network_budget_spent]

  # Analytics must never take the table down: whatever goes wrong while
  # storing a batch (a full log, a database that stopped answering) costs
  # this seat taps, not their game. A batch the server is too busy or too
  # full to take is dropped and the next one tried.
  defp store_taps(socket, taps, params) do
    clicks = Analytics.clicks_from_client(taps, params["now"])

    with {:ok, log} <- ensure_tap_log(socket, params),
         {:ok, log} <- Analytics.append_taps(log, clicks, network: socket.assigns.tap_network) do
      assign(socket, tap_log: log)
    else
      {:error, reason} when reason in @tap_stoppers ->
        stop_tap_log(socket, reason)

      {:error, %Ecto.Changeset{} = changeset} ->
        stop_tap_log(socket, "bad metadata #{inspect(changeset.errors)}")

      # The pruner took the log mid-game: the next batch opens a new one.
      {:error, :replay_gone} ->
        assign(socket, tap_log: nil)

      {:error, _busy_or_shed} ->
        socket
    end
  rescue
    error -> stop_tap_log(socket, Exception.message(error))
  catch
    :exit, reason -> stop_tap_log(socket, "exit: #{inspect(reason)}")
  end

  defp stop_tap_log(socket, why) do
    Logger.warning("Tap log for game #{socket.assigns.game_id} stopped: #{inspect(why)}")
    assign(socket, log_taps: false)
  end

  defp ensure_tap_log(%{assigns: %{tap_log: %Analytics.Replay{} = log}}, _params), do: {:ok, log}

  defp ensure_tap_log(socket, params) do
    Analytics.open_tap_log(
      %{
        game_name: socket.assigns.game_id,
        player_id: socket.assigns.user_id,
        display_name: socket.assigns.display_name,
        device: params["device"],
        viewport_w: params["w"],
        viewport_h: params["h"]
      },
      network: socket.assigns.tap_network
    )
  end

  # A bagged dealer's bid is 15 whatever the keys say.
  defp selected_bid(assigns) do
    bid = if assigns.game_state.bagged, do: "15", else: assigns.selected_bid
    validate_bid_selection(bid, assigns.selected_suit, assigns)
  end

  # Checks a bid selection the way the game will, so the player gets a
  # message instead of a silently ignored bid.
  defp validate_bid_selection(nil, _suit, _assigns), do: {:error, "Bid or Suit not selected."}
  defp validate_bid_selection(_bid, nil, _assigns), do: {:error, "Bid or Suit not selected."}
  defp validate_bid_selection("0", "pass", _assigns), do: {:ok, "0", :pass}

  defp validate_bid_selection("0", _suit, _assigns),
    do: {:error, "Invalid bid. If you select '0' as your bid, your suit must be 'pass'."}

  defp validate_bid_selection(_bid, "pass", _assigns),
    do: {:error, "Invalid suit. If you select a bid other than '0', your suit cannot be 'pass'."}

  defp validate_bid_selection(bid, suit, assigns) do
    {current_bid, _, _} = assigns.game_state.winning_bid
    suit = parse_suit!(suit)

    with {:ok, value, ^suit} <- Rules.parse_bid(bid, suit),
         true <- Rules.bid_allowed?(value, current_bid) do
      {:ok, bid, suit}
    else
      _ -> {:error, "Your bid must be higher than the current bid."}
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :review, review_kind(assigns))

    ~H"""
    <div
      id="game-container"
      class="game game-live"
      phx-hook="TapLog"
      data-taps={to_string(@log_taps)}
      data-phase={Phase.label(@game_state.phase)}
      data-current-turn={to_string(@user_id == @game_state.current_player_id)}
      data-bagged={to_string(@game_state.bagged)}
      data-current-bid={Integer.to_string(elem(@game_state.winning_bid, 0))}
      data-trump={optional_atom_to_string(@game_state.trump)}
      data-suit-led={optional_atom_to_string(@game_state.suit_led)}
      data-auto-playing={to_string(@auto_playing)}
      data-paused={to_string(@paused)}
      data-confirm-discard-clicked={to_string(@confirm_discard_clicked)}
      data-dealer={to_string(@dealer)}
    >
      <header class="game-header">
        <a href="/play?tab=public" class="game-brand" aria-label="Back to lobby (you can rejoin)">
          <img src={~p"/images/logo-mark.png"} alt="Forty Fives" width="44" height="40" />
        </a>
        <.top_score score={@score} />
        <button
          :if={@can_pause}
          id="pause-button"
          type="button"
          class={["score-button", "pause-button", @paused && "pause-on"]}
          phx-click={if @paused, do: "unpause", else: "pause"}
        >
          <svg class="pause-icon" viewBox="0 0 24 24" aria-hidden="true">
            <path
              :if={@paused}
              d="M8 5.2v13.6a.8.8 0 0 0 1.2.7l10.4-6.8a.8.8 0 0 0 0-1.4L9.2 4.5a.8.8 0 0 0-1.2.7z"
            />
            <path :if={!@paused} d="M7 5h3.2v14H7zM13.8 5H17v14h-3.2z" />
          </svg>
          <span class="pause-label">{if @paused, do: "Resume", else: "Pause"}</span>
        </button>
        <button id="open-scores" type="button" class="score-button" phx-click="toggle_score_overlay">Scores</button>
        <button
          id="open-rules"
          type="button"
          class="score-button"
          phx-click="toggle_rules_overlay"
          aria-label="Help"
        >?</button>
        <span id="coach-memory" phx-hook="CoachMemory" hidden></span>
        <%!-- Renews the seat cookie as each game opens. --%>
        <span id="keep-seat" phx-hook="KeepSeat" hidden></span>
        <%!-- Fades the parts of the table that come and go with the phase. --%>
        <span id="phase-motion" phx-hook="PhaseMotion" hidden></span>
      </header>

      <div
        id="game-status"
        class="game-status"
        phx-hook="ResumeAnywhere"
        data-auto-playing={to_string((@auto_playing and !@watching) or @idle_paused)}
      >
        <%!-- While a hand is in play the turn line is the headline; the
             phase is plain from the table itself. --%>
        <div id="phase-heading" class={["phase-heading", @in_hand && "sr-only"]}>
          <h1 class="phase-title" aria-live="polite">{phase_title(@game_state.phase)}</h1>
        </div>
        {render_facts(assigns)}
        <div
          id="turn-line"
          class={["turn-line", @turn_message == "" && "turn-line-empty"]}
          phx-hook="TurnAttention"
          data-your-turn={to_string(@your_turn)}
        >
          <%!-- As wide as the held clock pill, so the words stay centred. --%>
          <span class="turn-clock-mirror" aria-hidden="true"></span>
          <p class="turn-text" aria-live="polite" title={@turn_message}>
            <.turn_words message={@turn_message} />
          </p>
          <span
            id="turn-clock"
            class="turn-clock"
            phx-hook="TurnClock"
            data-ms-left={@turn_ms_left}
            data-ends={@game_state[:turn_ends]}
            role="timer"
          ></span>
          <%!-- Drains along the foot of the line over the last seconds. --%>
          <span
            id="turn-edge"
            class="turn-edge"
            phx-hook="TurnClock"
            data-ms-left={@turn_ms_left}
            data-ms-total={@turn_ms_total}
            aria-hidden="true"
          ></span>
        </div>
        <div id="pause-notice" role="status">
          <.pause_bar :if={@paused} away={@away} ms_left={@pause_ms_left} />
        </div>
        <p
          id="connection-notice"
          class="connection-notice"
          role="status"
          style="display: none"
          phx-disconnected={JS.show()}
          phx-connected={JS.hide()}
        >
          Reconnecting…
        </p>
      </div>

      <div
        id="game-play-area"
        class={[
          "game-play-area",
          (@game_state.phase == :discard and length(@game_state.hand) > 5) && "keep-eight"
        ]}
        phx-hook="CardMotion"
      >
        <section
          class={["phase-area", @in_hand && "hand-area"]}
          aria-label={Phase.label(@game_state.phase)}
        >
          <%= cond do %>
            <% @game_state.phase == :bidding -> %>
              {render_seats(assigns)}
              {render_bidding_buttons(assigns)}
            <% @in_hand -> %>
              {render_seats(assigns)}
              {render_trick(assigns)}
            <% true -> %>
              {render_scoring(assigns)}
          <% end %>
        </section>
        <%= if @in_hand do %>
          {render_player_hand(assigns)}
        <% end %>
      </div>
    </div>

    <%= if @overlay_visible or @rules_visible do %>
      <dialog
        id="game-dialog"
        class="score-overlay"
        phx-hook="GameDialog"
        phx-mounted={JS.ignore_attributes(["open"])}
        aria-labelledby="game-dialog-title"
        role="dialog"
      >
        <div class="dialog-backdrop" phx-click="close_game_dialog" aria-hidden="true"></div>
        <%!-- Help is one size whichever part is open, so its list stays put. --%>
        <section class={["game-dialog-panel", @rules_visible && "help-dialog"]}>
          <header class="dialog-header">
            <h2 id="game-dialog-title">
              {dialog_title(assigns)}<span
                :if={!@rules_visible && TableLink.code(@game_state)}
                id="table-code"
              > · {TableLink.code(@game_state)}</span>
            </h2>
            <TableHelp.rules_link :if={@rules_visible} />
            <button
              id="close-score-overlay"
              type="button"
              class="score-button"
              phx-click="close_game_dialog"
            >Close</button>
          </header>
          <div class="dialog-body">
            <%= if @rules_visible do %>
              <TableHelp.help_panel
                tab={@help_tab}
                now={@in_hand && TableHelp.tab_for(@game_state.phase)}
                game={@game_state}
                can_watch={@can_watch}
              />
            <% else %>
              {render_scoring(Map.put(assigns, :in_dialog, true))}
            <% end %>
          </div>
          <%!-- Under the body, so it stays in reach whatever the part's length. --%>
          <footer :if={@rules_visible and @in_hand and not @watching} class="dialog-footer">
            <button id="help-show" type="button" class="blue-button" phx-click="help_show">
              Show me on the table
            </button>
          </footer>
        </section>
      </dialog>
    <% end %>
    """
  end

  # The top bar: the game's totals, except while a hand is played, when it
  # is that hand's points so far (the high trump's 5 included), in the
  # accent, the bidders' out of their bid ("5/15"), and the high trump
  # itself once one has been played. Scores keeps the totals.
  #
  # There is room for two sides, yours and one more: with more than two, the
  # bidders', or the one with most points when the bid is yours or it is
  # between hands.
  defp header_score(%{game_state: %{phase: :playing} = state, teams: teams}) do
    points = state[:hand_points] || %{}

    bid =
      case state.winning_bid do
        {bid, bidder, _suit} when bid > 0 -> %{amount: bid, ours: bidder in teams.you.players}
        _ -> nil
      end

    high =
      case state[:high_trump] do
        %{card: %Card{} = card, player_id: id} ->
          %{card: card, holder: if(id not in teams.you.players, do: side_of(teams, id).called)}

        _ ->
          nil
      end

    {them, name} =
      if bid && not bid.ours do
        bidder = elem(state.winning_bid, 1)
        side = side_of(teams, bidder)
        {side, side_name(side, state.player_map[bidder])}
      else
        side = Enum.max_by(teams.others, &Map.get(points, &1.team, 0))
        {side, side_name(side, hd(side.each))}
      end

    %{
      hand: true,
      us: teams.you.called,
      you: Map.get(points, teams.you.team, 0),
      name: name,
      called: them.called,
      them: Map.get(points, them.team, 0),
      bid: bid,
      high: high
    }
  end

  defp header_score(%{teams: teams}) do
    them = Enum.max_by(teams.others, & &1.score)

    %{
      hand: false,
      us: teams.you.called,
      you: teams.you.score,
      name: side_name(them, hd(them.each)),
      called: them.called,
      them: them.score,
      bid: nil,
      high: nil
    }
  end

  # One name is all the bar has room for: a team of three goes by its bidder.
  defp side_name(%{called: "opponents", short: short}, _name), do: short
  defp side_name(_side, name), do: name

  defp side_of(teams, player_id),
    do: Enum.find([teams.you | teams.others], &(player_id in &1.players))

  attr :score, :map, required: true

  defp top_score(assigns) do
    ~H"""
    <div
      id="game-score"
      class={["game-score", @score.hand && "score-hand"]}
      role="img"
      aria-label={score_label(@score)}
    >
      <span class="score-side" aria-hidden="true">
        You
        <.score_figure points={@score.you} bid={@score.bid && @score.bid.ours && @score.bid.amount} />
      </span>
      <span class="score-divider" aria-hidden="true">/</span>
      <span class="score-side" aria-hidden="true">
        <span :if={@score.name != "Them"} class="score-name">{@score.name}</span>
        {if @score.name == "Them", do: "Them"}
        <.score_figure points={@score.them} bid={@score.bid && !@score.bid.ours && @score.bid.amount} />
      </span>
      <span :if={@score.high} id="high-card" class="score-high" aria-hidden="true">
        High
        <strong class={if @score.high.card.suit in [:hearts, :diamonds], do: "suit-red"}>
          {card_text(@score.high.card)}
        </strong>
      </span>
    </div>
    """
  end

  attr :points, :integer, required: true
  attr :bid, :any, default: nil

  # A side's points, and the bid they are playing for if it is theirs.
  defp score_figure(assigns) do
    ~H"""
    <strong :if={!@bid}>{@points}</strong>
    <strong :if={@bid}>{@points}/{@bid}</strong>
    """
  end

  defp score_label(%{hand: false} = score),
    do: "Game: #{score.us} #{score.you}, #{score.called} #{score.them}"

  defp score_label(score) do
    "This hand: #{score.us} #{score.you}, #{score.called} #{score.them}" <>
      bid_label(score.bid, score) <> high_label(score.high)
  end

  defp bid_label(nil, _score), do: ""

  defp bid_label(%{ours: ours, amount: bid}, score),
    do: ". #{capitalize_first(if ours, do: score.us, else: score.called)} bid #{bid}"

  defp high_label(nil), do: ""

  defp high_label(%{holder: nil, card: card}),
    do: ". High card #{Card.to_string(card)}, yours"

  defp high_label(%{holder: "opponents", card: card}),
    do: ". High card #{Card.to_string(card)}, theirs"

  defp high_label(%{holder: holder, card: card}),
    do: ". High card #{Card.to_string(card)}, #{holder}"

  # "5♠", "A♥", "10♦".
  defp card_text(%Card{value: value, suit: suit}),
    do: Map.get(@rank_letters, value, Integer.to_string(value)) <> @symbols[suit]

  # m:ss, as the pause clock starts out before its hook takes over.
  defp clock_text(ms) do
    seconds = div(ms + 999, 1000)

    "#{div(seconds, 60)}:#{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end

  defp dialog_title(%{rules_visible: true}), do: "Help"
  defp dialog_title(_assigns), do: "Scores"

  # The next game's seats at a finished table waiting for it, which a
  # player still at a private one may rearrange; nil anywhere else, and for
  # a player alone with bots at a public one, who has nobody to wait for.
  defp next_seats(%{game_state: state} = assigns) do
    with [_ | _] = seats <- state[:next_seats],
         false <- state[:abandoned] or assigns[:closed] == true or alone_with_bots?(assigns) do
      seats
    else
      _ -> nil
    end
  end

  attr :seats, :list, required: true
  # The seats as they were when the next game started without this player:
  # nothing left to rearrange.
  attr :fixed, :boolean, default: false
  # Whether partners can be changed: at a private table, not a public game.
  attr :swap, :boolean, default: true
  attr :variant, Variant, required: true

  # The next game's pairs of partners, the viewer's first, as every
  # player at the finished table sees them right now: who has tapped Next
  # game, who is away, who is coming in. Beside them the lobby's swap
  # button, which gives the viewer the next partner with each tap. As in the
  # lobby, the names just change places. Three teams keep the lobby's places
  # and its three buttons. In cutthroat, all in one box.
  defp next_pairs(assigns) do
    %{variant: variant, seats: seats} = assigns
    partners = Variant.partners?(variant)
    pairs = for pair <- Variant.groups(variant), do: Enum.map(pair, &Enum.at(seats, &1))

    pairs =
      if variant.sides == 2,
        do: Enum.sort_by(pairs, fn pair -> not Enum.any?(pair, & &1.you) end),
        else: pairs

    assigns =
      assign(assigns,
        pairs: pairs,
        partners: partners,
        swap_to: partners && assigns.swap && next_pairing_seat(seats, variant),
        taken: Variant.seats(variant)
      )

    ~H"""
    <div class="next-pairs-wrap">
      <div
        id="next-pairs"
        class={["queue-cards table-seats next-pairs", QueueLive.seats_class(@variant)]}
      >
        <div
          :for={pair <- @pairs}
          class="seat-pair"
          role="group"
          aria-label={if @partners, do: "Partners", else: "Players"}
        >
          <div
            :for={seat <- pair}
            class={[
              "player-card",
              seat.you && "seat-mine",
              seat.away && "player-card-away",
              seat.ready && "player-card-ready"
            ]}
          >
            <p>{seat.name}</p>
            <p :if={pair_note(seat)} class="player-card-note">{pair_note(seat)}</p>
          </div>
        </div>
        <div :if={@variant.sides == 2 and @partners} class="seat-vs">
          <button
            :if={@swap_to}
            id="swap-partners"
            type="button"
            class={["seat-swap", @fixed && "seat-swap-off"]}
            disabled={@fixed}
            phx-click="swap_seat"
            phx-value-position={@swap_to}
            aria-label="Change partners"
            title="Change partners"
          >
            <QueueLive.swap_icon />
          </button>
        </div>
        <QueueLive.swap_buttons
          :if={@variant.sides > 2 and @swap_to}
          variant={@variant}
          taken={@taken}
          label="Change partners"
          off={@fixed}
        />
      </div>
    </div>
    """
  end

  defp pair_note(%{ready: true}), do: "✓ ready"
  defp pair_note(%{away: true}), do: "away"
  defp pair_note(_seat), do: nil

  # The seat that takes the viewer to their next partner: the seat across
  # from the player after the one they have, in this game's seat order, so
  # that the taps come back round to the start. Only the viewer moves. nil
  # for someone not seated at the table.
  defp next_pairing_seat(seats, variant) do
    positions = Enum.with_index(seats)

    with {_me, mine} <- Enum.find(positions, fn {seat, _position} -> seat.you end) do
      others =
        positions
        |> Enum.reject(fn {seat, _position} -> seat.you end)
        |> Enum.sort_by(fn {seat, _position} -> seat.seat end)
        |> Enum.map(&elem(&1, 1))

      partner = Enum.find_index(others, &(&1 == Variant.across(variant, mine))) || -1
      next = Enum.at(others, rem(partner + 1, length(others)))
      Variant.across(variant, next)
    end
  end

  # Between hands the hand's bid, and what the bidders took, sits under the
  # headline, above the points. During one it is in the table's corner.
  defp render_facts(%{game_state: %{phase: :scoring, winning_bid: {bid, bidder, suit}}} = assigns)
       when bid > 0 do
    state = assigns.game_state
    team = Rules.team_for(state.player_ids, bidder, state.variant.sides)
    made = (state[:hand_points] || %{}) |> Map.get(team)

    assigns = assign(assigns, bid: bid, bidder: who(assigns, bidder), suit: suit, made: made)

    ~H"""
    <p id="hand-bid" class="hand-bid" aria-live="polite">
      <span class="facts-name">{@bidder}</span><span>bid {@bid}</span><.suit suit={@suit} /><span
        :if={@made}
        class="hand-made"
      >, made {@made}</span>
    </p>
    """
  end

  defp render_facts(assigns), do: ~H""

  attr :suit, :atom, required: true

  defp suit(assigns) do
    assigns = assign(assigns, :symbol, @symbols[assigns.suit])

    ~H"""
    <span
      :if={@symbol}
      class={["suit", @suit in [:hearts, :diamonds] && "suit-red"]}
      role="img"
      aria-label={Atom.to_string(@suit)}
    >{@symbol}</span>
    """
  end

  attr :suit, :atom, required: true

  # Trump keeps one corner of the table from the keep to the last trick, in
  # the same light chip the suit was bid with. Who bid is under their name,
  # and the bid is in the top bar during play.
  defp trump_chip(assigns) do
    assigns = assign(assigns, :symbol, @symbols[assigns.suit])

    ~H"""
    <div
      :if={@symbol}
      id="trump-chip"
      class={["trump-chip", @suit in [:hearts, :diamonds] && "red-suit"]}
    >
      <span class="trump-chip-suit" aria-hidden="true">{@symbol}</span>
      <span class="trump-chip-label">Trump<span class="sr-only">{@suit}</span></span>
    </div>
    """
  end

  # A bagged dealer did not win the bid: the others passed.
  defp won_bid(%{game_state: %{bagged: true}} = assigns) do
    {_, bidder, _} = assigns.game_state.winning_bid
    if bidder == assigns.user_id, do: "were bagged", else: "was bagged"
  end

  defp won_bid(_assigns), do: "won the bid"

  defp who(assigns, player_id) do
    if player_id == assigns.user_id, do: "You", else: assigns.game_state.player_map[player_id]
  end

  defp phase_title(:discard), do: "Discarding"
  defp phase_title(:scoring), do: "Hand results"
  defp phase_title(:final_scoring), do: "Game over"
  defp phase_title(phase), do: Phase.label(phase)

  # The pause bar covers the line, which keeps its place under it during a
  # hand.
  defp turn_message(%{paused: true, game_state: %{phase: :scoring}}), do: ""
  defp turn_message(%{paused: true}), do: "Paused"
  defp turn_message(%{watching: true}), do: "Watching bots"
  defp turn_message(%{auto_playing: true}), do: "Bot playing · Tap to resume"

  defp turn_message(%{game_state: %{phase: :discard}, confirm_discard_clicked: true}),
    do: "Cards kept · Waiting for others"

  defp turn_message(%{game_state: %{phase: :discard}}), do: "Your turn"

  # Everyone has bid: the bids stay up a moment before the keep.
  defp turn_message(
         %{
           game_state: %{
             phase: :bidding,
             current_player_id: nil,
             winning_bid: {bid, bidder, suit}
           }
         } =
           assigns
       )
       when bid > 0,
       do: "#{who(assigns, bidder)} #{won_bid(assigns)} · #{bid} #{@symbols[suit]}"

  defp turn_message(%{game_state: %{phase: :bidding, bagged: true}} = assigns)
       when assigns.user_id == assigns.game_state.current_player_id,
       do: "Bagged · Choose trump"

  defp turn_message(%{game_state: %{phase: :bidding, bagged: true, current_player_id: id}} = a)
       when is_binary(id),
       do: "#{a.game_state.player_map[id]} is bagged"

  defp turn_message(%{game_state: %{phase: :bidding}} = assigns)
       when assigns.user_id == assigns.game_state.current_player_id,
       do: "Your turn"

  # The hand's points are on the sheet and the totals in the top bar.
  defp turn_message(%{game_state: %{phase: :scoring}}), do: ""

  defp turn_message(%{game_state: %{phase: :final_scoring}} = assigns) do
    teams = team_summary(assigns)

    case winning_side(assigns, teams) do
      %{you: true, players: [_you]} -> "You win!"
      %{you: true} -> "Your team wins!"
      %{called: "opponents"} -> "Opponents win"
      %{players: [_one]} = side -> "#{side.names} wins"
      %{} = side -> "#{names(side.each)} win"
      nil -> "Game over"
    end
  end

  defp turn_message(%{game_state: %{phase: :playing, deal: %{}}} = assigns) do
    case who(assigns, assigns.game_state.dealing_player_id) do
      "You" -> "You deal"
      dealer -> "#{dealer} deals"
    end
  end

  defp turn_message(%{game_state: %{trick_winner_id: winner}} = assigns)
       when is_binary(winner) do
    "#{who(assigns, winner)} won the trick"
  end

  defp turn_message(assigns) do
    case assigns.game_state.current_player_id do
      nil -> ""
      id when id == assigns.user_id -> "Your turn"
      id -> "#{assigns.game_state.player_map[id]}'s turn"
    end
  end

  # Above the names on a paused table, whoever or whatever paused it: one
  # wide button that resumes the game. It takes the turn line's place, so it
  # covers nothing and nothing on the table moves. Paused for a friend who left, it says so,
  # and resuming puts a bot in their seat until they are back.
  attr :away, :list, required: true
  attr :ms_left, :integer, required: true

  defp pause_bar(assigns) do
    ~H"""
    <button id="pause-bar" type="button" class="pause-bar" phx-click="unpause">
      <span class="pause-bar-text">
        <span class="pause-bar-title">
          <svg class="pause-bar-mark" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M7 5h3.2v14H7zM13.8 5H17v14h-3.2z" />
          </svg>Paused
        </span>
        <span class="pause-bar-why">
          <span :if={@away != []} class="pause-bar-away">{names(@away)} left</span>
          <span
            id="pause-clock"
            class="pause-clock"
            phx-hook="PauseClock"
            data-ms-left={@ms_left}
            role="timer"
          >{clock_text(@ms_left)}</span>
        </span>
      </span>
      <span class="pause-bar-resume">
        <svg class="pause-icon" viewBox="0 0 24 24" aria-hidden="true">
          <path d="M8 5.2v13.6a.8.8 0 0 0 1.2.7l10.4-6.8a.8.8 0 0 0 0-1.4L9.2 4.5a.8.8 0 0 0-1.2.7z" />
        </svg>
        <span>{resume_words(@away)}</span>
      </span>
    </button>
    """
  end

  defp names([name]), do: name
  defp names(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  defp resume_words([]), do: "Resume"
  defp resume_words([_]), do: "Resume with bot"
  defp resume_words(_names), do: "Resume with bots"

  # The turn line in two weights: what is happening ("Your turn"), then,
  # lighter, what to do ("· Choose a card").
  attr :message, :string, required: true

  defp turn_words(assigns) do
    {head, rest} =
      case String.split(assigns.message, " · ", parts: 2) do
        [head, rest] -> {head, rest}
        [head] -> {head, nil}
      end

    assigns = assign(assigns, head: head, rest: rest)

    ~H"""
    <span class="turn-head">{@head}</span><span :if={@rest} class="turn-rest"> · {@rest}</span>
    """
  end

  # The seat is the viewer's to act on (their bid, their keep or their
  # card), no bot is holding it and the game is not paused.
  defp your_turn?(%{paused: true}), do: false
  defp your_turn?(%{auto_playing: true}), do: false

  defp your_turn?(%{game_state: %{phase: :discard}} = assigns),
    do: not assigns.confirm_discard_clicked

  defp your_turn?(%{game_state: %{phase: phase}} = assigns) when phase in [:bidding, :playing],
    do: assigns.game_state.current_player_id == assigns.user_id

  defp your_turn?(_assigns), do: false

  defp winning_side(%{game_state: state}, teams) do
    {_, bidder, _} = state.winning_bid
    bidders = bidder && side_of(teams, bidder)
    winner = Rules.winning_team(state.team_scores, bidders && bidders.team)
    Enum.find([teams.you | teams.others], &(&1.team == winner))
  end

  defp won_game?(assigns, teams), do: match?(%{you: true}, winning_side(assigns, teams))

  # How the hand just scored went for the viewer's side: won if it made its
  # bid or the bidders were set, read from the bidders' last history entry.
  defp hand_result(%{game_state: %{winning_bid: {bid, bidder, _}}}, teams) when bid > 0 do
    bidders = side_of(teams, bidder)

    case last_change_value(bidders.history) do
      nil -> nil
      change -> if change >= 0 == bidders.you, do: "won", else: "lost"
    end
  end

  defp hand_result(_assigns, _teams), do: nil

  defp game_result(%{game_state: %{phase: :final_scoring}} = assigns, teams),
    do: if(won_game?(assigns, teams), do: "won", else: "lost")

  defp game_result(_assigns, _teams), do: nil

  defp last_change_value([_ | _] = history) do
    with [_total, change] <- history |> List.last() |> String.split(" ", parts: 2),
         {value, ""} <- Integer.parse(change) do
      value
    else
      _ -> nil
    end
  end

  defp last_change_value(_history), do: nil

  # The live table's scores (never the Scores dialog's) ask the browser to
  # celebrate a win this view saw happen: the game, or else the hand.
  defp celebrate(%{in_dialog: true}), do: nil
  defp celebrate(%{scores_fresh: false}), do: nil
  defp celebrate(%{game_result: "won"}), do: "game"
  defp celebrate(%{game_result: nil, hand_result: "won"}), do: "hand"
  defp celebrate(_assigns), do: nil

  # The seats by where they sit from here: you (0), the next to play on your
  # left, and round the table (your partner, if you have one, is across) to
  # the player before you.
  defp seats(assigns) do
    state = assigns.game_state
    %{players: count, sides: sides} = state.variant
    me = Enum.find_index(state.player_ids, &(&1 == assigns.user_id))

    state.player_ids
    |> Enum.with_index()
    |> Enum.map(fn {id, index} ->
      position = rem(index - me + count, count)

      %{
        id: id,
        position: position,
        partner: position == sides,
        name: state.player_map[id],
        bot: id in state.bot_ids,
        on_turn: on_turn?(state, id),
        bidder: :bidder in seat_status(state, id),
        status: seat_status(state, id)
      }
    end)
    |> Enum.sort_by(& &1.position)
  end

  # While everyone keeps at once, the table waits on whoever has not yet.
  defp on_turn?(%{phase: :discard} = state, id), do: id not in state.received_discards_from
  defp on_turn?(state, id), do: id == state.current_player_id

  # What sits under a player's name. While bidding: their bid or pass, or
  # that they deal (the dealer bids last), or once the others have
  # passed, that they are bagged. After it, Bidder in place of
  # Dealer on whoever won the bid (the other seats put it on the name line,
  # as they do partner), and through the keep and the deal, how many cards
  # a player kept. The deal shows each count on the table once more; after
  # it, as at a real table, nobody's count is written down.
  defp seat_status(%{phase: :bidding} = state, id) do
    {_high, bidder, _suit} = state.winning_bid

    case Map.get(state.bids, id) do
      {0, _} -> [:pass]
      {bid, suit} -> [{:bid, bid, suit, id == bidder}]
      nil when id == state.dealing_player_id and state.bagged -> [:bagged]
      nil when id == state.dealing_player_id -> [:dealer]
      nil -> [:waiting]
    end
  end

  defp seat_status(state, id) do
    bid =
      case state.winning_bid do
        {bid, ^id, _suit} when bid > 0 -> [:bidder]
        _ -> []
      end

    bid ++ after_bid(state, id, Map.get(state[:kept] || %{}, id), bid == [])
  end

  # The count kept through the keep and the deal; in the tricks, the star.
  defp after_bid(%{phase: :discard}, _id, kept, _) when is_integer(kept), do: [{:kept, kept}]
  defp after_bid(%{phase: :discard}, _id, nil, true = _no_bid), do: [:waiting]

  defp after_bid(%{phase: :playing, deal: %{}}, _id, kept, _) when is_integer(kept),
    do: [{:kept, kept}]

  defp after_bid(%{phase: :playing} = state, id, _kept, _), do: high(state, id)
  defp after_bid(_state, _id, _kept, _), do: []

  # In the tricks, a star on whoever played the high trump so far, the card
  # itself being in the top bar.
  defp high(%{high_trump: %{card: %Card{}, player_id: id}}, id), do: [:high]
  defp high(_state, _id), do: []

  attr :status, :list, required: true

  defp seat_status_line(assigns) do
    ~H"""
    <span class="seat-status">
      <%= for {part, at} <- Enum.with_index(@status) do %>
        <span :if={at > 0} class="seat-sep" aria-hidden="true">·</span>
        <%= case part do %>
          <% {:bid, bid, suit, high} -> %>
            <span class={["seat-bid", !high && "outbid"]}>{bid} <.suit suit={suit} /></span>
          <% :pass -> %>
            <span class="seat-pass">Pass</span>
          <% :dealer -> %>
            <span class="seat-note">Dealer</span>
          <% :bagged -> %>
            <span class="seat-note">Bagged</span>
          <% :bidder -> %>
            <span class="seat-note">Bidder</span>
          <% :high -> %>
            <span class="seat-high">
              <span aria-hidden="true">★<span class="seat-high-word"> High</span></span>
              <span class="sr-only">High card</span>
            </span>
          <% {:kept, kept} -> %>
            <span class="seat-kept">Kept {kept}</span>
          <% :waiting -> %>
            <span class="seat-waiting" aria-label="Not yet">–</span>
        <% end %>
      <% end %>
    </span>
    """
  end

  # The other players in one row that holds its place for the whole hand:
  # bidding, keeping and every trick, from the left round as they sit.
  defp render_seats(assigns) do
    assigns = assign(assigns, :seats, assigns |> seats() |> Enum.reject(&(&1.position == 0)))

    ~H"""
    <div
      id="seat-row"
      class={["seat-row", "seats-#{@game_state.variant.players}"]}
      aria-label="Players"
    >
      <div
        :for={seat <- @seats}
        id={"seat-chip-#{seat.position}"}
        class={[
          "seat-chip",
          "seat-#{seat.position}",
          seat.on_turn && "seat-on-turn",
          seat.id == @game_state.trick_winner_id && "trick-winner"
        ]}
      >
        <p class="seat-name">
          <span class="seat-name-text" title={seat.name}>{seat.name}</span>
          <span :if={seat.partner and !seat.bidder} class="seat-tag seat-tag-partner"><span class="seat-dot">· </span>partner</span>
          <span :if={seat.bot} class="seat-tag seat-tag-bot"><span class="seat-dot">· </span>bot</span>
          <span :if={seat.bidder} class="seat-tag seat-tag-bidder"><span class="seat-dot">· </span>bidder</span>
        </p>
        <p class="seat-line"><.seat_status_line status={seat.status -- [:bidder]} /></p>
      </div>
    </div>
    """
  end

  # Where the trick is played, as the seats sit: your partner's card at the
  # top, yours at the bottom, left and right between them. Trump keeps the
  # top-left corner. With another number of players the cards lie under the
  # names, yours below them. The places are set out from the keep on, so the first
  # card lands on a table that is already there.
  #
  # Before the first lead the dealer deals (`Website45sV3.Game.Deal`): the
  # only time cards lie face down on the table. Each other player's place
  # holds their hand, the cards they kept and the cards thrown to them, the
  # dealer's the pack. The counts kept stay under the names, as in the keep.
  # Yours is dealt into your hand (see `deal.mjs`).
  defp render_trick(assigns) do
    state = assigns.game_state
    played = Map.new(state.played_cards, &{&1.player_id, &1.card})
    deal = state[:deal]

    assigns =
      assigns
      |> assign(:deal, deal)
      |> assign(:back, ~p"/images/cards/back-red.png")
      |> assign(
        :seats,
        Enum.map(seats(assigns), fn seat ->
          Map.merge(seat, %{card: played[seat.id], deal: deal && seat_deal(state, deal, seat.id)})
        end)
      )

    ~H"""
    <div
      id="table"
      class={[
        "trick",
        "seats-#{@game_state.variant.players}",
        @game_state.trick_winner_id && "trick-done",
        @deal && "trick-deal"
      ]}
      aria-label="Current trick"
    >
      <div
        :for={seat <- @seats}
        id={"seat-#{seat.position}"}
        class={[
          "trick-slot",
          "slot-#{seat.position}",
          @game_state.phase == :playing && seat.on_turn && "seat-on-turn",
          seat.id == @game_state.trick_winner_id && "trick-winner"
        ]}
      >
        <%= cond do %>
          <% seat.card -> %>
            <img
              class="card"
              src={get_image_location({seat.card.value, seat.card.suit})}
              alt={"#{seat.name} played the #{Card.to_string(seat.card)}"}
              phx-value-card={card_dom_value(seat.card)}
              width="160"
              height="245"
              decoding="sync"
            />
          <% seat.deal -> %>
            <div class={["deal-spot", seat.deal.dealer && "deal-dealer"]}>
              <span :if={seat.position != 0} class="deal-hand" aria-hidden="true">
                <span :for={_ <- 1..seat.deal.kept//1} class="deal-card"></span>
                <span :for={at <- seat.deal.throws} class="deal-card" data-deal-at={at}></span>
              </span>
              <span :if={seat.deal.dealer} id="deal-pack" class="deal-pack" aria-hidden="true">
                <span :for={_ <- 1..4} class="deal-card"></span>
              </span>
            </div>
          <% true -> %>
            <div class="empty-card" aria-label={"#{seat.name} has not played"}></div>
        <% end %>
      </div>
      <.trump_chip suit={@game_state.trump} />
      <%!-- Cards in flight (deal.mjs). --%>
      <div :if={@deal} id="deal-layer" class="deal-layer" phx-update="ignore" aria-hidden="true">
      </div>
      <span
        :if={@deal}
        id="deal-clock"
        phx-hook="Deal"
        data-elapsed={@deal.elapsed}
        data-total={@deal.total}
        data-flight={@deal.flight}
        data-back={@back}
        hidden
      ></span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :class, :string, required: true

  defp redeal_button(assigns) do
    ~H"""
    <button id={@id} type="button" class={["redeal-button", @class]} phx-click="redeal">
      <svg viewBox="0 0 24 24" aria-hidden="true">
        <path d="M20 12a8 8 0 1 1-2.34-5.66" />
        <path d="M20 4v5h-5" />
      </svg>
      <span>Redeal</span>
    </button>
    """
  end

  defp render_bidding_buttons(assigns) do
    {current_bid, _, _} = assigns.game_state.winning_bid
    is_current_player = assigns.user_id == assigns.game_state.current_player_id

    assigns =
      assigns
      |> assign(:current_bid, current_bid)
      |> assign(
        :can_control,
        is_current_player and not assigns.auto_playing and not assigns.paused
      )
      |> assign(:bid_values, @bid_values)
      |> assign(:suit_symbols, @suit_symbols)
      |> assign(:bid_step, bid_step(assigns))
      |> assign(:bid_marks, bid_marks(assigns))
      |> then(fn a ->
        if a.game_state.bagged and is_current_player, do: assign(a, :selected_bid, "15"), else: a
      end)

    ~H"""
    <div id="bidding-panel" class="bidding-panel">
      <div class="bid-keys">
        <button
          type="button"
          id="pass-bid-button"
          class={["bid-key pass-key", @selected_suit == "pass" && "active"]}
          phx-click="set_bid_pass"
          aria-pressed={to_string(@selected_suit == "pass")}
          disabled={not @can_control or @game_state.bagged}
        >
          Pass<span class="key-check" aria-hidden="true">✓</span>
        </button>
        <div
          class={["bid-numbers", @bid_step == {:bid, :bid} && "step-target"]}
          role="group"
          aria-label="Bid amount"
        >
          <%!-- A tap is lost if the patch between its press and release
               takes the key out of the page, even to put it back: so
               the keys have ids (or the patch builds new ones), and a
               step mark comes after them (before them, its coming and
               going moves them). --%>
          <%= for bid <- @bid_values do %>
            <% available = Rules.bid_allowed?(bid, @current_bid) and @can_control %>
            <button
              type="button"
              id={"bid-number-#{bid}"}
              class={["bid-key", @selected_bid == Integer.to_string(bid) && "active"]}
              phx-click="set_bid_number"
              phx-value-bid-number={bid}
              aria-pressed={to_string(@selected_bid == Integer.to_string(bid))}
              disabled={(@game_state.bagged and bid != 15) or not available}
            >
              {bid}<span class="key-check" aria-hidden="true">✓</span>
            </button>
          <% end %>
          <TableHelp.step_mark
            :if={{:bid, :bid} in @bid_marks}
            id="step-bid"
            flow={:bid}
            step={:bid}
            class={["step-above", "step-at-#{lowest_bid_col(@bid_values, @current_bid)}"]}
          />
        </div>
        <div
          class={["bid-suits", match?({_, :trump}, @bid_step) && "step-target"]}
          role="group"
          aria-label="Trump suit"
        >
          <%= for {suit, symbol, color} <- @suit_symbols do %>
            <button
              type="button"
              id={"bid-suit-#{suit}"}
              class={["bid-key", color == "red" && "red-suit", @selected_suit == suit && "active"]}
              phx-click="set_bid_suit"
              phx-value-bid-suit={suit}
              aria-label={capitalize_first(suit)}
              aria-pressed={to_string(@selected_suit == suit)}
              disabled={not @can_control}
            >
              {symbol}<span class="key-check" aria-hidden="true">✓</span>
            </button>
          <% end %>
          <TableHelp.step_mark
            :for={{flow, :trump} <- @bid_marks}
            id="step-trump"
            flow={flow}
            step={:trump}
            point="up"
            class="step-below"
          />
        </div>
      </div>
    </div>
    """
  end

  # The mark for a bid amount points at the lowest bid there is to make, never
  # 30: its place as a count of keys from the right of the row.
  defp lowest_bid_col(bid_values, current_bid) do
    index = Enum.find_index(bid_values, &Rules.bid_allowed?(&1, current_bid)) || 0
    length(bid_values) - 1 - index
  end

  # The step of a bid its marks point at, as `{flow, step}` for
  # `TableHelp.step_mark/1`; nil while they are not shown.
  defp bid_step(%{coach: :bid, selected_suit: "pass"}), do: {:pass, :confirm}

  defp bid_step(%{coach: :bid, game_state: %{bagged: true}, selected_suit: suit}),
    do: {:bagged, if(suit, do: :confirm, else: :trump)}

  defp bid_step(%{coach: :bid, selected_bid: nil}), do: {:bid, :bid}
  defp bid_step(%{coach: :bid, selected_suit: nil}), do: {:bid, :trump}
  defp bid_step(%{coach: :bid}), do: {:bid, :confirm}
  defp bid_step(_assigns), do: nil

  # The marks on the bid keys: the step being made, or, with a bot in the
  # seat or the game paused on the clock, each key to have tapped.
  defp bid_marks(%{review: :bid, game_state: %{bagged: true}}), do: [{:bagged, :trump}]
  defp bid_marks(%{review: :bid}), do: [{:bid, :bid}, {:bid, :trump}]
  defp bid_marks(assigns), do: List.wrap(bid_step(assigns))

  defp bid_selection_complete?(nil, _suit), do: false
  defp bid_selection_complete?(_bid, nil), do: false
  defp bid_selection_complete?("0", suit), do: suit == "pass"
  defp bid_selection_complete?(_bid, suit), do: suit != "pass"

  defp bid_summary(%{bid_error: error}) when is_binary(error), do: error

  # Bagged: the top bar already says so, and 15 is the only bid.
  defp bid_summary(%{game_state: %{bagged: true}, selected_suit: nil}), do: ""

  defp bid_summary(%{selected_bid: nil, selected_suit: suit}) when suit not in [nil, "pass"],
    do: "#{symbol(suit)} · choose a bid"

  defp bid_summary(%{selected_bid: bid, selected_suit: nil}) when not is_nil(bid),
    do: "#{bid} · choose trump"

  # A whole bid, or none, needs no words: the buttons show it.
  defp bid_summary(_assigns), do: ""

  defp symbol(suit), do: @symbols[parse_suit!(suit)]

  # Sorted the way most players hold their cards: trump (with the ace of
  # hearts) first, best to worst, then the other suits by colour.
  defp sort_hand(hand, trump) do
    suits = @suit_display_order[trump]

    Enum.sort_by(hand, fn card ->
      cond do
        trump && Card.trump?(card, trump) ->
          {0, -Card.eval_trump({card.suit, card.value}, trump)}

        # Before trump is named the ace of hearts still outranks its suit.
        Card.ace_of_hearts?(card) ->
          {1 + Enum.find_index(suits, &(&1 == :hearts)), -100}

        true ->
          {1 + Enum.find_index(suits, &(&1 == card.suit)),
           -Card.eval_offsuite({card.suit, card.value})}
      end
    end)
  end

  defp hand_cards(state, locked, my_turn) do
    deal_at = dealt_times(state)

    state.hand
    |> sort_hand(state.trump)
    |> Enum.map(fn card ->
      legal = state.legal_moves == [] or card in state.legal_moves

      %{
        card: card,
        deal_at: deal_at[card],
        value: card_dom_value(card),
        name: Card.to_string(card),
        playable: not locked and (state.phase != :playing or legal),
        # Only cards you may not play on your own turn are dimmed; a hand
        # that is waiting stays readable.
        illegal: state.phase == :playing and my_turn and not legal
      }
    end)
  end

  # While the deal is shown: card => when it leaves the pack for your hand.
  defp dealt_times(%{deal: %{dealt: dealt}}), do: Map.new(dealt)
  defp dealt_times(_state), do: %{}

  # Whether the hand's cards are out of reach: someone else's turn, a bot
  # in the seat, cards already kept, the bidding (cards are not chosen) or
  # a paused game.
  defp hand_locked?(assigns, my_turn) do
    state = assigns.game_state

    assigns.paused or assigns.auto_playing or assigns.confirm_discard_clicked or
      state.phase == :bidding or (state.phase == :playing and not my_turn)
  end

  # A bagged dealer's bid is 15; only the suit is theirs to choose.
  defp bagged_bid(%{game_state: %{bagged: true}, selected_suit: suit} = assigns, true)
       when suit != "pass",
       do: assign(assigns, :selected_bid, "15")

  defp bagged_bid(assigns, _my_turn), do: assigns

  defp render_player_hand(assigns) do
    state = assigns.game_state
    my_turn = state.current_player_id == assigns.user_id
    in_control = my_turn and not assigns.auto_playing and not assigns.paused
    locked = hand_locked?(assigns, my_turn)

    assigns =
      assigns
      |> assign(:cards, hand_cards(state, locked, in_control))
      |> assign(:hand_locked, locked)
      |> assign(:can_bid, in_control)
      # Your own line has no "not yet" dash: the turn line says it is on you.
      |> assign(:my_status, seat_status(state, assigns.user_id) -- [:waiting])
      |> assign(:selection_version, hand_selection_version(assigns))
      # The mark on the cards: the step being made, or the one to have made.
      |> assign(:hand_flow, Enum.find([assigns.coach, assigns.review], &(&1 in [:keep, :play])))
      |> bagged_bid(my_turn)

    ~H"""
    <section
      id="player-hand"
      class="hand-panel"
      phx-hook="CardSelection"
      aria-label="Your hand"
      data-phase={Phase.label(@game_state.phase)}
      data-locked={to_string(@hand_locked)}
      data-auto-playing={to_string(@auto_playing)}
      data-confirmed={to_string(@confirm_discard_clicked)}
      data-selection-version={@selection_version}
      data-min-keep={@game_state.variant.min_keep}
    >
      <p class="hand-seat">
        <span class="hand-seat-me">
          <span class="seat-name-text">You</span>
          <span :if={@my_status != []} class="seat-sep" aria-hidden="true">·</span>
          <.seat_status_line status={@my_status} />
        </span>
        <TableHelp.step_mark
          :if={@hand_flow}
          id="step-cards"
          flow={@hand_flow}
          step={:cards}
          class="step-beside step-before-pick"
        />
      </p>
      <div
        class={["player-hand", if(length(@cards) > 5, do: "player-hand-eight", else: "hand-fan")]}
        data-count={length(@cards)}
      >
        <%!-- Holds the hand's height once the last card has been played. --%>
        <span :if={@cards == []} class="hand-placeholder" aria-hidden="true"></span>
        <%= for card <- @cards do %>
          <button
            type="button"
            id={"card-button-#{card.value}"}
            class="card-button"
            data-card={card.value}
            data-deal-at={card.deal_at}
            aria-label={card.name}
            aria-pressed="false"
            aria-disabled={to_string(not card.playable)}
            disabled={not card.playable}
          >
            <img
              id={"hand-card-#{card.value}"}
              src={get_image_location({card.card.value, card.card.suit})}
              alt={card.name}
              class={["card", card.illegal && "grayed-out"]}
              data-card-value={card.value}
              width="160"
              height="245"
              decoding="sync"
              draggable="false"
            />
            <span class="card-check" aria-hidden="true">✓</span>
          </button>
        <% end %>
      </div>
      {render_hand_action(assigns)}
    </section>
    """
  end

  # The one action under the hand: Resume while a bot has the seat, Confirm
  # while bidding, otherwise keep/discard counts or Play Card.
  defp render_hand_action(assigns) do
    ~H"""
    <%= cond do %>
      <% @auto_playing -> %>
        <p class="selection-summary"></p>
        <div class="hand-actions">
          <button
            type="button"
            id="resume-control-overlay"
            class="blue-button hand-action"
            phx-click="resume_control"
            phx-disable-with="Resuming…"
            phx-mounted={JS.focus()}
          >Resume playing</button>
        </div>
      <% @paused and @can_pause -> %>
        <p class="selection-summary"></p>
        <div class="hand-actions">
          <button
            type="button"
            id="resume-game-button"
            class="blue-button hand-action"
            phx-click="unpause"
          >{if @away == [], do: "Resume game", else: resume_words(@away)}</button>
        </div>
      <% @game_state.phase == :bidding -> %>
        <p class="selection-summary" aria-live="polite">{bid_summary(assigns)}</p>
        <div class={["hand-actions", @can_redeal && "with-redeal"]}>
          <.redeal_button :if={@can_redeal} id="redeal-button" class="redeal-side" />
          <button
            type="button"
            id="confirm-bid-button"
            class={[
              "blue-button hand-action",
              match?({_, :confirm}, bid_step(assigns)) && "step-target"
            ]}
            phx-click="confirm_bid"
            phx-disable-with="Sending…"
            disabled={not @can_bid or not bid_selection_complete?(@selected_bid, @selected_suit)}
          >{if @selected_suit == "pass", do: "Confirm Pass", else: "Confirm Bid"}</button>
          <%!-- After the button, as on the bid keys (render_bidding_buttons). --%>
          <TableHelp.step_mark
            :if={match?({_, :confirm}, bid_step(assigns))}
            id="step-confirm"
            flow={elem(bid_step(assigns), 0)}
            step={:confirm}
            class="step-above"
          />
        </div>
      <% true -> %>
        <p id="selection-summary" class="selection-summary" aria-live="polite"></p>
        <div class="hand-actions">
          <button
            :if={@game_state.phase == :discard}
            type="button"
            id="confirm-discard-button"
            class="blue-button hand-action"
            data-hand-action="confirm_discard"
            disabled
          >Choose cards to keep</button>
          <button
            :if={@game_state.phase == :playing}
            type="button"
            id="play-card-button"
            class="blue-button hand-action"
            data-hand-action="play-card"
            disabled
          >Play Card</button>
          <TableHelp.step_mark
            :if={@coach in [:keep, :play]}
            id="step-confirm"
            flow={@coach}
            step={:confirm}
            class="step-above step-after-pick"
          />
        </div>
    <% end %>
    """
  end

  # A seat's part in the deal: how many cards it kept, when each card
  # thrown to it leaves the pack, and whether it deals.
  defp seat_deal(state, deal, id) do
    %{
      kept: Map.get(state[:kept] || %{}, id, 5),
      throws: for(%{to: ^id, at: at} <- deal.throws, do: at),
      dealer: id == state.dealing_player_id
    }
  end

  # The game's sides, the viewer's and the others in seat order. A side is
  # written by its players' names, except the other two of a game between
  # two teams, who are the opponents ("Them" in the top bar).
  defp team_summary(assigns) do
    %{variant: variant} = state = assigns.game_state

    {[you], others} =
      variant
      |> Variant.teams()
      |> Enum.with_index()
      |> Enum.map(fn {key, side} ->
        players = side_players(state, side)
        each = Enum.map(players, &state.player_map[&1])
        names = Enum.join(each, ", ")

        %{
          team: key,
          you: assigns.user_id in players,
          players: players,
          each: each,
          names: names,
          partner: partner_of(state, players, assigns.user_id),
          short: names,
          called: names,
          score: state.team_scores[key],
          history: state.history[key]
        }
      end)
      |> Enum.split_with(& &1.you)

    others =
      if two_teams?(variant),
        do: Enum.map(others, &%{&1 | short: "Them", called: "opponents"}),
        else: others

    called = if Variant.partners?(variant), do: "your team", else: "you"
    %{you: %{you | short: "You", called: called}, others: others}
  end

  defp partner_of(state, players, user_id),
    do: Enum.find_value(players, &(&1 != user_id && state.player_map[&1]))

  defp side_players(%{variant: variant, player_ids: ids}, side) do
    for {id, seat} <- Enum.with_index(ids), Variant.side(variant, seat) == side, do: id
  end

  defp two_teams?(variant), do: Variant.partners?(variant) and variant.sides == 2

  defp render_scoring(assigns) do
    teams = team_summary(assigns)

    sides = [teams.you | teams.others]
    rows = sides |> Enum.map(& &1.history) |> Enum.zip_with(& &1) |> Enum.reverse()
    variant = assigns.game_state.variant

    assigns =
      assigns
      |> assign(:sides, Enum.map(sides, &side_heading(&1, variant)))
      |> assign(:stacked, length(sides) > 3)
      |> assign(:rows, rows)
      |> assign(:in_dialog, Map.get(assigns, :in_dialog, false))
      |> assign(:rematch, assigns.game_state[:rematch_id] != nil)
      |> assign(:table_open, assigns.game_state[:table_open] == true)
      |> assign(:games, games_won(assigns, teams))
      |> assign(:pairs, next_seats(assigns))
      |> assign(:ready, assigns.game_state[:ready] == true)
      |> assign(:can_start, assigns.game_state[:can_start] == true)
      |> assign(:started_without, Map.get(assigns, :started_without, false))
      |> assign_again()
      |> then(fn a ->
        # Only a friend table's players are sent on from the final scores.
        stays = a.game_state.phase == :final_scoring and (a.table_open or not a.rematch)
        counted = not a.in_dialog and not stays
        assign(a, :seconds, if(counted, do: countdown_seconds(a.game_state.phase), else: nil))
      end)
      |> assign(:hand_result, hand_result(assigns, teams))
      |> assign(:game_result, game_result(assigns, teams))
      |> then(&assign(&1, :celebrate, celebrate(&1)))

    ~H"""
    <div
      id={if !@in_dialog, do: "scoring-panel"}
      class="scoring-panel"
      phx-hook={if !@in_dialog, do: "Celebrate"}
      data-hand={length(@rows)}
      data-hand-result={@hand_result}
      data-game-result={@game_result}
      data-celebrate={@celebrate}
    >
      <%!-- The latest hand's row is the game score; no separate totals. --%>
      <div
        class={["score-history score-sheet", "sides-#{length(@sides)}"]}
        tabindex="0"
        aria-label="Score history, latest hand first"
      >
        <table>
          <thead>
            <tr>
              <th
                :for={side <- @sides}
                scope="colgroup"
                colspan={if @stacked, do: 1, else: 2}
                class={if side.you, do: "score-you", else: "score-split"}
              >
                <span class="score-side-name" title={side.head}>{side.head}</span>
                <small :if={side.small} title={side.small}>{side.small}</small>
              </th>
            </tr>
            <tr :if={!@stacked} class="score-cols">
              <%= for side <- @sides do %>
                <th scope="col" class={!side.you && "score-split"}>
                  <span class="sr-only">Score</span>
                </th>
                <th scope="col"><span class="sr-only">This hand</span></th>
              <% end %>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <.score_cells
                :for={{entry, at} <- Enum.with_index(row)}
                entry={entry}
                you={at == 0}
                stacked={@stacked}
              />
            </tr>
            <tr :if={@rows == []}>
              <td colspan={if @stacked, do: length(@sides), else: length(@sides) * 2}>
                No hands scored yet.
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <%!-- The next pairs first, then the Games tally under them. --%>
      <.next_pairs
        :if={@pairs && not @in_dialog}
        seats={@pairs}
        variant={@game_state.variant}
        swap={@table_open}
        fixed={@started_without}
      />
      <p
        :if={@games && (@in_dialog or @game_state.phase == :final_scoring)}
        class="table-tally"
      >
        Games:
        <%= for {{name, won}, at} <- Enum.with_index(@games) do %>
          {if at > 0, do: "· "}{name} <strong>{won}</strong>
        <% end %>
      </p>
      <p :if={@seconds} class="game-hint">
        {if @game_state.phase == :final_scoring, do: "Leaving in", else: "Next hand in"}
        <span
          id="scoring-countdown"
          phx-hook="ScoringCountdown"
          data-seconds={@seconds}
          data-paused={to_string(@paused)}
        >{@seconds}</span>s
      </p>
      <div
        :if={@game_state.phase == :final_scoring and not @in_dialog}
        class={["final-actions", @shared && "final-actions-shared"]}
      >
        <button
          :if={@table_open}
          id="next-game-button"
          type="button"
          class={["blue-button", "next-game-button", @ready && "ready-button"]}
          aria-pressed={to_string(@ready)}
          phx-click={next_game_tap(assigns)}
        >{next_game_label(assigns)}</button>
        <button
          :if={@again}
          id="play-again-button"
          type="button"
          class={["blue-button", "next-game-button", @ready && "ready-button"]}
          aria-pressed={@shared && to_string(@ready)}
          phx-click={if @rematch, do: "play_again", else: next_game_tap(assigns)}
        >
          <svg
            :if={not @ready and not @started_without}
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2.5"
            stroke-linecap="round"
            stroke-linejoin="round"
            aria-hidden="true"
          >
            <path d="M20 12a8 8 0 1 1-2.5-5.8M20 3v5h-5" />
          </svg>
          <span>{if @ready or @started_without, do: next_game_label(assigns), else: "Play again"}</span>
        </button>
        <button
          :if={not @table_open}
          type="button"
          class={["blue-button", @again && "pass-button"]}
          phx-click="exit_game"
        >Back to lobby</button>
        <button
          :if={@can_start and not @started_without and @pairs}
          id="start-now-button"
          type="button"
          class="blue-button"
          phx-click="start_now"
        ><span>{start_label(@pairs)}</span></button>
      </div>
    </div>
    """
  end

  # Whether the final scores offer Play again, and whether it has others to
  # wait for (`shared`): a public game can be played again by its people and
  # bots, a friend table's on a slot being replaced from the lobby it
  # gathers in.
  defp assign_again(%{rematch: true} = assigns),
    do: assign(assigns, again: not assigns.table_open, shared: false)

  defp assign_again(assigns) do
    shared = assigns.pairs != nil
    assign(assigns, again: shared or alone_with_bots?(assigns), shared: shared)
  end

  # The table's one button on its final scores. It stays the same button
  # when the others start without this player, so a press already on its
  # way joins their game.
  defp next_game_tap(%{started_without: true}), do: "join_game"
  defp next_game_tap(%{ready: true}), do: "not_ready"
  defp next_game_tap(_assigns), do: "next_game"

  # Half as wide beside Back to lobby: one line, so the buttons keep their size.
  defp next_game_label(%{started_without: true, shared: true}), do: "Join game →"
  defp next_game_label(%{started_without: true}), do: "Join game in progress →"
  defp next_game_label(%{ready: true, pairs: pairs}), do: ready_count(pairs)
  defp next_game_label(_assigns), do: "Ready for next game"

  # The pressed Next game button: how many of the table's seats are ready.
  defp ready_count(nil), do: "Ready ✓"
  defp ready_count(seats), do: "Ready #{Enum.count(seats, & &1.ready)}/#{length(seats)} ✓"

  # Whose seats a bot takes if the ready players start now.
  defp start_label(seats) do
    case for seat <- seats, not seat.bot and not seat.ready, do: seat.name do
      [name] -> "Start with bot for #{name} →"
      names when length(names) > 3 -> "Start with #{length(names)} bots →"
      names -> "Start with bots for #{Enum.join(names, ", ")} →"
    end
  end

  # Games won at a private table, as `{name, count}`, yours first, once one
  # is decided. With more than two sides, only the others who have won one.
  defp games_won(%{game_state: state}, teams) do
    tally = state[:tally] || %{}

    if state[:rematch_id] != nil and Enum.any?(tally, &won_any?/1) do
      others = for side <- teams.others, do: {side.short, Map.get(tally, side.team, 0)}
      others = if match?([_], others), do: others, else: Enum.filter(others, &won_any?/1)
      [{"You", Map.get(tally, teams.you.team, 0)} | others]
    end
  end

  defp won_any?({_side, won}), do: won > 0

  # What stands over a side's scores: whose they are, and in smaller type
  # the players of a team that is not called by its names.
  defp side_heading(side, variant) do
    {head, small} =
      cond do
        two_teams?(variant) -> {if(side.you, do: "You", else: "Opponents"), side.names}
        side.you -> {"You", partner_name(side)}
        true -> {hd(side.each), side.each |> tl() |> List.first()}
      end

    %{you: side.you, head: head, small: small}
  end

  # On your own side of three, the other one: "You" is already there.
  defp partner_name(%{each: [_you]}), do: nil
  defp partner_name(%{partner: name}), do: name

  # A history entry is "<total> <change>", e.g. "35 +15" or "-20 -20":
  # one side's total and that hand's points, side by side.
  attr :entry, :string, default: nil
  attr :you, :boolean, default: false
  # Four sides or more: the hand's points under the total, not beside it.
  attr :stacked, :boolean, default: false

  defp score_cells(assigns) do
    {total, change} =
      case String.split(assigns.entry || "", " ", parts: 2) do
        [total, change] -> {total, change}
        _ -> {nil, nil}
      end

    assigns = assign(assigns, total: total, change: change)

    ~H"""
    <td :if={@stacked} class={if @you, do: "score-you", else: "score-split"}>
      <span class={["score-total", @you && "score-you"]}>{if @total, do: minus(@total), else: "—"}</span>
      <span class={["score-change", @you && "score-you"]}>{if @change, do: minus(@change), else: "—"}</span>
    </td>
    <td :if={!@stacked} class={if @you, do: "score-you score-total", else: "score-split score-total"}>
      {if @total, do: minus(@total), else: "—"}
    </td>
    <td :if={!@stacked} class={["score-change", @you && "score-you"]}>
      {if @change, do: minus(@change), else: "—"}
    </td>
    """
  end

  defp minus(text), do: String.replace(text, "-", "−")

  # The countdown mirrors the game process' own timers, so it reads the
  # same :game_timings config instead of duplicating the numbers.
  defp countdown_seconds(:scoring), do: div(GameController.timing(:scoring_display), 1000)

  defp countdown_seconds(:final_scoring),
    do: div(GameController.timing(:final_scoring_timeout), 1000)

  defp countdown_seconds(_phase), do: nil

  defp hand_selection_version(assigns) do
    hand_signature = Enum.map_join(assigns.game_state.hand, ",", &card_dom_value/1)

    Enum.join(
      [
        assigns.game_state.phase,
        assigns.game_state.current_player_id || "none",
        hand_signature,
        to_string(assigns.confirm_discard_clicked),
        to_string(assigns.auto_playing),
        # A pause drops a selection rather than leaving it on locked cards.
        to_string(assigns.paused)
      ],
      "|"
    )
  end

  defp dispatch_game(socket, message) do
    case GameController.dispatch(socket.assigns.game_id, message) do
      :ok ->
        socket

      {:error, :game_not_found} ->
        game_gone(socket)
    end
  end

  # A friend table that closed opens again from its link.
  defp game_gone(socket) do
    case TableCodes.of_game(socket.assigns.game_id) do
      code when is_binary(code) ->
        redirect(socket, to: TableLink.path(code))

      nil ->
        socket
        |> put_flash(:error, "Game no longer exists.")
        |> redirect(to: ~p"/play")
    end
  end

  defp card_dom_value(%Card{} = card), do: Card.encode(card)

  defp optional_atom_to_string(value) when is_atom(value) and not is_nil(value) do
    Atom.to_string(value)
  end

  defp optional_atom_to_string(_), do: ""

  def get_image_location({value, suit}) do
    "/images/cards/#{Card.card_to_filename({value, suit})}.png"
  end

  @valid_suits %{
    "hearts" => :hearts,
    "diamonds" => :diamonds,
    "clubs" => :clubs,
    "spades" => :spades
  }

  defp parse_suit!(suit) when is_binary(suit) do
    case Map.fetch(@valid_suits, suit) do
      {:ok, atom} -> atom
      :error -> raise ArgumentError, "invalid suit: #{inspect(suit)}"
    end
  end

  def capitalize_first(str) when is_binary(str) and byte_size(str) > 0 do
    first_char = String.slice(str, 0..0)
    rest_of_string = String.slice(str, 1..-1//1)
    String.upcase(first_char) <> rest_of_string
  end

  def capitalize_first(_), do: ""
end
