defmodule Website45sV3Web.Endpoint do
  use Phoenix.Endpoint, otp_app: :website_45s_v3

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  @session_options [
    store: :cookie,
    key: "_website_45s_v3_key",
    signing_salt: "HKncTFYb",
    same_site: "Lax",
    secure: Application.compile_env(:website_45s_v3, :secure_cookies, false),
    http_only: true
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [:peer_data, :x_headers, :user_agent, session: @session_options]]

  # iOS asks for the home-screen icon at the root, whatever the page says.
  plug Website45sV3Web.RootIcons

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phx.digest
  # when deploying your static files in production.
  plug Plug.Static,
    at: "/",
    from: :website_45s_v3,
    gzip: true,
    only: Website45sV3Web.static_paths()

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :website_45s_v3
  end

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {__MODULE__, :log_level, []}

  plug Plug.Parsers,
    parsers: [:urlencoded, :json],
    length: 1_000_000,
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug :put_slot_header
  plug Website45sV3Web.Router

  @doc """
  The level a request is logged at (`Plug.Telemetry`'s `:log` option);
  `false` logs nothing. The container healthcheck asks for `/healthz` every
  30 seconds, which would otherwise be most of the log.

  The links in account emails carry their token in the path, and anyone
  holding a log line could use it to reset a password or confirm an email:
  those requests are not logged at all. The journal is copied off the host
  daily (scripts/pull-prod-logs.sh). nginx leaves them out as well
  (deploy/contabo/nginx/conf.d/site.conf, `log_format ff`).
  """
  def log_level(%Plug.Conn{path_info: ["healthz"]}), do: false
  def log_level(%Plug.Conn{path_info: ["users", "reset_password", _]}), do: false
  def log_level(%Plug.Conn{path_info: ["users", "confirm", _]}), do: false
  def log_level(%Plug.Conn{path_info: ["users", "settings", "confirm_email", _]}), do: false
  def log_level(_conn), do: :info

  # Which blue/green copy answered (see Website45sV3.Slot); the deploy
  # script and its test read it to see where nginx sent a request.
  defp put_slot_header(conn, _opts) do
    case Website45sV3.Slot.name() do
      nil -> conn
      slot -> Plug.Conn.put_resp_header(conn, "x-ff-slot", slot)
    end
  end
end
