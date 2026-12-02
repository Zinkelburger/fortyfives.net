defmodule Website45sV3.Repo.Migrations.AddBrowserToSiteEvents do
  use Ecto.Migration

  def change do
    # The browser's family ("messenger", "safari") and the operating system
    # ("ios"), read from the user agent, which itself is still not stored
    # (see Website45sV3.Analytics.UserAgent).
    alter table(:site_events) do
      add :browser, :string
      add :os, :string
    end
  end
end
