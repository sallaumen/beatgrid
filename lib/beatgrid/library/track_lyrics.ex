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
  @max_label_chars 240
  # A re-decode of the same song moves a line start by tens of ms; a second is still
  # well inside one sung line and short of the next.
  @carry_window_ms 1_000

  @typedoc """
  One sung line, string-keyed because it is stored as JSON and pushed to the booth as is.

    * `"ms"`: where the line starts, a non-negative integer inside the recording
    * `"label"`: the trimmed, non-blank words, at most #{@max_label_chars} characters
    * `"end_ms"` (optional): the recognizer's end, always after `"ms"`
    * `"voice_end_ms"` (optional): where the singer really stops, at or after `"ms"`
    * `"gap_ms"` (optional, only beside `"voice_end_ms"`): how long the voice rests
      after that end, zero or more
    * `"edited"` (optional, only ever `true`): the DJ rewrote the words; a new
      transcription must not take them back (`carry_edits/3`)
    * `"heard"` (optional, only beside `"edited"`): the recognizer's words for the
      line, a label like any other, which a revert puts back

  A recording keeps at most #{@max_lines} lines, one per start, in start order.
  """
  @type line :: %{required(String.t()) => non_neg_integer() | String.t() | true}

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
          trimmed = words(label),
          do:
            %{"ms" => ms, "label" => trimmed}
            |> keep(line, "end_ms", &(&1 > ms))
            |> keep(line, "voice_end_ms", &(&1 >= ms))
            |> keep_gap(line)
            |> keep_edited(line)

    clean |> Enum.uniq_by(& &1["ms"]) |> Enum.sort_by(& &1["ms"]) |> Enum.take(@max_lines)
  end

  @doc """
  `heard`, a fresh transcript, with the DJ's corrections in `stored` put back.

  Each edited line gives its words to the nearest heard line starting within
  #{@carry_window_ms} ms, which keeps its own, newly measured timing. Nearer pairs
  go first and a heard line takes one correction. A heard line is out of reach when
  an uncorrected stored line starts nearer to it than the correction does: it is that
  line heard again, not the corrected one.

  A correction with no heard line in reach stays as stored, since the recognizer
  missing a phrase never deletes it, unless it starts past `duration_ms`: the
  recording it was written for is gone.
  """
  @spec carry_edits([line()], [line()], non_neg_integer() | nil) :: [line()]
  def carry_edits(heard, stored, duration_ms) do
    {edits, kept} = Enum.split_with(stored, &match?(%{"edited" => true}, &1))

    pairs =
      for edit <- edits,
          line <- heard,
          gap = abs(edit["ms"] - line["ms"]),
          gap <= @carry_window_ms,
          not Enum.any?(kept, &(abs(&1["ms"] - line["ms"]) < gap)),
          do: {gap, edit["ms"], line["ms"]}

    # heard start => the start of the correction it takes
    taken =
      pairs
      |> Enum.sort()
      |> Enum.reduce(%{}, fn {_gap, from, to}, acc ->
        if Map.has_key?(acc, to) or from in Map.values(acc), do: acc, else: Map.put(acc, to, from)
      end)

    words = Map.new(edits, &{&1["ms"], &1["label"]})

    corrected =
      for line <- heard, do: with_words(line, words[taken[line["ms"]]])

    unplaced = Enum.reject(edits, &(&1["ms"] in Map.values(taken)))
    normalize_lines(corrected ++ unplaced, duration_ms)
  end

  defp with_words(line, nil), do: line

  # Stored lines saved again (same bytes, a refused file) already carry their correction.
  defp with_words(%{"edited" => true} = line, label), do: Map.put(line, "label", label)

  defp with_words(line, label),
    do: Map.merge(line, %{"label" => label, "edited" => true, "heard" => line["label"]})

  defp keep_edited(line, %{"edited" => true} = source) do
    line = Map.put(line, "edited", true)
    if heard = words(source["heard"]), do: Map.put(line, "heard", heard), else: line
  end

  defp keep_edited(line, _source), do: line

  # The storable form of a label, or nil. Counted in characters, as a text input counts.
  defp words(label) when is_binary(label) do
    trimmed = String.trim(label)
    if trimmed != "" and String.length(trimmed) <= @max_label_chars, do: trimmed
  end

  defp words(_label), do: nil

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
