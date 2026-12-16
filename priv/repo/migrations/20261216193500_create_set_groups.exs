defmodule Beatgrid.Repo.Migrations.CreateSetGroups do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists table(:set_groups, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :string, null: false
      add :blocks, {:array, :map}, null: false, default: []
      add :styles, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists table(:group_sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :group_id, references(:set_groups, type: :uuid, on_delete: :nilify_all)
      add :name, :string, null: false
      add :slots, {:array, :map}, null: false
      add :fx_profile, :string
      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists index(:group_sessions, [:group_id], concurrently: true)
  end
end
