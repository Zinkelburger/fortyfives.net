defmodule Website45sV3Web.UserAuthTest do
  use Website45sV3Web.ConnCase, async: false

  alias Phoenix.LiveView
  alias Website45sV3.Accounts
  alias Website45sV3.Game.GameController
  alias Website45sV3Web.UserAuth
  import Phoenix.LiveViewTest
  import Website45sV3.AccountsFixtures
  import Ecto.Query, only: [from: 2]

  @remember_me_cookie "_website45s_v3_web_user_remember_me"
  @player_id_cookie "ff_seat"

  setup %{conn: conn} do
    conn =
      conn
      |> Map.replace!(:secret_key_base, Website45sV3Web.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})

    %{user: user_fixture(), conn: conn}
  end

  describe "store_lobby_return_to/2" do
    defp return_to_after(conn, params) do
      %{conn | params: params}
      |> UserAuth.store_lobby_return_to([])
      |> get_session(:user_return_to)
    end

    test "remembers a lobby", %{conn: conn} do
      assert return_to_after(conn, %{"return_to" => "/play"}) == "/play"

      assert return_to_after(conn, %{"return_to" => "/play/private/abc-1"}) ==
               "/play/private/abc-1"
    end

    test "refuses anything that is not a lobby", %{conn: conn} do
      for path <- [
            "https://evil.example",
            "//evil.example",
            "/users/settings",
            "/play/private/a/b"
          ] do
        refute return_to_after(conn, %{"return_to" => path})
      end
    end

    test "a visit without a lobby forgets an earlier lobby", %{conn: conn} do
      conn = put_session(conn, :user_return_to, "/play/private/abc")
      refute return_to_after(conn, %{})
    end

    test "keeps the page that required a login", %{conn: conn} do
      conn = put_session(conn, :user_return_to, "/users/settings")
      assert return_to_after(conn, %{}) == "/users/settings"
    end
  end

  describe "log_in_user/3" do
    test "stores the user token in the session", %{conn: conn, user: user} do
      conn = UserAuth.log_in_user(conn, user)
      assert token = get_session(conn, :user_token)
      assert get_session(conn, :live_socket_id) == "users_sessions:#{Base.url_encode64(token)}"
      assert redirected_to(conn) == ~p"/"
      assert Accounts.get_user_by_session_token(token)
    end

    test "clears everything previously stored in the session", %{conn: conn, user: user} do
      conn = conn |> put_session(:to_be_removed, "value") |> UserAuth.log_in_user(user)
      refute get_session(conn, :to_be_removed)
    end

    test "redirects to the configured path", %{conn: conn, user: user} do
      conn = conn |> put_session(:user_return_to, "/hello") |> UserAuth.log_in_user(user)
      assert redirected_to(conn) == "/hello"
    end

    test "writes the 60-day cookie", %{conn: conn, user: user} do
      conn = conn |> fetch_cookies() |> UserAuth.log_in_user(user)
      assert get_session(conn, :user_token) == conn.cookies[@remember_me_cookie]

      assert %{value: signed_token, max_age: max_age} = conn.resp_cookies[@remember_me_cookie]
      assert signed_token != get_session(conn, :user_token)
      assert max_age == 5_184_000
    end

    test "the remember-me cookie is HttpOnly, SameSite=Lax and follows the secure setting",
         %{conn: conn, user: user} do
      conn = conn |> fetch_cookies() |> UserAuth.log_in_user(user)

      assert %{http_only: true, same_site: "Lax", secure: secure} =
               conn.resp_cookies[@remember_me_cookie]

      assert secure == Application.get_env(:website_45s_v3, :secure_cookies, false)
    end

    test "keeps the anonymous player id across the session renewal", %{conn: conn, user: user} do
      # The queue/game seat is keyed on this id; losing it on login would eject
      # the player from a game in progress.
      conn =
        conn
        |> put_session(:user_id, "seat-123")
        |> put_session(:to_be_removed, "value")
        |> UserAuth.log_in_user(user)

      assert get_session(conn, :user_id) == "seat-123"
      refute get_session(conn, :to_be_removed)
      assert get_session(conn, :user_token)
    end
  end

  describe "logout_user/1" do
    test "erases session and cookies", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)

      conn =
        conn
        |> put_session(:user_token, user_token)
        |> put_req_cookie(@remember_me_cookie, user_token)
        |> fetch_cookies()
        |> UserAuth.log_out_user()

      refute get_session(conn, :user_token)
      refute conn.cookies[@remember_me_cookie]
      assert %{max_age: 0} = conn.resp_cookies[@remember_me_cookie]
      assert redirected_to(conn) == ~p"/"
      refute Accounts.get_user_by_session_token(user_token)
    end

    test "closes the open pages of the sign-in", %{conn: conn, user: user} do
      token = Accounts.generate_user_session_token(user)
      live_socket_id = Accounts.live_socket_id(token)
      Website45sV3Web.Endpoint.subscribe(live_socket_id)

      conn
      |> put_session(:user_token, token)
      |> UserAuth.log_out_user()

      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^live_socket_id}
    end

    # The weekly renewal gives the browser a new token; a tab opened before it
    # is still on the old one.
    test "signs out the tabs opened before a renewal", %{conn: conn, user: user} do
      first = aged_session_token(user, 16)
      conn = conn |> put_session(:user_token, first) |> UserAuth.fetch_current_user([])
      second = get_session(conn, :user_token)
      age_session_token(second, 8)
      conn = UserAuth.fetch_current_user(conn, [])
      third = get_session(conn, :user_token)
      assert length(Enum.uniq([first, second, third])) == 3

      topics = Enum.map([first, second, third], &Accounts.live_socket_id/1)
      Enum.each(topics, &Website45sV3Web.Endpoint.subscribe/1)

      conn = UserAuth.log_out_user(conn)

      for topic <- topics,
          do: assert_receive(%Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic})

      for token <- [first, second, third], do: refute(Accounts.get_user_by_session_token(token))
      refute get_session(conn, :earlier_user_tokens)
    end

    test "works even if user is already logged out", %{conn: conn} do
      conn = conn |> fetch_cookies() |> UserAuth.log_out_user()
      refute get_session(conn, :user_token)
      assert %{max_age: 0} = conn.resp_cookies[@remember_me_cookie]
      assert redirected_to(conn) == ~p"/"
    end

    test "keeps the anonymous player id across the session renewal", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)

      conn =
        conn
        |> put_session(:user_token, user_token)
        |> put_session(:user_id, "seat-123")
        |> fetch_cookies()
        |> UserAuth.log_out_user()

      assert get_session(conn, :user_id) == "seat-123"
      refute get_session(conn, :user_token)
    end
  end

  describe "fetch_current_user/2" do
    test "authenticates user from session", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)
      conn = conn |> put_session(:user_token, user_token) |> UserAuth.fetch_current_user([])
      assert conn.assigns.current_user.id == user.id
      # A fresh sign-in is left as it is.
      assert get_session(conn, :user_token) == user_token
      refute conn.resp_cookies[@remember_me_cookie]
    end

    # A sign-in lasts 60 days from its last renewal, so a regular player is
    # never signed out.
    defp aged_session_token(user, days) do
      token = Accounts.generate_user_session_token(user)
      age_session_token(token, days)
      token
    end

    defp age_session_token(token, days) do
      issued_at = NaiveDateTime.add(NaiveDateTime.utc_now(), -days * 86_400)

      {1, _} =
        Website45sV3.Repo.update_all(
          from(t in Website45sV3.Accounts.UserToken, where: t.token == ^token),
          set: [inserted_at: NaiveDateTime.truncate(issued_at, :second)]
        )
    end

    defp signed_remember_cookie(conn, token) do
      signed = put_resp_cookie(conn, @remember_me_cookie, token, sign: true)
      signed.resp_cookies[@remember_me_cookie].value
    end

    test "renews a week-old sign-in and its 60-day cookie on a page load", %{
      conn: conn,
      user: user
    } do
      old_token = aged_session_token(user, 8)
      signed = signed_remember_cookie(conn, old_token)

      conn =
        conn
        |> put_session(:user_token, old_token)
        |> put_req_cookie(@remember_me_cookie, signed)
        |> UserAuth.fetch_current_user([])

      assert conn.assigns.current_user.id == user.id
      new_token = get_session(conn, :user_token)
      assert new_token != old_token
      assert Accounts.get_user_by_session_token(new_token).id == user.id
      assert get_session(conn, :live_socket_id) == Accounts.live_socket_id(new_token)
      assert %{value: renewed, max_age: 5_184_000} = conn.resp_cookies[@remember_me_cookie]
      assert renewed != signed
      # Another tab may still be loading with the old one.
      assert Accounts.get_user_by_session_token(old_token)
    end

    test "renews a week-old sign-in found only in the 60-day cookie", %{conn: conn, user: user} do
      old_token = aged_session_token(user, 30)
      signed = signed_remember_cookie(conn, old_token)

      conn =
        conn |> put_req_cookie(@remember_me_cookie, signed) |> UserAuth.fetch_current_user([])

      assert conn.assigns.current_user.id == user.id
      assert get_session(conn, :user_token) != old_token
      assert %{max_age: 5_184_000} = conn.resp_cookies[@remember_me_cookie]
    end

    test "a renewed sign-in without the 60-day cookie is given one", %{conn: conn, user: user} do
      old_token = aged_session_token(user, 8)
      conn = conn |> put_session(:user_token, old_token) |> UserAuth.fetch_current_user([])

      assert get_session(conn, :user_token) != old_token
      assert %{max_age: 5_184_000} = conn.resp_cookies[@remember_me_cookie]
    end

    test "a sign-in under a week old, or a request that is not a page load, is not renewed", %{
      conn: conn,
      user: user
    } do
      young = aged_session_token(user, 6)
      conn1 = conn |> put_session(:user_token, young) |> UserAuth.fetch_current_user([])
      assert get_session(conn1, :user_token) == young

      old = aged_session_token(user, 8)

      conn2 =
        %{conn | method: "DELETE"}
        |> put_session(:user_token, old)
        |> UserAuth.fetch_current_user([])

      assert conn2.assigns.current_user.id == user.id
      assert get_session(conn2, :user_token) == old
    end

    test "mints an anonymous player id and stores it in the session and signed cookie", %{
      conn: conn
    } do
      conn = UserAuth.fetch_current_user(conn, [])

      assert {:ok, _} = Ecto.UUID.cast(conn.assigns.user_id)
      assert get_session(conn, :user_id) == conn.assigns.user_id
      refute conn.assigns.current_user

      assert %{
               value: signed_id,
               max_age: 14_400,
               http_only: true,
               same_site: "Lax",
               secure: secure
             } = conn.resp_cookies[@player_id_cookie]

      assert signed_id != conn.assigns.user_id
      assert secure == Application.get_env(:website_45s_v3, :secure_cookies, false)
    end

    test "recovers player id from the signed seat cookie when the session cookie is dropped", %{
      conn: conn
    } do
      first = UserAuth.fetch_current_user(conn, [])
      player_id = first.assigns.user_id
      %{value: signed_id} = first.resp_cookies[@player_id_cookie]

      recovered =
        conn
        |> put_req_cookie(@player_id_cookie, signed_id)
        |> UserAuth.fetch_current_user([])

      assert recovered.assigns.user_id == player_id
      assert get_session(recovered, :user_id) == player_id
      assert %{max_age: 14_400} = recovered.resp_cookies[@player_id_cookie]
    end

    test "recovers both remember-me user and seat cookie when the session cookie is dropped", %{
      conn: conn,
      user: user
    } do
      initial =
        conn
        |> UserAuth.fetch_current_user([])
        |> UserAuth.log_in_user(user)

      player_id = initial.assigns.user_id
      %{value: signed_seat} = initial.resp_cookies[@player_id_cookie]
      %{value: signed_remember} = initial.resp_cookies[@remember_me_cookie]

      recovered =
        conn
        |> put_req_cookie(@player_id_cookie, signed_seat)
        |> put_req_cookie(@remember_me_cookie, signed_remember)
        |> UserAuth.fetch_current_user([])

      assert recovered.assigns.current_user.id == user.id
      assert recovered.assigns.user_id == player_id
      assert get_session(recovered, :user_id) == player_id
    end

    test "ignores a forged or unsigned seat cookie and mints a fresh id", %{conn: conn} do
      forged = "forged-seat-id"

      conn =
        conn
        |> put_req_cookie(@player_id_cookie, forged)
        |> UserAuth.fetch_current_user([])

      assert {:ok, _} = Ecto.UUID.cast(conn.assigns.user_id)
      refute conn.assigns.user_id == forged
      assert get_session(conn, :user_id) == conn.assigns.user_id
    end

    test "ignores an expired signed seat cookie and mints a fresh id", %{conn: conn} do
      expired_token =
        Plug.Crypto.sign(
          conn.secret_key_base,
          @player_id_cookie <> "_cookie",
          "stale-seat-id",
          keys: Plug.Keys,
          max_age: 14_400,
          signed_at: System.system_time(:second) - 14_401
        )

      conn =
        conn
        |> put_req_cookie(@player_id_cookie, expired_token)
        |> UserAuth.fetch_current_user([])

      assert {:ok, _} = Ecto.UUID.cast(conn.assigns.user_id)
      refute conn.assigns.user_id == "stale-seat-id"
      assert get_session(conn, :user_id) == conn.assigns.user_id
    end

    test "keeps an existing session player id when the seat cookie is not set yet", %{conn: conn} do
      conn = conn |> put_session(:user_id, "seat-123") |> UserAuth.fetch_current_user([])
      assert conn.assigns.user_id == "seat-123"
      assert get_session(conn, :user_id) == "seat-123"
      assert %{value: signed_id, max_age: 14_400} = conn.resp_cookies[@player_id_cookie]
      assert signed_id != "seat-123"
    end

    test "reuses an existing player id, for anonymous and signed-in visitors alike",
         %{conn: conn, user: user} do
      conn = conn |> put_session(:user_id, "seat-123") |> UserAuth.fetch_current_user([])
      assert conn.assigns.user_id == "seat-123"
      refute conn.assigns.current_user

      user_token = Accounts.generate_user_session_token(user)

      conn =
        conn
        |> put_session(:user_token, user_token)
        |> put_session(:user_id, "seat-123")
        |> UserAuth.fetch_current_user([])

      assert conn.assigns.user_id == "seat-123"
      assert conn.assigns.current_user.id == user.id
    end

    test "authenticates user from cookies", %{conn: conn, user: user} do
      logged_in_conn =
        conn |> fetch_cookies() |> UserAuth.log_in_user(user)

      user_token = logged_in_conn.cookies[@remember_me_cookie]
      %{value: signed_token} = logged_in_conn.resp_cookies[@remember_me_cookie]

      conn =
        conn
        |> put_req_cookie(@remember_me_cookie, signed_token)
        |> UserAuth.fetch_current_user([])

      assert conn.assigns.current_user.id == user.id
      assert get_session(conn, :user_token) == user_token

      assert get_session(conn, :live_socket_id) ==
               "users_sessions:#{Base.url_encode64(user_token)}"
    end

    test "does not authenticate if data is missing", %{conn: conn, user: user} do
      _ = Accounts.generate_user_session_token(user)
      conn = UserAuth.fetch_current_user(conn, [])
      refute get_session(conn, :user_token)
      refute conn.assigns.current_user
    end
  end

  describe "on_mount: mount_current_user" do
    test "assigns current_user based on a valid user_token", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)
      session = conn |> put_session(:user_token, user_token) |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_user, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_user.id == user.id
    end

    test "assigns nil to current_user assign if there isn't a valid user_token", %{conn: conn} do
      user_token = "invalid_token"
      session = conn |> put_session(:user_token, user_token) |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_user, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_user == nil
    end

    test "assigns nil to current_user assign if there isn't a user_token", %{conn: conn} do
      session = conn |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_user, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_user == nil
    end

    test "assigns the anonymous player id from the session", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)

      session =
        conn
        |> put_session(:user_token, user_token)
        |> put_session(:user_id, "seat-123")
        |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_user, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.user_id == "seat-123"
      assert updated_socket.assigns.current_user.id == user.id
    end

    test "assigns a nil player id when the session has none", %{conn: conn} do
      session = conn |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_user, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.user_id == nil
    end
  end

  describe "the browser pipeline" do
    test "gives every visitor a player id once, and authenticates in the same pass",
         %{user: user} do
      conn = get(build_conn(), ~p"/")
      assert {:ok, _} = Ecto.UUID.cast(conn.assigns.user_id)
      assert get_session(conn, :user_id) == conn.assigns.user_id
      refute conn.assigns.current_user

      player_id = conn.assigns.user_id

      conn =
        build_conn()
        |> Phoenix.ConnTest.init_test_session(%{
          user_id: player_id,
          user_token: Accounts.generate_user_session_token(user)
        })
        |> get(~p"/")

      assert conn.assigns.user_id == player_id
      assert conn.assigns.current_user.id == user.id
    end

    test "dropping the session cookie still restores a player's seat in LiveView" do
      first = get(build_conn(), ~p"/play")
      player_id = first.assigns.user_id
      %{value: signed_seat} = first.resp_cookies[@player_id_cookie]

      game_name = "seat_recovery_#{System.unique_integer([:positive])}"

      players = [
        {"Guest", player_id},
        {"Bot 1", "bot_sr_1"},
        {"Bot 2", "bot_sr_2"},
        {"Bot 3", "bot_sr_3"}
      ]

      {:ok, game_pid} = GameController.start_game(game_name, players)

      on_exit(fn ->
        if Process.alive?(game_pid), do: Process.exit(game_pid, :kill)
      end)

      # Fresh conn with no session cookie, only the signed seat cookie.
      returning_conn = put_req_cookie(build_conn(), @player_id_cookie, signed_seat)

      {:ok, _lobby_view, lobby_html} = live(returning_conn, ~p"/play")
      assert lobby_html =~ "Rejoin"

      {:ok, _game_view, _game_html} = live(returning_conn, ~p"/game/#{game_name}")
    end
  end

  describe "on_mount: ensure_authenticated" do
    test "authenticates current_user based on a valid user_token", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)
      session = conn |> put_session(:user_token, user_token) |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:ensure_authenticated, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_user.id == user.id
    end

    test "redirects to login page if there isn't a valid user_token", %{conn: conn} do
      user_token = "invalid_token"
      session = conn |> put_session(:user_token, user_token) |> get_session()

      socket = %LiveView.Socket{
        endpoint: Website45sV3Web.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:ensure_authenticated, %{}, session, socket)
      assert updated_socket.assigns.current_user == nil
    end

    test "redirects to login page if there isn't a user_token", %{conn: conn} do
      session = conn |> get_session()

      socket = %LiveView.Socket{
        endpoint: Website45sV3Web.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:ensure_authenticated, %{}, session, socket)
      assert updated_socket.assigns.current_user == nil
    end
  end

  describe "on_mount: :redirect_if_user_is_authenticated" do
    test "redirects if there is an authenticated  user ", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)
      session = conn |> put_session(:user_token, user_token) |> get_session()

      assert {:halt, _updated_socket} =
               UserAuth.on_mount(
                 :redirect_if_user_is_authenticated,
                 %{},
                 session,
                 %LiveView.Socket{}
               )
    end

    test "doesn't redirect if there is no authenticated user", %{conn: conn} do
      session = conn |> get_session()

      assert {:cont, _updated_socket} =
               UserAuth.on_mount(
                 :redirect_if_user_is_authenticated,
                 %{},
                 session,
                 %LiveView.Socket{}
               )
    end
  end

  describe "redirect_if_user_is_authenticated/2" do
    test "redirects if user is authenticated", %{conn: conn, user: user} do
      conn = conn |> assign(:current_user, user) |> UserAuth.redirect_if_user_is_authenticated([])
      assert conn.halted
      assert redirected_to(conn) == ~p"/"
    end

    test "does not redirect if user is not authenticated", %{conn: conn} do
      conn = UserAuth.redirect_if_user_is_authenticated(conn, [])
      refute conn.halted
      refute conn.status
    end
  end

  describe "require_authenticated_user/2" do
    test "redirects if user is not authenticated", %{conn: conn} do
      conn = conn |> fetch_flash() |> UserAuth.require_authenticated_user([])
      assert conn.halted

      assert redirected_to(conn) == ~p"/users/log_in"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "You must log in to access this page."
    end

    test "stores the path to redirect to on GET", %{conn: conn} do
      halted_conn =
        %{conn | path_info: ["foo"], query_string: ""}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      assert get_session(halted_conn, :user_return_to) == "/foo"

      halted_conn =
        %{conn | path_info: ["foo"], query_string: "bar=baz"}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      assert get_session(halted_conn, :user_return_to) == "/foo?bar=baz"

      halted_conn =
        %{conn | path_info: ["foo"], query_string: "bar", method: "POST"}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      refute get_session(halted_conn, :user_return_to)
    end

    test "does not redirect if user is authenticated", %{conn: conn, user: user} do
      conn = conn |> assign(:current_user, user) |> UserAuth.require_authenticated_user([])
      refute conn.halted
      refute conn.status
    end
  end
end
