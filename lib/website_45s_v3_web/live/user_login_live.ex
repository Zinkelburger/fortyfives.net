defmodule Website45sV3Web.UserLoginLive do
  use Website45sV3Web, :live_view

  import Website45sV3Web.AuthLiveHelpers, only: [password_field: 1]

  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-[400px] mt-3">
      <.header class="text-center">
        Sign in
        <:subtitle>
          Don't have an account?
          <.link navigate={~p"/users/register"} class="font-semibold link">
            <span style="text-decoration: underline;">Sign up</span>
          </.link>
        </:subtitle>
      </.header>

      <div
        class="mx-auto max-w-[400px]"
        style="background-color: #071f31; padding-right: 10px; padding-left: 10px; border-radius: 10px; margin-top:0px; margin-bottom: 0px; border: 2px #d2e8f9 solid;"
      >
        <.simple_form for={@form} id="login_form" action={~p"/users/log_in"}>
          <div style="padding-top:5px;">
            <.input
              field={@form[:username_or_email]}
              type="text"
              label="Username or email"
              autocomplete="username"
              autocapitalize="none"
              spellcheck="false"
              required
              background_color="071f31"
            />
          </div>
          <.password_field
            field={@form[:password]}
            label="Password"
            autocomplete="current-password"
            required
          />
          <.turnstile id="login-turnstile" />
          <p :if={@error} id="login-error" class="login-error" role="alert">{@error}</p>
          <:actions>
            <.input field={@form[:remember_me]} type="checkbox" label="Keep me logged in" />
            <.link
              href={~p"/users/reset_password"}
              class="text-sm font-semibold"
              style="text-decoration: underline;"
            >
              Forgot your password?
            </.link>
          </:actions>
          <:actions>
            <.button
              phx-disable-with="Signing in..."
              class="green-button w-full"
              style="margin-bottom: 0; margin-top: 0;"
            >
              Sign in <span aria-hidden="true">→</span>
            </.button>
          </:actions>
          <:actions>
            <.link href={~p"/auth/google"} class="google-button w-full">
              <img src="/images/google_logo.svg" alt="" />
              <span>Sign in with Google</span>
            </.link>
          </:actions>
        </.simple_form>
      </div>
    </div>
    """
  end

  # The form posts straight to the session controller; nothing is tracked
  # live, so the password never reaches this process. A refused sign-in
  # comes back as a :login_error flash, shown in the form; other errors
  # (such as "You must log in") stay notices. The flash is cleared only
  # once connected: cleared in the static render, it would not reach the
  # connected mount.
  #
  # `?username=` fills the name in: the lobby sends a guest here when the
  # name they asked for is an account's.
  def mount(params, _session, socket) do
    username_or_email =
      Phoenix.Flash.get(socket.assigns.flash, :username_or_email) || username_param(params)

    # "Keep me logged in" starts ticked: left unticked, the sign-in ends when
    # the browser closes, which on a phone is most days.
    form =
      to_form(%{"username_or_email" => username_or_email, "remember_me" => "true"}, as: "user")

    error = Phoenix.Flash.get(socket.assigns.flash, :login_error)
    socket = if connected?(socket), do: clear_flash(socket, :login_error), else: socket

    {:ok, assign(socket, form: form, error: error), temporary_assigns: [form: form]}
  end

  defp username_param(%{"username" => name}) when is_binary(name), do: String.slice(name, 0, 160)
  defp username_param(_params), do: ""
end
