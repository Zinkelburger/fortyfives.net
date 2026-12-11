defmodule Website45sV3Web.UserConfirmationLiveTest do
  use Website45sV3Web.ConnCase

  import Phoenix.LiveViewTest
  import Website45sV3.AccountsFixtures

  alias Website45sV3.Accounts
  alias Website45sV3.Accounts.UserToken
  alias Website45sV3.Repo

  @dead_link "User confirmation link is invalid or it has expired"

  setup do
    user = user_fixture()

    token =
      extract_user_token(fn url ->
        Accounts.deliver_user_confirmation_instructions(user, url)
      end)

    %{user: user, token: token}
  end

  describe "Confirm user" do
    test "a link that can confirm shows the button", %{conn: conn, token: token} do
      {:ok, _lv, html} = live(conn, ~p"/users/confirm/#{token}")
      assert html =~ "Confirm Email"
      assert html =~ "Confirm my email"
    end

    test "opening the link confirms nothing until the button is pressed",
         %{conn: conn, user: user, token: token} do
      {:ok, _lv, _html} = live(conn, ~p"/users/confirm/#{token}")
      refute Accounts.get_user!(user.id).confirmed_at
    end

    test "confirms the account without signing in", %{conn: conn, user: user, token: token} do
      {:ok, lv, _html} = live(conn, ~p"/users/confirm/#{token}")

      {:ok, conn} =
        lv
        |> form("#confirmation_form")
        |> render_submit()
        |> follow_redirect(conn, "/")

      refute Phoenix.Flash.get(conn.assigns.flash, :info)
      refute Phoenix.Flash.get(conn.assigns.flash, :error)
      assert Accounts.get_user!(user.id).confirmed_at
      refute get_session(conn, :user_token)
    end

    test "a used link goes straight to the site, signed in or not",
         %{conn: conn, user: user, token: token} do
      {:ok, _user} = Accounts.confirm_user(token)

      for conn <- [conn, log_in_user(build_conn(), user)] do
        assert {:error, {:redirect, %{to: "/"} = redirect}} =
                 live(conn, ~p"/users/confirm/#{token}")

        assert redirect[:flash] in [nil, %{}]
      end
    end

    test "a used link still goes to the site after its validity has passed",
         %{conn: conn, token: token} do
      {:ok, _user} = Accounts.confirm_user(token)
      Repo.update_all(UserToken, set: [inserted_at: ~N[2020-01-01 00:00:00]])
      Accounts.purge_expired_tokens()

      assert {:error, {:redirect, %{to: "/"} = redirect}} =
               live(conn, ~p"/users/confirm/#{token}")

      assert redirect[:flash] in [nil, %{}]
    end

    test "an unknown link is an error for a visitor", %{conn: conn, user: user} do
      {:ok, conn} =
        conn
        |> live(~p"/users/confirm/invalid-token")
        |> follow_redirect(conn, ~p"/")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ @dead_link
      refute Accounts.get_user!(user.id).confirmed_at
    end

    test "an expired link sends its signed-in, unconfirmed owner to Settings",
         %{user: user, token: token} do
      Repo.update_all(UserToken, set: [inserted_at: ~N[2020-01-01 00:00:00]])
      conn = log_in_user(build_conn(), user)

      {:ok, conn} =
        conn
        |> live(~p"/users/confirm/#{token}")
        |> follow_redirect(conn, ~p"/users/settings")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ @dead_link
      refute Accounts.get_user!(user.id).confirmed_at
    end

    test "an unknown link says nothing to someone signed in and confirmed", %{user: user} do
      {:ok, _user} = Repo.update(Accounts.User.confirm_changeset(user))

      assert {:error, {:redirect, %{to: "/"} = redirect}} =
               build_conn() |> log_in_user(user) |> live(~p"/users/confirm/invalid-token")

      assert redirect[:flash] in [nil, %{}]
    end
  end
end
