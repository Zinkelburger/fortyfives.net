defmodule Website45sV3Web.ClientEvents do
  @moduledoc """
  Site events the browser reports itself, through `Website45sV3Web.SiteTracking`:

    * `"rules_read"` - the reader stopped on a section of `/rules` further
      down than any before in this page load (`section`, its place `index`
      of `of`, the page `layout`, and `seconds` since the page opened). The furthest a visitor
      got is their highest `index` (`assets/js/rules_nav.mjs`).
    * `"rules_jump"` - a tap on a link of the rules' contents (`section`,
      `from`: `"bar"` or `"rail"`). A jump can skip sections, so a reader
      who jumped did not necessarily read up to their furthest section.
    * `"rules_print"` - the rules' Print button.
    * `"rules_replay"` - the example hand replay was started or watched from
      start to finish (`stage`: `"started"` or `"done"`).
    * `"client_error"` - a script error on any page from the site's own
      scripts (`kind`, `message`, `source`, `line`, `col`; see
      `assets/js/client_errors.mjs`).

  A hook pushes `"site_track"` with a `name` and `data`. The browser is not
  trusted: only the names and fields listed here are kept, strings are cut
  short, and one page records a limited number of them, and one visitor's
  pages together what `RateLimiter.check_page_signal/1` allows, so a script
  cannot fill the table. The event is always handled here, also for sockets
  that are not tracked.

  Mount it with `on_mount: [{Website45sV3Web.ClientEvents, :default}]` after
  `Website45sV3Web.SiteTracking`.
  """

  alias Website45sV3.Security.RateLimiter
  alias Website45sV3Web.SiteTracking

  # A section's place on /rules: the insights page draws a row for each
  # number up to the highest `of`, so it is held to a page's worth.
  @max_section 200

  @fields %{
    "rules_read" => %{
      "section" => :string,
      "index" => {:integer, @max_section},
      "of" => {:integer, @max_section},
      "layout" => {:one_of, [Website45sV3Web.RulesGuide.layout()]},
      "seconds" => :integer
    },
    "rules_jump" => %{"section" => :string, "from" => :string},
    "rules_print" => %{},
    "rules_replay" => %{"stage" => {:one_of, ~w(started done)}},
    "client_error" => %{
      "kind" => :string,
      "message" => :string,
      "source" => :string,
      "line" => :integer,
      "col" => :integer
    }
  }
  @max_per_page 60
  @max_string 200
  @max_integer 10_000_000

  def on_mount(:default, _params, _session, socket) do
    {:cont,
     socket
     |> Phoenix.LiveView.put_private(:client_events, 0)
     |> Phoenix.LiveView.attach_hook(:client_events, :handle_event, &handle_event/3)}
  end

  defp handle_event("site_track", params, socket) do
    recorded = socket.private[:client_events] || 0

    # A browser can open pages without end: past the page's own limit, the
    # visitor's budget for what their pages send (shared with PageSignals).
    with %{"name" => name} <- params,
         %{} = fields <- @fields[name],
         true <- recorded < @max_per_page,
         false <- SiteTracking.anonymous?(socket),
         %{visitor_id: visitor_id} <- SiteTracking.context_of(socket),
         :ok <- RateLimiter.check_page_signal(visitor_id) do
      SiteTracking.track(socket, name, %{path: path(socket), data: data(fields, params["data"])})
      {:halt, Phoenix.LiveView.put_private(socket, :client_events, recorded + 1)}
    else
      _ -> {:halt, socket}
    end
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # The route the socket is on, as page views record it.
  defp path(%{assigns: %{site_tracking: %{last_route: route}}}), do: route
  defp path(_socket), do: nil

  defp data(fields, %{} = raw) do
    for {key, type} <- fields, value = clean(type, raw[key]), value != nil, into: %{} do
      {key, value}
    end
  end

  defp data(_fields, _raw), do: %{}

  defp clean(:string, value) when is_binary(value), do: String.slice(value, 0, @max_string)
  defp clean(:integer, value), do: clean({:integer, @max_integer}, value)

  defp clean({:one_of, values}, value), do: if(value in values, do: value)

  defp clean({:integer, max}, value) when is_integer(value) and value >= 0 and value <= max,
    do: value

  defp clean(_type, _value), do: nil
end
