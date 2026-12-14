defmodule Website45sV3Web.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. SQLite database tests must run
  synchronously because only one write transaction can hold the sandbox.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint Website45sV3Web.Endpoint

      use Website45sV3Web, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import Website45sV3Web.ConnCase
    end
  end

  setup tags do
    Website45sV3.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Makes the pages this `conn` opens say they are in front of their visitor,
  as a browser's does when it connects (`_vis`, seat_when_shown.mjs).

  A friend table seats on arrival only a page that says so
  (`QueueLive.sit_on_arrival/1`), and a test's page says nothing unless it
  is told to. Other connect params on the `conn` are kept; ones put
  afterwards replace this one.
  """
  def on_screen(conn) do
    params = conn.private[:live_view_connect_params] || %{}
    Phoenix.LiveViewTest.put_connect_params(conn, Map.put(params, "_vis", 1))
  end

  @doc """
  Setup helper that registers and logs in users.

      setup :register_and_log_in_user

  It stores an updated connection and a registered user in the
  test context.
  """
  def register_and_log_in_user(%{conn: conn}) do
    user = Website45sV3.AccountsFixtures.user_fixture()
    %{conn: log_in_user(conn, user), user: user}
  end

  @doc """
  Logs the given `user` into the `conn`.

  It returns an updated `conn`.
  """
  def log_in_user(conn, user) do
    token = Website45sV3.Accounts.generate_user_session_token(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(:user_token, token)
  end
end
