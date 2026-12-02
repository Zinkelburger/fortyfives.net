defmodule Website45sV3Web.PageLeaves do
  @moduledoc """
  Records when a page a visitor opened is closed: a `"page_leave"` site
  event for every page view, with the page's route as `path` and how long
  it was open as `data.seconds`.

  A LiveView cannot say this itself: a closed tab, a locked phone or a lost
  connection ends its process without a callback. So each tracked page is
  watched from here (`watch/2`, called by `Website45sV3Web.SiteTracking`
  when it records a page view), and its leave is recorded when its process
  goes, or when the same process moves on to another route.

  What `seconds` means: from the page view to the end of the page's
  connection. A phone that locks drops the connection, and the page joins
  again when it is back, as another page view with its own leave. A tab left
  open on a computer stays open. Use the median.

  Pages open when the server stops (a deploy) may go unrecorded.

  `config :website_45s_v3, Website45sV3Web.PageLeaves, enabled: false`
  turns it off: the test suite does, since a leave is written after the
  test that opened the page is over.
  """
  use GenServer

  alias Website45sV3Web.SiteTracking

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Watches the calling LiveView as a page at `route`, for the visitor in the
  tracking `context` (`SiteTracking.context_of/1`). Calling it again from the
  same process closes the page it was on.
  """
  def watch(%{} = context, route) when is_binary(route) do
    if enabled?(), do: GenServer.cast(__MODULE__, {:watch, self(), context, route, now()})
    :ok
  end

  def watch(_context, _route), do: :ok

  defp enabled? do
    Application.get_env(:website_45s_v3, __MODULE__, [])[:enabled] != false
  end

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_cast({:watch, pid, context, route, at}, pages) do
    case pages do
      %{^pid => {_ref, _context, ^route, _opened_at}} ->
        # The same page, tracked again: its clock keeps running.
        {:noreply, pages}

      %{^pid => {ref, _context, _route, _opened_at} = page} ->
        leave(page, at)
        {:noreply, Map.put(pages, pid, {ref, context, route, at})}

      _ ->
        {:noreply, Map.put(pages, pid, {Process.monitor(pid), context, route, at})}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, pages) do
    case Map.pop(pages, pid) do
      {nil, pages} ->
        {:noreply, pages}

      {page, pages} ->
        leave(page, now())
        {:noreply, pages}
    end
  end

  defp leave({_ref, context, route, opened_at}, at) do
    SiteTracking.record(context, "page_leave", %{
      path: route,
      data: %{seconds: div(at - opened_at, 1000)}
    })
  end

  defp now, do: System.monotonic_time(:millisecond)
end
