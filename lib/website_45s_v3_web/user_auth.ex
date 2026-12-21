defmodule Website45sV3Web.UserAuth do
  @moduledoc """
  Session handling for the web layer: logging users in and out, the plugs
  that load `current_user` for controllers, and the `on_mount` hooks that do
  the same for LiveViews.

  Every browser also carries an *anonymous player id* under the `:user_id`
  session key, backed by a short-lived signed cookie (`ff_seat`, 4 hours,
  renewed on each page load and as each game opens) so closing a mobile
  browser or webview does not drop the player's seat in a running or paused
  game. It is not a credential — it is the seat identity the queue and game
  processes key on, for signed-in and anonymous visitors alike — so it is
  minted once per browser and deliberately survives logging in and out,
  which would otherwise pull a player out of a game in progress.
  """

  use Website45sV3Web, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  require Logger

  alias Website45sV3.Accounts

  # Make the remember me cookie valid for 60 days.
  # If you want bump or reduce this value, also change
  # the token expiry itself in UserToken.
  @max_age 60 * 60 * 24 * 60
  @remember_me_cookie "_website45s_v3_web_user_remember_me"
  @remember_me_options [
    sign: true,
    max_age: @max_age,
    same_site: "Lax",
    secure: Application.compile_env(:website_45s_v3, :secure_cookies, false),
    http_only: true
  ]

  # A sign-in lasts 60 days from its last renewal, not from the day of signing
  # in: once its token is this old, the next page load swaps it for a new one
  # (and a new 60-day cookie, if the browser has one). Someone who plays every
  # week is never signed out. The old token is left to expire: another tab may
  # still be loading with it. Page loads only, so signing out (a DELETE)
  # deletes the token the browser holds, not one minted a moment before.
  @session_reissue_age_in_days 7

  # Separate from the session cookie so closing a mobile browser or in-app
  # webview doesn't orphan a seat in a running or paused game (which waits 30
  # minutes) without extending non-remember-me logins. Every page load renews
  # it, and so does a game table as it opens (`renew_player_id_cookie/1`):
  # moving to a table's next game is a live navigation, not a page load.
  @player_id_max_age 60 * 60 * 4
  @player_id_cookie "ff_seat"
  @player_id_options [
    sign: true,
    max_age: @player_id_max_age,
    same_site: "Lax",
    secure: Application.compile_env(:website_45s_v3, :secure_cookies, false),
    http_only: true
  ]

  @doc """
  Logs the user in.

  It renews the session ID and clears the whole session
  to avoid fixation attacks. See the renew_session
  function to customize this behaviour.

  It also sets a `:live_socket_id` key in the session,
  so LiveView sessions are identified and automatically
  disconnected on log out. The line can be safely removed
  if you are not using LiveView.
  """
  def log_in_user(conn, user, params \\ %{}) do
    token = Accounts.generate_user_session_token(user)
    user_return_to = get_session(conn, :user_return_to)

    conn
    |> renew_session()
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params)
    |> redirect(to: user_return_to || signed_in_path(conn))
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}) do
    put_resp_cookie(conn, @remember_me_cookie, token, @remember_me_options)
  end

  defp maybe_write_remember_me_cookie(conn, _token, _params) do
    conn
  end

  @doc """
  Whether this browser carries the 60-day remember-me cookie. It says what
  the browser was given, not that its token is still good.
  """
  def remembered?(conn) do
    conn = fetch_cookies(conn, signed: [@remember_me_cookie])
    is_binary(conn.cookies[@remember_me_cookie])
  end

  # Renews the session ID and erases the whole session to avoid fixation
  # attacks. The anonymous player id is the one value carried across: it is
  # a seat identity, not a credential (see the module docs), and dropping it
  # would eject the player from any game or queue they are in.
  defp renew_session(conn) do
    player_id = get_session(conn, :user_id)

    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_player_id(player_id)
  end

  defp put_player_id(conn, nil), do: conn
  defp put_player_id(conn, player_id), do: put_session(conn, :user_id, player_id)

  @doc """
  Logs the user out.

  It clears all session data for safety. See renew_session.
  """
  def log_out_user(conn) do
    user_token = get_session(conn, :user_token)
    user_token && Accounts.delete_user_session_token(user_token)

    if live_socket_id = get_session(conn, :live_socket_id) do
      Website45sV3Web.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session()
    |> delete_resp_cookie(
      @remember_me_cookie,
      Keyword.take(@remember_me_options, [:http_only, :same_site, :secure])
    )
    |> redirect(to: ~p"/")
  end

  @doc """
  Authenticates the user by looking into the session and remember me token,
  assigning `:current_user` (or `nil`), and ensures the request has an
  anonymous player id, assigned as `:user_id` and stored in the session.

  One plug, one lookup: every browser request needs both values, and doing
  them in separate plugs used to authenticate each request twice.
  """
  def fetch_current_user(conn, _opts) do
    {user_token, conn} = ensure_user_token(conn)

    {user, conn} =
      case user_token && Accounts.get_user_and_issue_time_by_session_token(user_token) do
        {user, issued_at} -> {user, maybe_reissue_token(conn, user, issued_at)}
        _ -> {nil, conn}
      end

    conn
    |> assign(:current_user, user)
    |> ensure_player_id()
  end

  defp maybe_reissue_token(%{method: "GET"} = conn, user, issued_at) do
    if NaiveDateTime.diff(NaiveDateTime.utc_now(), issued_at, :day) >=
         @session_reissue_age_in_days do
      token = Accounts.generate_user_session_token(user)
      conn = put_token_in_session(conn, token)

      if remembered?(conn),
        do: put_resp_cookie(conn, @remember_me_cookie, token, @remember_me_options),
        else: conn
    else
      conn
    end
  end

  defp maybe_reissue_token(conn, _user, _issued_at), do: conn

  defp ensure_player_id(conn) do
    {player_id, conn} = resolve_player_id(conn)

    conn
    |> put_player_id_in_session(player_id)
    |> put_player_id_cookie(player_id)
    |> assign(:user_id, player_id)
  end

  @doc """
  Starts the seat cookie's 4 hours again for the player id in the session.
  A request without one is left alone: it is never given a new id, which
  would take the place of the one its browser is playing under.
  """
  def renew_player_id_cookie(conn) do
    case get_session(conn, :user_id) do
      id when is_binary(id) and id != "" -> put_player_id_cookie(conn, id)
      _ -> conn
    end
  end

  defp put_player_id_cookie(conn, player_id),
    do: put_resp_cookie(conn, @player_id_cookie, player_id, @player_id_options)

  defp resolve_player_id(conn) do
    case get_session(conn, :user_id) do
      id when is_binary(id) and id != "" ->
        {id, conn}

      _ ->
        conn = fetch_cookies(conn, signed: [@player_id_cookie])

        case conn.cookies[@player_id_cookie] do
          id when is_binary(id) and id != "" -> {id, conn}
          _ -> {Ecto.UUID.generate(), conn}
        end
    end
  end

  defp put_player_id_in_session(conn, player_id) do
    if get_session(conn, :user_id) == player_id,
      do: conn,
      else: put_session(conn, :user_id, player_id)
  end

  def assign_canonical_path(conn, _opts) do
    assign(conn, :canonical_path, conn.request_path)
  end

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, put_token_in_session(conn, token)}
      else
        {nil, conn}
      end
    end
  end

  @doc """
  Handles mounting and authenticating the current_user in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_user` - Assigns current_user
      to socket assigns based on user_token, or nil if
      there's no user_token or no matching user. Also assigns
      `:user_id`, the anonymous player id from the session.

    * `:ensure_authenticated` - Authenticates the user from the session,
      and assigns the current_user to socket assigns based
      on user_token.
      Redirects to login page if there's no logged user.

    * `:redirect_if_user_is_authenticated` - Authenticates the user from the session.
      Redirects to signed_in_path if there's a logged user.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the current_user:

      defmodule Website45sV3Web.PageLive do
        use Website45sV3Web, :live_view

        on_mount {Website45sV3Web.UserAuth, :mount_current_user}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{Website45sV3Web.UserAuth, :ensure_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  def on_mount(:mount_current_user, _params, session, socket) do
    socket =
      socket
      |> mount_current_user(session)
      |> mount_player_id(session)
      |> attach_request_path_hook()

    {:cont, socket}
  end

  def on_mount(:ensure_authenticated, _params, session, socket) do
    socket = mount_current_user(socket, session)

    if socket.assigns.current_user do
      socket = attach_request_path_hook(socket)

      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, "You must log in to access this page.")
        |> Phoenix.LiveView.redirect(to: ~p"/users/log_in")

      {:halt, socket}
    end
  end

  # Sends a Google sign-up still on its generated name to /users/welcome,
  # which returns them here afterwards. Runs after `:mount_current_user`. The
  # redirect happens in handle_params, where the requested path is known.
  # Only the lobby pages use it: a game in progress is never interrupted.
  def on_mount(:offer_username, _params, _session, socket) do
    case socket.assigns.current_user do
      %{username_pending: true} when socket.router != nil ->
        {:cont,
         Phoenix.LiveView.attach_hook(socket, :offer_username, :handle_params, fn
           _params, uri, socket ->
             %URI{path: path} = URI.parse(uri)

             {:halt,
              Phoenix.LiveView.redirect(socket, to: ~p"/users/welcome?#{[return_to: path]}")}
         end)}

      _ ->
        {:cont, socket}
    end
  end

  def on_mount(:redirect_if_user_is_authenticated, _params, session, socket) do
    socket = mount_current_user(socket, session)

    if socket.assigns.current_user do
      {:halt, Phoenix.LiveView.redirect(socket, to: signed_in_path(socket))}
    else
      {:cont, attach_request_path_hook(socket)}
    end
  end

  # A socket without a router (e.g. one built directly in tests) cannot have
  # a :handle_params hook attached.
  defp attach_request_path_hook(%Phoenix.LiveView.Socket{router: nil} = socket), do: socket

  defp attach_request_path_hook(socket) do
    Phoenix.LiveView.attach_hook(socket, :save_request_path, :handle_params, fn
      _params, uri, socket ->
        {:cont, assign_request_path(socket, uri)}
    end)
  end

  defp assign_request_path(socket, uri) do
    path = URI.parse(uri).path

    socket
    |> Phoenix.Component.assign(:current_uri, path)
    |> Phoenix.Component.assign(:canonical_path, path)
  end

  defp mount_current_user(socket, session) do
    Phoenix.Component.assign_new(socket, :current_user, fn ->
      if user_token = session["user_token"] do
        Accounts.get_user_by_session_token(user_token)
      end
    end)
  end

  defp mount_player_id(socket, session) do
    Phoenix.Component.assign_new(socket, :user_id, fn -> session["user_id"] end)
  end

  @doc """
  Used for routes that require the user to not be authenticated.
  """
  def redirect_if_user_is_authenticated(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
      |> redirect(to: signed_in_path(conn))
      |> halt()
    else
      conn
    end
  end

  @doc """
  Used for routes that require the user to be authenticated.

  If you want to enforce the user email is confirmed before
  they use the application at all, here would be a good place.
  """
  def require_authenticated_user(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      conn
      |> put_flash(:error, "You must log in to access this page.")
      |> maybe_store_return_to()
      |> redirect(to: ~p"/users/log_in")
      |> halt()
    end
  end

  @doc """
  Whether the user may see `/admin`: their id is in the
  `:admin_user_ids` config (ADMIN_USER_IDS in the environment).
  """
  def admin?(%{id: id}) when is_integer(id) do
    id in Application.get_env(:website_45s_v3, :admin_user_ids, [])
  end

  def admin?(_user), do: false

  @doc """
  Used for routes that require an admin. Non-admins (logged in or not) are
  sent home; the section is not advertised to them.
  """
  def require_admin(conn, _opts) do
    if admin?(conn.assigns[:current_user]) do
      Logger.info("Admin page #{conn.request_path}: user #{conn.assigns.current_user.id}")
      # The root layout loads the replay player bundle for admin pages only.
      assign(conn, :admin_assets, true)
    else
      conn
      |> put_flash(:error, "Page not found.")
      |> redirect(to: ~p"/")
      |> halt()
    end
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, Accounts.live_socket_id(token))
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn

  defp signed_in_path(_conn), do: ~p"/"

  @doc """
  Returns `path` if it is a lobby page a player can be sent back to, else nil.
  It comes from a query string, so anything else (another site, a path we did
  not issue) is refused.
  """
  def lobby_path(path) when path in ["/", "/play", "/rules"], do: path

  def lobby_path("/play/private/" <> id = path) do
    if id =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/, do: path
  end

  def lobby_path("/play/" <> code = path) do
    if code =~ ~r/\A[A-Za-z]{4}\z/, do: path
  end

  def lobby_path(_path), do: nil

  @doc """
  Remembers the lobby named by `?return_to=` so signing in or registering goes
  back to it. A visit without one forgets any earlier lobby, so a player who
  walked away is not sent back there later. Other return paths (a page that
  required a login) are left alone.
  """
  def store_lobby_return_to(%{method: "GET"} = conn, _opts) do
    stored = get_session(conn, :user_return_to)

    case lobby_path(conn.params["return_to"]) do
      nil when is_binary(stored) ->
        if lobby_path(stored), do: delete_session(conn, :user_return_to), else: conn

      nil ->
        conn

      path ->
        put_session(conn, :user_return_to, path)
    end
  end

  def store_lobby_return_to(conn, _opts), do: conn
end
