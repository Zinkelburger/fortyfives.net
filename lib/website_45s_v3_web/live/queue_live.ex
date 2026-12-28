defmodule Website45sV3Web.QueueLive do
  @moduledoc """
  The lobby page.

  `/play` shows the public matchmaking queue (plus a "Play a Friend" tab for
  creating private lobbies) and `/play/:id` shows one private lobby, under
  the same two tabs. A player who is at a friend table
  (`PrivateQueueManager.table_of/1`) is taken to it by `/play` and by "Play
  a Friend", and by `/play` to its game if they are seated in one;
  `/play?tab=public` is the queue whatever table they are at. "Leave Game"
  on the table's page ends that: its code brings them back.
  Once the lobby's table is playing, the same link shows the table: someone
  who comes late takes an open seat there and plays at once (see
  `GameController.table/1`).
  A table that has closed opens again from the same link, as an empty lobby
  (`TableCodes`). Someone seated at one friend table who sits down at
  another leaves the first; any other game has to be rejoined or abandoned.
  Queue membership is owned by `QueueStarter` / `PrivateQueueManager`. The
  public queue's seats are drawn from the line-up `QueueStarter` broadcasts;
  a private lobby's from its seating.

  Every public queue page of a player shows the same thing: the page holds
  the player's place whenever the queue has them, from mount on, and a tap
  on Leave takes them out whoever else holds it (another tab, or this tab's
  own page from before a reconnect that the server has not seen close yet).
  """
  use Website45sV3Web, :live_view
  require Logger

  alias Website45sV3.Accounts
  alias Website45sV3.Accounts.User
  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.Matchmaking
  alias Website45sV3.Game.NetworkSeats
  alias Website45sV3.Game.Partners
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.QueueHolders
  alias Website45sV3.Game.QueueStarter
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Game.Variant
  alias Website45sV3.LinkCheckers
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Slot
  alias Website45sV3.Turnstile
  alias Website45sV3Web.ActiveGame
  alias Website45sV3Web.Presence
  alias Website45sV3Web.SiteTracking
  alias Website45sV3Web.SlotRouting
  alias Website45sV3Web.TableLink

  # The seats a private table can have; the lobby turns down one its game
  # does not (`Variant`).
  @private_seats ~w(0 1 2 3 4 5)

  # Most of the time nobody else is on their way to the public queue, and a
  # player who does not know that waits and then leaves. After this long in
  # the queue the page points at "Add a bot". It was 10 s, and more than
  # half of those who left without a game had gone by then; a wait given up
  # in the first seconds was not going to be a game (owner, 2026-12-20).
  @bot_hint_after_ms 5_000

  # How long after finding no table under a link the page looks again
  # before taking it as closed.
  @recheck_table_ms 1_000

  # How often, and how many times, a link whose table is between two games
  # is read again (`read_settled_table/2`).
  @between_games_ms 50
  @between_games_tries 40

  @tabs ~w(public private)

  @public_title "Play 45s Online | Join a Forty Fives Card Game Free"
  @private_title "Private Game | Play 45s Online Free"
  @active_game_message "Rejoin or abandon your current game first."

  def mount(params, session, socket) do
    user_id = session_user_id(session)
    Logger.metadata(player: QueueHolders.short_id(user_id))
    Phoenix.PubSub.subscribe(Website45sV3.PubSub, "user:#{user_id}")

    socket =
      assign(socket,
        user_id: user_id,
        display_name: display_name(socket.assigns.current_user, guest_name(socket)),
        guest_name: guest_name(socket),
        name_error: nil,
        name_taken: nil,
        name_typed: nil,
        editing_name: false,
        client_ip: client_ip(socket) || "session:#{user_id}",
        in_queue: false,
        returning: returning?(socket),
        on_screen: on_screen?(socket),
        link_checker: link_checker?(socket),
        seat_held: nil,
        queue_seats: [nil, nil, nil, nil],
        queue_place: nil,
        queue_version: 0,
        queue_joined_at: nil,
        bot_hint: false,
        bot_hint_timer: nil,
        server_full: false,
        network_limit: nil,
        private_id: nil,
        seating: [],
        variant: Variant.default(),
        table: nil,
        table_lobby: nil,
        arriving: true,
        tab: "public",
        handoff: nil,
        code_input: "",
        code_error: nil
      )

    handoff = handoff_from(params, user_id)

    case socket.assigns.live_action do
      :private_game -> mount_private(socket, readable(params["id"]), handoff, token(params["r"]))
      _ -> socket |> keep_variant(handoff) |> mount_public(handoff)
    end
  end

  # The game chosen on the Play a Friend tab, before there is a table whose
  # code keeps it, comes along when a deploy moves the page.
  defp keep_variant(socket, handoff),
    do: assign(socket, variant: Variant.get(handoff[:variant]) || Variant.default())

  # A link can hold any bytes (`/play/%FF`), and this one is shown on the page.
  defp readable(id), do: String.replace_invalid(id)

  defp token(r), do: if(is_binary(r), do: r)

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

  # A connected page holds the player's place if the queue has them: they
  # joined from another tab, or this tab reconnected while its old page,
  # which the server keeps until it notices the connection is gone, still
  # holds it. The first, static render only reads the queue: nothing keeps
  # that process alive to hold a place.
  defp mount_public(socket, handoff) do
    socket =
      assign(socket,
        handoff: if(handoff && handoff.lobby == nil, do: handoff),
        queue: %{},
        active_game: ActiveGame.fetch(socket.assigns.user_id),
        lobby_path: ~p"/play",
        page_title: @public_title
      )

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, QueueStarter.topic())
      {:ok, catch_up(socket)}
    else
      {version, seats, place} = QueueStarter.lineup(socket.assigns.user_id)
      {:ok, socket |> put_lineup(version, seats, place) |> assign(in_queue: place != nil)}
    end
  end

  # Brings this page in line with the public queue: it holds the player's
  # place while the queue has them and lets go once it does not.
  defp catch_up(socket) do
    %{user_id: user_id} = socket.assigns

    case QueueStarter.hold_if_queued(user_id, on_drop: departure_recorder(socket)) do
      {:queued, version, seats, place} ->
        socket |> put_lineup(version, seats, place) |> now_queued()

      {:not_queued, version, seats} ->
        socket |> put_lineup(version, seats, nil) |> now_out()
    end
  end

  defp now_queued(%{assigns: %{in_queue: true}} = socket), do: socket

  defp now_queued(socket) do
    %{user_id: user_id, display_name: display_name} = socket.assigns
    Presence.track(self(), "queue", user_id, %{display_name: display_name})

    socket
    |> assign(
      in_queue: true,
      server_full: false,
      queue_joined_at: System.monotonic_time(:millisecond)
    )
    |> schedule_bot_hint()
  end

  defp now_out(%{assigns: %{in_queue: false}} = socket), do: socket

  defp now_out(socket) do
    Presence.untrack(self(), "queue", socket.assigns.user_id)
    socket |> cancel_bot_hint() |> assign(in_queue: false)
  end

  defp read_players(%{assigns: %{live_action: :private_game}} = socket), do: socket

  defp read_players(socket) do
    {version, seats, place} = QueueStarter.lineup(socket.assigns.user_id)
    put_lineup(socket, version, seats, place)
  end

  # `queue_place` is the player's place in the line behind the four seats,
  # which only forms while the server is full: `nil` for a player with a
  # seat and for one who is not waiting.
  defp put_lineup(socket, version, seats, place) do
    place = if is_integer(place), do: place
    assign(socket, queue_seats: seats, queue_place: place, queue_version: version)
  end

  # A code written another way (`/play/kwpx`) goes to its proper address.
  defp mount_private(socket, private_id, handoff, rematch) do
    code = proper_code(private_id)

    Logger.metadata(
      lobby:
        if(is_binary(private_id) and byte_size(private_id) in [4, 36],
          do: lobby_label(private_id)
        ),
      code: if(TableCode.valid?(private_id), do: private_id)
    )

    cond do
      code != private_id ->
        to = if rematch, do: TableLink.path(code, r: rematch), else: TableLink.path(code)
        {:ok, redirect(socket, to: to)}

      codes_exhausted?(socket, private_id, handoff, rematch) ->
        {:ok, no_table(socket, private_id, :rate_limited)}

      true ->
        open_private(socket, private_id, handoff, rematch)
    end
  end

  # The id of a table as its link has it. One from before codes is a UUID,
  # whose letters alone may look like a code.
  defp proper_code(private_id) do
    code = TableCode.normalize(private_id)
    code? = TableCode.valid?(code) and Ecto.UUID.cast(private_id) == :error
    if code?, do: code, else: private_id
  end

  # A network that has tried too many wrong codes is told so for any code,
  # or a guess that found a table would show; but never at its own table.
  defp codes_exhausted?(socket, private_id, handoff, rematch) do
    %{client_ip: client_ip, user_id: user_id} = socket.assigns

    RateLimiter.table_codes_exhausted?(client_ip) and handoff == nil and
      Slot.verify_rematch(rematch, private_id) != :ok and
      not PrivateQueueManager.seated?(private_id, user_id) and
      game_from_lobby(user_id, private_id) == nil
  end

  defp open_private(socket, private_id, handoff, rematch) do
    handoff = if handoff && handoff.lobby == private_id, do: handoff

    if reopen_lobby?(private_id, handoff, rematch),
      do:
        PrivateQueueManager.reopen_queue(
          private_id,
          socket.assigns.user_id,
          TableCodes.variant(private_id)
        )

    if PrivateQueueManager.queue_exists?(private_id) do
      {:ok, show_lobby(socket, private_id, handoff)}
    else
      case game_from_lobby(socket.assigns.user_id, private_id) do
        # The table filled while this player was away: their seat is in it.
        game_name when is_binary(game_name) ->
          {:ok, redirect(socket, to: ~p"/game/#{game_name}")}

        nil ->
          mount_table(socket, private_id, read_settled_table(private_id))
      end
    end
  end

  defp show_lobby(socket, private_id, handoff) do
    topic = "private_queue:#{private_id}"

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, topic)
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, PrivateQueueManager.lobbies_topic())
    end

    socket =
      socket
      |> SiteTracking.put_data(%{lobby: PrivateQueueManager.lobby_tag(private_id)})
      |> assign(
        private_id: private_id,
        handoff: handoff,
        queue: Presence.list(topic),
        active_game: ActiveGame.fetch(socket.assigns.user_id),
        lobby_path: TableLink.path(private_id),
        page_title: @private_title
      )
      |> retake_seat()

    socket |> assign(queue: Presence.list(topic)) |> read_seating()
  end

  # The lobby lived on the other slot and opens here under the same id,
  # unless the players who got here first already have its table playing.
  defp reopen_lobby?(private_id, handoff, rematch) do
    (handoff != nil or Slot.verify_rematch(rematch, private_id) == :ok) and
      GameController.table_game(private_id) == nil
  end

  defp mount_table(socket, private_id, %{} = table),
    do: {:ok, show_table(socket, private_id, table)}

  # No table by that code right now. A table that closed is remembered by
  # its code (`TableCodes`) and opens again. Any other code: the page stays,
  # as the Play a Friend tab with the code in its field to correct, and
  # says why.
  #
  # A remembered table that is not here may be playing on the slot this one
  # is replacing. Only a request for the link finds that out (`SlotRouting`),
  # so a page that got here by its socket alone (a connection that came
  # back, a live navigation) is sent to ask: it loads the link again.
  defp mount_table(socket, private_id, nil) do
    cond do
      not TableCodes.known?(private_id) ->
        {:ok, no_table(socket, private_id, missed_code(socket, private_id))}

      by_socket_alone?(socket) ->
        {:ok, redirect(socket, to: TableLink.path(private_id))}

      true ->
        {:ok, reopen_closed(socket, private_id)}
    end
  end

  # No request for this address came before this mount: the page's
  # connection dropped and came back, or it was reached by a live
  # navigation. A page load, and anything that does not say, is a request.
  defp by_socket_alone?(socket) do
    connected?(socket) and
      SiteTracking.arrival(get_connect_params(socket) || %{})[:nav] in ~w(reconnect link back forward)
  end

  # A closed table opens again for the first page to come back to it: an
  # empty lobby under the same code, counted against the network's budget
  # for new tables. The static render only draws it, so a link preview
  # opens nothing; on a draining slot a tap on a seat carries the player to
  # the live one, which opens it.
  defp reopen_closed(socket, private_id) do
    %{user_id: user_id, client_ip: client_ip} = socket.assigns
    variant = TableCodes.variant(private_id)

    if connected?(socket) and not Slot.draining?() do
      with :ok <- RateLimiter.check_private_queue_create(client_ip),
           :ok <- PrivateQueueManager.reopen_queue(private_id, user_id, variant) do
        TableCodes.remember(private_id, variant)
        show_lobby(socket, private_id, nil)
      else
        {:error, :rate_limited} -> no_table(socket, private_id, :tables_limited)
        {:error, reason} -> no_table(socket, private_id, reason)
      end
    else
      socket |> assign(variant: variant) |> show_lobby(private_id, nil)
    end
  end

  defp no_table(socket, private_id, status) do
    if connected?(socket) do
      Logger.info("Private lobby #{lobby_label(private_id)}: link opened but #{status}")
    end

    shown = if TableCode.valid?(private_id), do: private_id, else: ""

    socket
    |> then(&if(connected?(&1), do: track_refused(&1, "code", status), else: &1))
    |> assign(
      private_id: nil,
      queue: %{},
      active_game: ActiveGame.fetch(socket.assigns.user_id),
      lobby_path: ~p"/play",
      page_title: @private_title,
      code_input: shown,
      code_error: code_error(status, private_id)
    )
  end

  # A code that opened nothing, counted against the network's wrong codes.
  defp missed_code(socket, private_id) do
    _ = RateLimiter.check_table_code_miss(socket.assigns.client_ip, private_id)
    :no_table
  end

  defp code_error(:rate_limited, _code), do: "Too many codes tried. Wait 10 minutes."

  # A closed table that could not be opened again (`reopen_closed/2`).
  defp code_error(:tables_limited, _code), do: create_error(:rate_limited)
  defp code_error(:too_many_lobbies, _code), do: create_error(:too_many_lobbies)

  defp code_error(:own, code), do: "You're already at table #{code}"

  defp code_error(_status, code) do
    cond do
      not TableCode.valid?(code) and String.length(code) == 36 -> "That table has closed"
      # Four letters, one of them never in a code (`WKCA`).
      code =~ ~r/\A[A-Z]{4}\z/ -> "No table #{code}"
      not TableCode.valid?(code) -> "Codes are #{TableCode.size()} letters"
      true -> "No table #{code}"
    end
  end

  # A code typed on the Play a Friend tab or under a table's seats: its
  # table's page, with the player joining it, or why there is none.
  defp find_code(socket, input) do
    code = TableCode.normalize(input)
    result = look_up_code(socket, input, code)
    socket |> track_code(input, code, result) |> answer_code(result, input, code)
  end

  # `:own` is the table this page is seated at: going there again would only
  # reload it and say nothing, as if the friend were still to come.
  defp look_up_code(%{assigns: assigns}, input, code) do
    cond do
      String.trim(input) == "" -> :blank
      code == assigns.private_id and assigns.in_queue -> :own
      not TableCode.valid?(code) -> :not_a_code
      RateLimiter.table_codes_exhausted?(assigns.client_ip) -> :rate_limited
      true -> table_state(code)
    end
  end

  defp table_state(code) do
    cond do
      PrivateQueueManager.queue_exists?(code) -> :open
      GameController.table_game(code) != nil -> :open
      TableCodes.known?(code) -> :closed
      true -> :no_table
    end
  end

  defp answer_code(socket, :open, _input, code),
    do: push_navigate(socket, to: TableLink.path(code))

  # A table that has closed here, or is playing on the slot this one is
  # replacing: a request finds out which (`SlotRouting`), where this page's
  # socket would only ever reach this slot.
  defp answer_code(socket, :closed, _input, code), do: redirect(socket, to: TableLink.path(code))

  defp answer_code(socket, :no_table, _input, code) do
    status = missed_code(socket, code)

    socket
    |> track_refused("code", status)
    |> assign(code_input: code, code_error: code_error(status, code))
  end

  defp answer_code(socket, :rate_limited, _input, code) do
    socket
    |> track_refused("code", :rate_limited)
    |> assign(code_input: code, code_error: code_error(:rate_limited, code))
  end

  defp answer_code(socket, result, input, code),
    do: assign(socket, code_input: input, code_error: code_error(result, code))

  # Every tap on Join, with what was typed and what came of it, so friends
  # who cannot find each other's table show up with the reason. A code is
  # at most a few letters: anything long, or with an @ in it, was pasted by
  # mistake and only its length is kept. Nothing for untracked visitors.
  defp track_code(socket, input, code, result) do
    unless SiteTracking.anonymous?(socket) do
      SiteTracking.track(socket, "code_typed", %{
        data: %{typed: typed_code(input, code), result: to_string(result)}
      })
    end

    socket
  end

  @typed_max 12

  defp typed_code(input, code) do
    typed = input |> String.replace(~r/[[:cntrl:]]/u, "") |> String.trim()

    cond do
      String.length(typed) <= @typed_max and not String.contains?(typed, "@") -> typed
      TableCode.valid?(code) -> "link to #{code}"
      true -> "#{String.length(typed)} characters"
    end
  end

  # The lobby's table is playing: its link shows the table.
  defp show_table(socket, private_id, table) do
    topic = GameController.table_topic(private_id)
    # The caller read the table before this page heard its changes: read
    # it again once it does, so none is missed in between.
    # Nothing there on the second read is the moment between two games,
    # or a table that closed before this page could hear of it.
    table =
      if connected?(socket) do
        Phoenix.PubSub.subscribe(Website45sV3.PubSub, topic)
        read_table(private_id) || recheck_table(table)
      else
        table
      end

    socket
    |> SiteTracking.put_data(%{lobby: PrivateQueueManager.lobby_tag(private_id)})
    |> assign(
      private_id: private_id,
      queue: %{},
      active_game: ActiveGame.fetch(socket.assigns.user_id),
      lobby_path: TableLink.path(private_id),
      page_title: @private_title,
      # On a draining slot the page follows the table's players to their
      # lobby on the live one once this game is over (`:table_closed`).
      table_lobby: if(Slot.draining?() and is_pid(table[:pid]), do: table_lobby(table.pid))
    )
    |> put_table(table)
  end

  # The lobby this page shows went away while it was open: its table filled
  # and is playing (a seated player is on their way to the game), or it
  # closed.
  defp lobby_gone(socket) do
    %{private_id: private_id, user_id: user_id} = socket.assigns
    Phoenix.PubSub.unsubscribe(Website45sV3.PubSub, "private_queue:#{private_id}")

    case {game_from_lobby(user_id, private_id), read_settled_table(private_id)} do
      {game_name, _table} when is_binary(game_name) ->
        redirect(socket, to: ~p"/game/#{game_name}")

      {nil, %{} = table} ->
        socket |> cancel_bot_hint() |> assign(in_queue: false) |> show_table(private_id, table)

      {nil, nil} ->
        table_closed(socket)
    end
  end

  # A table lets go of its link a moment before its next game takes it
  # (`GameController.table_moving?/1`), and its last game no longer answers
  # by then: nothing there may be that moment. A link about to be called
  # invalid waits for the next game, and reads once more after the move in
  # case it finished in between.
  defp read_settled_table(private_id, tries \\ @between_games_tries) do
    with nil <- read_table(private_id) do
      if is_binary(private_id) and tries > 0 and GameController.table_moving?(private_id) do
        Process.sleep(@between_games_ms)
        read_settled_table(private_id, tries - 1)
      else
        read_table(private_id)
      end
    end
  end

  defp recheck_table(table) do
    Process.send_after(self(), :recheck_table, @recheck_table_ms)
    table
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

  # The table's seats in the shape the lobby's are drawn from: an open
  # seat is `nil`.
  defp put_table(socket, table) do
    seating =
      Enum.map(table.seats, fn
        %{open: true} -> nil
        %{name: name} -> %{id: nil, name: name}
      end)

    assign(socket, table: table, variant: table.variant, seating: seating)
  end

  defp claimed_seat?(%{assigns: %{seating: seating, user_id: user_id}}),
    do: Enum.any?(seating, &(&1 && &1.id == user_id))

  # Reads the table again after `:table_changed`. The next game takes the
  # link over a moment after the last one lets go of it; a table that has
  # really closed says so itself (`:table_closed`).
  defp refresh_table(socket) do
    case read_table(socket.assigns.private_id) do
      %{} = table -> put_table(socket, table)
      nil -> socket
    end
  end

  # The table's own address now says it has closed.
  defp table_closed(socket),
    do: push_navigate(socket, to: TableLink.path(socket.assigns.private_id))

  # Another tab of this player is seated in the lobby: this page holds the
  # seat too. Only a connected page can hold a seat.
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

  defp lobby_label(id) when is_binary(id) and byte_size(id) == 4, do: id

  defp lobby_label(_id), do: "(malformed link)"

  defp session_user_id(%{"user_id" => user_id}) when is_binary(user_id), do: user_id
  defp session_user_id(_session), do: raise("user_id missing from the session")

  defp display_name(%{username: username}, _guest_name), do: username
  defp display_name(nil, guest_name) when is_binary(guest_name), do: guest_name
  defp display_name(_anonymous, _guest_name), do: "Anonymous"

  # The name a player without an account chose on this device (`StoreName`
  # in app.js keeps it), if it still passes the checks.
  defp guest_name(%{assigns: %{current_user: nil}} = socket) do
    with %{"_name" => name} when is_binary(name) <- get_connect_params(socket) || %{},
         {:ok, name} <- Accounts.guest_name(name) do
      name
    else
      _ -> nil
    end
  end

  defp guest_name(_socket), do: nil

  # The active tab lives in the URL (`/play?tab=private`) so it can be linked
  # to and survives a reload. Unknown values fall back to the public queue.
  def handle_params(params, uri, socket) do
    arriving = socket.assigns.arriving
    socket = assign(socket, tab: tab_from_params(params), arriving: false)

    case own_table(socket, params, arriving) do
      # The game page lives in another `live_session`: a full redirect.
      {:game, game_name} ->
        {:noreply, redirect(socket, to: ~p"/game/#{game_name}")}

      {:table, id} ->
        {:noreply, push_navigate(socket, to: TableLink.path(id))}

      nil ->
        if connected?(socket),
          do: {:noreply, act_on_params(params, uri, socket)},
          else: {:noreply, socket}
    end
  end

  # Where the player already is, when the address names no place. Someone
  # arriving at plain `/play` goes to the friend table they are at, or to
  # its game if they are seated in it; the Play a Friend tab is that table
  # too. A tab named in the address is that tab for a player seated in a
  # game, with the game's card: Play a Friend is where they make or join
  # another table. `/play?tab=public` is always the queue. Looked up each
  # time: a table can close, start its game or be left while this page is
  # open.
  defp own_table(%{assigns: %{live_action: :new}} = socket, params, arriving) do
    %{tab: tab, active_game: game, user_id: user_id} = socket.assigns
    plain = arriving and not Enum.any?(~w(tab start h r), &Map.has_key?(params, &1))

    cond do
      plain and match?(%{private: true}, game) -> {:game, game.id}
      game != nil -> nil
      plain or tab == "private" -> table_of(user_id)
      true -> nil
    end
  end

  defp own_table(_socket, _params, _arriving), do: nil

  defp table_of(user_id) do
    with id when is_binary(id) <- PrivateQueueManager.table_of(user_id), do: {:table, id}
  end

  # What a connected page's address asks it to do once; the address then
  # loses the param, so going back does not do it again.
  defp act_on_params(params, uri, socket) do
    private = socket.assigns.live_action == :private_game

    cond do
      # `b`: the link has been to the other slot and back (`SlotRouting`).
      Enum.any?(~w(h r b), &Map.has_key?(params, &1)) ->
        socket |> take_handoff() |> push_patch(to: page_path(socket, uri), replace: true)

      # The rules page's Play button (`/play?start=bots`), and Play again on
      # the final scores of a game against bots that has closed since
      # (`/play?start=again`). Only a connected page starts the game, so a
      # link preview or a prefetch never does.
      params["start"] in ~w(bots again) and not private ->
        socket |> play_bots(params["start"]) |> push_patch(to: page_path(socket), replace: true)

      private ->
        sit_on_arrival(socket)

      true ->
        rejoin_queue(socket)
    end
  end

  # The page's connection dropped and came back, and the public queue let
  # its player go meanwhile: they take their place again, with their bots.
  # Not if they are at a friend's table by now, or in a game.
  defp rejoin_queue(%{assigns: %{returning: true, in_queue: false, active_game: nil}} = socket) do
    user_id = socket.assigns.user_id

    with nil <- PrivateQueueManager.table_of(user_id),
         %{seat: seat, bots: bots} <- QueueStarter.take_back(user_id) do
      if Slot.draining?(),
        do: hand_off(socket, true, seat),
        else: rejoin_queue(socket, seat, bots)
    else
      _nothing_to_take_back -> socket
    end
  end

  defp rejoin_queue(socket), do: socket

  defp rejoin_queue(socket, seat, bots) do
    socket = join_queue(socket, seat: seat, from: "reconnect")
    %{in_queue: in_queue, queue_place: place, user_id: user_id} = socket.assigns

    if in_queue and place == nil and ActiveGames.find_game(user_id) == nil,
      do: spawn_bots(socket, min(bots, max_bots(socket)) - my_queued_bots(socket)),
      else: socket
  end

  # Seats the player again, in the seat they had, with the bots they had
  # added, as they were on the other slot. Bots come only with a player who
  # is seated here. A token from before seats were carried has none.
  defp take_handoff(%{assigns: %{handoff: %{} = handoff}} = socket) do
    socket = assign(socket, handoff: nil)
    joining = handoff.join and not socket.assigns.in_queue
    socket = if joining, do: join_queue(socket, seat: handoff[:seat]), else: socket

    # Only one page brings the player's bots: another tab of theirs arrives
    # with the same token, at the same moment after a deploy. The registry
    # lets one of them through for as long as it lives.
    if joining and socket.assigns.in_queue and brings_bots?(socket) do
      bots = min(handoff.bots, max_bots(socket)) - my_queued_bots(socket)
      spawn_bots(socket, bots, handoff[:bot_seats] || [])
    else
      socket
    end
  end

  defp take_handoff(socket), do: socket

  # Whoever opens a lobby's link, or types its code, takes a seat: having
  # the link means they came to play. There is no Join or Leave; going to
  # another page gives the seat up. Only a lobby still filling seats them
  # this way; a table that is playing shows its open seats to choose from.
  #
  # A person, that is. A link sent in a message is also opened by programs
  # (`LinkCheckers`), and one of them was seated as a guest's partner. So
  # the seat waits for a page nobody is looking at (`unseen/1`); such a
  # page still shows the lobby, and a tap on an open seat takes it.
  defp sit_on_arrival(socket) do
    %{private_id: id, table: table, in_queue: in_queue} = socket.assigns

    if is_binary(id) and table == nil and not in_queue and free_to_sit?(socket) do
      case {unseen(socket), Slot.draining?()} do
        {nil, false} ->
          socket |> assign(seat_held: nil) |> sit_down()

        # The page slept through the switch to the other slot, and its cookie
        # still leads its socket here: the table is there now.
        {nil, true} ->
          hand_off(socket, true)

        {why, _draining} ->
          hold_seat(socket, why)
      end
    else
      socket
    end
  end

  defp sit_down(socket) do
    from = friend_table_id(socket)
    socket = socket |> leave_friend_table() |> leave_game_behind()

    if blocked?(socket.assigns.active_game) do
      socket
    else
      socket = join_queue(socket)
      if socket.assigns.in_queue, do: socket, else: back_to_table(socket, from)
    end
  end

  # A public game the player walked away from ends for them when they come
  # to a friend's table: nobody is at it, and it would only wait out its
  # time. On 2026-12-19 (CHWC) a host played bots while a friend was on the
  # way, closed that page, and 17 minutes later its card kept them out of
  # their own table.
  #
  # Read again here, not from the card: a held page sits down later
  # (`"on_screen"`), and the player may be back at the game by then. A
  # table with no seat left takes nobody, so the game is kept for it.
  defp leave_game_behind(%{assigns: %{active_game: %{private: false}}} = socket) do
    %{user_id: user_id, private_id: id} = socket.assigns

    case ActiveGame.fetch(user_id) do
      %{private: false, left_behind: true} = game ->
        if nil in PrivateQueueManager.seating(id) do
          Logger.info(
            "Private lobby #{lobby_label(id)}: #{String.slice(user_id, 0, 8)} " <>
              "left game #{game.id}, which nobody was at, for this table"
          )

          socket |> assign(active_game: game) |> abandon("table_link")
        else
          assign(socket, active_game: game)
        end

      game ->
        assign(socket, active_game: game)
    end
  end

  defp leave_game_behind(socket), do: socket

  # Why nobody can be looking at this page, or `nil` when someone is:
  #
  #   * "checker": it comes from a network only link checkers use, or says
  #     it fetches previews. Never seated on arrival, whatever it says of
  #     itself afterwards.
  #   * "hidden": the page did not say it is on a screen. A link checker's
  #     page never is; a person's is in a background tab, or being loaded
  #     ahead by the browser, and takes its seat the moment they turn to it
  #     (`"on_screen"`). A page that says nothing counts as hidden.
  defp unseen(%{assigns: %{link_checker: true}}), do: "checker"
  defp unseen(%{assigns: %{on_screen: false}}), do: "hidden"
  defp unseen(_socket), do: nil

  # Said once for a page, in the log and (for a visitor who is tracked) the
  # site events: the way to see afterwards who was kept out of a seat. A
  # checker's line also says what its page said of itself, the only record
  # of whether the on-screen rule alone would have held it.
  defp hold_seat(%{assigns: %{seat_held: why}} = socket, why), do: socket

  defp hold_seat(socket, why) do
    %{private_id: id, user_id: user_id, on_screen: on_screen} = socket.assigns

    said =
      case {why, on_screen} do
        {"checker", true} -> ", page on screen"
        {"checker", false} -> ", page hidden"
        _hidden -> ""
      end

    Logger.info(
      "Private lobby #{lobby_label(id)}: #{String.slice(user_id, 0, 8)} opened the link, " <>
        "no seat (#{why})#{said}"
    )

    SiteTracking.track(socket, "seat_held", %{data: %{why: why}})
    assign(socket, seat_held: why)
  end

  # Whether the page said, as it connected, that it is in front of its
  # visitor (`_vis`, arrival.mjs).
  defp on_screen?(socket),
    do: connected?(socket) and (get_connect_params(socket) || %{})["_vis"] == 1

  defp link_checker?(socket) do
    connected?(socket) and
      (LinkCheckers.address?(client_ip(socket)) or
         LinkCheckers.fetcher?(get_connect_info(socket, :user_agent)))
  end

  # No game holds the player back: they have none, a friend table's, which
  # a page they just opened moves them from, or one they left behind, which
  # it ends for them. A page that only
  # reconnected (another table's old tab, back with the network) takes
  # nobody out of their game: it shows the game's card.
  defp free_to_sit?(%{assigns: %{active_game: nil}}), do: true

  defp free_to_sit?(%{assigns: %{active_game: game, returning: returning}}),
    do: (not blocked?(game) or left_behind?(game)) and not returning

  # A public game its player has been at and nobody is at now
  # (`leave_game_behind/1`).
  defp left_behind?(game), do: Map.get(game, :left_behind, false)

  # A page whose connection dropped and came back, rather than one the
  # player opened (the test client always joins for the first time).
  defp returning?(socket) do
    connected?(socket) and
      SiteTracking.arrival(get_connect_params(socket) || %{})[:nav] == "reconnect"
  end

  # A game the player has to rejoin or abandon before sitting anywhere else.
  # Not a friend table's: its seat can be taken back, so sitting down at
  # another friend table just leaves it (`leave_friend_table/1`).
  defp blocked?(nil), do: false
  defp blocked?(game), do: not Map.get(game, :private, false)

  # A bot takes the seat at the friend table the player is coming from.
  # The table waits a moment before ending for want of players: the one
  # they are going to may refuse them (`back_to_table/2`).
  defp leave_friend_table(%{assigns: %{active_game: %{private: true}}} = socket),
    do: abandon(socket, "table", moving: true)

  defp leave_friend_table(socket), do: socket

  # The friend table the player is seated at, by the id its link opens.
  defp friend_table_id(%{assigns: %{active_game: %{private: true, id: game_id}}}) do
    case Registry.lookup(Website45sV3.Registry, game_id) do
      [{pid, _}] -> GameController.table_id(pid)
      [] -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp friend_table_id(_socket), do: nil

  # A move gives up the seat at the table it starts from before the new
  # table has taken the player (it will not seat anyone who is in a game).
  # When the new table refuses them, they get the seat they left back: a
  # bot has it and it is open, to anyone, so it can be gone by now. A table
  # they were alone at is still there (`GameController.leave/4`). The page
  # shows their game's card again either way it stands.
  defp back_to_table(socket, from) when is_binary(from) do
    %{user_id: user_id, display_name: display_name} = socket.assigns

    with nil <- ActiveGames.find_game(user_id),
         %{pid: pid, seats: seats} <- read_settled_table(from),
         seat when is_integer(seat) <- Enum.find_index(seats, & &1.open),
         {:ok, _game_name} <- take_seat(pid, seat, {display_name, user_id}) do
      PrivateQueueManager.at_table(from, user_id)
    end

    assign(socket, active_game: ActiveGame.fetch(user_id))
  end

  defp back_to_table(socket, _from), do: socket

  defp abandon(%{assigns: %{active_game: %{id: game_id} = game}} = socket, from, opts \\ []) do
    ActiveGame.abandon(socket.assigns.user_id, game, opts)
    SiteTracking.track(socket, "abandon", %{game_name: game_id, data: %{from: from}})
    assign(socket, active_game: nil)
  end

  defp brings_bots?(socket) do
    key = {:handoff_bots, socket.assigns.user_id, queue_topic(socket)}
    match?({:ok, _pid}, Registry.register(Website45sV3.Registry, key, []))
  end

  # A link that opened no table keeps its address, where the page says
  # why: the Play a Friend tab's own address would lead a player at a
  # friend table away to it (`own_table/3`).
  defp page_path(%{assigns: %{live_action: :private_game, private_id: nil}}, uri),
    do: URI.parse(uri).path

  defp page_path(socket, _uri), do: page_path(socket)

  defp page_path(%{assigns: %{private_id: id}}) when is_binary(id), do: TableLink.path(id)
  defp page_path(%{assigns: %{tab: "private"}}), do: ~p"/play?tab=private"
  defp page_path(_socket), do: ~p"/play"

  defp tab_from_params(%{"id" => _private_id}), do: "private"
  defp tab_from_params(%{"tab" => tab}) when tab in @tabs, do: tab
  defp tab_from_params(_params), do: "public"

  # Runs for aborted mounts too (an invalid private link redirects straight
  # out of `mount/3`), hence the tolerant `assigns[...]` read. Not guaranteed
  # to run at all: a live navigation to another lobby page kills this process
  # without it. The queue monitors this process for that case (see
  # `QueueHolders`), so this is only the polite path.
  def terminate(_reason, socket) do
    if socket.assigns[:in_queue], do: leave_queue(socket, "disconnect")
    :ok
  end

  # The page came to the front (`SeatWhenShown` in app.js): its visitor is
  # looking at it, and takes the seat that waited for them.
  def handle_event("on_screen", _params, %{assigns: %{seat_held: "hidden"}} = socket) do
    socket = assign(socket, on_screen: true)
    {:noreply, if(connected?(socket), do: sit_on_arrival(socket), else: socket)}
  end

  def handle_event("on_screen", _params, socket), do: {:noreply, socket}

  def handle_event("join", _params, socket) do
    cond do
      socket.assigns.in_queue -> {:noreply, socket}
      Slot.draining?() -> {:noreply, hand_off(socket, true)}
      true -> {:noreply, join_queue(socket)}
    end
  end

  # An open seat at a table that is playing: the player takes it and goes
  # to the game, in the middle of a hand if need be.
  def handle_event("sit", %{"seat" => seat}, %{assigns: %{table: %{pid: pid}}} = socket)
      when seat in @private_seats do
    %{user_id: user_id, display_name: display_name, client_ip: client_ip} = socket.assigns

    cond do
      blocked?(socket.assigns.active_game) ->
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
        from = friend_table_id(socket)
        socket = leave_friend_table(socket)

        with :ok <- NetworkSeats.claim(user_id, client_ip),
             {:ok, game_name} <- take_seat(pid, String.to_integer(seat), {display_name, user_id}) do
          PrivateQueueManager.at_table(socket.assigns.private_id, user_id)
          SiteTracking.track(socket, "queue_join", %{data: %{queue: "private", table: true}})
          {:noreply, push_navigate(socket, to: ~p"/game/#{game_name}")}
        else
          {:error, {:network_limit, _limit} = reason} ->
            {:noreply, socket |> join_refused(reason) |> back_to_table(from)}

          {:error, :server_full} ->
            NetworkSeats.refused(user_id)
            {:noreply, socket |> join_refused(:server_full) |> back_to_table(from)}

          _refused ->
            NetworkSeats.refused(user_id)
            {:noreply, socket |> refresh_table() |> back_to_table(from)}
        end
    end
  end

  # An open seat at a private table: a seated player moves to it, anyone
  # else joins in it. Joining from a tab that is not holding the seat moves
  # a player seated from another tab. Taps past the per-player budget are
  # ignored.
  def handle_event("sit", %{"seat" => seat}, %{assigns: %{private_id: id}} = socket)
      when is_binary(id) and seat in @private_seats do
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

  # An open seat on the Play a Friend tab makes a table, and the player
  # sits in that seat when its page opens. So does one on the page of a code
  # that names no table, which is that tab at the code's address.
  def handle_event(
        "sit",
        %{"seat" => seat},
        %{assigns: %{live_action: :new, tab: "private"}} = socket
      )
      when seat in @private_seats,
      do: create_private(socket, String.to_integer(seat))

  def handle_event(
        "sit",
        %{"seat" => seat},
        %{assigns: %{live_action: :private_game, private_id: nil}} = socket
      )
      when seat in @private_seats,
      do: create_private(socket, String.to_integer(seat))

  # An open seat in the public queue: a player in the queue moves to it,
  # anyone else joins the queue in it. Taps past the per-player budget for
  # moves are ignored.
  def handle_event("sit", %{"seat" => seat}, %{assigns: %{live_action: :new}} = socket)
      when seat in ~w(0 1 2 3) do
    seat = String.to_integer(seat)
    %{user_id: user_id, in_queue: in_queue} = socket.assigns

    cond do
      in_queue and RateLimiter.check_seat_move(user_id) != :ok ->
        {:noreply, socket}

      in_queue ->
        QueueStarter.move_player(user_id, seat)
        {:noreply, read_players(socket)}

      Slot.draining?() ->
        {:noreply, hand_off(socket, true, seat)}

      true ->
        {:noreply, join_queue(socket, seat: seat)}
    end
  end

  # A seat no table has, or a tap on a page with no seats.
  def handle_event("sit", _params, socket), do: {:noreply, socket}

  # The next split of the button's two teams (`Partners.next/3`), in the
  # public queue its only two. A page that is not seated has no lit button.
  def handle_event("swap_partners", params, %{assigns: %{in_queue: true}} = socket) do
    case socket.assigns do
      %{table: %{}} ->
        {:noreply, socket}

      %{private_id: id} when is_binary(id) ->
        PrivateQueueManager.swap_partners(id, socket.assigns.user_id, swap_teams(params))
        {:noreply, read_seating(socket)}

      _public ->
        QueueStarter.swap_partners(socket.assigns.user_id)
        {:noreply, read_players(socket)}
    end
  end

  def handle_event("swap_partners", _params, socket), do: {:noreply, socket}

  # The game the table plays, chosen on the Play a Friend tab before there is
  # a table and by anyone seated in its lobby after. The table's code keeps
  # it, for when it opens again. A choice the lobby does not take (someone
  # sat down meanwhile) puts the menu back to the game it plays.
  def handle_event("set_variant", %{"variant" => id}, %{assigns: %{table: nil}} = socket) do
    %{private_id: private_id, in_queue: in_queue} = socket.assigns

    case Variant.get(id) do
      %Variant{} = variant when is_nil(private_id) ->
        {:noreply, assign(socket, variant: variant)}

      %Variant{} = variant when in_queue ->
        {:noreply, socket |> choose_variant(variant) |> read_seating() |> show_variant()}

      _ ->
        {:noreply, show_variant(socket)}
    end
  end

  def handle_event("set_variant", _params, socket), do: {:noreply, socket}

  def handle_event("leave", _params, socket) do
    {:noreply, leave(socket)}
  end

  # "Leave Game" at a friend table: out of the seat, whichever pages hold
  # it, and `/play` no longer leads here. The table's code brings them back.
  def handle_event("leave_table", _params, %{assigns: %{live_action: :private_game}} = socket) do
    socket = if socket.assigns.in_queue, do: leave(socket), else: socket
    PrivateQueueManager.forget_table(socket.assigns.user_id)
    {:noreply, push_navigate(socket, to: ~p"/play?tab=private")}
  end

  def handle_event("leave_table", _params, socket), do: {:noreply, socket}

  # A player without an account names themselves; an empty name goes back
  # to Anonymous. A seat they hold takes the new name at once.
  def handle_event("set_name", %{"name" => name}, %{assigns: %{current_user: nil}} = socket)
      when is_binary(name) do
    result = if String.trim(name) == "", do: {:ok, nil}, else: Accounts.guest_name(name)

    case result do
      {:ok, name} when name == socket.assigns.guest_name ->
        {:noreply,
         assign(socket, name_error: nil, name_taken: nil, name_typed: nil, editing_name: false)}

      {:ok, name} ->
        if RateLimiter.check_seat_move(socket.assigns.user_id) == :ok,
          do: {:noreply, rename(socket, name)},
          else: {:noreply, socket}

      # The refused name stays in the field, to be changed and not retyped.
      # An account's name may be the guest's own: the refusal offers sign-in.
      {:error, message} ->
        taken = if Accounts.registered_name?(name), do: String.trim(name)
        typed = String.slice(name, 0, User.max_name_length())
        {:noreply, assign(socket, name_error: message, name_taken: taken, name_typed: typed)}
    end
  end

  def handle_event("set_name", _params, socket), do: {:noreply, socket}

  # The name sits behind a pencil; the field shows only while it is changed.
  def handle_event("edit_name", _params, socket),
    do: {:noreply, assign(socket, editing_name: true)}

  def handle_event("cancel_name", _params, socket),
    do:
      {:noreply,
       assign(socket, editing_name: false, name_error: nil, name_taken: nil, name_typed: nil)}

  def handle_event("join_code", %{"code" => input}, socket) when is_binary(input) do
    if blocked?(socket.assigns.active_game),
      do:
        {:noreply,
         socket
         |> track_refused("code", :already_in_game)
         |> put_flash(:error, @active_game_message)},
      else: {:noreply, find_code(socket, input)}
  end

  def handle_event("create_private", _params, socket), do: create_private(socket)

  def handle_event("request_bot", _params, socket) do
    cond do
      Slot.draining?() ->
        {:noreply, hand_off(socket)}

      socket.assigns.active_game ->
        {:noreply,
         socket
         |> track_refused("bot", :already_in_game)
         |> put_flash(:error, @active_game_message)}

      my_queued_bots(socket) >= max_bots(socket) ->
        {:noreply,
         socket
         |> track_refused("bot", :bot_cap)
         |> put_flash(:error, "You already have #{max_bots(socket)} bots waiting.")}

      true ->
        {:noreply, add_bot(socket)}
    end
  end

  def handle_event("abandon_game", _params, socket) do
    case socket.assigns.active_game do
      nil ->
        {:noreply, socket}

      _game ->
        {:noreply, socket |> abandon("lobby") |> sit_after_abandon()}
    end
  end

  defp choose_variant(socket, variant) do
    %{private_id: id, user_id: user_id} = socket.assigns

    with :ok <- RateLimiter.check_seat_move(user_id),
         :ok <- PrivateQueueManager.set_variant(id, user_id, variant) do
      TableCodes.remember(id, variant)
    end

    socket
  end

  # A menu that has the focus keeps what was last chosen in it, whatever the
  # page is patched with: it is told (`VariantMenu` in app.js).
  defp show_variant(socket),
    do: push_event(socket, "variant", %{id: socket.assigns.variant.id})

  # Abandon on the page of a friend table that is filling: the game was all
  # that kept its link from seating them (`sit_on_arrival/1`), so they sit
  # down now. A host who abandoned here was left standing beside the table
  # with a friend in it, and made another. The tap is a person's, whatever
  # the page said when it opened. A table that is playing has its open
  # seats to choose from.
  defp sit_after_abandon(%{assigns: %{private_id: id, table: nil, in_queue: false}} = socket)
       when is_binary(id) do
    if Slot.draining?(),
      do: hand_off(socket, true),
      else: socket |> assign(seat_held: nil) |> join_queue()
  end

  defp sit_after_abandon(socket), do: socket

  # A bot is added to the table of whoever asks for it, so asking takes a
  # seat first. Bots added from outside the table used to fill it and start
  # the game without the player who added them.
  #
  # In the line behind a full queue there is no table to fill yet, and no
  # button: the server has no room for the game a bot would start.
  defp add_bot(%{assigns: %{queue_place: place}} = socket) when is_integer(place), do: socket
  defp add_bot(%{assigns: %{in_queue: true}} = socket), do: spawn_bots(socket, 1)

  defp add_bot(socket) do
    socket = join_queue(socket)
    %{in_queue: in_queue, queue_place: place, user_id: user_id} = socket.assigns

    # Refused, or in the line, or theirs was the last seat and the game is
    # starting.
    if in_queue and place == nil and ActiveGames.find_game(user_id) == nil,
      do: spawn_bots(socket, 1),
      else: socket
  end

  # A game against three bots at once, from the rules page's Play vs bots
  # (`start` "bots", its first hand coached) or a finished game's Play again
  # ("again"), never through the public queue: a person waiting there is not
  # seated with a newcomer.
  # The same limits as joining and adding three bots apply; the bots are
  # charged only once the game has started. The game's redirect comes on
  # the player's topic, as from the queue. While this slot drains for a
  # deploy the page reloads on the new one, which starts the game there.
  defp play_bots(socket, start) do
    %{user_id: user_id, client_ip: client_ip} = socket.assigns

    cond do
      Slot.draining?() and not Slot.seated_here?(user_id) ->
        SlotRouting.reload(socket, ~p"/play?start=#{start}")

      ActiveGames.find_game(user_id) != nil ->
        socket
        |> track_refused("bots", :already_in_game)
        |> assign(active_game: ActiveGame.fetch(user_id))
        |> put_flash(:error, @active_game_message)

      true ->
        socket = if socket.assigns.in_queue, do: leave(socket), else: socket

        with :ok <- RateLimiter.check_queue_join(client_ip),
             :ok <- bot_spawn_room(client_ip, 3),
             :ok <- NetworkSeats.claim(user_id, client_ip),
             :ok <- Matchmaking.start_game(bots_game_players(socket), queue: "bots") do
          charge_bots(client_ip, 3)
          PrivateQueueManager.forget_table(user_id)

          SiteTracking.track(socket, "queue_join", %{
            data: %{queue: "bots", from: bots_from(start)}
          })

          coach_first_hand(socket, start)
        else
          error -> bots_refused(socket, error)
        end
    end
  end

  defp bot_spawn_room(client_ip, count) do
    if RateLimiter.bot_spawn_room?(client_ip, count), do: :ok, else: {:error, :bots_rate_limited}
  end

  defp charge_bots(client_ip, count),
    do: Enum.each(1..count, fn _bot -> RateLimiter.check_bot_spawn(client_ip) end)

  # The game Play vs bots started opens with its first hand coached
  # (GameLive's "Tutorial").
  defp coach_first_hand(socket, "bots"),
    do: assign(socket, tutorial_game: ActiveGames.find_game(socket.assigns.user_id))

  defp coach_first_hand(socket, "again"), do: socket

  defp bots_from("bots"), do: "rules"
  defp bots_from("again"), do: "play_again"

  defp game_url(%{assigns: %{tutorial_game: game_name}}, game_name, url), do: url <> "?tutorial=1"
  defp game_url(_socket, _game_name, url), do: url

  defp bots_game_players(socket) do
    me =
      {Matchmaking.assign_display_name(socket.assigns.display_name, []), socket.assigns.user_id}

    [me | for(n <- 1..3, do: {"Bot#{n}", "bot_" <> Ecto.UUID.generate()})]
  end

  defp bots_refused(socket, {:error, :bots_rate_limited}) do
    socket
    |> track_refused("bots", :rate_limited)
    |> put_flash(:error, "You've added a lot of bots recently. Try again in a few minutes.")
  end

  defp bots_refused(socket, {:error, :too_many_games}) do
    NetworkSeats.release(socket.assigns.user_id)

    socket
    |> track_refused("bots", :server_full)
    |> put_flash(:error, "Server full")
  end

  defp bots_refused(socket, {:error, {:network_limit, _limit} = reason}),
    do: join_refused(socket, reason)

  defp bots_refused(socket, {:error, :rate_limited}), do: join_refused(socket, :rate_limited)

  defp bots_refused(socket, {:error, _reason}) do
    NetworkSeats.release(socket.assigns.user_id)

    socket
    |> track_refused("bots", :failed)
    |> put_flash(:error, "Could not start the game. Try again.")
  end

  # `seat` is the open seat tapped to make the table, if one was.
  defp create_private(socket, seat \\ nil) do
    cond do
      Slot.draining?() ->
        {:noreply, hand_off(socket)}

      blocked?(socket.assigns.active_game) ->
        {:noreply,
         socket
         |> track_refused("create", :already_in_game)
         |> put_flash(:error, @active_game_message)}

      true ->
        create_private_queue(socket, seat)
    end
  end

  defp create_private_queue(socket, seat) do
    private_id = TableCodes.fresh()
    %{user_id: user_id, client_ip: client_ip, variant: variant} = socket.assigns
    opts = [seat: seat, variant: variant]

    with :ok <- NetworkSeats.claim(user_id, client_ip),
         :ok <- PrivateQueueManager.create_queue(private_id, user_id, client_ip, opts) do
      TableCodes.remember(private_id, variant)
      create_private_queue_done(socket, private_id)
    else
      {:error, {:network_limit, limit}} ->
        {:noreply,
         socket |> track_refused("create", :network_limit) |> assign(network_limit: limit)}

      # The second half of a double tap: the first is already on its way to
      # its table.
      {:error, :too_soon} ->
        {:noreply, socket}

      {:error, reason} ->
        NetworkSeats.refused(user_id)

        {:noreply,
         socket |> track_refused("create", reason) |> put_flash(:error, create_error(reason))}
    end
  end

  defp create_private_queue_done(socket, private_id) do
    tag = PrivateQueueManager.lobby_tag(private_id)

    SiteTracking.track(socket, "private_created", %{
      data: %{lobby: tag, variant: socket.assigns.variant.id}
    })

    # The lobby's page seats them when it opens (`sit_on_arrival/1`).
    {:noreply, push_navigate(socket, to: TableLink.path(private_id))}
  end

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
  # it. Its seats stay open while the game is played, and once it closes
  # the page follows its players to their lobby on the live slot.
  def handle_info(:slot_draining, %{assigns: %{table: %{pid: pid}}} = socket) do
    {:noreply, socket |> assign(table_lobby: table_lobby(pid)) |> refresh_table()}
  end

  def handle_info(:table_changed, socket), do: {:noreply, refresh_table(socket)}

  def handle_info(:recheck_table, %{assigns: %{table: %{}, private_id: id}} = socket) do
    case read_settled_table(id) do
      %{} = table -> {:noreply, put_table(socket, table)}
      nil -> handle_info(:table_closed, socket)
    end
  end

  def handle_info(:recheck_table, socket), do: {:noreply, socket}

  def handle_info(:table_closed, %{assigns: %{table: %{}, table_lobby: lobby}} = socket)
      when is_binary(lobby) do
    {:noreply, SlotRouting.reload(socket, TableLink.path(lobby, r: Slot.rematch_token(lobby)))}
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

  # A private lobby of this player expired. Sent to every page of theirs,
  # without saying which lobby: only a page showing a lobby that is gone
  # acts on it. One on the public queue, at a playing table or in another
  # lobby stays as it is.
  def handle_info(:queue_closed, socket) do
    %{live_action: action, private_id: id, table: table} = socket.assigns

    if action == :private_game and table == nil and not PrivateQueueManager.queue_exists?(id) do
      {:noreply,
       socket
       |> assign(in_queue: false)
       |> put_flash(:error, "This game lobby has expired. Please create a new one.")}
    else
      {:noreply, socket}
    end
  end

  # Their table is full and its game cannot start: the server is at its
  # game cap (see `Matchmaking.start_game/2`). Sent after the join that
  # filled the table, so it outlasts that join's reset.
  def handle_info(:server_full, socket), do: {:noreply, assign(socket, server_full: true)}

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
      do: {:noreply, redirect(socket, to: game_url(socket, game_name, url))},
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
    socket = socket |> read_seating() |> left_on_another_page()

    cond do
      Enum.any?(socket.assigns.seating) -> {:noreply, follow_other_tab(socket, was_seated)}
      PrivateQueueManager.queue_exists?(id) -> {:noreply, socket}
      true -> {:noreply, lobby_gone(socket)}
    end
  end

  def handle_info(:lobby_changed, socket), do: {:noreply, socket}

  # The process that keeps the lobbies went down and none is left. The link
  # opens this one again, for whoever is on its page.
  def handle_info(:lobbies_gone, %{assigns: %{private_id: id, table: nil}} = socket)
      when is_binary(id) do
    {:noreply, socket |> cancel_bot_hint() |> assign(in_queue: false) |> lobby_gone()}
  end

  def handle_info(:lobbies_gone, socket), do: {:noreply, socket}

  # The public queue's seats changed. A message this page has already read
  # past is skipped. If the seats disagree with what this page holds (the
  # player joined or left from another page, or was matched), the queue
  # settles it.
  def handle_info({:queue_seats, version, _seats}, %{assigns: %{queue_version: seen}} = socket)
      when version <= seen,
      do: {:noreply, socket}

  def handle_info({:queue_seats, version, seats}, socket) do
    socket = assign(socket, queue_seats: seats, queue_version: version)

    case {seated?(socket), socket.assigns.in_queue} do
      {true, true} -> {:noreply, assign(socket, queue_place: nil)}
      {false, true} -> {:noreply, if(in_line?(socket), do: socket, else: catch_up(socket))}
      {true, false} -> {:noreply, catch_up(socket)}
      {false, false} -> {:noreply, socket}
    end
  end

  # The player's place in the line behind the seats, from the queue (see
  # `QueueStarter`), or `nil` once they have left it. Sent to every page of
  # theirs: one at a private table has no part in it, one that did not know
  # they were waiting (they joined from another page) holds the place too.
  # A message from the same change as the page's last read says nothing new
  # and is harmless; an older one is skipped.
  def handle_info({:queue_place, version, _place}, %{assigns: assigns} = socket)
      when version < assigns.queue_version or assigns.live_action == :private_game,
      do: {:noreply, socket}

  def handle_info({:queue_place, version, place}, socket) do
    socket = assign(socket, queue_version: version)

    case {place, socket.assigns.in_queue} do
      {nil, false} -> {:noreply, socket}
      {place, true} when is_integer(place) -> {:noreply, assign(socket, queue_place: place)}
      _joined_or_left_elsewhere -> {:noreply, catch_up(socket)}
    end
  end

  # Anything else a game tells its player (`{:next_game_failed, _}`, say)
  # is for the page at its table, not this one.
  def handle_info(_message, socket), do: {:noreply, socket}

  ## Queue helpers

  defp seated?(%{assigns: %{queue_seats: seats, user_id: user_id}}),
    do: Enum.any?(seats, &match?({_name, ^user_id}, &1))

  # The line stands behind four taken seats: a page that holds a place in
  # it and sees an open seat is behind (the queue started again, say).
  defp in_line?(%{assigns: %{queue_seats: seats, queue_place: place}}),
    do: is_integer(place) and not Enum.member?(seats, nil)

  # Leave means out, whichever other pages of the player hold the place.
  defp leave(socket) do
    topic = queue_topic(socket)
    Presence.untrack(self(), topic, socket.assigns.user_id)

    if socket.assigns.in_queue or socket.assigns.live_action != :private_game do
      leave_queue(socket, "explicit")
    end

    NetworkSeats.release(socket.assigns.user_id)

    socket = socket |> cancel_bot_hint() |> assign(in_queue: false)

    case socket.assigns.live_action do
      :private_game -> socket |> assign(queue: Presence.list(topic)) |> read_seating()
      _public -> read_players(socket)
    end
  end

  defp game_over(socket, game) do
    case socket.assigns.active_game do
      %{id: ^game} -> assign(socket, active_game: nil)
      _ -> socket
    end
  end

  # The table's game can end between reading it and asking it.
  defp take_seat(pid, seat, player) do
    GameController.take_seat(pid, seat, player)
  catch
    :exit, _ -> {:error, :table_closed}
  end

  # The lobby the table's players gather in again: the table's own (see
  # `GameLive`'s `rematch_path/1`).
  defp table_lobby(pid) do
    state = GameController.get_game_state(pid)
    state.table_id || state.rematch_id
  catch
    :exit, _ -> nil
  end

  # Only a player who will be seated on the other slot takes bots there, and
  # the seats go with them: theirs (or the one tapped) and, at a private
  # table, their bots', so the partners they chose stay partners.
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
          bot_seats: bot_seats,
          variant: socket.assigns.variant.id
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

  # In the public queue only the player's own seat goes with them; their
  # bots take the open ones.
  defp lobby_seats(%{assigns: %{live_action: :new, queue_seats: seats, user_id: user_id}}),
    do: {Enum.find_index(seats, &match?({_name, ^user_id}, &1)), []}

  defp lobby_seats(_socket), do: {nil, []}

  defp rename(socket, name) do
    %{user_id: user_id} = socket.assigns
    display_name = name || "Anonymous"

    if socket.assigns.in_queue do
      case socket.assigns.live_action do
        :private_game ->
          PrivateQueueManager.rename_player(socket.assigns.private_id, user_id, display_name)

        _ ->
          QueueStarter.rename_player(user_id, display_name)
      end

      Presence.update(self(), queue_topic(socket), user_id, %{display_name: display_name})
    end

    socket
    |> assign(guest_name: name, display_name: display_name, editing_name: false)
    |> assign(name_error: nil, name_taken: nil, name_typed: nil)
    |> push_event("store-name", %{name: name || ""})
  end

  defp queue_topic(%{assigns: %{live_action: :private_game, private_id: id}}),
    do: "private_queue:#{id}"

  defp queue_topic(_socket), do: "queue"

  # A playing table's seats come from its game (`put_table/2`).
  defp read_seating(%{assigns: %{table: %{}}} = socket), do: socket

  defp read_seating(%{assigns: %{private_id: id, variant: shown}} = socket) when is_binary(id) do
    %{variant: variant, seating: seating} =
      PrivateQueueManager.lobby(id) || %{variant: shown, seating: empty_seats(shown)}

    socket = assign(socket, variant: variant, seating: seating)
    if variant == shown, do: socket, else: show_variant(socket)
  end

  defp read_seating(socket), do: socket

  defp empty_seats(variant), do: Enum.map(Variant.seats(variant), fn _seat -> nil end)

  # The player tapped Leave on another page of theirs: this one is out too.
  defp left_on_another_page(socket) do
    if socket.assigns.in_queue and not claimed_seat?(socket) do
      Presence.untrack(self(), queue_topic(socket), socket.assigns.user_id)
      socket |> cancel_bot_hint() |> assign(in_queue: false)
    else
      socket
    end
  end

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

    # The network's place first (see `NetworkSeats`), then the seat itself.
    result =
      with :ok <- NetworkSeats.claim(user_id, socket.assigns.client_ip) do
        case socket.assigns.live_action do
          :private_game ->
            PrivateQueueManager.add_player(
              socket.assigns.private_id,
              {display_name, user_id},
              socket.assigns.client_ip,
              opts
            )

          _ ->
            join_public(socket, opts)
        end
      end

    case result do
      :ok ->
        # Already tracked when the page held the place before this join.
        Presence.track(self(), queue_topic(socket), user_id, %{display_name: display_name})
        waiting = waiting(socket)
        socket = read_players(socket)

        if Keyword.get(join_opts, :track, true) do
          SiteTracking.track(socket, "queue_join", %{
            data:
              join_source(
                %{queue: queue_kind(socket), waiting: ahead(socket) || waiting},
                join_opts[:from]
              )
          })
        end

        socket
        |> assign(
          in_queue: true,
          seat_held: nil,
          server_full: false,
          network_limit: nil,
          queue_joined_at: System.monotonic_time(:millisecond)
        )
        |> read_seating()
        |> schedule_bot_hint()

      {:error, {:network_limit, _limit} = reason} ->
        join_refused(socket, reason)

      {:error, reason} ->
        NetworkSeats.refused(user_id)
        join_refused(socket, reason)
    end
  end

  defp join_source(data, nil), do: data
  defp join_source(data, from), do: Map.put(data, :from, from)

  # In the public queue the player is no longer at a friend table.
  defp join_public(socket, opts) do
    %{display_name: display_name, user_id: user_id, client_ip: client_ip} = socket.assigns

    with :ok <- QueueStarter.add_player({display_name, user_id}, client_ip, opts),
         do: PrivateQueueManager.forget_table(user_id)
  end

  # Their network holds as many seats as it may for now: said on the page,
  # under the buttons, until a join goes through.
  defp join_refused(socket, {:network_limit, limit}) do
    socket
    |> track_refused("join", :network_limit)
    |> assign(network_limit: limit)
  end

  defp join_refused(socket, :already_in_game) do
    socket
    |> track_refused("join", :already_in_game)
    |> assign(active_game: ActiveGame.fetch(socket.assigns.user_id))
    |> put_flash(:error, @active_game_message)
  end

  defp join_refused(socket, :rate_limited) do
    socket
    |> track_refused("join", :rate_limited)
    |> put_flash(:error, "Too many queue joins from your network. Please wait and try again.")
  end

  # No room under the cap on seated people for one more at a playing table.
  defp join_refused(socket, :server_full) do
    socket
    |> track_refused("join", :server_full)
    |> put_flash(:error, "Server full")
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
      |> table_closed()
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

  # How many are waiting, before this player.
  defp waiting(%{assigns: %{live_action: :private_game, queue: queue}}), do: map_size(queue)
  defp waiting(%{assigns: %{queue_seats: seats}}), do: Enum.count(seats, & &1)

  # How many joined the public queue before this player, once the queue has
  # them: the four seated and those ahead in the line, or the others seated.
  defp ahead(%{assigns: %{live_action: :private_game}}), do: nil
  defp ahead(%{assigns: %{queue_place: place}}) when is_integer(place), do: place + 3
  defp ahead(socket), do: if(seated?(socket), do: waiting(socket) - 1)

  defp queue_waited_ms(%{assigns: %{queue_joined_at: joined_at}}) when is_integer(joined_at),
    do: System.monotonic_time(:millisecond) - joined_at

  defp queue_waited_ms(_socket), do: nil

  # The queue process decides atomically whether this was a departure: a
  # page closing is not one while another page of this session still holds
  # the place, and a matched player is already removed before their
  # redirect arrives.
  defp leave_queue(socket, reason) do
    if release_from_queue(socket, reason) == :ok do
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

  # A tap on Leave: out, whichever pages hold the place.
  defp release_from_queue(%{assigns: %{live_action: :private_game} = assigns}, "explicit") do
    PrivateQueueManager.remove_player(assigns.private_id, assigns.user_id)
  end

  defp release_from_queue(%{assigns: %{live_action: :private_game} = assigns}, _reason) do
    PrivateQueueManager.release_player(assigns.private_id, assigns.user_id)
  end

  defp release_from_queue(%{assigns: assigns}, "explicit") do
    QueueStarter.remove_player({assigns.display_name, assigns.user_id})
  end

  defp release_from_queue(%{assigns: assigns}, _reason) do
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
      waited = System.monotonic_time(:millisecond) - joined_at

      SiteTracking.record(context, "queue_leave", %{
        data: %{
          queue: queue,
          waited_ms: waited,
          reason: "disconnect",
          # Only the public queue shows the hint.
          hinted: queue == "public" and waited >= @bot_hint_after_ms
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

  # A player only ever needs enough bots to fill their game, so that is the
  # cap on bots one session can have waiting in a queue. The global process
  # cap lives in BotSupervisor.
  defp max_bots(%{assigns: %{live_action: :private_game, variant: variant}}),
    do: variant.players - 1

  defp max_bots(_socket), do: Variant.default().players - 1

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

        # The queue seated this player in a game as the tap came in, or let
        # them go: nothing to add a bot to.
        {:error, :requester_gone} ->
          {:halt, socket}

        # The lobby went as the tap came in: its last seat filled and the
        # game started (this player may be in it), or it closed.
        {:error, :queue_not_found} ->
          {:halt, socket |> track_refused("bot", :queue_not_found) |> lobby_gone()}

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

  ## Components

  # The public queue's four seats, taken in join order unless a player taps
  # one, and dealt in seat order, so seats 0 and 2 play 1 and 3 and are
  # drawn as partners, as at a private table; or the empty seats of the game
  # (`variant`) a new private table would play. The player's own seat reads
  # "You" only while this page has them in the queue. An open seat is a
  # button (`sit`), except for a player who has a game to go back to first.
  attr :seats, :list, required: true
  attr :user_id, :string, required: true
  attr :in_queue, :boolean, required: true
  attr :variant, Variant, default: nil
  attr :id, :string, default: "queue-seats"
  attr :seat_id, :string, default: "queue-seat"
  attr :locked, :boolean, default: false

  defp queue_seats(assigns) do
    assigns =
      assigns
      |> assign(taken: taken(assigns.seats, assigns.in_queue))
      |> update(:variant, &(&1 || Variant.default()))
      |> then(&assign(&1, groups: seat_groups(&1.variant, &1.seats)))

    ~H"""
    <div id={@id} class={["queue-cards table-seats queue-seats", seats_class(@variant)]}>
      <div :for={pair <- @groups} class="seat-pair" role="group" aria-label={group_label(@variant)}>
        <%= for {seat, player} <- pair do %>
          <div
            :if={player}
            id={"#{@seat_id}-#{seat}"}
            class={["player-card", mine?(player, @user_id, @in_queue) && "seat-mine"]}
          >
            <p :if={mine?(player, @user_id, @in_queue)}>You</p>
            <p :if={!mine?(player, @user_id, @in_queue)} title={elem(player, 0)}>
              {elem(player, 0)}
            </p>
          </div>
          <button
            :if={!player and !@locked}
            id={"#{@seat_id}-#{seat}"}
            type="button"
            class="seat-empty seat-open"
            phx-click="sit"
            phx-value-seat={seat}
            aria-label="Sit here"
          >
            Open
          </button>
          <div :if={!player and @locked} id={"#{@seat_id}-#{seat}"} class="seat-empty">Open</div>
        <% end %>
      </div>
      <.swap_buttons variant={@variant} taken={@taken} />
    </div>
    """
  end

  defp seat_groups(variant, seats) do
    for group <- Variant.groups(variant), do: Enum.map(group, &{&1, Enum.at(seats, &1)})
  end

  @doc """
  How a game's seats are laid out (`app.css`): two pairs side by side, a third
  under them, or everyone for themselves in one box.
  """
  def seats_class(variant) do
    cond do
      not Variant.partners?(variant) -> "table-seats-single"
      variant.sides > 2 -> "table-seats-three"
      true -> nil
    end
  end

  defp group_label(variant), do: if(Variant.partners?(variant), do: "Partners", else: "Seats")

  # The game a private table plays, a menu. In a lobby only someone seated
  # can choose, and only a game with a seat for everyone there.
  attr :variant, Variant, required: true
  attr :seated, :integer, default: 0
  attr :disabled, :boolean, default: false
  # On a page that lost its connection the tab's choice is made again; a
  # lobby's is the server's to say.
  attr :recover, :boolean, default: true

  defp variant_menu(assigns) do
    ~H"""
    <form
      id="variant-form"
      class="variant-form"
      phx-change="set_variant"
      phx-auto-recover={!@recover && "ignore"}
    >
      <label for="variant-select" class="sr-only">Game</label>
      <select
        id="variant-select"
        name="variant"
        class="variant-select"
        phx-hook="VariantMenu"
        data-plays={@variant.id}
        disabled={@disabled}
        autocomplete="off"
      >
        <option
          :for={variant <- Variant.all()}
          value={variant.id}
          selected={variant.id == @variant.id}
          disabled={variant.players < @seated}
          data-starts={to_string(variant.players == @seated)}
        >
          {Variant.label(variant)}
        </option>
      </select>
    </form>
    """
  end

  defp mine?({_name, id}, user_id, in_queue), do: in_queue and id == user_id

  # "Public Queue" and "Play a Friend" over every lobby page. On a private
  # lobby's page the friend tab is that page, and the queue is named in full
  # (`?tab=public`), or it would lead straight back here; elsewhere the
  # friend tab leads to the player's table, or to the tab that makes one.
  attr :tab, :string, required: true
  attr :on_lobby, :boolean, default: false

  defp lobby_tabs(assigns) do
    ~H"""
    <nav class="tabs" aria-label="Lobby type">
      <.link
        :if={@on_lobby}
        navigate={~p"/play?tab=public"}
        class="tab"
      >
        Public Queue
      </.link>
      <.link
        :if={!@on_lobby}
        patch={~p"/play"}
        class={["tab", @tab == "public" && "active"]}
        aria-current={@tab == "public" && "page"}
      >
        Public Queue
      </.link>
      <span :if={@on_lobby} class="tab active" aria-current="page">Play a Friend</span>
      <.link
        :if={!@on_lobby}
        patch={~p"/play?tab=private"}
        class={["tab", @tab == "private" && "active"]}
        aria-current={@tab == "private" && "page"}
      >
        Play a Friend
      </.link>
    </nav>
    """
  end

  # The top of a lobby page: a line about the table on the left (or, on the
  # Play a Friend tab, the menu of games) and the name
  # a player without an account goes by on the right, above the seats, then
  # the page's title. Under the tabs the
  # tab names the page, so its title is for screen readers only.
  attr :title, :string, required: true
  attr :hide_title, :boolean, default: false
  attr :info, :string, default: nil
  attr :guest, :boolean, default: false
  attr :guest_name, :string, default: nil
  attr :error, :string, default: nil
  attr :typed, :string, default: nil
  attr :sign_in, :string, default: nil
  attr :editing, :boolean, default: false
  slot :inner_block

  defp lobby_head(assigns) do
    ~H"""
    <div :if={(@guest or @info) || @inner_block != []} class="lobby-name">
      <p :if={@info} class="lobby-info">{@info}</p>
      {render_slot(@inner_block)}
      <.name_form
        :if={@guest}
        guest_name={@guest_name}
        error={@error}
        typed={@typed}
        sign_in={@sign_in}
        editing={@editing}
      />
    </div>
    <h1 class={["queue-title", @hide_title && "sr-only"]}>{@title}</h1>
    """
  end

  defp name_assigns(assigns) do
    %{
      guest: assigns.current_user == nil,
      guest_name: assigns.guest_name,
      error: assigns.name_error,
      typed: assigns.name_typed,
      sign_in: sign_in_path(assigns.name_taken, assigns[:lobby_path]),
      editing: assigns.editing_name
    }
  end

  # Sign-in with the refused name filled in, returning to this lobby.
  defp sign_in_path(nil, _lobby_path), do: nil
  defp sign_in_path(name, nil), do: ~p"/users/log_in?#{[username: name]}"

  defp sign_in_path(name, lobby_path),
    do: ~p"/users/log_in?#{[return_to: lobby_path, username: name]}"

  # Players without an account name themselves here; the name stays on the
  # device. Signed-in players go by their username. The name shows with a
  # pencil; the field opens on a tap and closes on Save or Escape. The hook
  # sits on the wrapper, which stays, so a save reaches the device after
  # the field has closed.
  attr :guest_name, :string, default: nil
  attr :error, :string, default: nil
  attr :typed, :string, default: nil
  attr :sign_in, :string, default: nil
  attr :editing, :boolean, default: false

  defp name_form(assigns) do
    assigns = assign(assigns, :max, User.max_name_length())

    ~H"""
    <div id="guest-name" class="guest-name" phx-hook="StoreName">
      <button
        :if={!@editing}
        id="edit-name-button"
        type="button"
        class="name-edit"
        phx-click="edit_name"
        aria-label={"Change name (#{@guest_name || "Anonymous"})"}
      >
        <span class="name-edit-value">{@guest_name || "Anonymous"}</span>
        <svg
          aria-hidden="true"
          xmlns="http://www.w3.org/2000/svg"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <path d="M17 3a2.85 2.85 0 0 1 4 4L7.5 20.5 2 22l1.5-5.5Z" /><path d="m15 5 4 4" />
        </svg>
      </button>
      <form :if={@editing} id="name-form" class="name-form" phx-submit="set_name">
        <label for="name-input" class="sr-only">Name</label>
        <input
          id="name-input"
          name="name"
          type="text"
          value={@typed || @guest_name}
          placeholder="Anonymous"
          maxlength={@max}
          autocomplete="nickname"
          autocapitalize="words"
          enterkeyhint="done"
          phx-mounted={JS.focus()}
          phx-keydown="cancel_name"
          phx-key="Escape"
          aria-invalid={to_string(@error != nil)}
          aria-describedby={@error && "name-error"}
        />
        <button type="submit" class="name-save">Save</button>
        <p :if={@error} id="name-error" class="name-error">
          {@error}<span :if={@sign_in}> · <.link href={@sign_in}>Sign in</.link></span>
        </p>
      </form>
    </div>
    """
  end

  # A private table's seats, partners in a box together. An open seat
  # is a button: it seats a visitor and moves a player who is already seated.
  attr :seating, :list, required: true
  attr :variant, Variant, required: true
  attr :user_id, :string, required: true
  attr :locked, :boolean, default: false
  attr :swap, :boolean, default: false

  defp table_seats(assigns) do
    groups = seat_groups(assigns.variant, assigns.seating)
    assigns = assign(assigns, groups: groups, taken: taken(assigns.seating, assigns.swap))

    ~H"""
    <div class={["queue-cards table-seats", seats_class(@variant)]}>
      <div :for={pair <- @groups} class="seat-pair" role="group" aria-label={group_label(@variant)}>
        <%= for {seat, player} <- pair do %>
          <div
            :if={player}
            class={["player-card", player.id == @user_id && "seat-mine"]}
          >
            <p>{player.name}</p>
            <p :if={player[:note]} class="player-card-note">{player.note}</p>
          </div>
          <button
            :if={!player}
            id={"seat-#{seat}"}
            type="button"
            class="seat-open"
            phx-click="sit"
            phx-value-seat={seat}
            disabled={@locked}
            aria-label="Sit here"
          >
            Open
          </button>
        <% end %>
      </div>
      <.swap_buttons variant={@variant} taken={@taken} />
    </div>
    """
  end

  @doc """
  The swap buttons of a game with partners, one between every two teams: it
  splits those two teams' players another way with each tap
  (`Partners.next/3`) and takes every tap. `taken` is the seats with someone
  in them, none for a page that cannot change them; a button with nobody to
  swap stands there unlit. `off` hides them in their places.
  """
  attr :variant, Variant, required: true
  attr :taken, :list, required: true
  attr :label, :string, default: "Swap partners"
  attr :off, :boolean, default: false

  def swap_buttons(assigns) do
    ~H"""
    <div :for={{a, b} = teams <- Partners.swaps(@variant)} class={["seat-vs", "seat-vs-#{a}-#{b}"]}>
      <button
        id={if @variant.sides == 2, do: "swap-partners", else: "swap-partners-#{a}-#{b}"}
        type="button"
        class={["seat-swap", @off && "seat-swap-off"]}
        phx-click="swap_partners"
        phx-value-teams={"#{a}-#{b}"}
        disabled={@off or not Partners.swap?(@taken, @variant, teams)}
        aria-label={swap_label(@label, @variant, teams)}
        title={@label}
      >
        <.swap_icon />
      </button>
    </div>
    """
  end

  defp swap_label(label, %{sides: 2}, _teams), do: label
  defp swap_label(label, _variant, {a, b}), do: "#{label}, teams #{a + 1} and #{b + 1}"

  def swap_icon(assigns) do
    ~H"""
    <svg
      aria-hidden="true"
      xmlns="http://www.w3.org/2000/svg"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      stroke-linecap="round"
      stroke-linejoin="round"
    >
      <path d="M4 8h15M15 4l4 4-4 4M20 16H5M9 12l-4 4 4 4" />
    </svg>
    """
  end

  @doc "The two teams a swap button names (`swap_buttons/1`), or `nil`."
  def swap_teams(%{"teams" => "0-1"}), do: {0, 1}
  def swap_teams(%{"teams" => "0-2"}), do: {0, 2}
  def swap_teams(%{"teams" => "1-2"}), do: {1, 2}
  def swap_teams(_params), do: nil

  # The seats with someone in them, for the swap buttons of a page that has
  # the player seated.
  defp taken(seats, true),
    do: for({player, seat} when player != nil <- Enum.with_index(seats), do: seat)

  defp taken(_seats, false), do: []

  # Shown to a full table whose game is waiting for the game cap.
  defp server_full(assigns) do
    ~H"""
    <p id="server-full" class="queue-status">Server full. Waiting for a table.</p>
    """
  end

  # Where the four seats would be, for a player in the line behind them:
  # their place, 1 for the next to be seated, and why there is a line. As
  # tall as the seats and with the reason inside it, so the button a
  # player tapped to join has Leave exactly where it was.
  attr :place, :integer, required: true

  defp queue_line(assigns) do
    ~H"""
    <div id="queue-line" class="queue-line">
      <p>Place in line</p>
      <p id="queue-place" class="queue-line-place">{@place}</p>
      <p id="server-full">Server full. Waiting for a table.</p>
    </div>
    """
  end

  # Shown when the visitor's network holds every seat it may (`NetworkSeats`).
  # "Due to demand" only when the server's filling is what set the figure.
  attr :limit, :integer, required: true

  defp network_limit(assigns) do
    ~H"""
    <p id="network-limit" class="queue-notice" role="status">
      {if @limit < NetworkSeats.max_seats(), do: "Due to demand, your", else: "Your"} wifi is limited to {@limit} players.
    </p>
    """
  end

  # Join / leave / bot controls shared by the public queue and private lobbies.
  attr :in_queue, :boolean, required: true
  attr :active_game, :any, required: true
  attr :join_label, :string, required: true
  attr :leave_label, :string, required: true
  attr :seats, :integer, required: true
  attr :bot_hint, :boolean, default: false
  attr :bots, :boolean, default: true

  defp queue_actions(%{active_game: %{}} = assigns) do
    ~H"""
    <ActiveGame.card game={@active_game} />
    """
  end

  # Join and Leave take turns in one spot, and "Add a bot" keeps its own, so
  # a tap never lands on a button that moved under it. `phx-disable-with`
  # holds the button until the server answers; a tap that cannot be sent
  # (no connection) leaves it looking pending (`app.css`).
  defp queue_actions(assigns) do
    ~H"""
    <div class="queue-actions">
      <button
        :if={!@in_queue}
        id="join-queue-button"
        type="button"
        phx-click="join"
        phx-disable-with=""
        class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 green-button queue-toggle"
      >
        {@join_label}
      </button>
      <button
        :if={@in_queue}
        id="leave-queue-button"
        type="button"
        phx-click="leave"
        phx-disable-with=""
        class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 red-button queue-toggle"
      >
        {@leave_label}
      </button>
      <.add_bot_button :if={@bots} seats={@seats} hint={@in_queue and @bot_hint} />
    </div>
    """
  end

  # Each click seats one bot; the count shows how full the table is, and the
  # last seat (`of`) starts the game. `hint` points at the button and says how many
  # bots would start the game.
  attr :seats, :integer, required: true
  attr :of, :integer, default: 4
  attr :hint, :boolean, default: false

  defp add_bot_button(assigns) do
    assigns = assign(assigns, :needed, max(assigns.of - assigns.seats, 1))

    ~H"""
    <span class={["bot-button-wrap", @hint && "bot-hint-on"]}>
      <button
        id="add-bot-button"
        type="button"
        phx-click="request_bot"
        class="text-sm font-semibold leading-6 text-white rounded-lg py-2 px-3 request-bot-button"
        aria-label={"Add a bot (#{@seats} of #{@of} seats filled)"}
        title="Add a bot"
      >
        <span aria-hidden="true">🤖</span>
        <span>Add a bot</span>
        <span class="bot-seat-count" aria-hidden="true">{@seats}/{@of}</span>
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

  # A friend table's way out, where the public queue has Leave Queue.
  defp leave_table_button(assigns) do
    ~H"""
    <button
      id="leave-table-button"
      type="button"
      phx-click="leave_table"
      phx-disable-with=""
      class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 red-button queue-toggle"
    >
      Leave Game
    </button>
    """
  end

  # The link without its scheme, so a phone shows all of it; the code at
  # its end stands out, to be read out across a room. Copy and Share send
  # the whole address (`data-url`).
  attr :private_id, :string, required: true

  defp share_link(assigns) do
    url = TableLink.url(assigns.private_id)
    shown = String.replace(url, ~r{\Ahttps?://}, "")
    code = if TableCode.valid?(assigns.private_id), do: assigns.private_id, else: ""
    assigns = assign(assigns, url: url, base: String.replace_suffix(shown, code, ""), code: code)

    ~H"""
    <div class="share-link-group">
      <span id="share_link" class="share-link-url" data-url={@url}><span class="share-link-base">{@base}</span><span
        :if={@code != ""}
        class="share-link-code"
      >{@code}</span></span>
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

  # The Play a Friend tab: a new table, or a friend's by its code. While a
  # code is typed, Join is the filled button and Create Private Game an
  # outline (`app.css`).
  attr :active_game, :any, required: true
  attr :variant, Variant, required: true
  attr :network_limit, :any, default: nil
  attr :code_input, :string, default: ""
  attr :code_error, :string, default: nil
  attr :name, :map, required: true

  defp friend_panel(assigns) do
    ~H"""
    <div id="friend-panel" class="queue-page queue-page-private">
      <.lobby_head title="Play a Friend" hide_title {@name}>
        <.variant_menu variant={@variant} disabled={blocked?(@active_game)} />
      </.lobby_head>
      <.queue_seats
        seats={empty_seats(@variant)}
        variant={@variant}
        user_id=""
        in_queue={false}
        id="friend-seats"
        seat_id="friend-seat"
        locked={blocked?(@active_game)}
      />
      <ActiveGame.card :if={@active_game} game={@active_game} />
      <button
        :if={!blocked?(@active_game)}
        id="create-private-button"
        type="button"
        phx-click="create_private"
        class="text-sm font-semibold leading-6 text-white rounded-lg bg-zinc-900 py-2 px-3 green-button"
      >
        Create Private Game
      </button>
      <.code_form
        :if={!blocked?(@active_game)}
        code_input={@code_input}
        code_error={@code_error}
      />
      <.network_limit :if={@network_limit} limit={@network_limit} />
    </div>
    """
  end

  # A friend's table by its code, on the Play a Friend tab and under a
  # table's own seats: going to the friend's table gives up the seat here.
  attr :code_input, :string, default: ""
  attr :code_error, :string, default: nil

  defp code_form(assigns) do
    ~H"""
    <form
      id="code-form"
      class="code-form"
      phx-submit="join_code"
      novalidate
    >
      <label for="code-input" class="code-or">or enter a friend's code</label>
      <div class="code-row">
        <input
          id="code-input"
          name="code"
          type="text"
          value={@code_input}
          placeholder="4-letter code"
          maxlength="64"
          autocomplete="off"
          autocapitalize="characters"
          autocorrect="off"
          spellcheck="false"
          enterkeyhint="go"
          class="code-input"
          phx-mounted={@code_error && JS.focus()}
          aria-invalid={to_string(@code_error != nil)}
          aria-describedby={@code_error && "code-error"}
        />
        <button type="submit" id="join-code-button" class="code-join" phx-disable-with="">
          Join
        </button>
      </div>
      <p :if={@code_error} id="code-error" class="code-error" role="alert" phx-hook="CodeError">
        {@code_error}
      </p>
    </form>
    """
  end

  def render(%{live_action: :private_game, table: %{}} = assigns) do
    ~H"""
    <div class="tabs-container">
      <.lobby_tabs tab="private" on_lobby />
      <div id="queue-root" class="queue-page">
        <.lobby_head title="Private Game" hide_title {name_assigns(assigns)} />
        <p class="queue-subtitle">{if @table.playing, do: "Game in progress", else: "Game over"}</p>

        <.table_seats
          seating={@seating}
          variant={@variant}
          user_id={@user_id}
          locked={blocked?(@active_game)}
        />

        <ActiveGame.card :if={@active_game} game={@active_game} />
        <p :if={!@active_game && !Enum.member?(@seating, nil)} class="queue-status">
          Table full
        </p>
        <div :if={!@active_game} class="queue-actions queue-actions-single">
          <.leave_table_button />
        </div>
        <.network_limit :if={@network_limit} limit={@network_limit} />
      </div>
    </div>
    """
  end

  # A code that names no table: the Play a Friend tab, at that address.
  def render(%{live_action: :private_game, private_id: nil} = assigns) do
    ~H"""
    <div class="tabs-container">
      <.lobby_tabs tab="private" on_lobby />
      <.friend_panel
        active_game={@active_game}
        variant={@variant}
        network_limit={@network_limit}
        code_input={@code_input}
        code_error={@code_error}
        name={name_assigns(assigns)}
      />
    </div>
    """
  end

  def render(%{live_action: :private_game} = assigns) do
    ~H"""
    <div class="tabs-container">
      <.lobby_tabs tab="private" on_lobby />
      <div id="queue-root" class="queue-page">
        <.lobby_head
          title="Private Game"
          hide_title
          info="Share this link with friends:"
          {name_assigns(assigns)}
        />
        <div class="share-link-row">
          <.share_link private_id={@private_id} />
        </div>

        <.variant_menu
          variant={@variant}
          seated={Enum.count(@seating, & &1)}
          disabled={!@in_queue}
          recover={false}
        />
        <.table_seats
          seating={@seating}
          variant={@variant}
          user_id={@user_id}
          locked={@active_game != nil}
          swap={@in_queue}
        />
        <div :if={@seat_held == "hidden"} id="seat-when-shown" phx-hook="SeatWhenShown" hidden></div>
        <%!-- A person on a network link checkers come from: not seated on
        arrival, and told how to sit. --%>
        <p :if={@seat_held == "checker"} id="seat-held" class="queue-status">
          Tap an open seat to join
        </p>

        <.server_full :if={@in_queue and @server_full and Enum.all?(@seating)} />
        <ActiveGame.card :if={@active_game} game={@active_game} />
        <div :if={!@active_game} class="queue-actions">
          <.leave_table_button />
          <.add_bot_button seats={map_size(@queue)} of={@variant.players} />
        </div>
        <.network_limit :if={@network_limit} limit={@network_limit} />
        <.code_form
          :if={!@active_game}
          code_input={@code_input}
          code_error={@code_error}
        />
      </div>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="tabs-container">
      <.lobby_tabs tab={@tab} />

      <div :if={@tab == "public"} id="queue-root" class="queue-page">
        <.lobby_head
          title="Queue"
          hide_title
          info={Variant.label(Variant.default())}
          {name_assigns(assigns)}
        />

        <.queue_line :if={@queue_place} place={@queue_place} />
        <.queue_seats
          :if={!@queue_place}
          seats={@queue_seats}
          user_id={@user_id}
          in_queue={@in_queue}
          locked={@active_game != nil}
        />

        <.server_full :if={@in_queue and @server_full and !@queue_place and Enum.all?(@queue_seats)} />
        <.queue_actions
          in_queue={@in_queue}
          active_game={@active_game}
          join_label="Join Queue"
          leave_label="Leave Queue"
          seats={Enum.count(@queue_seats, & &1)}
          bot_hint={@bot_hint}
          bots={@queue_place == nil}
        />
        <.network_limit :if={@network_limit} limit={@network_limit} />
      </div>

      <.friend_panel
        :if={@tab == "private"}
        active_game={@active_game}
        variant={@variant}
        network_limit={@network_limit}
        code_input={@code_input}
        code_error={@code_error}
        name={name_assigns(assigns)}
      />
    </div>
    """
  end
end
