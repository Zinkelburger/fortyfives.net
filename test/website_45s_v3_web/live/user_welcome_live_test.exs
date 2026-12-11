defmodule Website45sV3Web.UserWelcomeLiveTest do
  use Website45sV3Web.ConnCase

  alias Website45sV3.Accounts
  alias Website45sV3.Security.RateLimiter
  import Phoenix.LiveViewTest
  import Website45sV3.AccountsFixtures

  setup %{conn: conn} do
    RateLimiter.reset()
    {:ok, user} = Accounts.get_or_create_google_user(google_auth())
    %{conn: log_in_user(conn, user), user: user}
  end

  describe "lobby pages" do
    test "send a Google sign-up on a generated name to pick one", %{conn: conn, user: user} do
      assert user.username_pending
      assert "player_" <> _ = user.username

      for path <- [~p"/", ~p"/rules"] do
        assert {:error, {:redirect, %{to: to}}} = live(conn, path)
        assert to == ~p"/users/welcome?#{[return_to: path]}"
      end
    end

    test "leave everyone else alone", %{conn: conn} do
      conn = log_in_user(conn, user_fixture())
      assert {:ok, _lv, _html} = live(conn, ~p"/rules")
    end

    test "stop sending them once they keep the generated name", %{conn: conn, user: user} do
      {:ok, _user} = Accounts.keep_username(user)
      assert {:ok, _lv, _html} = live(conn, ~p"/rules")
    end
  end

  describe "welcome page" do
    test "starts empty and offers to keep the generated name", %{conn: conn, user: user} do
      {:ok, lv, html} = live(conn, ~p"/users/welcome?return_to=/play")

      assert html =~ "Pick the name other players see at the table."
      assert html =~ "Save and play"
      assert html =~ "Keep #{user.username}"
      assert lv |> element("#user_username") |> render() =~ ~s(value="")
    end

    test "saves a chosen name and returns to the lobby page", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/welcome?return_to=/rules")
      name = "Chosen_#{System.unique_integer([:positive])}"

      assert {:ok, conn} =
               lv
               |> form("#welcome_form", %{"user" => %{"username" => name}})
               |> render_submit()
               |> follow_redirect(conn, "/rules")

      assert html_response(conn, 200)
      user = Accounts.get_user!(user.id)
      assert user.username == name
      refute user.username_pending
    end

    test "keeps the generated name", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/welcome?return_to=/rules")

      assert {:error, {:redirect, %{to: "/rules"}}} =
               lv |> element("#keep_username") |> render_click()

      kept = Accounts.get_user!(user.id)
      assert kept.username == user.username
      refute kept.username_pending
    end

    test "treats submitting the generated name as keeping it", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/welcome")

      assert {:error, {:redirect, %{to: "/"}}} =
               lv
               |> form("#welcome_form", %{"user" => %{"username" => user.username}})
               |> render_submit()

      refute Accounts.get_user!(user.id).username_pending
    end

    test "says a name is taken while it is typed", %{conn: conn} do
      other = user_fixture()
      {:ok, lv, _html} = live(conn, ~p"/users/welcome")

      assert lv
             |> form("#welcome_form", %{"user" => %{"username" => other.username}})
             |> render_change() =~ "has already been taken"
    end

    test "a taken name does not spend the rename budget", %{conn: conn, user: user} do
      previous = Application.get_env(:website_45s_v3, :security_rate_limits)
      Application.put_env(:website_45s_v3, :security_rate_limits, username: [max_account: 1])
      on_exit(fn -> Application.put_env(:website_45s_v3, :security_rate_limits, previous) end)

      other = user_fixture()
      {:ok, lv, _html} = live(conn, ~p"/users/welcome")
      submit = fn name -> form(lv, "#welcome_form", %{"user" => %{"username" => name}}) end

      assert render_submit(submit.(other.username)) =~ "has already been taken"
      assert render_submit(submit.(other.username)) =~ "has already been taken"

      new_name = unique_username()
      render_submit(submit.(new_name))
      assert Accounts.get_user!(user.id).username == new_name
    end

    test "refuses a name that is taken or banned", %{conn: conn, user: user} do
      other = user_fixture()
      {:ok, lv, _html} = live(conn, ~p"/users/welcome")

      for {name, error} <- [
            {other.username, "has already been taken"},
            {"admin", "Contains a banned word"}
          ] do
        result =
          lv
          |> form("#welcome_form", %{"user" => %{"username" => name}})
          |> render_submit()

        assert result =~ error
      end

      assert Accounts.get_user!(user.id).username_pending
    end

    test "only returns to lobby pages", %{conn: conn} do
      private = "/play/private/#{Ecto.UUID.generate()}"
      {:ok, _lv, html} = live(conn, ~p"/users/welcome?#{[return_to: private]}")
      assert html =~ "Save and play"

      for unsafe <- ["//evil.example", "https://evil.example/", "/admin", "/play/private/../x"] do
        # Keeping the name ends the offer, so each case needs a fresh sign-up.
        {:ok, user} = Accounts.get_or_create_google_user(google_auth())
        conn = log_in_user(build_conn(), user)
        {:ok, lv, _html} = live(conn, ~p"/users/welcome?#{[return_to: unsafe]}")

        assert {:error, {:redirect, %{to: "/"}}} =
                 lv |> element("#keep_username") |> render_click()
      end
    end

    test "sends anyone not being offered a name straight on", %{conn: conn} do
      conn = log_in_user(conn, user_fixture())

      assert {:error, {:redirect, %{to: "/play"}}} =
               live(conn, ~p"/users/welcome?return_to=/play")
    end

    test "requires signing in", %{conn: _conn} do
      assert {:error, {:redirect, %{to: "/users/log_in"}}} =
               live(build_conn(), ~p"/users/welcome")
    end
  end

  describe "settings" do
    test "changing the username there also stops the offer", %{user: user} do
      {:ok, renamed} = Accounts.update_user_username(user, %{"username" => "Renamed_#{user.id}"})
      refute renamed.username_pending
    end
  end
end
