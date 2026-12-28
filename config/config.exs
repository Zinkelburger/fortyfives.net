# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# `security_rate_limits` is the single source of truth for the rate limiter.
# `Website45sV3.Security.RateLimiter` carries identical compile-time defaults
# purely as a fallback when a key is absent; when changing a value here, keep
# the module's @default_* attributes equal so both agree.
config :website_45s_v3,
  ecto_repos: [Website45sV3.Repo],
  security_rate_limits: [
    login: [window_ms: 15 * 60 * 1000, max_ip: 30, max_account: 8],
    queue: [window_ms: 60 * 60 * 1000, max_ip: 120, max_create_ip: 10],
    registration: [window_ms: 60 * 60 * 1000, max_ip: 5],
    username_lookups: [window_ms: 60 * 60 * 1000, max_network: 100],
    email: [window_ms: 60 * 60 * 1000, max_ip: 20, max_address: 5],
    bots: [window_ms: 10 * 60 * 1000, max_ip: 30],
    seats: [window_ms: 10 * 60 * 1000, max_player: 100],
    site_events: [window_ms: 24 * 60 * 60 * 1000, max_network: 10_000],
    recordings: [window_ms: 24 * 60 * 60 * 1000, max_network_bytes: 30_000_000]
  ]

# Gameplay analytics retention (see Website45sV3.Analytics). Recording can
# be switched off at runtime with REPLAY_RECORDING=false.
config :website_45s_v3, Website45sV3.Analytics,
  record_replays: true,
  replay_days: 60,
  replay_max_bytes: 2_000_000_000,
  game_events_days: 365

# User ids allowed into /admin (replays, game logs). Set ADMIN_USER_IDS in
# the environment; empty means nobody. Ids, not usernames: a username can be
# changed or claimed by whoever registers it first.
config :website_45s_v3, :admin_user_ids, []

# Configures the endpoint
config :website_45s_v3, Website45sV3Web.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "fortyfives.net"],
  render_errors: [
    formats: [html: Website45sV3Web.ErrorHTML, json: Website45sV3Web.ErrorJSON],
    layout: false
  ],
  pubsub_server: Website45sV3.PubSub,
  live_view: [signing_salt: "ZuJ162sV"]

# Configures the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :website_45s_v3, Website45sV3.Mailer, adapter: Bamboo.LocalAdapter

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.28.2",
  default: [
    args:
      ~w(js/app.js js/admin.js js/recorder.js --bundle --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  default: [
    args: ~w(
      --input=css/app.css
      --output=../priv/static/assets/app.css
    ),
    cd: Path.expand("../assets", __DIR__)
  ]

# Configures Elixir's Logger
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

config :ueberauth, Ueberauth,
  providers: [
    # An address Google has not verified is ours to refuse, with its own
    # message (`Accounts.get_or_create_google_user/1`).
    google:
      {Ueberauth.Strategy.Google, [default_scope: "email profile", allow_unverified_email: true]}
  ]

# Cloudflare Turnstile. The site key is public; the secret comes from the
# TURNSTILE_SECRET environment variable (see config/runtime.exs). Dev and
# test override the site key below.
config :website_45s_v3, :turnstile_site_key, "0x4AAAAAAFXwLE0rGD_pC4pm"

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
