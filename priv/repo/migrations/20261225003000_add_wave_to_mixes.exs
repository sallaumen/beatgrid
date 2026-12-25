defmodule Beatgrid.Repo.Migrations.AddWaveToMixes do
  use Ecto.Migration

  # Expand before deploying the reader. Brief ALTER lock, no default or table
  # rewrite. Old rows acquire a trace on first use, not in a backfill.
  def up do
    alter table(:mixes) do
      add_if_not_exists :wave, :binary
    end
  end

  # Older releases can leave the column in place. Drop only after the worker
  # has drained: a trace without its audio cannot be rebuilt until a new download.
  def down do
    alter table(:mixes) do
      remove_if_exists :wave, :binary
    end
  end
end
