defmodule Website45sV3Web.Router do
  use Website45sV3Web, :router

  import Website45sV3Web.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {Website45sV3Web.Layouts, :root}
    plug :protect_from_forgery
    # `put_content_security_policy/2` below replaces this header with the real
    # nonce-bearing policy. The conservative default stays here anyway: it is
    # what a browser would get if that plug were ever dropped or reordered out
    # of the pipeline, and it is the form Sobelow's Config.CSP check reads.
    # COOP keeps other sites' windows out of ours; Google sign-in is a
    # redirect, not a popup, so nothing here needs a cross-origin opener.
    plug :put_secure_browser_headers, %{
      "content-security-policy" => "default-src 'self'",
      "cross-origin-opener-policy" => "same-origin"
    }

    plug :put_content_security_policy
    plug :no_referrer_from_token_pages
    # A page names one release's JavaScript and styles. Reopened from the
    # browser's own copy after a deploy (a restored tab, Back), it would ask
    # for files that are gone.
    plug :keep_no_copy
    # Loads `current_user` and the anonymous player id in one pass.
    plug :fetch_current_user
    plug Website45sV3Web.VisitorId
    plug Website45sV3Web.SlotRouting
    plug :assign_canonical_path
  end

  # For requests a page sends on its own: the analytics beacons
  # (PageSignalController, which sets no cookie) and the table's renewal of
  # its seat cookie (SeatCookieController). The session says who it is and
  # nothing else is needed. The request carries the page's CSRF token. One
  # without a good token goes on with an empty session, so it is dropped like
  # any post with no visitor, and the visitor's own session is left alone.
  pipeline :beacon do
    plug :fetch_session
    plug :protect_from_forgery, with: :clear_session
  end

  scope "/site", Website45sV3Web do
    pipe_through :beacon

    post "/signal", PageSignalController, :create
    post "/seat", SeatCookieController, :renew
  end

  # Liveness/readiness probe for container healthchecks and uptime monitors.
  # Outside `:browser` on purpose: no session, CSRF or CSP work, and no cookie
  # churn from monitors that never send one back.
  scope "/", Website45sV3Web do
    get "/healthz", HealthController, :index
    get "/healthz/auth", HealthController, :auth
  end

  # The analysis board's network weights, for the browser to evaluate. No
  # session or cookie, so Cloudflare and the browser can keep the file: its
  # name changes with its contents.
  scope "/analysis", Website45sV3Web do
    get "/weights/:file", AnalysisWeightsController, :show
  end

  # A page opened from an account email's link has its token in the address:
  # the browser would send it on as the Referer of everything the page
  # loads, into nginx's error log among other places.
  @token_page ~r{^/users/(settings/confirm_email|confirm|reset_password)/[^/]+}

  defp no_referrer_from_token_pages(conn, _opts) do
    if conn.request_path =~ @token_page,
      do: put_resp_header(conn, "referrer-policy", "no-referrer"),
      else: conn
  end

  defp keep_no_copy(conn, _opts),
    do: put_resp_header(conn, "cache-control", "no-store")

  defp put_content_security_policy(conn, _opts) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    policy =
      [
        "default-src 'self'",
        "base-uri 'self'",
        "object-src 'none'",
        "frame-ancestors 'self'",
        "form-action 'self'",
        "script-src 'self' 'nonce-#{nonce}' 'strict-dynamic' https://challenges.cloudflare.com",
        "style-src 'self' 'unsafe-inline'",
        "font-src 'self' data:",
        "img-src 'self' data:",
        "connect-src 'self' wss://fortyfives.net wss://www.fortyfives.net https://challenges.cloudflare.com",
        # 'self' keeps Phoenix LiveReload's iframe working in dev; an explicit
        # frame-src is not backed by default-src, so omitting it blocked the
        # reloader silently.
        "frame-src 'self' https://challenges.cloudflare.com",
        "worker-src 'self' blob:",
        "manifest-src 'self'",
        "upgrade-insecure-requests"
      ]
      |> Enum.join("; ")

    conn
    |> assign(:csp_nonce, nonce)
    |> put_resp_header("content-security-policy", policy)
  end

  #  Bamboo mailbox preview in development
  if Application.compile_env(:website_45s_v3, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: Website45sV3Web.Telemetry
      forward "/mailbox", Bamboo.SentEmailViewerPlug
    end
  end

  scope "/auth", Website45sV3Web do
    pipe_through [:browser]

    get "/:provider", AuthController, :request
    get "/:provider/callback", AuthController, :callback
  end

  ## Authentication routes

  scope "/", Website45sV3Web do
    pipe_through [:browser, :redirect_if_user_is_authenticated, :store_lobby_return_to]

    live_session :redirect_if_user_is_authenticated,
      on_mount: [
        {Website45sV3Web.UserAuth, :redirect_if_user_is_authenticated},
        {Website45sV3Web.SiteTracking, :default},
        {Website45sV3Web.ClientEvents, :default},
        {Website45sV3Web.SlotRouting, :default}
      ] do
      live "/users/register", UserRegistrationLive, :new
      live "/users/log_in", UserLoginLive, :new
      live "/users/reset_password", UserForgotPasswordLive, :new
    end

    post "/users/log_in", UserSessionController, :create
  end

  scope "/", Website45sV3Web do
    pipe_through [:browser, :require_authenticated_user]

    live_session :require_authenticated_user,
      on_mount: [
        {Website45sV3Web.UserAuth, :ensure_authenticated},
        {Website45sV3Web.SiteTracking, :default},
        {Website45sV3Web.ClientEvents, :default},
        {Website45sV3Web.SlotRouting, :default}
      ] do
      live "/users/settings", UserSettingsLive, :edit
      live "/users/settings/confirm_email/:token", UserSettingsLive, :confirm_email
      live "/users/welcome", UserWelcomeLive, :edit
    end
  end

  scope "/", Website45sV3Web do
    pipe_through [:browser]

    get "/learn", RedirectController, :rules

    # default session for “play”
    live_session :default,
      on_mount: [
        {Website45sV3Web.UserAuth, :mount_current_user},
        {Website45sV3Web.UserAuth, :offer_username},
        {Website45sV3Web.SiteTracking, :default},
        {Website45sV3Web.ClientEvents, :default},
        {Website45sV3Web.SlotRouting, :default}
      ],
      root_layout: {Website45sV3Web.Layouts, :root} do
      live "/", HomeLive, :index
      live "/rules", LearnLive, :index
      live "/privacy", PrivacyLive, :index
      live "/play", QueueLive, :new
      live "/play/private/:id", QueueLive, :private_game
      live "/play/:id", QueueLive, :private_game
    end

    # separate session for “game” with its own root layout
    live_session :game,
      on_mount: [
        {Website45sV3Web.UserAuth, :mount_current_user},
        {Website45sV3Web.SiteTracking, :default},
        {Website45sV3Web.ClientEvents, :default},
        {Website45sV3Web.SlotRouting, :default}
      ],
      root_layout: {Website45sV3Web.Layouts, :game_root} do
      live "/game/:id", GameLive, :new
      live "/analysis", AnalysisLive, :index
    end
  end

  # Gameplay analytics: game event logs and session replays. Plain
  # controller pages; the replay player is a separate JS bundle loaded only
  # here (see `require_admin/2` and the root layout).
  scope "/admin", Website45sV3Web do
    pipe_through [:browser, :require_authenticated_user, :require_admin]

    get "/", AdminController, :index
    get "/insights", AdminController, :insights
    get "/games/:id", AdminController, :game
    get "/games/:id/events.json", AdminController, :game_events
    get "/replays/:id", AdminController, :replay
    get "/replays/:id/events.json", AdminController, :replay_events
  end

  scope "/", Website45sV3Web do
    pipe_through [:browser]

    delete "/users/log_out", UserSessionController, :delete

    live_session :current_user,
      on_mount: [
        {Website45sV3Web.UserAuth, :mount_current_user},
        {Website45sV3Web.SiteTracking, :default},
        {Website45sV3Web.ClientEvents, :default},
        {Website45sV3Web.SlotRouting, :default}
      ] do
      # Works signed in too: changing the password in Settings asks for the
      # one the player has forgotten.
      live "/users/reset_password/:token", UserResetPasswordLive, :edit
      live "/users/confirm/:token", UserConfirmationLive, :edit
      live "/users/confirm", UserConfirmationInstructionsLive, :new
    end
  end
end
