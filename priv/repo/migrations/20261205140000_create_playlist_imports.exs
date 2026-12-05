defmodule Beatgrid.Repo.Migrations.CreatePlaylistImports do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def change do
    create_if_not_exists table(:playlist_imports, primary_key: false) do
      add :set_id, references(:rec_sets, type: :uuid, on_delete: :delete_all), primary_key: true
      add :source_url, :text, null: false
      add :manifest, :map, null: false
    end

    create_if_not_exists unique_index(:playlist_imports, [:source_url], concurrently: true)
  end
end
