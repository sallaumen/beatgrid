defmodule Beatgrid.Repo.Migrations.BindAdoptedRecordings do
  use Ecto.Migration

  # Do not backfill: a later scan cannot prove either the bytes that moved
  # or the order of two operations in the same millisecond.
  def up do
    alter table(:operations) do
      add_if_not_exists :recording_sha256, :text
      add_if_not_exists :source_sha256, :text
      add_if_not_exists :recorded_order, :bigint
      add_if_not_exists :replaced, :map
    end

    alter table(:tracks) do
      add_if_not_exists :written_sha256, :text
    end

    execute "CREATE SEQUENCE IF NOT EXISTS operations_recorded_order_seq AS bigint OWNED BY operations.recorded_order"

    execute "ALTER TABLE operations ALTER COLUMN recorded_order SET DEFAULT nextval('operations_recorded_order_seq'::regclass)"
  end

  def down do
    alter table(:tracks) do
      remove_if_exists :written_sha256, :text
    end

    alter table(:operations) do
      remove_if_exists :replaced, :map
      remove_if_exists :recorded_order, :bigint
      remove_if_exists :source_sha256, :text
      remove_if_exists :recording_sha256, :text
    end
  end
end
