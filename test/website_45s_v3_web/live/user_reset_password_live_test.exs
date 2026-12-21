defmodule Website45sV3Web.UserResetPasswordLiveTest do
  use Website45sV3Web.ConnCase

  import Phoenix.LiveViewTest
  import Website45sV3.AccountsFixtures

  alias Website45sV3.Accounts

  setup do
    user = user_fixture()

    token =
      extract_user_token(fn url ->
        Accounts.deliver_user_reset_password_instructions(user, url)
      end)

    %{token: token, user: user}
  end

  describe "Reset password page" do
    test "renders reset password with valid token", %{conn: conn, token: token} do
      {:ok, _lv, html} = live(conn, ~p"/users/reset_password/#{token}")

      assert html =~ "Reset Password"
    end

    # The token would go on as the Referer of everything the page loads.
    test "sends no Referer from the page; the form without a token still does", %{
      conn: conn,
      token: token
    } do
      conn = get(conn, ~p"/users/reset_password/#{token}")
      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

      conn = get(build_conn(), ~p"/users/reset_password")
      refute get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    end

    test "does not render reset password with invalid token", %{conn: conn} do
      {:error, {:redirect, to}} = live(conn, ~p"/users/reset_password/invalid")

      assert to == %{
               flash: %{"error" => "Reset password link is invalid or it has expired."},
               to: ~p"/"
             }
    end

    test "renders errors for invalid data", %{conn: conn, token: token} do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      result =
        lv
        |> element("#reset_password_form")
        |> render_change(user: %{"password" => "short", "password_confirmation" => "different"})

      assert result =~ "should be at least 8 character"
      assert result =~ "Does not match password"
    end
  end

  describe "Reset Password" do
    test "resets password once", %{conn: conn, token: token, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      {:ok, conn} =
        lv
        |> form("#reset_password_form",
          user: %{
            "password" => "new valid password",
            "password_confirmation" => "new valid password"
          }
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log_in")

      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Password reset successfully"
      assert Accounts.get_user_by_email_and_password(user.email, "new valid password")
    end

    # Settings asks for the password they have forgotten.
    test "works in a signed-in browser, which it signs out", %{
      conn: conn,
      token: token,
      user: user
    } do
      conn = log_in_user(conn, user)
      session = get_session(conn, :user_token)
      Website45sV3Web.Endpoint.subscribe(Accounts.live_socket_id(session))
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      {:ok, conn} =
        lv
        |> form("#reset_password_form",
          user: %{
            "password" => "new valid password",
            "password_confirmation" => "new valid password"
          }
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log_in")

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Password reset successfully"
      refute Accounts.get_user_by_session_token(session)
      # Closing this page's own socket would lose the redirect.
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "refuses a token that expired after the page was opened",
         %{conn: conn, token: token, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      # The page is open; the token goes stale underneath it.
      {1, nil} =
        Website45sV3.Repo.update_all(Website45sV3.Accounts.UserToken,
          set: [inserted_at: ~N[2020-01-01 00:00:00]]
        )

      {:ok, conn} =
        lv
        |> form("#reset_password_form",
          user: %{
            "password" => "new valid password",
            "password_confirmation" => "new valid password"
          }
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
               "Reset password link is invalid or it has expired"

      refute Accounts.get_user_by_email_and_password(user.email, "new valid password")
    end

    test "refuses a token invalidated by a completed reset elsewhere",
         %{conn: conn, token: token, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      # Resetting the password (from another tab, say) deletes every token.
      {:ok, _} = Accounts.reset_user_password(user, %{password: "changed elsewhere"})

      {:ok, conn} =
        lv
        |> form("#reset_password_form",
          user: %{"password" => "attacker choice", "password_confirmation" => "attacker choice"}
        )
        |> render_submit()
        |> follow_redirect(conn, ~p"/")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "invalid or it has expired"
      assert Accounts.get_user_by_email_and_password(user.email, "changed elsewhere")
    end

    test "does not reset password on invalid data", %{conn: conn, token: token} do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      result =
        lv
        |> form("#reset_password_form",
          user: %{
            "password" => "short",
            "password_confirmation" => "does not match"
          }
        )
        |> render_submit()

      assert result =~ "Reset Password"
      assert result =~ "should be at least 8 character(s)"
      assert result =~ "Does not match password"
    end
  end

  describe "Reset password navigation" do
    test "redirects to login page when the Log in button is clicked", %{conn: conn, token: token} do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      {:ok, conn} =
        lv
        |> element("main a", "Log in")
        |> render_click()
        |> follow_redirect(conn, ~p"/users/log_in")

      assert conn.resp_body =~ "Log in"
    end

    test "redirects to password reset page when the Register button is clicked", %{
      conn: conn,
      token: token
    } do
      {:ok, lv, _html} = live(conn, ~p"/users/reset_password/#{token}")

      {:ok, conn} =
        lv
        |> element("main a", "Register")
        |> render_click()
        |> follow_redirect(conn, ~p"/users/register")

      assert conn.resp_body =~ "Register"
    end
  end
end
