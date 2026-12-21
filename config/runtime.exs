import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/website_45s_v3 start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :website_45s_v3, Website45sV3Web.Endpoint, server: true
end

# Comma-separated user ids (users.id) allowed into /admin; unset means
# nobody. A value that is not an integer stops the boot rather than being
# silently ignored.
if admins = System.get_env("ADMIN_USER_IDS") do
  config :website_45s_v3,
         :admin_user_ids,
         admins
         |> String.split(",")
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == ""))
         |> Enum.map(&String.to_integer/1)
end

# The analysis board's trained weights (<variant>.bin, from the private
# Frank-45s-Opus repo). Unset means priv/analysis; a variant without a file
# plays with the site bot and shows no hints.
if dir = System.get_env("ANALYSIS_WEIGHTS_DIR") do
  config :website_45s_v3, :analysis_weights_dir, dir
end

# Which blue/green copy this is (see Website45sV3.Slot); set by the
# web_blue/web_green services in deploy/contabo/docker-compose.yml.
case System.get_env("FF_SLOT", "") do
  "" -> :ok
  slot when slot in ["blue", "green"] -> config :website_45s_v3, :slot, slot
  slot -> raise "FF_SLOT must be blue or green, got #{inspect(slot)}"
end

if System.get_env("REPLAY_RECORDING") in ["false", "0", "off"] do
  config :website_45s_v3, Website45sV3.Analytics, record_replays: false
end

# Allow an explicit non-production override while preserving dev's dummy pair.
if config_env() != :prod do
  if turnstile_secret = System.get_env("TURNSTILE_SECRET") do
    config :website_45s_v3, :turnstile_secret, turnstile_secret
  end
end

if config_env() == :prod do
  # Turnstile is off unless TURNSTILE_ENABLED=true; the rate limits in
  # config.exs apply either way. With it off, no widget is shown and nothing
  # is verified (a nil site key), so a bot wave can be met by setting the
  # flag and recreating `web`. A value that is neither on nor off stops the
  # boot rather than silently leaving the forms unprotected.
  turnstile_enabled =
    case System.get_env("TURNSTILE_ENABLED", "") |> String.trim() |> String.downcase() do
      value when value in ["true", "1", "yes", "on"] -> true
      value when value in ["", "false", "0", "no", "off"] -> false
      value -> raise "TURNSTILE_ENABLED must be true or false, got #{inspect(value)}"
    end

  if turnstile_enabled do
    turnstile_secret = String.trim(System.get_env("TURNSTILE_SECRET", ""))

    if turnstile_secret == "" do
      raise "TURNSTILE_ENABLED is set but TURNSTILE_SECRET is empty"
    end

    config :website_45s_v3, :turnstile_secret, turnstile_secret

    # The site key and secret must belong to the same Turnstile widget.
    # Setting both in `.env` lets a widget be replaced without a rebuild. A
    # blank value keeps the site key from config.exs.
    case String.trim(System.get_env("TURNSTILE_SITE_KEY", "")) do
      "" -> :ok
      site_key -> config :website_45s_v3, :turnstile_site_key, site_key
    end
  else
    config :website_45s_v3, :turnstile_site_key, nil
  end

  # The limits go by the machine: new games are refused, networks held to
  # fewer seats and recording dropped by how busy its CPU and memory are,
  # not by a count of seated people (`Website45sV3.Load`).
  #
  # MACHINE_CORES is the cores the machine really has. The Contabo box
  # shows 4 vCPUs and does the work of 2 (docs/capacity.md), which is the
  # default here; on another machine, set it to what
  # `Website45sV3.Load.measure_cores/0` returns there. Too low a figure
  # only makes the site call itself full early. LOAD_SOURCE=seats puts the
  # limits back on the seat count (`:max_seated_players`), for a copy of
  # this image run on a machine that is busy with other things.
  config :website_45s_v3, Website45sV3.Load,
    source: if(System.get_env("LOAD_SOURCE") == "seats", do: :seats, else: :machine),
    cores:
      (case Float.parse(System.get_env("MACHINE_CORES", "")) do
         {cores, _rest} when cores > 0 -> cores
         _ -> 2.0
       end)

  # Game processes are close to free (docs/capacity.md); this only bounds
  # them. Most games are one person and three bots, so it also has to be
  # above the people the machine can carry, about 900.
  config :website_45s_v3, max_concurrent_games: 2_000

  # Eight connections: SQLite lets many read while one writes, and the
  # steady writes (recording batches, site events) share one connection in
  # `Website45sV3.Analytics.Writer`. A query waits up to half a second for
  # a connection (a second once the pool has been busy for two) before it
  # is refused; the library's 50 ms refused page loads in the load test of
  # 2026-12-11 (docs/capacity.md).
  config :website_45s_v3, Website45sV3.Repo,
    database: System.fetch_env!("DATABASE_PATH"),
    pool_size: 8,
    queue_target: 500,
    queue_interval: 2000,
    cache_size: -8000,
    busy_timeout: 5000,
    synchronous: :full,
    default_transaction_mode: :immediate

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "fortyfives.net"
  port = String.to_integer(System.get_env("PORT") || "4000")

  config :website_45s_v3, Website45sV3Web.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: port
    ],
    secret_key_base: secret_key_base,
    check_origin: [
      "https://fortyfives.net",
      "https://www.fortyfives.net"
    ]

  # Bamboo + SES. AWS_* and GOOGLE_* are required and must be non-empty in
  # prod; `fetch_env!` fails fast at boot rather than at first send/login.
  config :website_45s_v3, Website45sV3.Mailer,
    adapter: Bamboo.SesAdapter,
    access_key_id: System.fetch_env!("AWS_ACCESS_KEY_ID"),
    secret_access_key: System.fetch_env!("AWS_SECRET_ACCESS_KEY"),
    region: System.get_env("AWS_SES_REGION", "us-east-1"),
    # Mail is sent while the player waits for the page to answer: two tries,
    # not ExAws's ten.
    ex_aws: [retries: [max_attempts: 2, base_backoff_in_ms: 10, max_backoff_in_ms: 1_000]]

  config :ex_aws, :hackney_opts, connect_timeout: 4_000, recv_timeout: 8_000

  # Google's token and profile answers, waited for in the sign-in request.
  config :oauth2, adapter: {Tesla.Adapter.Httpc, connect_timeout: 4_000, timeout: 8_000}

  config :ueberauth, Ueberauth.Strategy.Google.OAuth,
    client_id: System.fetch_env!("GOOGLE_CLIENT_ID"),
    client_secret: System.fetch_env!("GOOGLE_CLIENT_SECRET")
end
