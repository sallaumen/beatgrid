defmodule Beatgrid.Repo.Migrations.BindAdoptedRecordings do
  use Ecto.Migration

  # Do not backfill: a later scan cannot prove either the bytes that moved
  # or the order of two operations in the same millisecond.
  def up do
    alter table(:operations) do
      add_if_not_exists :recording_sha256, :string
      add_if_not_exists :source_sha256, :string
      add_if_not_exists :recorded_order, :bigint
    end

    execute "CREATE SEQUENCE IF NOT EXISTS operations_recorded_order_seq AS bigint OWNED BY operations.recorded_order"

    execute "ALTER TABLE operations ALTER COLUMN recorded_order SET DEFAULT nextval('operations_recorded_order_seq'::regclass)"
  end

  def down do
    alter table(:operations) do
      remove_if_exists :recorded_order, :bigint
      remove_if_exists :source_sha256, :string
      remove_if_exists :recording_sha256, :string
    end
  end
end
