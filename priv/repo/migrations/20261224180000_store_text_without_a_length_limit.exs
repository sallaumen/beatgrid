defmodule Beatgrid.Repo.Migrations.StoreTextWithoutALengthLimit do
  use Ecto.Migration

  # `:string` columns hold 255 characters, and PostgreSQL raises on the 256th: one
  # long path, credit or tool message stopped a whole import, undo or paid lookup.
  # varchar to text changes only the catalogue. No row or index is rewritten.
  def up do
    execute """
    DO $$
    DECLARE col record;
    BEGIN
      FOR col IN
        SELECT c.table_name, c.column_name, c.data_type
        FROM information_schema.columns c
        JOIN information_schema.tables t USING (table_schema, table_name)
        WHERE c.table_schema = current_schema()
          AND t.table_type = 'BASE TABLE'
          AND c.table_name NOT LIKE 'oban%'
          AND (c.data_type = 'character varying' OR c.udt_name = '_varchar')
      LOOP
        EXECUTE format('ALTER TABLE %I ALTER COLUMN %I TYPE %s', col.table_name, col.column_name,
          CASE col.data_type WHEN 'ARRAY' THEN 'text[]' ELSE 'text' END);
      END LOOP;
    END
    $$
    """
  end

  def down, do: :ok
end
