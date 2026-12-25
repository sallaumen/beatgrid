defmodule Beatgrid.Repo.Migrations.ForgetWhenFilesWereChecked do
  use Ecto.Migration

  # The old check passed a copy cut half way as whole, and refused songs with a tag
  # after their last frame. Without a date the Vistoria decodes the file again. The
  # verdicts stay, so a file known to be broken does not reach a deck meanwhile.
  def up, do: execute("UPDATE tracks SET integrity_checked_at = NULL")

  def down, do: :ok
end
