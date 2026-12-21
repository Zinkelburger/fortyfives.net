defmodule Website45sV3Web.UserLoginLiveTest do
  use Website45sV3Web.ConnCase

  import Phoenix.LiveViewTest
  import Website45sV3.AccountsFixtures

  describe "Log in page" do
    test "renders log in page", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/users/log_in")

      assert html =~ "Log in"
      assert html =~ "Register"
      assert html =~ "Forgot your password?"
    end

    test "Keep me logged in starts ticked", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log_in")

      assert has_element?(lv, ~s(input[type=checkbox][name="user[remember_me]"][checked]))
      assert has_element?(lv, ~s(input[name="user[username_or_email]"][autocomplete=username]))
    end

    test "?username= fills the name in", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log_in?username=Grandpa&return_to=/play")

      assert has_element?(lv, ~s(input[name="user[username_or_email]"][value=Grandpa]))
    end

    test "redirects if already logged in", %{conn: conn} do
      result =
        conn
        |> log_in_user(user_fixture())
        |> live(~p"/users/log_in")
        |> follow_redirect(conn, "/")

      assert {:ok, _conn} = result
    end

    test "tracks nothing live: no phx-change on the inputs, and the toggle is client-side",
         %{conn: conn} do
      {:ok, lv, html} = live(conn, ~p"/users/log_in")

      refute html =~ ~s(phx-change=)
      assert has_element?(lv, ~s(#user_password[type="password"]))
      assert has_element?(lv, ~s(#user_password-container[phx-update="ignore"]))
      # The eye button carries a JS command, not a server event name.
      assert has_element?(lv, ~s(#user_password-container button[phx-click^="[["]))
    end

    test "prefills the identifier a failed attempt was made with", %{conn: conn} do
      {:ok, _lv, html} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> fetch_flash()
        |> Phoenix.Controller.put_flash(:username_or_email, "someone")
        |> live(~p"/users/log_in")

      assert html =~ ~s(value="someone")
    end

    test "shows a refused sign-in in the form, not as a notice", %{conn: conn} do
      {:ok, lv, _html} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> fetch_flash()
        |> Phoenix.Controller.put_flash(:login_error, "Invalid username or password")
        |> live(~p"/users/log_in")

      assert lv |> element("#login-error") |> render() =~ "Invalid username or password"
      refute has_element?(lv, "#flash-error")
    end

    test "any other error stays a notice", %{conn: conn} do
      {:ok, lv, _html} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> fetch_flash()
        |> Phoenix.Controller.put_flash(:error, "You must log in to access this page.")
        |> live(~p"/users/log_in")

      refute has_element?(lv, "#login-error")
      assert has_element?(lv, "#flash-error", "You must log in")
    end
  end

  describe "user login" do
    test "redirects if user login with valid credentials", %{conn: conn} do
      password = "123456789abcd"
      user = user_fixture(%{password: password})

      {:ok, lv, _html} = live(conn, ~p"/users/log_in")

      form =
        form(lv, "#login_form",
          user: %{username_or_email: user.email, password: password, remember_me: true}
        )

      conn = submit_form(form, conn)

      assert redirected_to(conn) == ~p"/"
    end

    test "redirects to login page with a flash error if there are no valid credentials", %{
      conn: conn
    } do
      {:ok, lv, _html} = live(conn, ~p"/users/log_in")

      form =
        form(lv, "#login_form",
          user: %{username_or_email: "test@email.com", password: "123456", remember_me: true}
        )

      conn = submit_form(form, conn)

      assert Phoenix.Flash.get(conn.assigns.flash, :login_error) == "Invalid email or password"

      assert redirected_to(conn) == "/users/log_in"
    end
  end

  describe "login navigation" do
    test "redirects to registration page when the Register button is clicked", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log_in")

      {:ok, _login_live, login_html} =
        lv
        |> element(~s|header a[href="/users/register"]|)
        |> render_click()
        |> follow_redirect(conn, ~p"/users/register")

      assert login_html =~ "Register"
    end

    test "redirects to forgot password page when the Forgot Password button is clicked", %{
      conn: conn
    } do
      {:ok, lv, _html} = live(conn, ~p"/users/log_in")

      {:ok, conn} =
        lv
        |> element("main a", "Forgot your password?")
        |> render_click()
        |> follow_redirect(conn, ~p"/users/reset_password")

      assert conn.resp_body =~ "Forgot your password?"
    end
  end
end
