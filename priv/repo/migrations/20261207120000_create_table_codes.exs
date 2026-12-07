defmodule Website45sV3.Repo.Migrations.CreateTableCodes do
  use Ecto.Migration

  def change do
    # The codes of private tables, kept after a table closes so its link
    # opens it again (see Website45sV3.Game.TableCodes).
    create table(:table_codes, primary_key: false) do
      add :code, :string, primary_key: true
      add :last_used_at, :utc_datetime, null: false
    end

    create index(:table_codes, [:last_used_at])
  end
end
