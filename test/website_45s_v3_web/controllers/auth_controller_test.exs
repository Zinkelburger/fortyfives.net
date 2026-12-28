defmodule Website45sV3Web.AuthControllerTest do
  use Website45sV3Web.ConnCase, async: false

  import Website45sV3.AccountsFixtures

  alias Website45sV3.Accounts
  alias Website45sV3Web.AuthController

  # `plug Ueberauth` runs the real Google strategy on the callback route, so
  # the interesting branches are driven by invoking the action with the
  # `ueberauth_auth` assign the plug would have produced.
  # The endpoint normally sets the key that signs the remember-me cookie.
  defp callback_with(conn, auth) do
    conn
    |> Map.replace!(:secret_key_base, Website45sV3Web.Endpoint.config(:secret_key_base))
    |> init_test_session(%{})
    |> fetch_flash()
    |> assign(:ueberauth_auth, auth)
    |> AuthController.callback(%{})
  end

  describe "GET /auth/google/callback" do
    test "a callback the strategy rejects is a flash and a redirect", %{conn: conn} do
      conn = get(conn, ~p"/auth/google/callback")

      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Authentication failed"
      refute get_session(conn, :user_token)
    end
  end

  defmodule GoogleErrorPage do
    @moduledoc false
    @behaviour Tesla.Adapter

    def call(env, _opts) do
      {:ok, %{env | status: 502, headers: [{"content-type", "text/html"}], body: "<html>"}}
    end
  end

  describe "Google answering with an error page" do
    setup do
      oauth = Ueberauth.Strategy.Google.OAuth
      changes = [{:oauth2, :adapter, GoogleErrorPage}]
      changes = [{:ueberauth, oauth, [client_id: "a", client_secret: "b"]} | changes]

      for {app, key, value} <- changes do
        previous = Application.fetch_env(app, key)
        Application.put_env(app, key, value)

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(app, key, value)
            :error -> Application.delete_env(app, key)
          end
        end)
      end

      :ok
    end

    test "is a failed sign-in, not an error page of ours", %{conn: conn} do
      conn = get(conn, ~p"/auth/google")
      query = conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn =
            conn
            |> recycle()
            |> get(~p"/auth/google/callback?#{[code: "x", state: query["state"]]}")

          assert redirected_to(conn) == ~p"/users/log_in"
          assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Authentication failed"
        end)

      assert log =~ "Google sign-in broke"
    end

    test "a visitor who cancels at Google is no warning", %{conn: conn} do
      conn = get(conn, ~p"/auth/google")
      query = conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      params = [error: "access_denied", state: query["state"]]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = conn |> recycle() |> get(~p"/auth/google/callback?#{params}")
          assert redirected_to(conn) == ~p"/users/log_in"
        end)

      refute log =~ "Google sign-in"
    end
  end

  describe "callback/2 with a Google identity" do
    test "creates and signs in a new user", %{conn: conn} do
      conn = callback_with(conn, google_auth(email: "brand.new@example.com"))

      assert redirected_to(conn) == ~p"/"
      assert token = get_session(conn, :user_token)
      assert user = Accounts.get_user_by_session_token(token)
      assert user.email == "brand.new@example.com"
      assert user.confirmed_at
    end

    test "keeps a Google sign-in after the browser closes", %{conn: conn} do
      conn = callback_with(conn, google_auth())

      assert %{max_age: max_age} = conn.resp_cookies["_website45s_v3_web_user_remember_me"]
      assert max_age == 60 * 60 * 24 * 60
    end

    test "signs in an already-linked user", %{conn: conn} do
      auth = google_auth()
      {:ok, existing} = Accounts.get_or_create_google_user(auth)

      conn = callback_with(conn, auth)

      assert redirected_to(conn) == ~p"/"
      assert Accounts.get_user_by_session_token(get_session(conn, :user_token)).id == existing.id
    end

    test "links and signs in a confirmed local account", %{conn: conn} do
      user = confirmed_user_fixture()
      conn = callback_with(conn, google_auth(email: user.email, uid: "google-linked"))

      assert redirected_to(conn) == ~p"/"
      assert Accounts.get_user_by_session_token(get_session(conn, :user_token)).id == user.id
      assert Accounts.get_user!(user.id).google_uid == "google-linked"
    end

    test "refuses an unconfirmed local account with a clear message", %{conn: conn} do
      user = user_fixture()
      conn = callback_with(conn, google_auth(email: user.email))

      refute get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/log_in"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "An account with this email exists but is not confirmed. " <>
                 "Confirm it or reset its password first."
    end

    test "refuses an unverified Google email", %{conn: conn} do
      conn = callback_with(conn, google_auth(email_verified: false))

      refute get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "has not verified"
    end

    test "refuses a profile without an email", %{conn: conn} do
      conn = callback_with(conn, google_auth(email: nil))

      refute get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "did not share an email"
    end

    test "refuses an email already linked to another Google account", %{conn: conn} do
      user = confirmed_user_fixture()
      {:ok, _} = Accounts.get_or_create_google_user(google_auth(email: user.email, uid: "g-1"))

      conn = callback_with(conn, google_auth(email: user.email, uid: "g-2"))

      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "different Google account"
    end

    test "keeps the anonymous player id across sign-in", %{conn: conn} do
      conn =
        conn
        |> Map.replace!(:secret_key_base, Website45sV3Web.Endpoint.config(:secret_key_base))
        |> init_test_session(%{user_id: "seat-123"})
        |> fetch_flash()
        |> assign(:ueberauth_auth, google_auth())
        |> AuthController.callback(%{})

      assert get_session(conn, :user_token)
      assert get_session(conn, :user_id) == "seat-123"
    end
  end
end
