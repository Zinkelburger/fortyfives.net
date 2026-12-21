defmodule Website45sV3.MixProject do
  use Mix.Project

  # Keep in sync with the newest release tag. Tags are
  # `v<MAJOR>.<MINOR>.<PATCH>.<BUILD>` (currently v2.0.1.9) but Mix requires
  # strict semver, so only the first three components are recorded here; the
  # Docker image tag (github.ref_name) carries the full four-part tag.
  @version "2.0.1"

  def project do
    [
      app: :website_45s_v3,
      version: @version,
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      listeners: [Phoenix.CodeReloader],
      aliases: aliases(),
      deps: deps(),
      # Realistic floor for `mix test --cover`; raise as coverage grows.
      test_coverage: [summary: [threshold: 60]]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Website45sV3.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:bcrypt_elixir, "~> 4.0"},
      {:phoenix, "~> 1.8.15"},
      {:phoenix_ecto, "~> 4.7.0"},
      # ecto_sql 3.15 goes in together with ecto 3.15 and ecto_sqlite3 0.27:
      # with 0.26 it breaks every page of someone signed in.
      {:ecto_sql, "~> 3.14.0"},
      {:ecto_sqlite3, "~> 0.26.0"},
      # Only the one-off PostgreSQL importer needs this driver.
      {:postgrex, "~> 0.23.0", only: :dev, runtime: false},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_reload, "~> 1.5", only: :dev},
      {:phoenix_live_view, "~> 1.2"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.9"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5", runtime: Mix.env() == :dev},
      {:bamboo, "~> 2.3"},
      {:bamboo_ses, "~> 0.5.0"},
      # ueberauth_google 0.12.1 still declares ~> 0.10.0; 0.11 signs the OAuth
      # state cookie (CSRF hardening) and the strategy works unchanged.
      {:ueberauth, "~> 0.11", override: true},
      {:ueberauth_google, "~> 0.11"},
      {:finch, "~> 0.24"},
      {:telemetry_metrics, "~> 1.2"},
      {:telemetry_poller, "~> 1.3"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.4"},
      {:bandit, "~> 1.14"},
      {:sobelow, "~> 0.18", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["tailwind default", "esbuild default"],
      "assets.deploy": ["tailwind default --minify", "esbuild default --minify", "phx.digest"]
    ]
  end
end
