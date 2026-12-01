defmodule Beatgrid.Library.TrackLyrics do
  @moduledoc """
  Machine-transcribed lyric lines of one recording. `sha256` and `file` name
  the exact file version they were heard in; a changed file makes them stale.

  This module owns what a lyric line is (`t:line/0`): `normalize_lines/2` turns
  anything a recognizer or an editor hands in into that shape, and the changeset
  refuses to store anything else.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @max_lines 500
  @max_label_bytes 240

  @typedoc """
  One sung line, string-keyed because it is stored as JSON and pushed to the booth as is.

    * `"ms"`: where the line starts, a non-negative integer inside the recording
    * `"label"`: the trimmed, non-blank words, at most #{@max_label_bytes} bytes
    * `"end_ms"` (optional): the recognizer's end, always after `"ms"`
    * `"voice_end_ms"` (optional): where the singer really stops, at or after `"ms"`
    * `"gap_ms"` (optional, only beside `"voice_end_ms"`): how long the voice rests
      after that end, zero or more

  A recording keeps at most #{@max_lines} lines, one per start, in start order.
  """
  @type line :: %{required(String.t()) => non_neg_integer() | String.t()}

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
    |> validate_change(:lines, fn :lines, lines ->
      if normalize_lines(lines, nil) == lines, do: [], else: [lines: "has malformed lyric lines"]
    end)
    |> unique_constraint(:track_id)
    |> foreign_key_constraint(:track_id)
  end

  @doc """
  The storable lines among `lines`: malformed ones are dropped, labels trimmed,
  one line per start, in order. `duration_ms` drops lines that start past the
  end of the recording; `nil` when the length is unknown.
  """
  @spec normalize_lines([term()], non_neg_integer() | nil) :: [line()]
  def normalize_lines(lines, duration_ms) do
    clean =
      for %{"ms" => ms, "label" => label} = line <- lines,
          is_integer(ms) and ms >= 0 and (is_nil(duration_ms) or ms < duration_ms),
          is_binary(label) and byte_size(label) <= @max_label_bytes,
          trimmed = String.trim(label),
          trimmed != "",
          do:
            %{"ms" => ms, "label" => trimmed}
            |> keep(line, "end_ms", &(&1 > ms))
            |> keep(line, "voice_end_ms", &(&1 >= ms))
            |> keep_gap(line)

    clean |> Enum.uniq_by(& &1["ms"]) |> Enum.sort_by(& &1["ms"]) |> Enum.take(@max_lines)
  end

  # The rest is measured from the voice end, so it only means something beside one.
  defp keep_gap(%{"voice_end_ms" => _} = line, source),
    do: keep(line, source, "gap_ms", &(&1 >= 0))

  defp keep_gap(line, _source), do: line

  defp keep(line, source, key, valid?) do
    case source do
      %{^key => value} when is_integer(value) ->
        if valid?.(value), do: Map.put(line, key, value), else: line

      _ ->
        line
    end
  end
end
