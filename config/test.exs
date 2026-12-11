import Config

# Only in tests, remove the complexity from the password hashing algorithm
config :bcrypt_elixir, :log_rounds, 1

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :website_45s_v3, Website45sV3.Repo,
  database: Path.expand("../priv/test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool_size: 3,
  cache_size: -8000,
  busy_timeout: 5000,
  synchronous: :full,
  default_transaction_mode: :immediate,
  pool: Ecto.Adapters.SQL.Sandbox

# Analytics rows are written in the process that asks, inside the test's
# sandbox, not by the writer process later.
config :website_45s_v3, Website45sV3.Analytics.Writer, inline: true

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :website_45s_v3, Website45sV3Web.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "fDW+HKtRqa7XRlMZ40SZHdbm+B/fNLeCQtqSbtuCeez9horLpJE9Bl9hCxG82aYV",
  server: false

# In test we don't send emails.
config :website_45s_v3, Website45sV3.Mailer, adapter: Bamboo.TestAdapter

# Shrink the game's cosmetic delays so tests can drive a full game quickly.
# Idle/discard timeouts stay long so tests control every move themselves.
config :website_45s_v3, :game_timings,
  bot_move_delay: 10,
  bid_display: 0,
  trick_transition: 10,
  scoring_display: 10,
  deal_display: 0

# The analysis board's bots move at once.
config :website_45s_v3, :analysis_delays, %{move: 0, trick: 0, keep: 0}

# Disable Turnstile entirely in tests (no widget, no verification)
config :website_45s_v3, :turnstile_site_key, nil

# Keep the token sweeper from running inside a test run; its first sweep
# would happen outside the Ecto sandbox.
config :website_45s_v3, Website45sV3.Accounts.TokenSweeper, initial_delay_ms: :timer.hours(1)
config :website_45s_v3, Website45sV3.Analytics.Pruner, initial_delay_ms: :timer.hours(1)

# A page's leave is written when its LiveView is gone, which for most tests
# is after the test is over: page_leaves_test.exs turns it on for itself.
config :website_45s_v3, Website45sV3Web.PageLeaves, enabled: false

# Tests that need an admin set the list themselves.
config :website_45s_v3, :admin_user_ids, []

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Tests tap Pause and Resume back to back (game_live_test.exs).
config :website_45s_v3, :pause_double_tap_ms, 0

# The suite adds far more bots from loopback than one visitor could; the
# per-network bot budget has its own tests in rate_limiter_test.exs.
# The same for site events: every LiveView test is one loopback network. The
# per-network budgets have their own tests.
config :website_45s_v3, :security_rate_limits,
  bots: [max_ip: 100_000],
  site_events: [max_network: 1_000_000]
