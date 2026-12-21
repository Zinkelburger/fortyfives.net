defmodule Website45sV3Web.UserSessionControllerTest do
  use Website45sV3Web.ConnCase, async: false

  import Website45sV3.AccountsFixtures
  alias Website45sV3.Security.RateLimiter

  setup do
    :ok = RateLimiter.reset()
    %{user: user_fixture()}
  end

  test "a sign-in with no form in it is refused", %{conn: conn} do
    assert conn |> post(~p"/users/log_in", %{"user" => "abc"}) |> redirected_to() ==
             ~p"/users/log_in"
  end

  describe "POST /users/log_in" do
    test "logs the user in", %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.email, "password" => valid_user_password()}
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/"

      # Now do a logged in request and assert on the menu
      conn = get(conn, ~p"/")
      response = html_response(conn, 200)
      assert response =~ ~p"/users/settings"
      assert response =~ ~p"/users/log_out"
    end

    test "a sign-in lasts 60 days, whatever an older page's box says", %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "user" => %{
            "username_or_email" => user.email,
            "password" => valid_user_password(),
            "remember_me" => "false"
          }
        })

      assert %{max_age: 5_184_000} = conn.resp_cookies["_website45s_v3_web_user_remember_me"]
      assert redirected_to(conn) == ~p"/"
    end

    test "logs the user in with return to", %{conn: conn, user: user} do
      conn =
        conn
        |> init_test_session(user_return_to: "/foo/bar")
        |> post(~p"/users/log_in", %{
          "user" => %{
            "username_or_email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert redirected_to(conn) == "/foo/bar"
      refute Phoenix.Flash.get(conn.assigns.flash, :info)
    end

    test "login following registration", %{conn: conn, user: user} do
      conn =
        conn
        |> post(~p"/users/log_in", %{
          "_action" => "registered",
          "post_auth_token" => post_auth_token(:registered, user),
          "user" => %{
            "username" => user.username,
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert redirected_to(conn) == ~p"/"
      assert token = get_session(conn, :user_token)
      refute Phoenix.Flash.get(conn.assigns.flash, :info)

      # A new account stays signed in after the browser closes (session cookie gone).
      assert %{max_age: max_age} = conn.resp_cookies["_website45s_v3_web_user_remember_me"]
      assert max_age == 60 * 60 * 24 * 60

      returning =
        build_conn()
        |> put_req_cookie(
          "_website45s_v3_web_user_remember_me",
          conn.resp_cookies["_website45s_v3_web_user_remember_me"].value
        )
        |> get(~p"/")

      assert get_session(returning, :user_token) == token
      assert returning.assigns.current_user.id == user.id
    end

    test "login following password update", %{conn: conn, user: user} do
      conn =
        conn
        |> post(~p"/users/log_in", %{
          "_action" => "password_updated",
          "post_auth_token" => post_auth_token(:password_updated, user),
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert get_session(conn, :user_token)
      refute Phoenix.Flash.get(conn.assigns.flash, :info)
      assert %{max_age: 5_184_000} = conn.resp_cookies["_website45s_v3_web_user_remember_me"]
    end

    test "a password update keeps the browser's 60-day sign-in", %{conn: conn, user: user} do
      remembered =
        post(conn, ~p"/users/log_in", %{
          "user" => %{
            "username_or_email" => user.email,
            "password" => valid_user_password()
          }
        })

      %{value: old_cookie} = remembered.resp_cookies["_website45s_v3_web_user_remember_me"]

      # The change revokes every sign-in of the account, that cookie's too.
      {:ok, _} =
        Website45sV3.Accounts.update_user_password(user, valid_user_password(), %{
          "password" => "a new valid password",
          "password_confirmation" => "a new valid password"
        })

      conn =
        build_conn()
        |> put_req_cookie("_website45s_v3_web_user_remember_me", old_cookie)
        |> post(~p"/users/log_in", %{
          "_action" => "password_updated",
          "post_auth_token" => post_auth_token(:password_updated, user),
          "user" => %{"email" => user.email, "password" => "a new valid password"}
        })

      assert redirected_to(conn) == ~p"/users/settings"

      assert %{value: new_cookie, max_age: 5_184_000} =
               conn.resp_cookies["_website45s_v3_web_user_remember_me"]

      assert new_cookie != old_cookie
    end

    # The settings page was opened before the address changed in another tab.
    test "a password update signs in with an out-of-date address", %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "_action" => "password_updated",
          "post_auth_token" => post_auth_token(:password_updated, user),
          "user" => %{"email" => "old@example.com", "password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert get_session(conn, :user_token)
    end

    test "a password update's token signs in to its own account only", %{conn: conn, user: user} do
      other = user_fixture(%{password: "another valid password"})

      conn =
        post(conn, ~p"/users/log_in", %{
          "_action" => "password_updated",
          "post_auth_token" => post_auth_token(:password_updated, user),
          "user" => %{"email" => other.email, "password" => "another valid password"}
        })

      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid email or password"
    end

    for change <- [:reset, :settings] do
      test "a new password (#{change}) lifts the wrong-guess lock", %{conn: conn, user: user} do
        guess = fn password ->
          post(conn, ~p"/users/log_in", %{
            "user" => %{"username_or_email" => user.email, "password" => password}
          })
        end

        locked =
          Enum.find_value(1..50, fn _ ->
            refused = guess.("wrong password")
            Phoenix.Flash.get(refused.assigns.flash, :login_error) =~ "Too many failed attempts"
          end)

        assert locked
        new = %{password: "a new valid password", password_confirmation: "a new valid password"}

        {:ok, _} =
          case unquote(change) do
            :reset ->
              Website45sV3.Accounts.reset_user_password(user, new)

            :settings ->
              Website45sV3.Accounts.update_user_password(user, valid_user_password(), new)
          end

        assert get_session(guess.("a new valid password"), :user_token)
      end
    end

    test "redirects to login page with invalid credentials", %{conn: conn} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "user" => %{
            "username_or_email" => "invalid@email.com",
            "password" => "invalid_password"
          }
        })

      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid email or password"
      assert redirected_to(conn) == ~p"/users/log_in"
    end

    test "rejects a client-selected post-authentication bypass", %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "_action" => "registered",
          "user" => %{
            "username" => user.username,
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      refute get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) =~ "expired"
    end

    test "rate limits repeated attempts for one account", %{conn: conn, user: user} do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)

      Application.put_env(:website_45s_v3, :security_rate_limits,
        login: [window_ms: 60_000, max_ip: 100, max_account: 1],
        queue: [window_ms: 60_000, max_ip: 100, max_create_ip: 100]
      )

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous)
        RateLimiter.reset()
      end)

      params = %{
        "user" => %{"username_or_email" => user.email, "password" => "wrong password"}
      }

      _first = post(conn, ~p"/users/log_in", params)
      second = post(conn, ~p"/users/log_in", params)

      assert Phoenix.Flash.get(second.assigns.flash, :login_error) =~ "Too many failed attempts"
    end

    test "a spent account budget refuses even the real password until reset",
         %{conn: conn, user: user} do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)

      # Test controller enforcement independently of wall-clock bucket edges.
      # RateLimiterTest covers expiry; a 300ms window could roll over between
      # the two requests on CI and admit the correct password legitimately.
      Application.put_env(:website_45s_v3, :security_rate_limits,
        login: [window_ms: 60_000, max_ip: 100, max_account: 1],
        queue: [window_ms: 60_000, max_ip: 100, max_create_ip: 100]
      )

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous)
        RateLimiter.reset()
      end)

      post(conn, ~p"/users/log_in", %{
        "user" => %{"username_or_email" => user.email, "password" => "wrong password"}
      })

      assert RateLimiter.login_account_exhausted?({:user, user.id})

      # The message is enforced, not decorative: a correct password is refused
      # too while the budget is spent.
      refused =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.email, "password" => valid_user_password()}
        })

      refute get_session(refused, :user_token)
      assert redirected_to(refused) == ~p"/users/log_in"
      assert Phoenix.Flash.get(refused.assigns.flash, :login_error) =~ "Too many failed attempts"

      # ...and honoured again once the account budget is reset.
      RateLimiter.reset_login_account({:user, user.id})

      admitted =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.email, "password" => valid_user_password()}
        })

      assert get_session(admitted, :user_token)
      assert redirected_to(admitted) == ~p"/"
      refute RateLimiter.login_account_exhausted?({:user, user.id})
    end

    test "the account budget is keyed on the account, whichever identifier is used",
         %{conn: conn, user: user} do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)

      Application.put_env(:website_45s_v3, :security_rate_limits,
        login: [window_ms: 60_000, max_ip: 100, max_account: 1],
        queue: [window_ms: 60_000, max_ip: 100, max_create_ip: 100]
      )

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous)
        RateLimiter.reset()
      end)

      post(conn, ~p"/users/log_in", %{
        "user" => %{"username_or_email" => user.email, "password" => "wrong password"}
      })

      by_username =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.username, "password" => valid_user_password()}
        })

      refute get_session(by_username, :user_token)

      assert Phoenix.Flash.get(by_username.assigns.flash, :login_error) =~
               "Too many failed attempts"
    end

    test "refuses every attempt once the network budget is spent", %{conn: conn, user: user} do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)

      Application.put_env(:website_45s_v3, :security_rate_limits,
        login: [window_ms: 60_000, max_ip: 2, max_account: 100],
        queue: [window_ms: 60_000, max_ip: 100, max_create_ip: 100]
      )

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous)
        RateLimiter.reset()
      end)

      wrong = %{"user" => %{"username_or_email" => user.email, "password" => "wrong password"}}

      right = %{
        "user" => %{"username_or_email" => user.email, "password" => valid_user_password()}
      }

      post(conn, ~p"/users/log_in", wrong)
      post(conn, ~p"/users/log_in", wrong)

      refused = post(conn, ~p"/users/log_in", right)
      refute get_session(refused, :user_token)
      assert Phoenix.Flash.get(refused.assigns.flash, :login_error) =~ "Too many login attempts"
      assert redirected_to(refused) == ~p"/users/log_in"

      # Another network is unaffected.
      other = %{conn | remote_ip: {203, 0, 113, 77}}
      admitted = post(other, ~p"/users/log_in", right)
      assert get_session(admitted, :user_token)
    end

    test "fails closed when the client IP cannot be determined", %{conn: conn, user: user} do
      # The test adapter substitutes loopback for a nil peer, so the action is
      # invoked directly with the conn a peer-less transport would produce.
      refused =
        conn
        |> init_test_session(%{})
        |> fetch_flash()
        |> Map.put(:remote_ip, nil)
        |> Website45sV3Web.UserSessionController.create(%{
          "user" => %{"username_or_email" => user.email, "password" => valid_user_password()}
        })

      refute get_session(refused, :user_token)
      assert redirected_to(refused) == ~p"/users/log_in"
      assert Phoenix.Flash.get(refused.assigns.flash, :login_error) =~ "Too many login attempts"
    end

    test "a failed challenge does not consume another account's failure budget", %{
      conn: conn,
      user: user
    } do
      previous_limits = Application.get_env(:website_45s_v3, :security_rate_limits)
      previous_site_key = Application.get_env(:website_45s_v3, :turnstile_site_key)
      previous_secret = Application.get_env(:website_45s_v3, :turnstile_secret)

      Application.put_env(:website_45s_v3, :security_rate_limits,
        login: [window_ms: 60_000, max_ip: 100, max_account: 1],
        queue: [window_ms: 60_000, max_ip: 100, max_create_ip: 100]
      )

      Application.put_env(:website_45s_v3, :turnstile_site_key, "configured")
      Application.delete_env(:website_45s_v3, :turnstile_secret)

      on_exit(fn ->
        Application.put_env(:website_45s_v3, :security_rate_limits, previous_limits)
        Application.put_env(:website_45s_v3, :turnstile_site_key, previous_site_key)
        Application.put_env(:website_45s_v3, :turnstile_secret, previous_secret)
        RateLimiter.reset()
      end)

      params = %{
        "user" => %{
          "username_or_email" => user.email,
          "password" => valid_user_password()
        }
      }

      first = post(conn, ~p"/users/log_in", params)
      second = post(conn, ~p"/users/log_in", params)

      assert Phoenix.Flash.get(first.assigns.flash, :login_error) =~ "verification challenge"
      assert Phoenix.Flash.get(second.assigns.flash, :login_error) =~ "verification challenge"

      Application.put_env(:website_45s_v3, :turnstile_site_key, nil)
      successful = post(conn, ~p"/users/log_in", params)

      assert get_session(successful, :user_token)
      assert redirected_to(successful) == ~p"/"
    end
  end

  describe "POST /users/log_in with malformed or odd input" do
    test "a list where a string is expected is an ordinary failure, not a crash",
         %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username_or_email" => ["a", "b"], "password" => "whatever"}
        })

      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid username or password"

      conn =
        post(build_conn(), ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.email, "password" => ["x"]}
        })

      refute get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid email or password"
    end

    test "no credentials at all is an ordinary failure", %{conn: conn} do
      conn = post(conn, ~p"/users/log_in", %{"user" => %{}})
      assert redirected_to(conn) == ~p"/users/log_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid username or password"

      conn = post(build_conn(), ~p"/users/log_in", %{})
      assert redirected_to(conn) == ~p"/users/log_in"
    end

    test "the wrong-credentials message names what the visitor typed", %{conn: conn, user: user} do
      by_username =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.username, "password" => "wrong"}
        })

      assert Phoenix.Flash.get(by_username.assigns.flash, :login_error) ==
               "Invalid username or password"

      assert Phoenix.Flash.get(by_username.assigns.flash, :username_or_email) ==
               user.username

      by_email =
        post(build_conn(), ~p"/users/log_in", %{
          "user" => %{"username_or_email" => user.email, "password" => "wrong"}
        })

      assert Phoenix.Flash.get(by_email.assigns.flash, :login_error) ==
               "Invalid email or password"
    end

    test "a failed post-registration sign-in says so instead of blaming registration",
         %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "_action" => "registered",
          "post_auth_token" => post_auth_token(:registered, user),
          "user" => %{"username" => user.username, "email" => user.email, "password" => "wrong"}
        })

      refute get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/log_in"

      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) =~
               "could not sign you in automatically"
    end

    test "a username/password login without a post-auth token is a normal login",
         %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log_in", %{
          "user" => %{"username" => user.username, "password" => "wrong"}
        })

      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid username or password"
    end

    test "a registration whose confirmation email failed still signs in, with a warning",
         %{conn: conn, user: user} do
      token =
        Phoenix.Token.sign(Website45sV3Web.Endpoint, "post-auth", {
          :registered,
          user.id,
          :confirmation_email_failed
        })

      conn =
        post(conn, ~p"/users/log_in", %{
          "_action" => "registered",
          "post_auth_token" => token,
          "user" => %{
            "username" => user.username,
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/"

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~
               "could not send your confirmation email"

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "/users/confirm"
    end
  end

  describe "DELETE /users/log_out" do
    test "logs the user out", %{conn: conn, user: user} do
      conn = conn |> log_in_user(user) |> delete(~p"/users/log_out")
      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      refute Phoenix.Flash.get(conn.assigns.flash, :info)
    end

    test "succeeds even if the user is not logged in", %{conn: conn} do
      conn = delete(conn, ~p"/users/log_out")
      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      refute Phoenix.Flash.get(conn.assigns.flash, :info)
    end
  end

  defp post_auth_token(purpose, user) do
    Phoenix.Token.sign(Website45sV3Web.Endpoint, "post-auth", {purpose, user.id})
  end
end
