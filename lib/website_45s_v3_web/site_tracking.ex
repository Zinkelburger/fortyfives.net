defmodule Website45sV3Web.SiteTracking do
  @moduledoc """
  Records `Website45sV3.Analytics.SiteEvent`s from LiveViews: a page view
  each time a connected view lands on a new route, and whatever the view
  reports through `track/3` (joining the queue, adding a bot, ...).

  Only connected sockets are tracked, and known crawlers are skipped, so the
  numbers count people whose browser ran the page. Paths are stored as the
  route pattern (`/game/:id`), never with ids or tokens in them.

  A page view says how the page was reached in `data.nav` (see `arrival/1`):
  the browser's Back shows as `"back"`, and as `data.redirects` when the
  page it went back to sent the browser on to this one. A loaded page also
  says how long it took to connect (`data.connect_ms`), and a page joining
  again how long its connection was down.

  Every event carries the browser's family and operating system
  (`Website45sV3.Analytics.UserAgent`). What only the browser sees of a
  page (hidden, left, never connected) comes in through
  `Website45sV3Web.PageSignals`, which this hook also attaches.

  The browser decides how many of these it sends, so what is stored is
  limited: per network per UTC day (`RateLimiter.check_site_event/1`; the
  context holds the client's address for that, and it is never stored) and
  for the whole site per UTC day (`Analytics.take_site_event_slot/0`).
  Past either, events are dropped and the pages carry on.

  A visitor `Website45sV3Web.TrackingRegion` does not track (`"untracked"`
  in the session, see `Website45sV3Web.VisitorId`) is recorded under an id
  made for this one page connection, with no seat id, viewport or referrer,
  and only what the server itself sees: what the browser would report
  (`Website45sV3Web.ClientEvents`, `Website45sV3Web.PageSignals`) is not
  kept for them (`anonymous?/1`). The socket's `:site_untracked` assign says
  which, for the table's replay.

  Mount it with `on_mount: [{Website45sV3Web.SiteTracking, :default}]`
  after the hook that assigns `:user_id`.
  """
  require Logger

  alias Website45sV3.Analytics
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.UserAgent
  alias Website45sV3.Analytics.Writer
  alias Website45sV3.LinkCheckers
  alias Website45sV3.Repo
  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Turnstile

  @crawler ~r/bot|crawl|spider|slurp|headless|lighthouse|preview|facebookexternalhit/i
  @mobile ~r/Mobi|Android|iPhone|iPad/
  # What the browser says of a page load (assets/js/arrival.mjs).
  # "back_forward": one of the two, in a browser that does not say which.
  @page_loads ~w(navigate reload back forward back_forward prerender)

  def on_mount(:default, _params, session, socket) do
    socket =
      socket
      |> Phoenix.Component.assign(:site_untracked, session["untracked"] == true)
      |> Phoenix.Component.assign(:site_tracking, socket_context(socket, session))
      |> Website45sV3Web.PageSignals.attach()

    if socket.assigns.site_tracking && socket.router do
      {:cont, Phoenix.LiveView.attach_hook(socket, :site_tracking, :handle_params, &page_view/3)}
    else
      {:cont, socket}
    end
  end

  @doc """
  Records `name` for this socket's visitor. A no-op for sockets that are not
  tracked (disconnected renders, crawlers, tests that build sockets by hand).
  """
  def track(socket, name, attrs \\ %{})

  def track(%{assigns: %{site_tracking: context}}, name, attrs), do: record(context, name, attrs)
  def track(_socket, _name, _attrs), do: :ok

  @doc """
  Merges `data` into the `data` of every event this socket records from now
  on, page views included (a private lobby tags its events with the lobby).
  """
  def put_data(%{assigns: %{site_tracking: %{} = context}} = socket, data) do
    context = Map.update(context, :data, data, &Map.merge(&1, data))
    Phoenix.Component.assign(socket, :site_tracking, context)
  end

  def put_data(socket, _data), do: socket

  @doc """
  The socket's tracking context, for recording an event after the LiveView
  is gone (see `record/3`). `nil` when the socket is not tracked.
  """
  def context_of(%{assigns: %{site_tracking: %{} = context}}), do: context
  def context_of(_socket), do: nil

  @doc """
  True for a socket whose visitor is recorded under a one-connection id
  (see the module docs): what their browser reports is not kept.
  """
  def anonymous?(%{assigns: %{site_tracking: %{anonymous: true}}}), do: true
  def anonymous?(_socket), do: false

  @doc """
  Records `name` with a context taken by `context_of/1`; a no-op for `nil`.
  """
  def record(%{} = context, name, attrs) do
    {data, attrs} = attrs |> Map.new() |> Map.pop(:data, %{})

    context
    |> Map.drop([:last_route, :arrival])
    |> Map.merge(attrs)
    |> Map.put(:data, Map.merge(Map.get(context, :data, %{}), data))
    |> Map.put(:name, name)
    |> insert()
  end

  def record(_context, _name, _attrs), do: :ok

  @doc """
  Puts the client's address on a context from `visitor_context/4`, for the
  per-network limit. Only the limiter sees it; it is never stored. An
  address only link checkers come from (`LinkCheckers`) is no visitor's:
  `nil`, whatever its browser looks like.
  """
  def put_client(%{} = context, client_ip) when is_binary(client_ip) do
    if LinkCheckers.address?(client_ip), do: nil, else: Map.put(context, :client, client_ip)
  end

  def put_client(context, _client_ip), do: context

  @doc """
  The tracking context of a browser that is not on a socket (a beacon, see
  `Website45sV3Web.PageSignals`), for `record/3`: the visitor and player
  ids of its session, its user agent, and `"_vw"`, `"_vh"` and `"_ref"` as a
  page's connect params have them. `nil` for a browser that is not tracked:
  no visitor id, a crawler, Meta's link scanner.
  """
  def visitor_context(visitor_id, player_id, user_agent, params) when is_binary(visitor_id) do
    user_agent = user_agent || ""

    context = %{
      visitor_id: visitor_id,
      player_id: player_id,
      device: if(Regex.match?(@mobile, user_agent), do: "mobile", else: "desktop"),
      browser: UserAgent.browser(user_agent),
      os: UserAgent.os(user_agent),
      viewport_w: positive_int(params["_vw"]),
      viewport_h: positive_int(params["_vh"]),
      referrer: referrer_host(params["_ref"])
    }

    if Regex.match?(@crawler, user_agent) or link_scanner?(context), do: nil, else: context
  end

  def visitor_context(_visitor_id, _player_id, _user_agent, _params), do: nil

  @doc """
  The route pattern (`/game/:id`) `path` has in `router`, as events store
  paths, and the path's params. `nil` for a path that is no page.
  """
  def route(router, path) when is_binary(path) do
    case Phoenix.Router.route_info(router, "GET", path, nil) do
      %{route: route, path_params: params} -> {route, params}
      _ -> nil
    end
  end

  def route(_router, _path), do: nil

  defp socket_context(socket, session) do
    user_agent = Phoenix.LiveView.get_connect_info(socket, :user_agent)

    with true <- Phoenix.LiveView.connected?(socket),
         params = Phoenix.LiveView.get_connect_params(socket) || %{},
         %{} = context <- session_context(session, user_agent, params) do
      arrival = if context[:anonymous], do: %{}, else: arrival(params)

      context
      |> Map.merge(%{arrival: arrival, last_route: nil})
      |> put_client(
        Turnstile.client_ip(
          Phoenix.LiveView.get_connect_info(socket, :x_headers),
          Phoenix.LiveView.get_connect_info(socket, :peer_data)
        )
      )
    else
      _ -> nil
    end
  end

  defp session_context(%{"untracked" => true}, user_agent, _params) do
    # Nothing the page sent is kept, only what the request itself says.
    case visitor_context(
           SiteEvent.untracked_prefix() <> Ecto.UUID.generate(),
           nil,
           user_agent,
           %{}
         ) do
      %{} = context -> Map.put(context, :anonymous, true)
      nil -> nil
    end
  end

  defp session_context(session, user_agent, params),
    do: visitor_context(session["visitor_id"], session["user_id"], user_agent, params)

  # Meta opens every link sent in a Messenger or Instagram message in a
  # scripted browser of its own, seconds after it is sent. It runs the page,
  # so it gets a socket, and its user agent is an ordinary Chrome's; what
  # gave it away at first was a facebook.com referrer with one of its two
  # fixed window sizes. Counted as visitors, these made every shared private
  # table look like an invitation nobody accepted. It has since come as an
  # iPhone's Safari in another size, so the address it comes from is what
  # is relied on (`put_client/2`); this stays for one that comes from
  # somewhere new.
  defp link_scanner?(%{referrer: referrer, viewport_w: w, viewport_h: h})
       when referrer in ["facebook.com", "m.facebook.com"] and is_integer(w) and is_integer(h) do
    {w, h} == {412, 915} or (w == 1050 and h >= 1800)
  end

  defp link_scanner?(_context), do: false

  defp page_view(_params, uri, socket) do
    route =
      case route(socket.router, URI.parse(uri).path) do
        {route, _params} -> route
        nil -> nil
      end

    context = socket.assigns.site_tracking

    # handle_params also runs for patches within a page (tabs, modals);
    # only a move to a different route counts as a new page.
    if route && route != context.last_route do
      # How the page was reached is true of the socket's first page only.
      arrival = if context.last_route, do: %{}, else: context.arrival
      track(socket, "page_view", %{path: route, data: arrival})
      # Its "page_leave" follows when the page closes.
      Website45sV3Web.PageLeaves.watch(context, route)

      {:cont, Phoenix.Component.assign(socket, :site_tracking, %{context | last_route: route})}
    else
      {:cont, socket}
    end
  end

  # How the visitor got to this page, for the page view's `data`:
  #
  #   * `nav` - `"navigate"` (a link, a typed address, a redirect), `"reload"`
  #     (the visitor's, or the site loading the page it is on again),
  #     `"back"`, `"forward"`, `"back_forward"`: a page the browser loaded;
  #     `"link"`: a live navigation within the site, with `"back"` and
  #     `"forward"` again for the browser's buttons; `"reconnect"`: the same
  #     page joining again after its connection dropped.
  #   * `redirects` - on a loaded page, how many redirects led to it, if any.
  #     Back onto a game that is over reads `nav: "back", redirects: 1` on
  #     the lobby.
  #   * `connect_ms` - on a loaded page, from the start of the navigation
  #     to the page joining its live connection. A page that has none after
  #     10 seconds also records a `"no_connect"`.
  #   * `count`, `offline_ms`, `hidden` - on a reconnect: which one it is for
  #     this page, how long the browser knew the connection to be down, and
  #     `hidden: true` when the page was in the background for it (a phone
  #     that slept, not a bad network; the sleep itself is not counted in
  #     `offline_ms`, see `"page_shown"` for it).
  @doc false
  def arrival(params) do
    nav = params["_nav"]

    cond do
      positive_int(params["_mounts"]) ->
        reconnect(params)

      is_binary(params["_live_referer"]) ->
        %{nav: if(nav in ~w(back forward), do: nav, else: "link")}

      nav in @page_loads ->
        page_load(nav, params)

      true ->
        %{}
    end
  end

  defp page_load(nav, params) do
    %{nav: nav}
    |> put_if(:redirects, params["_redir"], 1..20)
    |> put_if(:connect_ms, params["_ms"], 0..600_000)
  end

  defp reconnect(params) do
    %{nav: "reconnect", count: params["_mounts"]}
    |> put_if(:offline_ms, params["_gap"], 0..86_400_000)
    |> Map.merge(if params["_hid"] == 1, do: %{hidden: true}, else: %{})
  end

  defp put_if(map, key, value, range) when is_integer(value),
    do: if(value in range, do: Map.put(map, key, value), else: map)

  defp put_if(map, _key, _value, _range), do: map

  # Our own pages are not a referrer; neither is an empty or garbled value.
  defp referrer_host(url) when is_binary(url) and url != "" do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        host = host |> String.downcase() |> String.replace_prefix("www.", "")
        if host in ["fortyfives.net", "localhost"], do: nil, else: String.slice(host, 0, 100)

      _ ->
        nil
    end
  end

  defp referrer_host(_url), do: nil

  defp positive_int(n) when is_integer(n) and n > 0 and n < 20_000, do: n
  defp positive_int(_n), do: nil

  # Analytics must never take a page down, or make it wait: the row is
  # written by `Website45sV3.Analytics.Writer`, after this returns, and a
  # write that fails is dropped. A client whose address is unknown is
  # limited by its visitor id.
  defp insert(attrs) do
    {client, attrs} = Map.pop(attrs, :client)
    client = client || (is_binary(attrs[:visitor_id]) && "visitor:" <> attrs.visitor_id)
    changeset = SiteEvent.changeset(%SiteEvent{}, attrs)

    with :ok <- RateLimiter.check_site_event(client),
         :ok <- Analytics.take_site_event_slot(),
         true <- changeset.valid? || {:error, changeset} do
      Writer.cast(fn -> Repo.insert(changeset) end)
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        Logger.debug("site event dropped: #{inspect(changeset.errors)}")

      {:error, _limited} ->
        :ok
    end
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Exqlite.Error] ->
      Logger.warning("site event not recorded: #{Exception.message(error)}")
  end
end
