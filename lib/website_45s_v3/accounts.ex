defmodule Website45sV3.Accounts do
  @moduledoc """
  The Accounts context.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Website45sV3.Accounts.{User, UserNotifier, UserToken}
  alias Website45sV3.Analytics
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Game.{GameController, GameEvents, GameLog}
  alias Website45sV3.Repo
  alias Website45sV3.Security.RateLimiter

  # Account changes are logged by user id, never by email or username, so
  # the logs say what happened to an account without holding personal data.
  defp log_change({:ok, %User{id: id}} = result, what) do
    Logger.info("#{what}: user #{id}")
    result
  end

  defp log_change(result, _what), do: result

  ## Database getters

  @doc """
  Gets a user by email.

  ## Examples

      iex> get_user_by_email("foo@example.com")
      %User{}

      iex> get_user_by_email("unknown@example.com")
      nil

  """
  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  def get_user_by_username(username) when is_binary(username) do
    Repo.get_by(User, username: username)
  end

  @doc """
  Gets a user by email and password.

  ## Examples

      iex> get_user_by_email_and_password("foo@example.com", "correct_password")
      %User{}

      iex> get_user_by_email_and_password("foo@example.com", "invalid_password")
      nil

  """
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: email)
    if User.valid_password?(user, password), do: user
  end

  def get_user_by_username_and_password(username, password)
      when is_binary(username) and is_binary(password) do
    user = Repo.get_by(User, username: username)
    if User.valid_password?(user, password), do: user
  end

  @doc "The user with this id, if the password is theirs."
  def get_user_by_id_and_password(id, password) when is_integer(id) and is_binary(password) do
    user = Repo.get(User, id)
    if User.valid_password?(user, password), do: user
  end

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  def get_user!(id), do: Repo.get!(User, id)

  ## User registration

  @doc """
  Registers a user.

  ## Examples

      iex> register_user(%{field: value})
      {:ok, %User{}}

      iex> register_user(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def register_user(attrs) do
    %User{}
    |> User.registration_changeset(attrs)
    |> Repo.insert()
    |> log_change("Account created")
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking user changes.

  Uniqueness of the email and username is deliberately *not* checked here:
  this changeset runs on every keystroke of the registration form, unprotected
  by Turnstile or a rate limit, and an unthrottled "has already been taken"
  would let anyone enumerate accounts. Uniqueness is reported on submit by
  `register_user/1`. The forms tell the typist a *username* is taken on
  their own, through `username_taken?/2` behind a budget (see
  `Website45sV3Web.AuthLiveHelpers.flag_taken_username/2`); an email is
  only ever checked on submit.

  ## Examples

      iex> change_user_registration(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_registration(%User{} = user, attrs \\ %{}) do
    User.registration_changeset(user, attrs,
      hash_password: false,
      validate_email: false,
      validate_username: false
    )
  end

  ## Settings

  @doc """
  Returns a changeset for the username form. Uniqueness is not checked here,
  for the same reason as `change_user_registration/2`.
  """
  def change_user_username(user, attrs \\ %{}) do
    User.username_changeset(user, attrs, validate_username: false)
  end

  @doc """
  True when an account other than `user` has `username`. The column compares
  without case, so "debbie" finds "Debbie". Names are shown at every table,
  so the answer is not a secret, but callers still budget it.
  """
  def username_taken?(username, %User{id: id}) when is_binary(username) do
    query = from u in User, where: u.username == ^username
    query = if id, do: from(u in query, where: u.id != ^id), else: query
    Repo.exists?(query)
  end

  @doc """
  Changes the username. No password is asked for: Google sign-ups never set
  one, and a username (unlike the email or password) cannot be used to take
  the account. Callers rate limit it (`RateLimiter.check_username_change/1`).
  """
  def update_user_username(user, attrs) do
    user
    |> User.username_changeset(attrs)
    |> Ecto.Changeset.put_change(:username_pending, false)
    |> Repo.update()
  end

  @doc """
  The name a player without an account goes by at the table: `{:ok, name}`
  when it passes the checks a username does (`User.name_error/1`), or
  `{:error, message}`. A registered player's username, matched without
  case, is theirs alone, and the names the site gives anonymous players and
  bots stay its own.
  """
  def guest_name(name) when is_binary(name) do
    name = String.trim(name)

    cond do
      User.reserved_name?(name) ->
        {:error, "Taken"}

      error = User.name_error(name) ->
        {:error, error}

      registered_name?(name) ->
        {:error, "Taken"}

      true ->
        {:ok, name}
    end
  end

  def guest_name(_name), do: {:error, "can't be blank"}

  @doc """
  Whether `name` is an account's username, matched without case. A guest
  refused such a name may be its owner, signed out.
  """
  def registered_name?(name) when is_binary(name) do
    name = String.trim(name)
    lower = String.downcase(name)

    # SQLite's `lower` leaves "É" alone and Elixir's does not, so the name as
    # it was typed is compared too.
    Repo.exists?(
      from u in User,
        where: fragment("lower(?)", u.username) == ^lower or u.username == ^name
    )
  end

  @doc """
  Records that a Google sign-up chose to keep their generated username, so
  they are not offered to pick one again.
  """
  def keep_username(%User{} = user) do
    user
    |> Ecto.Changeset.change(username_pending: false)
    |> Repo.update()
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user email.

  ## Examples

      iex> change_user_email(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_email(user, attrs \\ %{}) do
    User.email_changeset(user, attrs, validate_email: false)
  end

  @doc """
  Emulates that the email will change without actually changing
  it in the database.

  ## Examples

      iex> apply_user_email(user, "valid password", %{email: ...})
      {:ok, %User{}}

      iex> apply_user_email(user, "invalid password", %{email: ...})
      {:error, %Ecto.Changeset{}}

  """
  def apply_user_email(user, password, attrs) do
    user
    |> User.email_changeset(attrs)
    |> User.validate_current_password(password)
    |> Ecto.Changeset.apply_action(:update)
  end

  @doc """
  Updates the user email using the given token.

  If the token matches, the user email is updated and the token is deleted.
  The confirmed_at date is also updated to the current time.
  """
  def update_user_email(user, token) do
    context = "change:#{user.email}"

    with {:ok, query} <- UserToken.verify_change_email_token_query(token, context),
         %UserToken{sent_to: email} <- Repo.one(query),
         {:ok, _} <- Repo.transaction(user_email_multi(user, email, context)) do
      Logger.info("Email changed: user #{user.id}")
      :ok
    else
      _ -> :error
    end
  end

  defp user_email_multi(user, email, context) do
    changeset =
      user
      |> User.email_changeset(%{email: email})
      |> User.confirm_changeset()

    # The confirmation tokens go too: they were sent to the address the
    # account is leaving, and nothing should keep it on file.
    Ecto.Multi.new()
    |> Ecto.Multi.update(:user, changeset)
    |> Ecto.Multi.delete_all(
      :tokens,
      UserToken.user_and_contexts_query(user, [context, "confirm"])
    )
  end

  @doc ~S"""
  Delivers the update email instructions to the given user.

  ## Examples

      iex> deliver_user_update_email_instructions(user, current_email, &url(~p"/users/settings/confirm_email/#{&1})")
      {:ok, %{to: ..., body: ...}}

  """
  def deliver_user_update_email_instructions(%User{} = user, current_email, update_email_url_fun)
      when is_function(update_email_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "change:#{current_email}")

    Repo.insert!(user_token)
    UserNotifier.deliver_update_email_instructions(user, update_email_url_fun.(encoded_token))
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.

  ## Examples

      iex> change_user_password(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_password(user, attrs \\ %{}) do
    User.password_changeset(user, attrs, hash_password: false)
  end

  @doc """
  Updates the user password.

  ## Examples

      iex> update_user_password(user, "valid password", %{password: ...})
      {:ok, %User{}}

      iex> update_user_password(user, "invalid password", %{password: ...})
      {:error, %Ecto.Changeset{}}

  Every session is revoked and its open LiveView sockets disconnected,
  except the session token given as `keep_session:` (the one making the
  change, which signs in again with the new password straight after).

  """
  def update_user_password(user, password, attrs, opts \\ []) do
    changeset =
      user
      |> User.password_changeset(attrs)
      |> User.validate_current_password(password)

    Ecto.Multi.new()
    |> Ecto.Multi.update(:user, changeset)
    |> revoke_all_tokens(user)
    |> Repo.transaction()
    |> case do
      {:ok, %{user: user, sessions: sessions}} ->
        disconnect_sessions(sessions, Keyword.get(opts, :keep_session))
        # The wrong guesses were at the old password.
        RateLimiter.reset_login_account({:user, user.id})
        log_change({:ok, user}, "Password changed")

      {:error, :user, changeset, _} ->
        {:error, changeset}
    end
  end

  ## Deleting an account

  @deleted_name "Deleted player"

  @doc """
  The name a deleted account's seats show in past games.
  """
  def deleted_name, do: @deleted_name

  @doc """
  Whether `confirmation` lets `user` delete their account: their password,
  or for an account made with Google, whose password is random and never
  shown, their username (or a password they set since).
  """
  def deletion_confirmed?(%User{} = user, confirmation) when is_binary(confirmation) do
    (google_account?(user) and is_binary(user.username) and
       String.trim(confirmation) == user.username) or
      User.valid_password?(user, confirmation)
  end

  def deletion_confirmed?(_user, _confirmation), do: false

  @doc "True for an account made by signing in with Google."
  def google_account?(%User{google_uid: uid}), do: is_binary(uid)

  @doc """
  Deletes `user` and everything that names them: their tokens (sessions,
  remember-me, confirmation and reset links), their session replays (the
  recorded table shows their name), and their name in past games, which
  becomes #{inspect(@deleted_name)} in `game_logs`, in each game's event
  log, including a game still being played, and in the other players'
  session replays of those games (`Analytics.rename_in_replays/4`). Open
  LiveView sessions of the account are disconnected, except the session
  token given as `keep_session:` (the page asking, which then sends the
  browser away itself).

  Only games and replays from after the account was made are touched: a
  guest may have gone by the same name before it was registered, and a
  registered name is refused to guests from then on. Site events are kept:
  they carry only anonymous ids, not the account. Names the account used
  before a username change are not known and stay.
  """
  def delete_user(%User{} = user, opts \\ []) do
    since = user.inserted_at

    own_replays =
      from(r in Replay, where: r.display_name == ^user.username and r.inserted_at >= ^since)

    Ecto.Multi.new()
    |> Ecto.Multi.all(:sessions, UserToken.session_tokens_query(user))
    |> Ecto.Multi.run(:games, fn repo, _ ->
      {:ok, forget_in_games(repo, user.username, since)}
    end)
    # The tables their own recordings were made at: a game still being
    # played has no log yet.
    |> Ecto.Multi.all(:recorded, from(r in own_replays, distinct: true, select: r.game_name))
    |> Ecto.Multi.delete_all(:replays, own_replays)
    |> Ecto.Multi.delete(:user, user)
    |> Repo.transaction()
    |> case do
      {:ok, %{sessions: sessions, games: games, recorded: recorded, user: deleted}} ->
        disconnect_sessions(sessions, Keyword.get(opts, :keep_session))

        if is_binary(deleted.username) and deleted.username != "" do
          GameController.rename_everywhere(deleted.username, @deleted_name)
          forget_in_replays(Enum.uniq(games ++ recorded), deleted.username, since)
        end

        log_change({:ok, deleted}, "Account deleted")

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  defp forget_in_games(_repo, username, _since)
       when not is_binary(username) or username == "",
       do: []

  defp forget_in_games(repo, username, since) do
    # The names are a JSON array in the column: narrow the scan by text,
    # then check the decoded list.
    pattern = "%" <> Jason.encode!(username) <> "%"

    from(g in GameLog,
      where: like(fragment("CAST(? AS TEXT)", g.player_usernames), ^pattern),
      where: g.inserted_at >= ^since,
      select: %{
        id: g.id,
        game_name: g.game_name,
        player_usernames: g.player_usernames,
        events: g.events
      }
    )
    |> repo.all()
    |> Enum.filter(&(username in &1.player_usernames))
    |> Enum.map(fn game ->
      names = Enum.map(game.player_usernames, &if(&1 == username, do: @deleted_name, else: &1))

      from(g in GameLog, where: g.id == ^game.id)
      |> repo.update_all(
        set: [player_usernames: names, events: rename_in_events(game.events, username)]
      )

      game.game_name
    end)
  end

  # After the account is gone, so the recordings' rewrite does not hold
  # the database's writer while the account's own rows are deleted. A
  # recording it fails on keeps the name until it ages out (60 days).
  defp forget_in_replays(game_names, username, since) do
    Analytics.rename_in_replays(game_names, username, @deleted_name, since)
  rescue
    error ->
      Logger.error("Account deleted, replays not renamed: #{Exception.message(error)}")
  end

  defp rename_in_events(nil, _username), do: nil

  defp rename_in_events(events, username) do
    case GameEvents.decode(events) do
      {:ok, %{"players" => players} = document} when is_list(players) ->
        players =
          Enum.map(players, fn
            %{"name" => ^username} = player -> Map.put(player, "name", @deleted_name)
            player -> player
          end)

        :zlib.gzip(Jason.encode!(%{document | "players" => players}))

      _ ->
        events
    end
  rescue
    # A log that does not unzip is left as it is.
    ErlangError -> events
  end

  # Deletes every token the user holds, remembering the session tokens so
  # their open LiveView sockets can be told to disconnect once the
  # transaction commits. Deleting a token only stops it being accepted on
  # the next mount; a socket that is already connected keeps its
  # `current_user` until it is disconnected.
  defp revoke_all_tokens(multi, user) do
    multi
    |> Ecto.Multi.all(:sessions, UserToken.session_tokens_query(user))
    |> Ecto.Multi.delete_all(:tokens, UserToken.user_and_contexts_query(user, :all))
  end

  defp disconnect_sessions(tokens, keep) do
    for token <- tokens, token != keep do
      topic = live_socket_id(token)

      Phoenix.PubSub.broadcast(Website45sV3.PubSub, topic, %Phoenix.Socket.Broadcast{
        topic: topic,
        event: "disconnect",
        payload: %{}
      })
    end

    :ok
  end

  @doc """
  The topic a session's LiveView sockets are identified by (the session's
  `:live_socket_id`); broadcasting "disconnect" on it closes them.
  """
  def live_socket_id(token), do: "users_sessions:#{Base.url_encode64(token)}"

  ## Session

  @doc """
  Generates a session token.
  """
  def generate_user_session_token(user) do
    {token, user_token} = UserToken.build_session_token(user)
    Repo.insert!(user_token)
    token
  end

  @doc """
  Gets the user with the given signed token.
  """
  def get_user_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)
    Repo.one(query)
  end

  @doc """
  The user with the given signed token and when that token was issued, as
  `{user, inserted_at}`, or nil. One query: it runs on every page load.
  """
  def get_user_and_issue_time_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)

    query
    |> Ecto.Query.exclude(:select)
    |> select([token, user], {user, token.inserted_at})
    |> Repo.one()
  end

  @doc """
  Deletes the signed token with the given context.
  """
  def delete_user_session_token(token) do
    Repo.delete_all(UserToken.token_and_context_query(token, "session"))
    :ok
  end

  @doc """
  Deletes every token that has expired and returns how many were removed.
  Run periodically by `Website45sV3.Accounts.TokenSweeper`.
  """
  def purge_expired_tokens do
    {count, _} = Repo.delete_all(UserToken.expired_query())
    count
  end

  ## Confirmation

  @doc ~S"""
  Delivers the confirmation email instructions to the given user.

  ## Examples

      iex> deliver_user_confirmation_instructions(user, &url(~p"/users/confirm/#{&1}"))
      {:ok, %{to: ..., body: ...}}

      iex> deliver_user_confirmation_instructions(confirmed_user, &url(~p"/users/confirm/#{&1}"))
      {:error, :already_confirmed}

  """
  def deliver_user_confirmation_instructions(%User{} = user, confirmation_url_fun)
      when is_function(confirmation_url_fun, 1) do
    if user.confirmed_at do
      {:error, :already_confirmed}
    else
      {encoded_token, user_token} = UserToken.build_email_token(user, "confirm")
      Repo.insert!(user_token)
      UserNotifier.deliver_confirmation_instructions(user, confirmation_url_fun.(encoded_token))
    end
  end

  @doc """
  Confirms a user by the given token.

  If the token matches, the user account is marked as confirmed. The token
  is kept: people open the link in their confirmation email again, some as
  their way back to the site, and `confirmation_link/1` has to go on
  recognising it. Confirming an account that is already confirmed changes
  nothing and returns it.
  """
  def confirm_user(token) do
    with {:ok, query} <- UserToken.verify_email_token_query(token, "confirm"),
         %User{} = user <- Repo.one(query) do
      confirm_once(user)
    else
      _ -> :error
    end
  end

  defp confirm_once(%User{confirmed_at: nil} = user) do
    case Repo.update(User.confirm_changeset(user)) do
      {:ok, user} -> log_change({:ok, user}, "Email confirmed")
      {:error, _changeset} -> :error
    end
  end

  defp confirm_once(%User{} = user), do: {:ok, user}

  @doc """
  What the link in a confirmation email is good for, without using it:

    * `:pending` - it can confirm its account
    * `:confirmed` - its account is confirmed already (by this link or any
      other way), however old the link is
    * `:unknown` - anything else: never issued, expired on an account that
      is still unconfirmed, or sent to an address the account has left
  """
  def confirmation_link(token) when is_binary(token) do
    with {:ok, query} <- UserToken.confirm_link_query(token),
         {confirmed_at, usable?} <- Repo.one(query) do
      cond do
        confirmed_at -> :confirmed
        # SQLite answers the comparison with 1 or 0.
        usable? in [true, 1] -> :pending
        true -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  def confirmation_link(_token), do: :unknown

  ## Reset password

  @doc ~S"""
  Delivers the reset password email to the given user.

  ## Examples

      iex> deliver_user_reset_password_instructions(user, &url(~p"/users/reset_password/#{&1}"))
      {:ok, %{to: ..., body: ...}}

  """
  def deliver_user_reset_password_instructions(%User{} = user, reset_password_url_fun)
      when is_function(reset_password_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "reset_password")
    Repo.insert!(user_token)
    UserNotifier.deliver_reset_password_instructions(user, reset_password_url_fun.(encoded_token))
  end

  @doc """
  Gets the user by reset password token.

  ## Examples

      iex> get_user_by_reset_password_token("validtoken")
      %User{}

      iex> get_user_by_reset_password_token("invalidtoken")
      nil

  """
  def get_user_by_reset_password_token(token) do
    with {:ok, query} <- UserToken.verify_email_token_query(token, "reset_password"),
         %User{} = user <- Repo.one(query) do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Resets the user password, revoking every session and disconnecting their
  open LiveView sockets, except the one of the session token given as
  `keep_session:` (the page asking, which then sends the browser away itself).

  The link came to the account's address, so a reset also confirms the
  account: signing in with Google can link to it from then on
  (`get_or_create_google_user/1`). Wrong guesses at the old password no
  longer count against signing in.

  ## Examples

      iex> reset_user_password(user, %{password: "new long password", password_confirmation: "new long password"})
      {:ok, %User{}}

      iex> reset_user_password(user, %{password: "valid", password_confirmation: "not the same"})
      {:error, %Ecto.Changeset{}}

  """
  def reset_user_password(user, attrs, opts \\ []) do
    changeset = User.password_changeset(user, attrs)
    changeset = if user.confirmed_at, do: changeset, else: User.confirm_changeset(changeset)

    Ecto.Multi.new()
    |> Ecto.Multi.update(:user, changeset)
    |> revoke_all_tokens(user)
    |> Repo.transaction()
    |> case do
      {:ok, %{user: user, sessions: sessions}} ->
        disconnect_sessions(sessions, Keyword.get(opts, :keep_session))
        RateLimiter.reset_login_account({:user, user.id})
        log_change({:ok, user}, "Password reset")

      {:error, :user, changeset, _} ->
        {:error, changeset}
    end
  end

  ## Google sign-in

  def get_user_by_google_uid(uid) when is_binary(uid) do
    Repo.get_by(User, google_uid: uid)
  end

  @doc """
  Finds the user for a Google sign-in, linking or creating one as needed.

  A user already linked to the Google account (by `uid`) is returned as is.
  Otherwise the Google email is used, and only when Google itself reports it
  verified: an unverified address can be claimed by anyone with a Google
  account, so trusting it would hand over whichever local account shares it.
  Even a verified address is only auto-linked to a local account that has
  confirmed the same email; an unconfirmed local account may have been
  registered by someone else who guessed the address first, so linking it
  would let that someone into the newcomer's account with the password they
  chose. That case is refused and the user told to confirm or reset first.

  Returns `{:ok, user}`, or `{:error, reason}` where `reason` is one of
  `:uid_missing`, `:email_missing`, `:email_unverified`, `:unconfirmed_account`,
  `:google_account_mismatch` (the email is confirmed and already linked to a
  *different* Google account) or an `Ecto.Changeset`.
  """
  def get_or_create_google_user(%Ueberauth.Auth{uid: uid, info: info} = auth) do
    email = info.email

    cond do
      not is_binary(uid) or uid == "" ->
        {:error, :uid_missing}

      user = get_user_by_google_uid(uid) ->
        {:ok, user}

      not is_binary(email) or String.trim(email) == "" ->
        {:error, :email_missing}

      not google_email_verified?(auth) ->
        {:error, :email_unverified}

      true ->
        link_or_create_google_user(uid, String.trim(email))
    end
  end

  defp google_email_verified?(%Ueberauth.Auth{extra: %Ueberauth.Auth.Extra{raw_info: raw_info}})
       when is_map(raw_info) do
    # ueberauth_google stores Google's userinfo document under `:user`; the
    # OpenID `email_verified` claim in it is what we need.
    case Map.get(raw_info, :user) || Map.get(raw_info, "user") do
      %{"email_verified" => true} -> true
      _ -> false
    end
  end

  defp google_email_verified?(_auth), do: false

  defp link_or_create_google_user(uid, email) do
    case get_user_by_email(email) do
      nil ->
        create_google_user(uid, email)

      %User{confirmed_at: nil} ->
        {:error, :unconfirmed_account}

      %User{google_uid: nil} = user ->
        user
        |> User.google_link_changeset(uid)
        |> Repo.update()
        |> log_change("Google account linked")

      %User{} ->
        {:error, :google_account_mismatch}
    end
  end

  # A username collision between choosing a name and inserting it surfaces
  # as a changeset error thanks to the unique constraint; retry with a fresh
  # random name rather than failing the sign-in.
  defp create_google_user(uid, email) do
    insert_google_user(uid, email, random_username(), 3)
  end

  defp insert_google_user(uid, email, username, attempts_left) do
    # The password is unguessable and never shown; a Google user who wants
    # password sign-in goes through "forgot password".
    password = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    %User{}
    |> User.registration_changeset(%{email: email, username: username, password: password})
    |> Ecto.Changeset.change(google_uid: uid, username_pending: true)
    |> User.confirm_changeset()
    |> Ecto.Changeset.unique_constraint(:google_uid)
    |> Repo.insert()
    |> case do
      {:error, %Ecto.Changeset{errors: [username: _]}} when attempts_left > 1 ->
        insert_google_user(uid, email, random_username(), attempts_left - 1)

      result ->
        log_change(result, "Account created with Google")
    end
  end

  @doc """
  A random, currently unused `player_xxxxxxx` username. Given to Google
  sign-ups, which do not pick a name to sign in; they are offered to choose
  one afterwards (`/users/welcome`) and can change it in settings. Never derived from the email address: the username is shown to
  strangers at the table.
  """
  def random_username do
    candidate =
      "player_" <> Base.encode32(:crypto.strong_rand_bytes(4), case: :lower, padding: false)

    if get_user_by_username(candidate), do: random_username(), else: candidate
  end
end
