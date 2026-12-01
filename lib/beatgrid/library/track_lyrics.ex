defmodule Beatgrid.Library.TrackLyrics do
  @moduledoc """
  Machine-transcribed lyric lines of one recording. `sha256` and `file` name
  the exact file version they were heard in; a changed file makes them stale.
  Lines are `%{"ms", "label"}` with an optional `"end_ms"`, in source order. When the
  voice could be separated, a line also carries `"voice_end_ms"` (where the singer
  stops) and `"gap_ms"` (how long the voice rests after it).
  """
  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:id, Uniq.UUID, autogenerate: true, version: 7, type: :uuid}
  @foreign_key_type Uniq.UUID
  @timestamps_opts [type: :utc_datetime]

  schema "track_lyrics" do
    belongs_to :track, Beatgrid.Library.Track
    field :sha256, :string
    field :file, :map
    field :lines, {:array, :map}, default: []
    timestamps()
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(lyrics, attrs) do
    lyrics
    |> cast(attrs, [:track_id, :sha256, :file, :lines])
    |> validate_required([:track_id, :sha256, :file])
    |> unique_constraint(:track_id)
    |> foreign_key_constraint(:track_id)
  end
end
