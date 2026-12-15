defmodule Website45sV3.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Start the Registry
      {Registry, keys: :unique, name: Website45sV3.Registry},
      # The tables waiting with nobody at them, by queue: "public" or
      # "private" (`GameController`, "Empty tables").
      {Registry, keys: :duplicate, name: Website45sV3.WaitingTables},
      # Start the Telemetry supervisor
      Website45sV3Web.Telemetry,
      # Start the Ecto repository
      Website45sV3.Repo,
      # Sweeps expired session/email tokens so the users_tokens table stays bounded
      {Website45sV3.Accounts.TokenSweeper,
       Application.get_env(:website_45s_v3, Website45sV3.Accounts.TokenSweeper, [])},
      # Deletes old session replays and game event logs (see Website45sV3.Analytics)
      {Website45sV3.Analytics.Pruner,
       Application.get_env(:website_45s_v3, Website45sV3.Analytics.Pruner, [])},
      # Writes recording batches and site events in groups, on one connection
      Website45sV3.Analytics.Writer,
      # Start the PubSub system
      {Phoenix.PubSub, name: Website45sV3.PubSub},
      Website45sV3Web.Presence,
      # Start Finch
      {Finch, name: Website45sV3.Finch},
      Website45sV3.Security.RateLimiter,
      # Records when a visitor's page closes (site analytics)
      Website45sV3Web.PageLeaves,
      Website45sV3.Turnstile.Outcomes,
      Website45sV3.AuthHealth,
      # Game processes must be up before the Endpoint accepts requests: the
      # lobby and game LiveViews call into them on mount.
      Website45sV3.Game.ActiveGames,
      # Reads how full the machine is; the limits below go by it
      Website45sV3.Load,
      # Seats held per network, limited by how full the server is
      Website45sV3.Game.NetworkSeats,
      Website45sV3.Game.GameSupervisor,
      Website45sV3.Game.QueueStarter,
      Website45sV3.Game.PrivateQueueManager,
      Website45sV3.Game.BotSupervisor,
      # Start the Endpoint (http/https)
      Website45sV3Web.Endpoint
      # Start a worker by calling: Website45sV3.Worker.start_link(arg)
      # {Website45sV3.Worker, arg}
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Website45sV3.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    Website45sV3Web.Endpoint.config_change(changed, removed)
    :ok
  end
end
