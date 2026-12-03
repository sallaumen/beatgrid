defmodule Beatgrid.Repo.Migrations.AddBeatTimesToTracks do
  use Ecto.Migration

  # The beats the analyzer tracked on the record, in milliseconds from its start. Nullable and
  # additive: a release without the column ignores it, and a row analysed before it existed reads
  # nil (not yet tracked), which the analysis context queues again. An empty list is "analysed, no
  # beats found" (a clip too short, a recording with no pulse).
  def up do
    alter table(:tracks) do
      add_if_not_exists :beat_times_ms, {:array, :integer}
    end
  end

  # Reversible: dropping the column loses only the tracked beats, which "Analisar biblioteca" rebuilds.
  def down do
    alter table(:tracks) do
      remove_if_exists :beat_times_ms, {:array, :integer}
    end
  end
end
