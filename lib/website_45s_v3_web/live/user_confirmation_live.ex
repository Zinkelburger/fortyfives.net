defmodule Website45sV3Web.UserConfirmationLive do
  use Website45sV3Web, :live_view

  alias Website45sV3.Accounts

  @dead_link "User confirmation link is invalid or it has expired."

  def render(%{live_action: :edit} = assigns) do
    ~H"""
    <div class="mx-auto max-w-[400px]">
      <.header class="text-center">Confirm Email</.header>

      <.simple_form for={@form} id="confirmation_form" phx-submit="confirm_account">
        <.input field={@form[:token]} type="hidden" />
        <:actions>
          <.button
            phx-disable-with="Confirming..."
            class="green-button w-full"
            style="margin-top: 1rem;"
          >Confirm my email</.button>
        </:actions>
      </.simple_form>
    </div>
    """
  end

  # The link is looked at before anything is shown. Only one that can still
  # confirm gets the button (a button, not the visit itself, does the
  # confirming, since mail scanners open links). A link whose account is
  # confirmed already goes straight to the site: people open the email
  # again, some as their way back in, and there is nothing left to press.
  def mount(%{"token" => token}, _session, socket) do
    case Accounts.confirmation_link(token) do
      :pending ->
        form = to_form(%{"token" => token}, as: "user")
        {:ok, assign(socket, form: form), temporary_assigns: [form: nil]}

      :confirmed ->
        {:ok, redirect(socket, to: ~p"/")}

      :unknown ->
        {:ok, dead_link(socket)}
    end
  end

  # Do not log in the user after confirmation to avoid a
  # leaked token giving the user access to the account.
  def handle_event("confirm_account", %{"user" => %{"token" => token}}, socket) do
    case Accounts.confirm_user(token) do
      {:ok, _} -> {:noreply, redirect(socket, to: ~p"/")}
      :error -> {:noreply, dead_link(socket)}
    end
  end

  # A link that confirms nothing. Someone signed in to a confirmed account
  # has nothing to fix, so they are sent on without a word. Someone signed
  # in to an unconfirmed one goes to Settings, which can send a new link.
  defp dead_link(socket) do
    case socket.assigns[:current_user] do
      %{confirmed_at: confirmed_at} when not is_nil(confirmed_at) ->
        redirect(socket, to: ~p"/")

      %{} ->
        socket |> put_flash(:error, @dead_link) |> redirect(to: ~p"/users/settings")

      nil ->
        socket |> put_flash(:error, @dead_link) |> redirect(to: ~p"/")
    end
  end
end
