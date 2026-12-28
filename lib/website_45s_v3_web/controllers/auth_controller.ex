defmodule Website45sV3Web.AuthController do
  use Website45sV3Web, :controller

  require Logger

  @ueberauth Ueberauth.init([])

  @visitor_errors ~w(missing_code invalid_code invalid_grant csrf_attack access_denied)

  plug :ueberauth

  alias Website45sV3.Accounts
  alias Website45sV3Web.UserAuth

  # The strategy raises on answers it does not expect: Google down, or an
  # error page in place of a token.
  defp ueberauth(conn, _opts) do
    Ueberauth.call(conn, @ueberauth)
  rescue
    error ->
      Logger.warning("Google sign-in raised: #{inspect(error.__struct__)}")
      conn |> authentication_failed() |> halt()
  end

  def request(conn, _params), do: redirect(conn, to: "/")

  def callback(%{assigns: %{ueberauth_auth: auth}} = conn, _params) do
    case Accounts.get_or_create_google_user(auth) do
      {:ok, user} ->
        Logger.info("Google sign-in ok: user #{user.id}")
        UserAuth.log_in_user(conn, user)

      {:error, reason} ->
        Logger.info("Google sign-in refused: #{inspect(reason)}")

        conn
        |> put_flash(:error, failure_message(reason))
        |> redirect(to: ~p"/users/log_in")
    end
  end

  def callback(%{assigns: %{ueberauth_failure: failure}} = conn, _params) do
    errors = Enum.map(failure.errors, &{&1.message_key, &1.message})

    # A visitor who cancelled, or came back late or twice, is no fault of
    # Google's or ours; anything else is (`scripts/ff check` looks for it).
    if Enum.all?(failure.errors, &(&1.message_key in @visitor_errors)),
      do: Logger.info("Google sign-in not finished: #{inspect(errors)}"),
      else: Logger.warning("Google sign-in broke: #{inspect(errors)}")

    authentication_failed(conn)
  end

  defp authentication_failed(conn) do
    conn
    |> put_flash(:error, "Authentication failed")
    |> redirect(to: ~p"/users/log_in")
  end

  defp failure_message(:unconfirmed_account) do
    "An account with this email exists but is not confirmed. " <>
      "Confirm it or reset its password first."
  end

  defp failure_message(:email_unverified) do
    "Google has not verified the email address on this account, so it cannot be used to sign in."
  end

  defp failure_message(:email_missing) do
    "Google did not share an email address for this account."
  end

  defp failure_message(:google_account_mismatch) do
    "This email is already linked to a different Google account."
  end

  defp failure_message(reason) do
    Logger.error("Google sign-in could not be completed: #{inspect(reason)}")
    "Authentication failed"
  end
end
