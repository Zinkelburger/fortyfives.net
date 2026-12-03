defmodule Website45sV3Web.UserSettingsLive do
  use Website45sV3Web, :live_view

  import Website45sV3Web.AuthLiveHelpers, only: [client_ip: 1, password_field: 1]

  require Logger

  alias Website45sV3.Accounts
  alias Website45sV3.Security.RateLimiter

  def render(assigns) do
    ~H"""
    <div
      class="space-y-12 divide-y mx-auto max-w-[400px] mb-10"
      style="border: 2px solid #d2e8f9; border-radius: 10px; padding:10px; background-color: #071f31; margin-top: 35px;"
    >
      <div>
        <p style="color: #d2e8f9">
          Change your username
        </p>
        <p style="color: #a9c4dc; font-size: 0.95rem;">
          This is the name other players see at the table.
        </p>
        <.simple_form
          for={@username_form}
          id="username_form"
          phx-submit="update_username"
          phx-change="validate_username"
        >
          <.input
            field={@username_form[:username]}
            type="text"
            label="Username"
            required
            background_color="071f31"
          />
          <:actions>
            <.button
              phx-disable-with="Changing..."
              class="w-full green-button"
              style="margin-top: 10px;"
            >
              Change Username
            </.button>
          </:actions>
        </.simple_form>
      </div>
      <div style="border-bottom; 0px;">
        <p style="color: #d2e8f9">
          Change your email
        </p>
        <.simple_form
          for={@email_form}
          id="email_form"
          phx-submit="update_email"
          phx-change="validate_email"
        >
          <.input
            field={@email_form[:email]}
            type="email"
            label="New Email"
            required
            background_color="071f31"
          />
          <.password_field
            field={@email_form[:current_password]}
            name="current_password"
            id="current_password_for_email"
            label="Current password"
            autocomplete="current-password"
            phx-debounce="blur"
            required
          />
          <:actions>
            <.button
              phx-disable-with="Changing..."
              class="w-full green-button"
              style="margin-top: 10px;"
            >
              Change Email
            </.button>
          </:actions>
        </.simple_form>
      </div>
      <div style="margin-top: 0px;">
        <p style="color: #d2e8f9; margin-bottom: 20px; margin-top: 5px;">
          Change your password
        </p>
        <.simple_form
          for={@password_form}
          id="password_form"
          action={~p"/users/log_in?_action=password_updated"}
          method="post"
          phx-change="validate_password"
          phx-submit="update_password"
          phx-trigger-action={@trigger_submit}
        >
          <input type="hidden" name="post_auth_token" value={@post_auth_token} />
          <.input
            field={@password_form[:email]}
            type="hidden"
            id="hidden_user_email"
            value={@current_email}
          />
          <.password_field
            field={@password_form[:password]}
            label="New password"
            autocomplete="new-password"
            required
          />
          <.password_field
            field={@password_form[:password_confirmation]}
            label="Confirm new password"
            autocomplete="new-password"
          />
          <.password_field
            field={@password_form[:current_password]}
            name="current_password"
            id="current_password_for_password"
            label="Current password"
            autocomplete="current-password"
            phx-debounce="blur"
            required
          />
          <:actions>
            <.button
              phx-disable-with="Changing..."
              class="w-full green-button"
              style="margin-top: 10px; margin-bottom: 4px;"
            >
              Change Password
            </.button>
          </:actions>
        </.simple_form>
      </div>
      <div id="delete-account" style="padding-top: 20px;">
        <p style="color: #d2e8f9">
          Delete your account
        </p>
        <p style="color: #a9c4dc; font-size: 0.95rem;">
          Your account and email are removed. Past games show "Deleted player".
        </p>
        <.simple_form for={@delete_form} id="delete_account_form" phx-submit="delete_account">
          <.password_field
            :if={@has_password}
            field={@delete_form[:confirmation]}
            id="current_password_for_delete"
            label="Current password"
            autocomplete="current-password"
            required
          />
          <.input
            :if={!@has_password}
            field={@delete_form[:confirmation]}
            type="text"
            label={"Type #{@current_user.username} to confirm"}
            autocomplete="off"
            required
            background_color="071f31"
          />
          <p :if={@delete_error} id="delete-account-error" style="color: #f3a6a6; font-size: 0.95rem;">
            {@delete_error}
          </p>
          <:actions>
            <.button
              phx-disable-with="Deleting..."
              data-confirm="Delete your account? This cannot be undone."
              class="w-full red-button"
              style="margin-top: 10px; margin-bottom: 4px;"
            >
              Delete Account
            </.button>
          </:actions>
        </.simple_form>
      </div>
      <p
        class="text-center"
        style="font-size: 0.8rem; font-weight: 400; margin: 16px 0 0; line-height: 1.2;"
      >
        <.link
          navigate={~p"/privacy"}
          class="text-[#d2e8f9] no-underline hover:underline"
        >
          Privacy
        </.link>
        <span class="text-[#d2e8f9]" aria-hidden="true">&nbsp;·&nbsp;</span>
        <a
          href="mailto:contact@fortyfives.net"
          class="text-[#d2e8f9] no-underline hover:underline"
        >
          Contact
        </a>
      </p>
    </div>
    """
  end

  def mount(%{"token" => token}, _session, socket) do
    socket =
      case Accounts.update_user_email(socket.assigns.current_user, token) do
        :ok ->
          put_flash(socket, :info, "Email changed successfully.")

        :error ->
          put_flash(socket, :error, "Email change link is invalid or it has expired.")
      end

    {:ok, push_navigate(socket, to: ~p"/users/settings")}
  end

  # Passwords typed into the forms are never stored in assigns: the inputs
  # keep their own value in the browser (see `password_field/1`) and reach
  # this process only when a form is submitted or validated.
  def mount(_params, session, socket) do
    user = socket.assigns.current_user
    email_changeset = Accounts.change_user_email(user)
    password_changeset = Accounts.change_user_password(user)

    socket =
      socket
      |> assign(:current_email, user.email)
      # Kept so a password change can leave this session's socket connected
      # while every other session is signed out (see `update_password`).
      |> assign(:session_token, session["user_token"])
      |> assign(:client_ip, client_ip(socket))
      |> assign(:username_form, to_form(Accounts.change_user_username(user)))
      |> assign(:email_form, to_form(email_changeset))
      |> assign(:password_form, to_form(password_changeset))
      |> assign(:trigger_submit, false)
      |> assign(:post_auth_token, nil)
      # A Google account's password is random and never shown.
      |> assign(:has_password, not Accounts.google_account?(user))
      |> assign(:delete_form, to_form(%{"confirmation" => ""}, as: :delete))
      |> assign(:delete_error, nil)

    {:ok, socket}
  end

  def handle_event("validate_username", %{"user" => user_params}, socket) do
    username_form =
      socket.assigns.current_user
      |> Accounts.change_user_username(user_params)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, username_form: username_form)}
  end

  def handle_event("update_username", %{"user" => user_params}, socket) do
    user = socket.assigns.current_user
    changeset = Accounts.change_user_username(user, user_params)

    # Local checks first, so a typo does not spend the daily budget.
    with true <- changeset.valid? || {:error, Map.put(changeset, :action, :insert)},
         :ok <- RateLimiter.check_username_change(user.id),
         {:ok, user} <- Accounts.update_user_username(user, user_params) do
      {:noreply,
       socket
       |> assign(current_user: user)
       |> assign(username_form: to_form(Accounts.change_user_username(user)))
       |> put_flash(:info, "Username changed to #{user.username}.")}
    else
      {:error, :rate_limited} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You have changed your username too often. Try again tomorrow."
         )}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, username_form: to_form(Map.put(changeset, :action, :insert)))}
    end
  end

  def handle_event("validate_email", %{"user" => user_params}, socket) do
    email_form =
      socket.assigns.current_user
      |> Accounts.change_user_email(user_params)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, email_form: email_form)}
  end

  def handle_event("update_email", params, socket) do
    %{"current_password" => password, "user" => user_params} = params
    user = socket.assigns.current_user

    with {:ok, applied_user} <- Accounts.apply_user_email(user, password, user_params),
         :ok <-
           RateLimiter.check_email_change(socket.assigns.client_ip, user.id, applied_user.email),
         {:ok, _email} <-
           Accounts.deliver_user_update_email_instructions(
             applied_user,
             user.email,
             &url(~p"/users/settings/confirm_email/#{&1}")
           ) do
      info = "A link to confirm your email change has been sent to the new address."
      {:noreply, put_flash(socket, :info, info)}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :email_form, to_form(Map.put(changeset, :action, :insert)))}

      {:error, :rate_limited} ->
        {:noreply,
         put_flash(socket, :error, "Too many email change requests. Please try again later.")}

      {:error, reason} ->
        Logger.error(
          "Could not send email-change instructions to user #{user.id}: #{inspect(reason)}"
        )

        {:noreply,
         put_flash(
           socket,
           :error,
           "We could not send a confirmation link to the new address. Please try again later."
         )}
    end
  end

  def handle_event("delete_account", params, socket) do
    user = socket.assigns.current_user
    confirmation = get_in(params, ["delete", "confirmation"])

    with true <- Accounts.deletion_confirmed?(user, confirmation),
         {:ok, _user} <- Accounts.delete_user(user) do
      {:noreply,
       socket
       |> put_flash(:info, "Your account has been deleted.")
       |> redirect(to: ~p"/")}
    else
      false ->
        error =
          if socket.assigns.has_password,
            do: "Wrong password.",
            else: "That is not your username."

        {:noreply, assign(socket, :delete_error, error)}

      {:error, reason} ->
        Logger.error("Could not delete user #{user.id}: #{inspect(reason)}")
        {:noreply, assign(socket, :delete_error, "Your account could not be deleted. Try again.")}
    end
  end

  def handle_event("validate_password", %{"user" => user_params}, socket) do
    password_form =
      socket.assigns.current_user
      |> Accounts.change_user_password(user_params)
      |> Map.put(:action, :validate)
      |> to_form()

    {:noreply, assign(socket, password_form: password_form)}
  end

  def handle_event("update_password", params, socket) do
    %{"current_password" => password, "user" => user_params} = params
    user = socket.assigns.current_user

    case Accounts.update_user_password(user, password, user_params,
           keep_session: socket.assigns.session_token
         ) do
      {:ok, user} ->
        password_form =
          user
          |> Accounts.change_user_password(user_params)
          |> to_form()

        post_auth_token = Phoenix.Token.sign(socket, "post-auth", {:password_updated, user.id})

        {:noreply,
         assign(socket,
           trigger_submit: true,
           password_form: password_form,
           post_auth_token: post_auth_token
         )}

      {:error, changeset} ->
        {:noreply, assign(socket, password_form: to_form(changeset))}
    end
  end
end
