defmodule Website45sV3Web.PageSignals do
  @moduledoc """
  Site events for what only the browser sees of a page
  (`assets/js/page_signals.mjs`), recorded through
  `Website45sV3Web.SiteTracking`:

    * `"page_hidden"` and `"page_shown"` - the lobby or the table went to
      the background (another tab or app, a locked phone) and came back.
      `page_shown` has `hidden_ms`. In the lobby both have `in_queue: true`
      for a visitor waiting in the queue; at the table both carry the
      `game_name`, and the game's timeline in the admin shows them
      (`Website45sV3.Analytics.Trail`).
      A turn that ran out between a `page_hidden` and its `page_shown` was
      not being looked at. A `page_hidden` with nothing after it is a page
      that never came back.
    * `"tap"` - a tap in the lobby: `el` (what was tapped), `phx` (its
      event), `text`, and `dead: true` for a tap on nothing that responds.
      The table's taps are in its replay instead.
    * `"page_exit"` - how a page was left, as it unloaded. `how`: `"back"`,
      `"forward"`, `"back_forward"`, `"reload"`, `"link"` (to `to`, a route
      of this site, or `to_host`), `"closed"` (the tab was closed, an
      address typed or the browser's own reload pressed: none of these is
      announced, and after a reload the next page view says `nav: "reload"`),
      or `"unknown"` in a browser that announces nothing (Firefox and Safari
      before 2026). `by_site: true`: a script started it, not the
      visitor (the lobby sending players to their table, LiveView reloading
      the page). `hidden: true`: the page was already in the background.
      `cached: true`: the browser kept the page for Back.
    * `"no_connect"` - a page that ran its scripts but had no live
      connection `waited_ms` after loading (`offline: true` when the browser
      said it had no network). A seat whose player never moved has one of
      these, a late page view with a long `connect_ms`, or nothing at all:
      the page never ran.

  A page going away shows two ways. `page_exit` is the browser
  saying why, and exists only when the page really unloaded. A
  `"queue_leave"` with reason `"disconnect"`, or a table's seat going to a
  bot, is the server seeing the connection end, whatever the cause. One of
  those without a `page_exit` is a connection that ended with the page
  still there: a phone that slept, a network that dropped.

  The first three come over the page's socket as a `"page_signal"` event,
  handled by a hook `attach/1` puts on every LiveView. The last two come
  as beacons to `Website45sV3Web.PageSignalController`, since they are sent
  as the connection goes, or without one. The browser is not trusted: only
  the names and fields listed here are kept, each checked, and a limited
  number is recorded: 150 for one page over its socket, and for one
  visitor what `Website45sV3.Security.RateLimiter` allows
  (`check_page_signal/1` over sockets, `check_signal/1` for beacons).
  """

  alias Website45sV3.Security.RateLimiter
  alias Website45sV3Web.SiteTracking

  @max_per_page 150
  @max_string 100
  @watched ["/play", "/play/:id", "/play/private/:id", "/game/:id"]
  @lobby ["/play", "/play/:id", "/play/private/:id"]
  @exits ~w(back forward back_forward reload link closed unknown)

  @doc """
  Handles `"page_signal"` on this socket's LiveView, tracked or not, so a
  view never sees the event.
  """
  def attach(socket) do
    socket
    |> Phoenix.LiveView.put_private(:page_signals, 0)
    |> Phoenix.LiveView.attach_hook(:page_signals, :handle_event, &handle_event/3)
  end

  defp handle_event("page_signal", params, socket) do
    recorded = socket.private[:page_signals] || 0

    with true <- recorded < @max_per_page,
         false <- SiteTracking.anonymous?(socket),
         route when is_binary(route) <- route(socket),
         {name, attrs} <- signal(params, route, socket.assigns),
         :ok <- RateLimiter.check_page_signal(visitor_id(socket)) do
      SiteTracking.track(socket, name, Map.put(attrs, :path, route))
      {:halt, Phoenix.LiveView.put_private(socket, :page_signals, recorded + 1)}
    else
      _ -> {:halt, socket}
    end
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp route(%{assigns: %{site_tracking: %{last_route: route}}}), do: route
  defp route(_socket), do: nil

  defp visitor_id(%{assigns: %{site_tracking: %{visitor_id: id}}}), do: id
  defp visitor_id(_socket), do: nil

  defp signal(%{"name" => name} = params, route, assigns)
       when name in ["page_hidden", "page_shown"] and route in @watched do
    hidden_ms = with %{"data" => %{"hidden_ms" => ms}} <- params, do: integer(ms, 86_400_000)

    data =
      %{}
      |> put(:hidden_ms, name == "page_shown" && is_integer(hidden_ms) && hidden_ms)
      |> put(:in_queue, route in @lobby && assigns[:in_queue] == true)

    {name, at_table(%{data: data}, route, assigns[:game_id])}
  end

  defp signal(%{"name" => "tap", "data" => %{} = tap}, route, _assigns) when route in @lobby do
    data =
      %{}
      |> put(:el, string(tap["el"]))
      |> put(:phx, string(tap["phx"]))
      |> put(:text, string(tap["text"]))
      |> put(:dead, tap["dead"] == true)

    {"tap", %{data: data}}
  end

  defp signal(_params, _route, _assigns), do: nil

  @doc """
  Records a beacon: `params` as the browser posted them, for the visitor in
  `context` (`SiteTracking.visitor_context/4`). Anything that is not a
  signal of a page of this site is dropped.
  """
  def beacon(%{} = context, router, %{"name" => name, "path" => path} = params)
      when name in ["page_exit", "no_connect"] do
    with {route, path_params} <- SiteTracking.route(router, path),
         %{} = data <- beacon_data(name, params, router) do
      attrs = at_table(%{path: route, data: data}, route, path_params["id"])
      SiteTracking.record(context, name, attrs)
    else
      _ -> :ok
    end
  end

  def beacon(_context, _router, _params), do: :ok

  defp beacon_data("page_exit", %{"how" => how} = params, router) when how in @exits do
    to =
      case SiteTracking.route(router, params["to"]) do
        {route, _params} -> route
        nil -> nil
      end

    %{how: how}
    |> put(:to, to)
    |> put(:to_host, host(params["to_host"]))
    |> put(:by_site, params["by_site"] == "1")
    |> put(:hidden, params["hidden"] == "1")
    |> put(:cached, params["cached"] == "1")
  end

  defp beacon_data("no_connect", params, _router) do
    %{}
    |> put(:waited_ms, integer(params["waited_ms"], 600_000))
    |> put(:offline, params["offline"] == "1")
    |> put(:hidden, params["hidden"] == "1")
  end

  defp beacon_data(_name, _params, _router), do: nil

  # An event at the table names its game, as the table's other events do.
  defp at_table(attrs, "/game/:id", game) when is_binary(game) and byte_size(game) <= 64,
    do: Map.put(attrs, :game_name, game)

  defp at_table(attrs, _route, _game), do: attrs

  # Only what is there is stored: no `false`, no `nil`.
  defp put(map, _key, value) when value in [nil, false], do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp string(value) when is_binary(value) and value != "",
    do: String.slice(value, 0, @max_string)

  defp string(_value), do: nil

  # A whole number of milliseconds, as a socket sends it (an integer) or a
  # beacon does (digits).
  defp integer(value, max) when is_integer(value) and value >= 0 and value <= max, do: value

  defp integer(value, max) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> integer(n, max)
      _ -> nil
    end
  end

  defp integer(_value, _max), do: nil

  defp host(value) when is_binary(value) do
    host = value |> String.downcase() |> String.replace_prefix("www.", "")
    if host =~ ~r/\A[a-z0-9.-]{1,100}\z/, do: host
  end

  defp host(_value), do: nil
end
