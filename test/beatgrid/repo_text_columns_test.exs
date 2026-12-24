defmodule Beatgrid.RepoTextColumnsTest do
  use Beatgrid.DataCase, async: true

  # A length limit belongs in a changeset, where it is an error the caller handles.
  # In the column it is an exception that stops the whole batch. In a migration use
  # `:text`; Ecto's `:string` is varchar(255).
  test "no column of the app raises on a long text" do
    %{rows: limited} =
      Repo.query!("""
      SELECT table_name || '.' || column_name
      FROM information_schema.columns
      WHERE table_schema = current_schema() AND table_name NOT LIKE 'oban%'
        AND (data_type = 'character varying' OR udt_name = '_varchar')
      """)

    assert limited == []
  end
end
