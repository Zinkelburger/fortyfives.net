defmodule Website45sV3Web.SlotRouting do
  @moduledoc """
  The app's side of blue/green routing (see `Website45sV3.Slot`).

  As a plug in the `:browser` pipeline it sets the `ff_slot` cookie to the
  slot that served the page. nginx only reads that cookie for a slot that
  is draining, so it pins a browser to the old slot while the deploy lets
  its games finish. A draining slot keeps a request only from a player
  seated in one of its games; anyone else gets the cookie cleared and is
  sent back to the same URL, which nginx then hands to the live slot.

  A friend table's link (`/play/KWPX`) is the one address a stranger to a
  game can arrive at while that game plays on the draining slot: a
  latecomer the group sent the link to. The live slot has never heard of
  the table, only of its code (`TableCodes`, in the database both slots
  share), and would open an empty lobby under it. So the live slot asks
  first, through the browser: it names the other slot in the cookie and
  sends the request round again, marked `?b=1`. nginx follows the cookie
  only to a slot that is draining. That slot keeps the request if the
  table is playing there, and the latecomer takes a seat in the game;
  otherwise it sends it on as it does any visitor's, the mark still on, and
  the live slot, asked a second time, opens the lobby. With nothing
  draining the marked request comes straight back here. One extra redirect
  for a link to a closed table, and no slot has to know of the other.

  As an `on_mount` hook it reloads a LiveView when its slot starts to
  drain, unless the player is seated in a game there. `QueueLive` handles
  the message itself, so the reload can carry the player's seat in the
  queue or lobby. It also reloads a page that slept through a release: its
  socket missed that message and joins the new slot with the old release's
  JavaScript and styles.
  """
  import Plug.Conn

  alias Website45sV3.Game.GameController
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.TableCodes
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Slot
  alias Website45sV3.Turnstile

  @cookie "ff_slot"
  # Marks a table's link the other slot has been asked about.
  @asked "b"
  @slots ~w(blue green)
  @cookie_options [
    max_age: 24 * 60 * 60,
    http_only: true,
    same_site: "Lax",
    secure: Application.compile_env(:website_45s_v3, :secure_cookies, false)
  ]

  def init(opts), do: opts

  def call(conn, _opts) do
    case Slot.name() do
      nil -> conn
      slot -> route(conn |> fetch_cookies() |> fetch_query_params(), slot)
    end
  end

  defp route(conn, slot) do
    code = table_code(conn)

    cond do
      not Slot.draining?() ->
        if ask_other?(conn, code),
          do: ask_other(conn, slot),
          else: put_resp_cookie(conn, @cookie, slot, @cookie_options)

      Slot.seated_here?(get_session(conn, :user_id)) or playing_here?(code) ->
        put_resp_cookie(conn, @cookie, slot, @cookie_options)

      # Sent here because of the cookie: clear it and go again.
      conn.cookies[@cookie] == slot and conn.method == "GET" ->
        conn
        |> delete_resp_cookie(@cookie, Keyword.delete(@cookie_options, :max_age))
        |> put_resp_header("cache-control", "no-store")
        |> Phoenix.Controller.redirect(to: current_path(conn))
        |> halt()

      # Sent here without the cookie: nginx still names this slot live, or
      # an nginx worker from before the switch took the request. Serve it,
      # but do not pin the browser here; the page's LiveView connects with a
      # new request, which goes to the live slot.
      true ->
        conn
    end
  end

  defp current_path(%{query_string: ""} = conn), do: conn.request_path
  defp current_path(conn), do: conn.request_path <> "?" <> conn.query_string

  # The code in a friend table's link. Not with a handoff or a rematch
  # token: those open the table's lobby on the live slot. Nor from a network
  # that has used up its wrong codes: its page says so for any code
  # (`QueueLive`), and where the request went would tell a guess from a
  # table.
  defp table_code(%{method: "GET", path_info: ["play", code], query_params: params} = conn) do
    if TableCode.valid?(code) and not Map.has_key?(params, "h") and not Map.has_key?(params, "r") and
         not RateLimiter.table_codes_exhausted?(Turnstile.client_ip(conn)),
       do: code
  end

  defp table_code(_conn), do: nil

  # A table that is not here, lobby or game, but whose code is remembered:
  # closed, or playing on the slot this one is replacing.
  defp ask_other?(_conn, nil), do: false

  defp ask_other?(conn, code) do
    not Map.has_key?(conn.query_params, @asked) and not here?(code) and TableCodes.known?(code)
  end

  defp here?(code) do
    PrivateQueueManager.queue_exists?(code) or GameController.table_game(code) != nil or
      GameController.table_moving?(code)
  end

  defp playing_here?(nil), do: false
  defp playing_here?(code), do: GameController.table_game(code) != nil

  defp ask_other(conn, slot) do
    [other] = @slots -- [slot]
    # The query as it came, with the mark added: encoding the parsed params
    # again raises on a nested one (`?a[b]=1`).
    mark = @asked <> "=1"
    query = if conn.query_string == "", do: mark, else: conn.query_string <> "&" <> mark

    conn
    |> put_resp_cookie(@cookie, other, @cookie_options)
    |> put_resp_header("cache-control", "no-store")
    |> Phoenix.Controller.redirect(to: conn.request_path <> "?" <> query)
    |> halt()
  end

  @doc false
  def on_mount(:default, _params, session, socket) do
    if Slot.name() && Phoenix.LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(Website45sV3.PubSub, Slot.topic())
      user_id = session["user_id"]
      socket = if Phoenix.LiveView.static_changed?(socket), do: reload(socket), else: socket

      {:cont,
       Phoenix.LiveView.attach_hook(socket, :slot_routing, :handle_info, fn
         :slot_draining, socket -> on_drain(socket, user_id)
         _msg, socket -> {:cont, socket}
       end)}
    else
      {:cont, socket}
    end
  end

  defp on_drain(%{view: Website45sV3Web.QueueLive} = socket, _user_id), do: {:cont, socket}

  defp on_drain(socket, user_id) do
    if Slot.seated_here?(user_id) do
      {:halt, socket}
    else
      {:halt, reload(socket)}
    end
  end

  @doc """
  Reloads the page (or loads `to`). The request reaches this slot again
  with the cookie, and the plug above sends it on to the live slot.
  """
  def reload(socket, to \\ nil) do
    Phoenix.LiveView.push_event(socket, "ff-reload", if(to, do: %{to: to}, else: %{}))
  end
end
