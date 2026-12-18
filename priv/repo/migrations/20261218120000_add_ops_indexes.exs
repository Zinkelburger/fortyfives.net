defmodule Website45sV3.Repo.Migrations.AddOpsIndexes do
  use Ecto.Migration

  def change do
    # Indexes only, for the questions asked of live play
    # (Website45sV3.Analytics.Ops, Health): events of one kind in a period,
    # a player's events, a friend table's games, the games of one queue.
    # `if_not_exists` so the slot that runs it second, or a rerun, changes
    # nothing; the other slot's code never notices an index.
    create_if_not_exists index(:site_events, [:name, :inserted_at])
    create_if_not_exists index(:site_events, [:player_id])
    create_if_not_exists index(:game_logs, [:lobby])
    create_if_not_exists index(:game_logs, [:queue, :inserted_at])
  end
end
