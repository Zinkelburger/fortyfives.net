defmodule Website45sV3Web.AccountDeletionTest do
  use Website45sV3Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Website45sV3.AccountsFixtures

  alias Website45sV3.Accounts
  alias Website45sV3.Accounts.User
  alias Website45sV3.Accounts.UserToken
  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Game.GameEvents
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Repo

  defp game_log(names) do
    document = %{
      "v" => 1,
      "players" => Enum.with_index(names, &%{"seat" => &2, "id" => "p#{&2}", "name" => &1})
    }

    Repo.insert!(%GameLog{
      player_usernames: names,
      game_name: "del_#{System.unique_integer([:positive])}",
      events: :zlib.gzip(Jason.encode!(document))
    })
  end

  defp replay(name) do
    Repo.insert!(%Replay{
      game_name: "del_game",
      player_id: Ecto.UUID.generate(),
      display_name: name
    })
  end

  defp player_names(%GameLog{events: events}) do
    {:ok, %{"players" => players}} = GameEvents.decode(events)
    Enum.map(players, & &1["name"])
  end

  describe "Accounts.delete_user/1" do
    test "removes the account, its tokens and replays, and its name in past games" do
      user = user_fixture()
      Accounts.generate_user_session_token(user)
      shared = game_log([user.username, "Bot1", "Ann", "Bot3"])
      other = game_log(["Ann", "Ben", "Bot2", "Bot3"])
      mine = replay(user.username)
      theirs = replay("Ann")

      assert {:ok, _} = Accounts.delete_user(user)

      refute Repo.get(User, user.id)
      assert Repo.all(from(t in UserToken, where: t.user_id == ^user.id)) == []

      shared = Repo.get!(GameLog, shared.id)
      assert shared.player_usernames == ["Deleted player", "Bot1", "Ann", "Bot3"]
      assert player_names(shared) == ["Deleted player", "Bot1", "Ann", "Bot3"]

      assert Repo.get!(GameLog, other.id).player_usernames == ["Ann", "Ben", "Bot2", "Bot3"]
      refute Repo.get(Replay, mine.id)
      assert Repo.get(Replay, theirs.id)
    end

    test "games and replays from before the account was made are left alone" do
      user = user_fixture(%{username: "Sam"})
      before = NaiveDateTime.add(user.inserted_at, -3600)
      old = game_log(["Sam", "Bot1", "Bot2", "Bot3"])
      Repo.update_all(from(g in GameLog, where: g.id == ^old.id), set: [inserted_at: before])
      old_replay = replay("Sam")

      Repo.update_all(from(r in Replay, where: r.id == ^old_replay.id),
        set: [inserted_at: before]
      )

      assert {:ok, _} = Accounts.delete_user(user)
      assert Repo.get!(GameLog, old.id).player_usernames == ["Sam", "Bot1", "Bot2", "Bot3"]
      assert Repo.get(Replay, old_replay.id)
    end

    test "a name that only contains the username is left alone" do
      user = user_fixture(%{username: "Mary"})
      log = game_log(["Mary2", "Bot1", "Bot2", "Bot3"])

      assert {:ok, _} = Accounts.delete_user(user)
      assert Repo.get!(GameLog, log.id).player_usernames == ["Mary2", "Bot1", "Bot2", "Bot3"]
    end

    test "confirmation is the password, or the username for a Google account" do
      user = user_fixture()
      assert Accounts.deletion_confirmed?(user, valid_user_password())
      refute Accounts.deletion_confirmed?(user, "wrong password")
      refute Accounts.deletion_confirmed?(user, user.username)
      refute Accounts.deletion_confirmed?(user, nil)

      {:ok, google} = Accounts.get_or_create_google_user(google_auth())
      assert Accounts.deletion_confirmed?(google, google.username)
      assert Accounts.deletion_confirmed?(google, " #{google.username} ")
      refute Accounts.deletion_confirmed?(google, "someone else")
      refute Accounts.deletion_confirmed?(google, "")
    end
  end

  describe "Delete account in settings" do
    test "with the password, deletes the account and signs out", %{conn: conn} do
      user = user_fixture()
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, ~p"/users/settings")

      assert {:error, {:redirect, %{to: "/"}}} =
               view
               |> form("#delete_account_form", delete: %{confirmation: valid_user_password()})
               |> render_submit()

      refute Repo.get(User, user.id)

      conn = get(recycle(conn), ~p"/users/settings")
      assert redirected_to(conn) =~ "/users/log_in"
    end

    test "a wrong password keeps the account", %{conn: conn} do
      user = user_fixture()
      {:ok, view, _html} = conn |> log_in_user(user) |> live(~p"/users/settings")

      html =
        view
        |> form("#delete_account_form", delete: %{confirmation: "not it"})
        |> render_submit()

      assert html =~ "Wrong password."
      assert Repo.get(User, user.id)
    end

    test "a Google account confirms with its username", %{conn: conn} do
      {:ok, user} = Accounts.get_or_create_google_user(google_auth())
      {:ok, view, html} = conn |> log_in_user(user) |> live(~p"/users/settings")
      assert html =~ "Type #{user.username} to confirm"

      assert {:error, {:redirect, %{to: "/"}}} =
               view
               |> form("#delete_account_form", delete: %{confirmation: user.username})
               |> render_submit()

      refute Repo.get(User, user.id)
    end
  end
end
