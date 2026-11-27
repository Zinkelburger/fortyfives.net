defmodule Website45sV3Web.QueueLive do
  @moduledoc """
  The lobby page.

  `/play` shows the public matchmaking queue (plus a "Play a Friend" tab for
  creating private lobbies) and `/play/private/:id` shows one private lobby.
  Once the lobby's table is playing, the same link shows the table: someone
  who comes late takes a bot's seat there for its next game (see
  `GameController.table/1`).
  Queue membership is owned by `QueueStarter` / `PrivateQueueManager`; the
  list of who is waiting is rendered from `Presence`, keyed by session user
  id so a player with two tabs open still shows as one card.
  """
  use Website45sV3Web, :live_view
  require Logger

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueStarter
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Slot
  alias Website45sV3.Turnstile
  alias Website45sV3Web.Presence
  alias Website45sV3Web.SiteTracking
  alias Website45sV3Web.SlotRouting

  # A player only ever needs 3 bots to fill their game, so that is the cap on
  # bots one session can have waiting in a queue. The global process cap
  # lives in BotSupervisor.
  @max_bots_per_requester 3

  # Most of the time nobody else is on their way to the public queue, and a
  # player who does not know that waits and then leaves. After this long in
  # the queue the page points at "Add a bot".
  @bot_hint_after_ms 10_000

  @tabs ~w(public private)

  @public_title "Play 45s Online | Join a Forty Fives Card Game Free"
  @private_title "Private Game | Play 45s Online Free"
  @invalid_link_message "That private game link is invalid or has expired."
  @active_game_message "Rejoin or abandon your current game first."

  def mount(params, session, socket) do
    user_id = session_user_id(session)
    Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user_id}")

    socket =
      assign(socket,
        user_id: user_id,
        display_name: display_name(socket.assigns.current_user),
        client_ip: client_ip(socket) || "session:#{user_id}",
        in_queue: false,
        queue_joined_at: nil,
        bot_hint: false,
        bot_hint_timer: nil,
        private_id: nil,
        seating: [],
        table: nil,
        table_lobby: nil,
        tab: "public",
        handoff: nil
      )

    handoff = handoff_from(params, user_id)

    case socket.assigns.live_action do
      :private_game -> mount_private(socket, params["id"], handoff, params["r"])
      _ -> mount_public(assign(socket, handoff: if(handoff && handoff.lobby == nil, do: handoff)))
    end
  end

  # A deploy moved this page from the other blue/green slot (see
  # Website45sV3.Slot): `h` says where the player sat, `r` that a finished
  # private game offered this lobby for another one.
  defp handoff_from(%{"h" => token}, user_id) do
    case Slot.verify_handoff(token, user_id) do
      {:ok, handoff} -> handoff
      :error -> nil
    end
  end

  defp handoff_from(_params, _user_id), do: nil

  defp mount_public(socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, "queue")

    {:ok,
     assign(socket,
       queue: Presence.list("queue"),
       active_game: fetch_active_game(socket.assigns.user_id),
       lobby_path: ~p"/play",
       page_title: @public_title
     )}
  end

  defp mount_private(socket, private_id, handoff, rematch) do
    handoff = if handoff && handoff.lobby == private_id, do: handoff

    # The lobby lived on the other slot; open it here under the same id.
    if handoff || Slot.verify_rematch(rematch, private_id) == :ok do
      PrivateQueueManager.reopen_queue(private_id, socket.assigns.user_id)
    end

    if PrivateQueueManager.queue_exists?(private_id) do
      topic = "private_queue:#{private_id}"
      if connected?(socket), do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, topic)

      socket =
        socket
        |> SiteTracking.put_data(%{lobby: PrivateQueueManager.lobby_tag(private_id)})
        |> assign(
          private_id: private_id,
          handoff: handoff,
          queue: Presence.list(topic),
          active_game: fetch_active_game(socket.assigns.user_id),
          lobby_path: ~p"/play/private/#{private_id}",
          page_title: @private_title
        )
        |> retake_seat()

      {:ok, socket |> assign(queue: Presence.list(topic)) |> read_seating()}
    else
      case game_from_lobby(socket.assigns.user_id, private_id) do
        # The table filled while this player was away: their seat is in it.
        game_name when is_binary(game_name) ->
          {:ok, redirect(socket, to: ~p"/game/#{game_name}")}

        nil ->
          mount_table(socket, private_id, read_table(private_id))
      end
    end
  end

  defp mount_table(socket, private_id, %{} = table),
    do: {:ok, show_table(socket, private_id, table)}

  defp mount_table(socket, private_id, nil) do
    # The redirect happens on the first (disconnected) render, so the
    # visitor never gets a tracked socket; the log is the only record.
    Logger.info("Private lobby #{lobby_label(private_id)}: link opened but the lobby is gone")

    {:ok,
     socket
     |> put_flash(:error, @invalid_link_message)
     |> redirect(to: ~p"/play")}
  end

  # The lobby's table is playing: its link shows the table.
  defp show_table(socket, private_id, table) do
    topic = GameController.table_topic(private_id)
    if connected?(socket), do: Phoenix.PubSub.subscribe(Website45sV3.PubSub, topic)

    socket =
      socket
      |> SiteTracking.put_data(%{lobby: PrivateQueueManager.lobby_tag(private_id)})
      |> assign(
        private_id: private_id,
        queue: %{},
        active_game: fetch_active_game(socket.assigns.user_id),
        lobby_path: ~p"/play/private/#{private_id}",
        page_title: @private_title
      )
      |> put_table(table)

    # A claimed seat shows as waiting here while this page is open.
    if connected?(socket) and claimed_seat?(socket), do: wait_at_table(socket)
    socket
  end

  # The lobby this page shows went away while it was open: its table filled
  # and is playing (a seated player is on their way to the game), or it
  # closed.
  defp lobby_gone(socket) do
    %{private_id: private_id, user_id: user_id} = socket.assigns
    Phoenix.PubSub.unsubscribe(Website45sV3.PubSub, "private_queue:#{private_id}")

    case {game_from_lobby(user_id, private_id), read_table(private_id)} do
      {game_name, _table} when is_binary(game_name) ->
        redirect(socket, to: ~p"/game/#{game_name}")

      {nil, %{} = table} ->
        socket |> cancel_bot_hint() |> assign(in_queue: false) |> show_table(private_id, table)

      {nil, nil} ->
        table_closed(socket)
    end
  end

  defp read_table(private_id) do
    with true <- is_binary(private_id),
         game_pid when is_pid(game_pid) <- GameController.table_game(private_id) do
      Map.put(GameController.table(game_pid), :pid, game_pid)
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  # The table's seats in the shape the lobby's are drawn from: an open seat
  # nobody has claimed is `nil`.
  defp put_table(socket, table) do
    seating =
      Enum.map(table.seats, fn
        %{next: {name, id}} -> %{id: id, name: name, away: false, note: "next game"}
        %{open: true} -> nil
        %{name: name} -> %{id: nil, name: name, away: false}
      end)

    assign(socket, table: table, seating: seating)
  end

  defp claimed_seat?(%{assigns: %{seating: seating, user_id: user_id}}),
    do: Enum.any?(seating, &(&1 && &1.id == user_id))

  defp wait_at_table(socket) do
    topic = GameController.table_topic(socket.assigns.private_id)
    Presence.track(self(), topic, socket.assigns.user_id, %{})
  end

  # Reads the table again after `:table_changed`. The next game takes the
  # link over a moment after the last one lets go of it; a table that has
  # really closed says so itself (`:table_closed`).
  defp refresh_table(socket) do
    case read_table(socket.assigns.private_id) do
      %{} = table -> put_table(socket, table)
      nil -> socket
    end
  end

  defp table_closed(socket) do
    socket
    |> put_flash(:error, @invalid_link_message)
    |> push_navigate(to: ~p"/play")
  end

  # The lobby kept this player's seat: they made the table a moment ago, or
  # their page lost its connection (see `PrivateQueueManager`). Only a
  # connected page can hold a seat.
  defp retake_seat(socket) do
    %{private_id: private_id, user_id: user_id} = socket.assigns

    if connected?(socket) and PrivateQueueManager.seated?(private_id, user_id) do
      join_queue(socket, track: false)
    else
      socket
    end
  end

  defp game_from_lobby(user_id, private_id) when is_binary(private_id) do
    with game_name when is_binary(game_name) <- ActiveGames.find_game(user_id),
         [{game_pid, _}] <- Registry.lookup(Website45sV3.Registry, game_name),
         tag when is_binary(tag) <- game_lobby(game_pid),
         true <- String.starts_with?(private_id, tag) do
      game_name
    else
      _ -> nil
    end
  end

  defp game_from_lobby(_user_id, _private_id), do: nil

  defp game_lobby(game_pid) do
    GameController.lobby(game_pid)
  catch
    :exit, _ -> nil
  end

  # Every browser request passes through `UserAuth.fetch_current_user`,
  # which stores a per-session id. A missing id means that pipeline was
  # bypassed; failing loudly beats sharing one identity between every
  # anonymous player.
  defp lobby_label(id) when is_binary(id) and byte_size(id) == 36,
    do: PrivateQueueManager.lobby_tag(id)

  defp lobby_label(_id), do: "(malformed link)"

  defp session_user_id(%{"user_id" => user_id}) when is_binary(user_id), do: user_id
  defp session_user_id(_session), do: raise("user_id missing from the session")

  defp display_name(%{username: username}), do: username
  defp display_name(_anonymous), do: "Anonymous"

  # The active tab lives in the URL (`/play?tab=private`) so it can be linked
  # to and survives a reload. Unknown values fall back to the public queue.
  def handle_params(params, _uri, socket) do
    socket = assign(socket, tab: tab_from_params(params))

    if connected?(socket) and (Map.has_key?(params, "h") or Map.has_key?(params, "r")) do
      {:noreply, socket |> take_handoff() |> push_patch(to: page_path(socket), replace: true)}
    else
      {:noreply, socket}
    end
  end

  # Seats the player again, in the seat they had, with the bots they had
  # added, as they were on the other slot. Bots come only with a player who
  # is seated here. A token from before seats were carried has none.
  defp take_handoff(%{assigns: %{handoff: %{} = handoff}} = socket) do
    socket = assign(socket, handoff: nil)

    socket =
      if handoff.join and not socket.assigns.in_queue,
        do: join_queue(socket, seat: handoff[:seat]),
        else: socket

    if socket.assigns.in_queue do
      bots = min(handoff.bots, @max_bots_per_requester - my_queued_bots(socket))
      spawn_bots(socket, bots, handoff[:bot_seats] || [])
    else
      socket
    end
  end

  defp take_handoff(socket), do: socket

  defp page_path(%{assigns: %{private_id: id}}) when is_binary(id), do: ~p"/play/private/#{id}"
  defp page_path(%{assigns: %{tab: "private"}}), do: ~p"/play?tab=private"
  defp page_path(_socket), do: ~p"/play"

  defp tab_from_params(%{"tab" => tab}) when tab in @tabs, do: tab
  defp tab_from_params(_params), do: "public"

  # Runs for aborted mounts too (an invalid private link redirects straight
  # out of `mount/3`), hence the tolerant `assigns[...]` read. Not guaranteed
  # to run at all: a live navigation to another lobby page kills this process
  # without it. The queue monitors this process for that case (see
  # `QueueHolders`), so this is only the polite path.
  #
  # A private seat outlives a lost connection: the lobby sees this process
  # exit and keeps the seat for a while, so nothing is released here.
  def terminate(reason, socket) do
    cond do
      !socket.assigns[:in_queue] -> :ok
      socket.assigns[:private_id] && reason == {:shutdown, :closed} -> :ok
      true -> leave_queue(socket, "disconnect")
    end

    :ok
  end

  def handle_event("join", _params, %{assigns: %{in_queue: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("join", _params, socket) do
    if Slot.draining?(),
      do: {:noreply, hand_off(socket, true)},
      else: {:noreply, join_queue(socket)}
  end

  # A bot's seat at a table that is playing: the player has it from the
  # next game on.
  def handle_event("sit", %{"seat" => seat}, %{assigns: %{table: %{pid: pid}}} = socket)
      when seat in ~w(0 1 2 3) do
    %{user_id: user_id, display_name: display_name, client_ip: client_ip} = socket.assigns

    cond do
      socket.assigns.active_game ->
        {:noreply,
         socket
         |> track_refused("join", :already_in_game)
         |> put_flash(:error, @active_game_message)}

      RateLimiter.check_queue_join(client_ip) != :ok ->
        {:noreply,
         socket
         |> track_refused("join", :rate_limited)
         |> put_flash(
           :error,
           "Too many queue joins from your network. Please wait and try again."
         )}

      true ->
        case claim_seat(pid, String.to_integer(seat), {display_name, user_id}) do
          :ok ->
            wait_at_table(socket)
            SiteTracking.track(socket, "queue_join", %{data: %{queue: "private", table: true}})

          _refused ->
            :ok
        end

        {:noreply, refresh_table(socket)}
    end
  end

  # An open seat at a private table: a seated player moves to it, anyone
  # else joins in it. Seats 0 and 2 are partners, as are 1 and 3. Joining
  # from a tab that is not holding the seat moves a player seated from
  # another tab. Taps past the per-player budget are ignored.
  def handle_event("sit", %{"seat" => seat}, %{assigns: %{private_id: id}} = socket)
      when is_binary(id) and seat in ~w(0 1 2 3) do
    seat = String.to_integer(seat)

    cond do
      RateLimiter.check_seat_move(socket.assigns.user_id) != :ok ->
        {:noreply, socket}

      socket.assigns.in_queue ->
        PrivateQueueManager.move_player(id, socket.assigns.user_id, seat)
        {:noreply, read_seating(socket)}

      Slot.draining?() ->
        {:noreply, hand_off(socket, true, seat)}

      true ->
        {:noreply, join_queue(socket, seat: seat)}
    end
  end

  # A seat outside 0-3, or a tap on a page with no seats.
  def handle_event("sit", _params, socket), do: {:noreply, socket}

  def handle_event("leave", _params, %{assigns: %{table: %{pid: pid}}} = socket) do
    unclaim_seat(pid, socket.assigns.user_id)
    topic = GameController.table_topic(socket.assigns.private_id)
    Presence.untrack(self(), topic, socket.assigns.user_id)
    {:noreply, refresh_table(socket)}
  end

  def handle_event("leave", _params, socket) do
    topic = queue_topic(socket)
    Presence.untrack(self(), topic, socket.assigns.user_id)

    if socket.assigns.in_queue do
      leave_queue(socket, "explicit")
    end

    {:noreply,
     socket
     |> cancel_bot_hint()
     |> assign(in_queue: false, queue: Presence.list(topic))
     |> read_seating()}
  end

  def handle_event("create_private", _params, socket) do
    cond do
      Slot.draining?() ->
        {:noreply, hand_off(socket)}

      socket.assigns.active_game ->
        {:noreply,
         socket
         |> track_refused("create", :already_in_game)
         |> put_flash(:error, @active_game_message)}

      true ->
        create_private_queue(socket)
    end
  end

  def handle_event("request_bot", _params, socket) do
    cond do
      Slot.draining?() ->
        {:noreply, hand_off(socket)}

      socket.assigns.active_game ->
        {:noreply,
         socket
         |> track_refused("bot", :already_in_game)
         |> put_flash(:error, @active_game_message)}

      my_queued_bots(socket) >= @max_bots_per_requester ->
        {:noreply,
         socket
         |> track_refused("bot", :bot_cap)
         |> put_flash(:error, "You already have #{@max_bots_per_requester} bots waiting.")}

      true ->
        {:noreply, add_bot(socket)}
    end
  end

  def handle_event("abandon_game", _params, socket) do
    case socket.assigns.active_game do
      nil ->
        {:noreply, socket}

      %{id: game_id} = game ->
        # The card can be a game behind: a private table that has started
        # its next game since has the player in it. It can also move on
        # while this leave waits on it; the table's `rematch_id` finds the
        # seat in its next game then (see `GameController.leave/3`).
        user_id = socket.assigns.user_id
        game_id = ActiveGames.find_game(user_id) || game_id
        GameController.leave(game_id, user_id, game[:rematch_id])
        SiteTracking.track(socket, "abandon", %{game_name: game_id, data: %{from: "lobby"}})
        # A game that is gone drops its seat records a moment later; an
        # immediate "Join Queue" click must not be refused meanwhile.
        ActiveGames.remove_player(user_id, game_id)

        {:noreply,
         socket
         |> assign(active_game: nil)
         |> put_flash(:info, "You left your game.")}
    end
  end

  # A bot is added to the table of whoever asks for it, so asking takes a
  # seat first. Bots added from outside the table used to fill it and start
  # the game without the player who added them.
  defp add_bot(%{assigns: %{in_queue: true}} = socket), do: spawn_bots(socket, 1)

  defp add_bot(socket) do
    socket = join_queue(socket)

    # Refused, or theirs was the last seat and the game is starting.
    if socket.assigns.in_queue and ActiveGames.find_game(socket.assigns.user_id) == nil do
      spawn_bots(socket, 1)
    else
      socket
    end
  end

  defp create_private_queue(socket) do
    private_id = Ecto.UUID.generate()

    case PrivateQueueManager.create_queue(
           private_id,
           socket.assigns.user_id,
           socket.assigns.client_ip,
           seat: socket.assigns.display_name
         ) do
      :ok ->
        tag = PrivateQueueManager.lobby_tag(private_id)
        SiteTracking.track(socket, "private_created", %{data: %{lobby: tag}})

        # The lobby seats its creator, so their page only takes the seat back
        # (`retake_seat/1`, untracked); this is their join.
        SiteTracking.track(socket, "queue_join", %{
          data: %{queue: "private", waiting: 0, lobby: tag}
        })

        {:noreply, push_navigate(socket, to: ~p"/play/private/#{private_id}")}

      {:error, reason} ->
        {:noreply,
         socket |> track_refused("create", reason) |> put_flash(:error, create_error(reason))}
    end
  end

  defp create_error(:too_soon), do: "Please wait before creating another link"
  defp create_error(:too_many_lobbies), do: "Private games are temporarily at capacity"
  defp create_error(:rate_limited), do: "Too many private games created from your network"

  defp create_error(reason) when reason in [:invalid_id, :already_exists],
    do: "Unable to create a private game"

  # Records that the lobby turned the visitor down, so a group that could
  # not get a game started shows up in the data and not only in a flash.
  defp track_refused(socket, action, reason) do
    SiteTracking.track(socket, "refused", %{
      data: %{action: action, reason: to_string(reason), queue: queue_kind(socket)}
    })

    socket
  end

  # Ignore game updates that might still be broadcast to the user after they
  # navigate away from the game page. Without this clause the LiveView would
  # crash when it receives a `{:update_state, _}` message while the user is in
  # the queue.
  def handle_info({:update_state, _new_state}, socket) do
    {:noreply, socket}
  end

  # A table that is playing stays on its slot; so does the page watching
  # it. It plays no next game here, so a seat claimed for one is given up,
  # and once it closes the page follows its players to their lobby on the
  # live slot.
  def handle_info(:slot_draining, %{assigns: %{table: %{pid: pid}}} = socket) do
    %{private_id: private_id, user_id: user_id} = socket.assigns
    unclaim_seat(pid, user_id)
    Presence.untrack(self(), GameController.table_topic(private_id), user_id)
    {:noreply, socket |> assign(table_lobby: table_lobby(pid)) |> refresh_table()}
  end

  def handle_info(:table_changed, socket), do: {:noreply, refresh_table(socket)}

  def handle_info(:table_closed, %{assigns: %{table: %{}, table_lobby: lobby}} = socket)
      when is_binary(lobby) do
    {:noreply,
     SlotRouting.reload(socket, ~p"/play/private/#{lobby}?#{[r: Slot.rematch_token(lobby)]}")}
  end

  def handle_info(:table_closed, %{assigns: %{table: %{}}} = socket),
    do: {:noreply, table_closed(socket)}

  def handle_info(:table_closed, socket), do: {:noreply, socket}

  # This slot is draining: carry on on the other one, unless the player has
  # a game here (the game card stays, and so does the page).
  def handle_info(:slot_draining, socket), do: {:noreply, hand_off(socket)}

  def handle_info(:suggest_bots, socket) do
    hint = socket.assigns.in_queue and socket.assigns.live_action != :private_game
    {:noreply, assign(socket, bot_hint: hint, bot_hint_timer: nil)}
  end

  def handle_info(:queue_closed, socket) do
    {:noreply,
     socket
     |> assign(in_queue: false)
     |> put_flash(:error, "This game lobby has expired. Please create a new one.")}
  end

  # The user's running game ended or crashed while they were on the lobby
  # page: retire the "game in progress" card.
  def handle_info({:game_end, game}, socket), do: {:noreply, game_over(socket, game)}

  def handle_info({:game_crash, game, _reason}, socket), do: {:noreply, game_over(socket, game)}

  def handle_info(:auto_playing, socket), do: {:noreply, socket}

  def handle_info(:auto_play_disabled, socket), do: {:noreply, socket}

  # The game page lives in a different `live_session`, so this has to be a
  # full redirect: `push_navigate` across live sessions only logs a warning
  # and then falls back to the same reload.
  #
  # A game the player is no longer seated in (they abandoned it from the
  # card as their table moved on to it) is not followed.
  def handle_info({:redirect, "/game/" <> game_name = url}, socket) do
    if ActiveGames.find_game(socket.assigns.user_id) == game_name,
      do: {:noreply, redirect(socket, to: url)},
      else: {:noreply, socket}
  end

  def handle_info({:redirect, url}, socket) do
    {:noreply, redirect(socket, to: url)}
  end

  # Presence is authoritative, so re-read it rather than merging the diff by
  # hand (a hand merge dropped a user entirely when only one of their tabs
  # left).
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
    {:noreply, socket |> assign(queue: Presence.list(queue_topic(socket))) |> read_seating()}
  end

  # A private lobby's seating changed (see `PrivateQueueManager.seating/1`).
  # Seats all empty can mean the lobby itself is gone.
  def handle_info(:lobby_changed, %{assigns: %{table: %{}}} = socket), do: {:noreply, socket}

  def handle_info(:lobby_changed, %{assigns: %{private_id: id}} = socket) when is_binary(id) do
    was_seated = claimed_seat?(socket)
    socket = read_seating(socket)

    cond do
      Enum.any?(socket.assigns.seating) -> {:noreply, follow_other_tab(socket, was_seated)}
      PrivateQueueManager.queue_exists?(id) -> {:noreply, socket}
      true -> {:noreply, lobby_gone(socket)}
    end
  end

  def handle_info(:lobby_changed, socket), do: {:noreply, socket}

  ## Queue helpers

  defp game_over(socket, game) do
    case socket.assigns.active_game do
      %{id: ^game} -> assign(socket, active_game: nil)
      _ -> socket
    end
  end

  # The table's game can end between reading it and asking it.
  defp claim_seat(pid, seat, player) do
    GameController.claim_seat(pid, seat, player)
  catch
    :exit, _ -> {:error, :table_closed}
  end

  defp unclaim_seat(pid, user_id) do
    GameController.unclaim_seat(pid, user_id)
  catch
    :exit, _ -> :ok
  end

  # The lobby the table's players gather in again (`rematch_id`).
  defp table_lobby(pid) do
    GameController.get_game_state(pid).rematch_id
  catch
    :exit, _ -> nil
  end

  # Only a player who will be seated on the other slot takes bots there, and
  # at a private table the seats go with them: theirs (or the one tapped)
  # and their bots', so the partners they chose stay partners.
  defp hand_off(socket, join \\ nil, seat \\ nil) do
    %{user_id: user_id, private_id: private_id, in_queue: in_queue} = socket.assigns
    join = if is_nil(join), do: in_queue, else: join

    if Slot.seated_here?(user_id) do
      socket
    else
      {my_seat, bot_seats} = if join, do: lobby_seats(socket), else: {nil, []}

      token =
        Slot.handoff_token(%{
          user: user_id,
          lobby: private_id,
          join: join,
          bots: if(join, do: my_queued_bots(socket), else: 0),
          seat: seat || my_seat,
          bot_seats: bot_seats
        })

      to = page_path(socket)

      SlotRouting.reload(
        socket,
        to <> if(String.contains?(to, "?"), do: "&", else: "?") <> URI.encode_query(h: token)
      )
    end
  end

  # The private lobby seats of this player and of the bots they added.
  defp lobby_seats(%{assigns: %{private_id: id, user_id: user_id}} = socket)
       when is_binary(id) do
    bots = my_bot_ids(socket)
    seating = Enum.with_index(PrivateQueueManager.seating(id))

    mine =
      Enum.find_value(seating, fn {player, seat} -> player && player.id == user_id && seat end)

    {mine, for({%{id: bot_id}, seat} <- seating, bot_id in bots, do: seat)}
  end

  defp lobby_seats(_socket), do: {nil, []}

  defp queue_topic(%{assigns: %{live_action: :private_game, private_id: id}}),
    do: "private_queue:#{id}"

  defp queue_topic(_socket), do: "queue"

  # A playing table's seats come from its game (`put_table/2`).
  defp read_seating(%{assigns: %{table: %{}}} = socket), do: socket

  defp read_seating(%{assigns: %{private_id: id}} = socket) when is_binary(id),
    do: assign(socket, seating: PrivateQueueManager.seating(id))

  defp read_seating(socket), do: socket

  # Another tab of this player just sat down: this one holds the seat too,
  # as a tab opened after the join does (`retake_seat/1`), and offers Leave
  # rather than Join. A seat this tab saw already (it left while another tab
  # holds on) is not taken back.
  defp follow_other_tab(socket, was_seated) do
    if not socket.assigns.in_queue and not was_seated and claimed_seat?(socket),
      do: join_queue(socket, track: false),
      else: socket
  end

  # Adds the user to their queue and tracks presence. On refusal (their
  # session is still seated in a running game) refreshes the banner instead.
  #
  # `track: false` is for a seat being taken back, which is not a new join.
  # `seat:` is the seat asked for at a private table (moving a player seated
  # from another tab).
  defp join_queue(socket, join_opts \\ []) do
    %{display_name: display_name, user_id: user_id} = socket.assigns

    opts = [on_drop: departure_recorder(socket), seat: join_opts[:seat]]

    result =
      case socket.assigns.live_action do
        :private_game ->
          PrivateQueueManager.add_player(
            socket.assigns.private_id,
            {display_name, user_id},
            socket.assigns.client_ip,
            opts
          )

        _ ->
          QueueStarter.add_player({display_name, user_id}, socket.assigns.client_ip, opts)
      end

    case result do
      :ok ->
        {:ok, _ref} =
          Presence.track(self(), queue_topic(socket), user_id, %{display_name: display_name})

        if Keyword.get(join_opts, :track, true) do
          SiteTracking.track(socket, "queue_join", %{
            data: %{queue: queue_kind(socket), waiting: map_size(socket.assigns.queue)}
          })
        end

        socket
        |> assign(in_queue: true, queue_joined_at: System.monotonic_time(:millisecond))
        |> read_seating()
        |> schedule_bot_hint()

      {:error, reason} ->
        join_refused(socket, reason)
    end
  end

  defp join_refused(socket, :already_in_game) do
    socket
    |> track_refused("join", :already_in_game)
    |> assign(active_game: fetch_active_game(socket.assigns.user_id))
    |> put_flash(:error, "You already have a game in progress.")
  end

  defp join_refused(socket, :rate_limited) do
    socket
    |> track_refused("join", :rate_limited)
    |> put_flash(:error, "Too many queue joins from your network. Please wait and try again.")
  end

  defp join_refused(socket, :table_full) do
    socket
    |> track_refused("join", :table_full)
    |> put_flash(:error, "Table full")
  end

  defp join_refused(socket, :queue_not_found) do
    # The table filled and is playing: the link shows it now.
    if read_table(socket.assigns.private_id) do
      push_navigate(socket, to: socket.assigns.lobby_path)
    else
      socket
      |> track_refused("join", :queue_not_found)
      |> put_flash(:error, @invalid_link_message)
      |> push_navigate(to: ~p"/play")
    end
  end

  # A private table is waiting for its own people, so only the public queue
  # suggests bots.
  defp schedule_bot_hint(%{assigns: %{live_action: :private_game}} = socket), do: socket

  defp schedule_bot_hint(socket) do
    socket = cancel_bot_hint(socket)
    timer = Process.send_after(self(), :suggest_bots, @bot_hint_after_ms)
    assign(socket, bot_hint_timer: timer)
  end

  defp cancel_bot_hint(socket) do
    if timer = socket.assigns.bot_hint_timer, do: Process.cancel_timer(timer)
    assign(socket, bot_hint: false, bot_hint_timer: nil)
  end

  defp queue_kind(%{assigns: %{live_action: :private_game}}), do: "private"
  defp queue_kind(_socket), do: "public"

  defp queue_waited_ms(%{assigns: %{queue_joined_at: joined_at}}) when is_integer(joined_at),
    do: System.monotonic_time(:millisecond) - joined_at

  defp queue_waited_ms(_socket), do: nil

  # The queue process decides atomically whether this was a departure: it is
  # not while another tab of this session still holds the place, and a
  # matched player is already removed before their redirect arrives.
  defp leave_queue(socket, reason) do
    if release_from_queue(socket) == :ok do
      SiteTracking.track(socket, "queue_leave", %{
        data: %{
          queue: queue_kind(socket),
          waited_ms: queue_waited_ms(socket),
          reason: reason,
          hinted: socket.assigns.bot_hint
        }
      })
    end
  end

  defp release_from_queue(%{assigns: %{live_action: :private_game} = assigns}) do
    PrivateQueueManager.release_player(assigns.private_id, assigns.user_id)
  end

  defp release_from_queue(%{assigns: assigns}) do
    QueueStarter.release_player(assigns.user_id)
  end

  # Records the departure if the queue drops this player because this
  # process died without `terminate/2`. Runs in another process, so it
  # captures plain values rather than the socket.
  defp departure_recorder(socket) do
    context = SiteTracking.context_of(socket)
    queue = queue_kind(socket)
    joined_at = System.monotonic_time(:millisecond)

    fn ->
      SiteTracking.record(context, "queue_leave", %{
        data: %{
          queue: queue,
          waited_ms: System.monotonic_time(:millisecond) - joined_at,
          reason: "disconnect"
        }
      })
    end
  end

  defp client_ip(socket) do
    Turnstile.client_ip(
      Phoenix.LiveView.get_connect_info(socket, :x_headers),
      Phoenix.LiveView.get_connect_info(socket, :peer_data)
    )
  end

  # Authoritative queue size (the assigns copy lags behind presence
  # broadcasts). Bots register themselves synchronously on spawn, so this is
  # accurate immediately after each spawn.
  defp my_queued_bots(socket), do: length(my_bot_ids(socket))

  defp my_bot_ids(socket) do
    user_id = socket.assigns.user_id

    for {bot_id, %{metas: metas}} <- Presence.list(queue_topic(socket)),
        Enum.any?(metas, &(Map.get(&1, :requester) == user_id)),
        do: bot_id
  end

  # `seats` are the private lobby seats the bots ask for, in order; a bot
  # without one takes the first open seat.
  defp spawn_bots(socket, count, seats \\ [])

  defp spawn_bots(socket, count, _seats) when count < 1, do: socket

  defp spawn_bots(socket, count, seats) do
    # Read presence fresh: the assigns copy may not include bots spawned a
    # moment ago, and duplicate names confuse the table.
    names = socket |> queue_topic() |> Presence.list() |> next_bot_names(count)
    seats = Enum.take(seats ++ List.duplicate(nil, count), count)

    Enum.zip(names, seats)
    |> Enum.reduce_while(socket, fn {name, seat}, socket ->
      case charge_and_start_bot(socket, name, seat) do
        {:ok, _pid} ->
          SiteTracking.track(socket, "bot_added", %{
            data: %{
              queue: queue_kind(socket),
              in_queue: socket.assigns.in_queue,
              hinted: socket.assigns.bot_hint
            }
          })

          {:cont, socket}

        {:error, :too_many_bots} ->
          {:halt,
           socket
           |> track_refused("bot", :too_many_bots)
           |> put_flash(:error, "Too many bots are playing right now. Try again soon.")}

        {:error, :rate_limited} ->
          {:halt,
           socket
           |> track_refused("bot", :rate_limited)
           |> put_flash(
             :error,
             "You've added a lot of bots recently. Try again in a few minutes."
           )}

        {:error, :table_full} ->
          {:halt, socket |> track_refused("bot", :table_full) |> put_flash(:error, "Table full")}

        {:error, :queue_not_found} ->
          {:halt,
           socket
           |> track_refused("bot", :queue_not_found)
           |> put_flash(:error, @invalid_link_message)
           |> push_navigate(to: ~p"/play")}

        {:error, reason} ->
          {:halt,
           socket
           |> track_refused("bot", bot_error_reason(reason))
           |> put_flash(:error, "Could not add a bot. Try again.")}
      end
    end)
  end

  defp bot_error_reason(reason) when is_atom(reason), do: reason
  defp bot_error_reason(_reason), do: :other

  # The per-session cap only counts bots still waiting; this per-network
  # budget keeps one client from taking the whole shared bot pool.
  defp charge_and_start_bot(socket, name, seat) do
    with :ok <- RateLimiter.check_bot_spawn(socket.assigns.client_ip) do
      start_bot(socket, name, seat)
    end
  end

  defp start_bot(%{assigns: %{live_action: :private_game} = assigns}, name, seat) do
    BotSupervisor.start_private_bot(assigns.private_id, name, assigns.user_id, seat)
  end

  defp start_bot(%{assigns: assigns}, name, _seat) do
    BotSupervisor.start_bot(name, assigns.user_id)
  end

  defp next_bot_names(presence, count) do
    existing_bot_numbers =
      presence
      |> Map.values()
      |> Enum.flat_map(fn %{metas: metas} -> Enum.map(metas, & &1.display_name) end)
      |> Enum.flat_map(&bot_number/1)

    start = Enum.max(existing_bot_numbers, fn -> 0 end) + 1

    Enum.map(start..(start + count - 1)//1, &("Bot" <> Integer.to_string(&1)))
  end

  defp bot_number("Bot" <> num) do
    case Integer.parse(num) do
      {int, ""} -> [int]
      _ -> []
    end
  end

  defp bot_number(_name), do: []

  ## Active-game banner

  # Resolves the user's running game (if any) into what the banner needs.
  # Falls back to nil if the game died between the lookup and the state read.
  defp fetch_active_game(user_id) do
    with game_name when is_binary(game_name) <- ActiveGames.find_game(user_id),
         [{game_pid, _}] <- Registry.lookup(Website45sV3.Registry, game_name) do
      try do
        game_state = GameController.get_game_state(game_pid)

        others =
          game_state.player_ids
          |> Enum.reject(&(&1 == user_id))
          |> Enum.map(&Map.get(game_state.player_map, &1, "Anonymous"))

        %{id: game_name, players: others, rematch_id: game_state.rematch_id}
      catch
        :exit, _ -> nil
      end
    else
      _ -> nil
    end
  end

  ## Components

  attr :game, :map, required: true

  defp active_game_card(assigns) do
    ~H"""
    <div class="active-game-card">
      <p class="active-game-title">You have a game in progress</p>
      <p :if={@game.players != []} class="active-game-players">
        Playing with {Enum.join(@game.players, ", ")}
      </p>
      <div class="active-game-actions">
        <.link
          id="rejoin-game-button"
          href={~p"/game/#{@game.id}"}
          class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 green-button"
        >
          Rejoin Game
        </.link>
        <button
          id="abandon-game-button"
          type="button"
          phx-click="abandon_game"
          data-confirm="Abandon this game? If anyone else is at the table, a bot takes your seat."
          class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 red-button"
        >
          Abandon
        </button>
      </div>
    </div>
    """
  end

  # One card per waiting player. Presence keeps one meta per connected tab,
  # so one meta stands in for the user. A private lobby adds an `away` meta
  # for a seat it is keeping; any connected tab outranks it.
  attr :queue, :map, required: true

  defp queue_cards(assigns) do
    ~H"""
    <div class="queue-cards" aria-label="Players waiting">
      <div
        :for={meta <- seat_metas(@queue)}
        class={["player-card", meta[:away] && "player-card-away"]}
      >
        <p>{meta.display_name}</p>
        <p :if={meta[:away]} class="player-card-note">away</p>
      </div>
    </div>
    """
  end

  defp seat_metas(queue) do
    for {_user_id, %{metas: metas}} <- queue do
      Enum.find(metas, hd(metas), &(!&1[:away]))
    end
  end

  # A private table's four seats as its two pairs of partners. An open seat
  # is a button: it seats a visitor and moves a player who is already seated.
  attr :seating, :list, required: true
  attr :user_id, :string, required: true
  attr :locked, :boolean, default: false

  defp table_seats(assigns) do
    pairs = for pair <- [[0, 2], [1, 3]], do: Enum.map(pair, &{&1, Enum.at(assigns.seating, &1)})
    assigns = assign(assigns, :pairs, pairs)

    ~H"""
    <div class="queue-cards table-seats">
      <div :for={pair <- @pairs} class="seat-pair" role="group" aria-label="Partners">
        <%= for {seat, player} <- pair do %>
          <div
            :if={player}
            class={[
              "player-card",
              player.away && "player-card-away",
              player.id == @user_id && "seat-mine"
            ]}
          >
            <p>{player.name}</p>
            <p :if={player.away || player[:note]} class="player-card-note">
              {if player.away, do: "away", else: player.note}
            </p>
          </div>
          <button
            :if={!player}
            id={"seat-#{seat}"}
            type="button"
            class="seat-open"
            phx-click="sit"
            phx-value-seat={seat}
            disabled={@locked}
          >
            Sit
          </button>
        <% end %>
      </div>
      <span class="seat-vs" aria-hidden="true">vs</span>
    </div>
    """
  end

  # Join / leave / bot controls shared by the public queue and private lobbies.
  attr :in_queue, :boolean, required: true
  attr :active_game, :any, required: true
  attr :join_label, :string, required: true
  attr :leave_label, :string, required: true
  attr :waiting_message, :string, required: true
  attr :seats, :integer, required: true
  attr :bot_hint, :boolean, default: false

  defp queue_actions(%{active_game: %{}} = assigns) do
    ~H"""
    <.active_game_card game={@active_game} />
    """
  end

  defp queue_actions(%{in_queue: false} = assigns) do
    ~H"""
    <div class="queue-actions">
      <button
        id="join-queue-button"
        type="button"
        phx-click="join"
        class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 green-button"
      >
        {@join_label}
      </button>
      <.add_bot_button seats={@seats} />
    </div>
    """
  end

  defp queue_actions(assigns) do
    ~H"""
    <p class="queue-status">{@waiting_message}</p>
    <div class="queue-actions">
      <button
        id="leave-queue-button"
        type="button"
        phx-click="leave"
        class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 red-button"
      >
        {@leave_label}
      </button>
      <.add_bot_button seats={@seats} hint={@bot_hint} />
    </div>
    """
  end

  # Each click seats one bot; the count shows how full the table is, and the
  # 4th seat starts the game. `hint` points at the button and says how many
  # bots would start the game.
  attr :seats, :integer, required: true
  attr :hint, :boolean, default: false

  defp add_bot_button(assigns) do
    assigns = assign(assigns, :needed, max(4 - assigns.seats, 1))

    ~H"""
    <span class={["bot-button-wrap", @hint && "bot-hint-on"]}>
      <button
        id="add-bot-button"
        type="button"
        phx-click="request_bot"
        class="text-sm font-semibold leading-6 text-white rounded-lg py-2 px-3 request-bot-button"
        aria-label={"Add a bot (#{@seats} of 4 seats filled)"}
        title="Add a bot"
      >
        <span aria-hidden="true">🤖</span>
        <span>Add a bot</span>
        <span class="bot-seat-count" aria-hidden="true">{@seats}/4</span>
      </button>
      <span :if={@hint} id="bot-hint" class="bot-hint" role="status">
        <svg
          aria-hidden="true"
          xmlns="http://www.w3.org/2000/svg"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2.5"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <path d="M12 20V5M5.5 11.5 12 5l6.5 6.5" />
        </svg>
        Add {@needed} {if @needed == 1, do: "bot", else: "bots"} to start
      </span>
    </span>
    """
  end

  attr :private_id, :string, required: true

  defp share_link(assigns) do
    ~H"""
    <div class="share-link-group">
      <span id="share_link" class="share-link-url">{url(~p"/play/private/#{@private_id}")}</span>
      <button
        id="copy_button"
        type="button"
        class="share-link-copy"
        phx-hook="CopyShareLink"
        aria-label="Copy the invite link"
      >
        <svg
          class="copy-icon"
          aria-hidden="true"
          xmlns="http://www.w3.org/2000/svg"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <rect x="9" y="9" width="13" height="13" rx="2" /><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1" />
        </svg>
        <svg
          class="copy-check"
          aria-hidden="true"
          xmlns="http://www.w3.org/2000/svg"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <polyline points="20 6 9 17 4 12" />
        </svg>
        <span class="copy-icon">Copy</span>
        <span class="copy-check">Copied!</span>
      </button>
      <button type="button" id="share-game" class="share-link-copy" phx-hook="ShareGame" hidden>Share</button>
    </div>
    """
  end

  def render(%{live_action: :private_game, table: %{}} = assigns) do
    assigns = assign(assigns, :claimed, claimed_seat?(%{assigns: assigns}))

    ~H"""
    <div id="queue-root" class="queue-page">
      <h1 class="queue-title">Private Game</h1>
      <p class="queue-subtitle">{if @table.playing, do: "Game in progress", else: "Game over"}</p>

      <.table_seats seating={@seating} user_id={@user_id} locked={@active_game != nil} />

      <.active_game_card :if={@active_game} game={@active_game} />
      <p :if={!@claimed && !@active_game && !Enum.member?(@seating, nil)} class="queue-status">
        Table full
      </p>
      <div :if={@claimed} class="queue-actions">
        <button
          id="leave-queue-button"
          type="button"
          phx-click="leave"
          class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 red-button"
        >
          Leave
        </button>
      </div>
    </div>
    """
  end

  def render(%{live_action: :private_game} = assigns) do
    ~H"""
    <div id="queue-root" class="queue-page">
      <h1 class="queue-title">Private Game</h1>
      <p class="queue-subtitle">Share this link with friends:</p>
      <div class="share-link-row">
        <.share_link private_id={@private_id} />
      </div>

      <.table_seats seating={@seating} user_id={@user_id} locked={@active_game != nil} />

      <.queue_actions
        in_queue={@in_queue}
        active_game={@active_game}
        join_label="Join Private Game"
        leave_label="Leave"
        waiting_message="You are in the game lobby"
        seats={map_size(@queue)}
      />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="tabs-container">
      <nav class="tabs" aria-label="Lobby type">
        <.link
          patch={~p"/play"}
          class={["tab", @tab == "public" && "active"]}
          aria-current={@tab == "public" && "page"}
        >
          Public Queue
        </.link>
        <.link
          patch={~p"/play?tab=private"}
          class={["tab", @tab == "private" && "active"]}
          aria-current={@tab == "private" && "page"}
        >
          Play a Friend
        </.link>
      </nav>

      <div :if={@tab == "public"} id="queue-root" class="queue-page">
        <h1 class="queue-title">Queue</h1>
        <p class="queue-subtitle">4 players, 2 teams</p>

        <.queue_cards queue={@queue} />

        <.queue_actions
          in_queue={@in_queue}
          active_game={@active_game}
          join_label="Join Queue"
          leave_label="Leave Queue"
          waiting_message="You are in the queue"
          seats={map_size(@queue)}
          bot_hint={@bot_hint}
        />
      </div>

      <div :if={@tab == "private"} class="queue-page queue-page-private">
        <p class="queue-subtitle">Invite a friend with a private link:</p>
        <.active_game_card :if={@active_game} game={@active_game} />
        <button
          :if={!@active_game}
          id="create-private-button"
          type="button"
          phx-click="create_private"
          class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 green-button"
        >
          Create Private Game
        </button>
      </div>
    </div>
    """
  end
end
