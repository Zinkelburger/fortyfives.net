defmodule Website45sV3Web.PageSignalController do
  @moduledoc """
  Takes the beacons of `assets/js/page_signals.mjs`: what a browser says
  of a page as it unloads (`"page_exit"`) or when it has no live connection
  (`"no_connect"`). See `Website45sV3Web.PageSignals` for what is kept.

  The answer is always an empty 204: a beacon's sender is gone or cannot
  use it. The visitor is the one in the session cookie, and the post must
  carry the page's CSRF token (`_csrf_token`); one without a visitor or a
  good token is dropped. So is one sent from where visitors are not tracked
  (`TrackingRegion`), wherever the page was loaded.
  """
  use Website45sV3Web, :controller

  alias Website45sV3.Security.RateLimiter
  alias Website45sV3.Turnstile
  alias Website45sV3Web.PageSignals
  alias Website45sV3Web.SiteTracking
  alias Website45sV3Web.TrackingRegion

  def create(conn, params) do
    with true <- TrackingRegion.tracked?(conn),
         %{} = context <- context(conn, params),
         :ok <- RateLimiter.check_signal(context.visitor_id) do
      PageSignals.beacon(context, conn.private.phoenix_router, params)
    end

    send_resp(conn, :no_content, "")
  end

  defp context(conn, params) do
    get_session(conn, :visitor_id)
    |> SiteTracking.visitor_context(
      get_session(conn, :user_id),
      conn |> get_req_header("user-agent") |> List.first(),
      %{"_vw" => integer(params["vw"]), "_vh" => integer(params["vh"]), "_ref" => params["ref"]}
    )
    |> SiteTracking.put_client(Turnstile.client_ip(conn))
  end

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp integer(_value), do: nil
end
