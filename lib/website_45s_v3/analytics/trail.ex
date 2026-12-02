defmodule Website45sV3.Analytics.Trail do
  @moduledoc """
  A visitor's site events (`Website45sV3.Analytics.SiteEvent`) as plain
  text, one line per event in the order they happened: the form meant for
  reading and for handing to a model.

      bin/website_45s_v3 rpc "IO.puts(Website45sV3.Analytics.Trail.recent(hours: 24))"
      bin/website_45s_v3 rpc "IO.puts(Website45sV3.Analytics.Trail.text(\\"<visitor id>\\"))"

      Visitor 6f1c2a0e · mobile · messenger on ios · 390x844 · from facebook.com
      12-02 15:20:36  page_view    /play  nav=navigate connect_ms=412
      12-02 15:20:40  queue_join          queue=public waiting=0
      12-02 15:20:42  page_exit    /play  how=back to=/game/:id
      12-02 15:20:42  queue_leave         reason=disconnect waited_ms=1580
      12-02 15:20:42  page_view    /play  nav=back redirects=1

  Times are UTC, to the second. What each event and field means is in
  `SiteEvent`, `Website45sV3Web.SiteTracking` and
  `Website45sV3Web.PageSignals`.

  `game_notes/3` gives the same events for one game's table as lines for
  the game's own timeline (`Website45sV3.Analytics.Timeline`).
  """
  import Ecto.Query

  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Repo

  @default_days 7
  @default_hours 24
  @max_visitors 50

  @doc """
  The trail of one visitor over the last `:days` (default #{@default_days}).
  """
  def text(visitor_id, opts \\ []) when is_binary(visitor_id) do
    since = ago(Keyword.get(opts, :days, @default_days) * 24)

    from(e in SiteEvent,
      where: e.visitor_id == ^visitor_id and e.inserted_at >= ^since,
      order_by: e.id
    )
    |> Repo.all()
    |> visitor_text(visitor_id)
  end

  @doc """
  The trails of the visitors seen in the last `:hours` (default
  #{@default_hours}), the latest visitor first, at most `:visitors` of them
  (default #{@max_visitors}).
  """
  def recent(opts \\ []) do
    since = ago(Keyword.get(opts, :hours, @default_hours))

    events = Repo.all(from(e in SiteEvent, where: e.inserted_at >= ^since, order_by: e.id))

    events
    |> Enum.group_by(& &1.visitor_id)
    |> Enum.sort_by(fn {_visitor, events} -> -List.last(events).id end)
    |> Enum.take(Keyword.get(opts, :visitors, @max_visitors))
    |> Enum.map_join("\n\n", fn {visitor_id, events} -> visitor_text(events, visitor_id) end)
  end

  @doc """
  What the players' browsers reported at the table of `game_name`, as
  `{ms_since_start, text}` for `Timeline.lines/3`: pages going to the
  background, coming back and being left. `players` is the game log's list
  (`"id"`, `"name"`). Site events are stamped to the second, so a line can
  sit up to a second off the game's own.
  """
  def game_notes(game_name, players, %DateTime{} = started_at) when is_binary(game_name) do
    names = for %{"id" => id, "name" => name} <- List.wrap(players), into: %{}, do: {id, name}

    from(e in SiteEvent,
      where: e.game_name == ^game_name and e.name in ["page_hidden", "page_shown", "page_exit"],
      order_by: e.id
    )
    |> Repo.all()
    |> Enum.map(fn event ->
      at = DateTime.from_naive!(event.inserted_at, "Etc/UTC")
      who = Map.get(names, event.player_id, "A player")
      {DateTime.diff(at, started_at, :millisecond), note(event.name, who, event.data)}
    end)
  end

  def game_notes(_game_name, _players, _started_at), do: []

  defp note("page_hidden", who, _data), do: "#{who}'s page went to the background"

  defp note("page_shown", who, %{"hidden_ms" => ms}) when is_integer(ms),
    do: "#{who}'s page came back after #{Float.round(ms / 1000, 1)}s in the background"

  defp note("page_shown", who, _data), do: "#{who}'s page came back from the background"

  defp note("page_exit", who, data) do
    how =
      case data do
        %{"how" => "closed"} -> "closed the page"
        %{"how" => "reload"} -> "reloaded the page"
        %{"how" => "link", "to" => to} -> "left the page for #{to}"
        %{"how" => "link", "to_host" => host} -> "left the page for #{host}"
        %{"how" => how} when how in ["back", "forward"] -> "left the page with #{how}"
        _ -> "left the page"
      end

    "#{who} #{how}" <> if(data["by_site"], do: " (the site's doing)", else: "")
  end

  defp visitor_text([], visitor_id), do: "Visitor #{short(visitor_id)}: nothing recorded"

  defp visitor_text(events, visitor_id) do
    name_width = events |> Enum.map(&String.length(&1.name)) |> Enum.max()
    path_width = events |> Enum.map(&String.length(&1.path || "")) |> Enum.max()

    lines =
      Enum.map(events, fn event ->
        [
          Calendar.strftime(event.inserted_at, "%m-%d %H:%M:%S"),
          String.pad_trailing(event.name, name_width),
          String.pad_trailing(event.path || "", path_width),
          details(event)
        ]
        |> Enum.join("  ")
        |> String.trim_trailing()
      end)

    Enum.join([header(visitor_id, List.last(events)) | lines], "\n")
  end

  defp header(visitor_id, event) do
    [
      "Visitor #{short(visitor_id)}",
      event.device,
      event.browser && "#{event.browser} on #{event.os}",
      event.viewport_w && "#{event.viewport_w}x#{event.viewport_h}",
      event.referrer && "from #{event.referrer}"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp details(event) do
    game = if event.game_name, do: ["game=#{event.game_name}"], else: []

    fields =
      event.data
      |> Enum.sort()
      |> Enum.map(fn {key, value} -> "#{key}=#{value(value)}" end)

    Enum.join(game ++ fields, " ")
  end

  defp value(value) when is_binary(value),
    do: if(value =~ ~r/\s/, do: inspect(value), else: value)

  defp value(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp value(value), do: inspect(value)

  defp short(visitor_id), do: String.slice(visitor_id, 0, 8)

  defp ago(hours) do
    NaiveDateTime.utc_now() |> NaiveDateTime.add(-hours * 3600) |> NaiveDateTime.truncate(:second)
  end
end
