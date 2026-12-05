defmodule Beatgrid.Imports.PlaylistImport do
  @moduledoc "The reviewed source and ordered recording slots for a playlist-backed set."
  use Ecto.Schema

  alias Beatgrid.Sets.RecSet

  @primary_key false
  schema "playlist_imports" do
    belongs_to :set, RecSet, type: Uniq.UUID, primary_key: true
    field :source_url, :string
    field :manifest, :map
  end
end
