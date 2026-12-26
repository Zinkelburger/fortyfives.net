defmodule Website45sV3.Repo.Migrations.AddVariant do
  use Ecto.Migration

  def change do
    # The game a private table plays (Website45sV3.Game.Variant): the one a
    # closed table opens with again, and the one each saved game was. Null is
    # four players in two teams, the only game before this.
    alter table(:table_codes) do
      add :variant, :string
    end

    alter table(:game_logs) do
      add :variant, :string
    end
  end
end
