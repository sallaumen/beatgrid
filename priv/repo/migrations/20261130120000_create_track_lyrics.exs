defmodule Beatgrid.Repo.Migrations.CreateTrackLyrics do
  use Ecto.Migration

  def change do
    create_if_not_exists table(:track_lyrics, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :track_id, references(:tracks, type: :uuid, on_delete: :delete_all), null: false
      add :sha256, :string, null: false
      add :file, :map, null: false
      add :lines, {:array, :map}, null: false, default: []
      timestamps(type: :utc_datetime)
    end

    create_if_not_exists unique_index(:track_lyrics, [:track_id])
  end
end
