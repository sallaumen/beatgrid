defmodule Beatgrid.Library.Track do
  @moduledoc """
  A physical audio file in the library. The row mirrors a file on disk
  (`rel_path` is relative to the library root); the DB never owns the file.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Beatgrid.Library.Normalize

  @type t :: %__MODULE__{}

  @formats ~w(mp3 m4a flac wav aac ogg other)a
  @statuses ~w(present missing quarantined)a
  @quality_issues ~w(missing_tags low_bitrate truncated corrupt not_audio too_short silent)a
  @loudness_measurement_origins ~w(library_file original_backup post_gain restore_backup)a

  @primary_key {:id, Uniq.UUID, autogenerate: true, version: 7, type: :uuid}
  @foreign_key_type Uniq.UUID
  @timestamps_opts [type: :utc_datetime]

  schema "tracks" do
    field :playback_id, :string, virtual: true
    # Passed only with the result of an adoption, never reconstructed from the latest row.
    field :adoption_id, Uniq.UUID, virtual: true
    field :rel_path, :string
    field :filename, :string
    field :content_sha256, :string
    # The bytes the app last wrote here itself: gain, genre or a restored backup. The hash
    # above still names the recording as it was catalogued.
    field :written_sha256, :string
    field :file_size_bytes, :integer
    field :format, Ecto.Enum, values: @formats

    field :bitrate_kbps, :integer
    field :sample_rate_hz, :integer
    field :channels, :integer
    field :duration_ms, :integer

    field :tag_title, :string
    field :tag_artist, :string
    field :tag_album, :string
    field :tag_album_artist, :string
    field :tag_year, :integer
    field :tag_track_no, :integer
    field :tag_isrc, :string
    field :tag_genre, :string
    field :tag_comment, :string
    field :raw_tags, :map, default: %{}

    field :norm_artist, :string
    field :norm_title, :string

    field :source_playlist, :string
    field :genre_folder, :string
    field :status, Ecto.Enum, values: @statuses, default: :present
    field :quality_issues, {:array, Ecto.Enum}, values: @quality_issues, default: []

    field :rating, :integer
    field :personal_note, :string
    field :tags, {:array, :string}, default: []
    field :cue_points, {:array, :map}, default: []

    field :last_scanned_at, :utc_datetime

    # Playability census (Resgate): does the file exist and decode end to end?
    field :integrity_status, Ecto.Enum,
      values: [:unchecked, :ok, :corrupt, :missing_file],
      default: :unchecked

    field :integrity_error, :string
    field :integrity_checked_at, :utc_datetime

    # Curadoria humana: final clássico que o salão espera — nunca cortar cedo.
    field :sacred_ending, :boolean, default: false

    field :bpm_detected, :float
    field :camelot_detected, :string
    field :analyzed_at, :utc_datetime

    # The beats the analyzer tracked, ms from the start; nil until tracked, [] when none were found.
    field :beat_times_ms, {:array, :integer}

    field :loudness_lufs, :float
    field :true_peak_dbtp, :float
    field :loudness_attempted_at, :utc_datetime
    field :original_loudness_lufs, :float
    field :original_true_peak_dbtp, :float
    field :original_loudness_measured_at, :utc_datetime
    field :loudness_measurement_origin, Ecto.Enum, values: @loudness_measurement_origins
    field :gain_applied_db, :float
    field :gain_applied_at, :utc_datetime
    field :sc_attempted_at, :utc_datetime

    field :bpm_manual, :float
    field :camelot_manual, :string
    field :manual_fields, {:array, :string}, default: []

    field :gold_status, Ecto.Enum, values: [:candidate, :confirmed]
    field :gold_manual, :boolean
    field :youtube_views, :integer
    field :youtube_published_at, :date

    field :sc_match_confidence, Ecto.Enum, values: [:high, :medium, :low]
    field :sc_art_trusted, :boolean, default: true

    belongs_to :soundcharts_song, Beatgrid.Soundcharts.Song, foreign_key: :soundcharts_song_id

    # Sung lines that matched a library search by phrase (`TrackLyricsQuery.matching_lines/1`).
    field :lyric_hits, {:array, :map}, virtual: true, default: []
    field :lyric_only, :boolean, virtual: true, default: false

    timestamps()
  end

  @castable ~w(rel_path filename content_sha256 written_sha256 file_size_bytes format
               bitrate_kbps sample_rate_hz channels duration_ms
               tag_title tag_artist tag_album tag_album_artist tag_year
               tag_track_no tag_isrc tag_genre tag_comment raw_tags
               source_playlist genre_folder status quality_issues
               integrity_status integrity_error integrity_checked_at sacred_ending
               rating personal_note tags cue_points last_scanned_at sc_match_confidence
               sc_art_trusted bpm_detected camelot_detected analyzed_at beat_times_ms
               loudness_lufs true_peak_dbtp loudness_attempted_at
               original_loudness_lufs original_true_peak_dbtp original_loudness_measured_at
               loudness_measurement_origin
               gain_applied_db gain_applied_at sc_attempted_at
               bpm_manual camelot_manual manual_fields
               gold_status gold_manual youtube_views youtube_published_at
               soundcharts_song_id)a

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(track, attrs) do
    track
    |> cast(attrs, @castable)
    |> validate_required([:rel_path, :filename, :format])
    |> validate_number(:rating, greater_than_or_equal_to: 0, less_than_or_equal_to: 10)
    |> validate_tag_lengths()
    |> put_normalized()
    |> unique_constraint(:rel_path)
  end

  @tag_max_length 255
  @short_tags ~w(tag_title tag_artist tag_album tag_album_artist tag_isrc tag_genre)a

  @doc "The longest text a short tag column (title, artist, album, ISRC, genre) holds."
  @spec tag_max_length() :: pos_integer()
  def tag_max_length, do: @tag_max_length

  defp validate_tag_lengths(changeset) do
    Enum.reduce(@short_tags, changeset, fn field, changeset ->
      validate_length(changeset, field, max: @tag_max_length, count: :codepoints)
    end)
  end

  defp put_normalized(changeset) do
    changeset
    |> put_change(:norm_artist, Normalize.normalize(get_field(changeset, :tag_artist)))
    |> put_change(:norm_title, Normalize.normalize(get_field(changeset, :tag_title)))
  end

  @editable_tags %{
    "artist" => :tag_artist,
    "title" => :tag_title,
    "album" => :tag_album,
    "genre" => :tag_genre,
    "year" => :tag_year
  }

  @doc "Clears what was measured on a file whose bytes another recording replaces."
  @spec unmeasured() :: map()
  def unmeasured do
    %{
      written_sha256: nil,
      integrity_status: :unchecked,
      integrity_error: nil,
      integrity_checked_at: nil,
      loudness_lufs: nil,
      true_peak_dbtp: nil,
      loudness_attempted_at: nil,
      loudness_measurement_origin: nil,
      original_loudness_lufs: nil,
      original_true_peak_dbtp: nil,
      original_loudness_measured_at: nil,
      gain_applied_db: nil,
      gain_applied_at: nil
    }
  end

  @doc """
  Clears everything read from the audio, for a track whose file becomes another recording:
  `unmeasured/0` plus length, tempo, key and beats. What the DJ typed is not here.
  """
  @spec unread() :: map()
  def unread do
    Map.merge(unmeasured(), %{
      content_sha256: nil,
      file_size_bytes: nil,
      bitrate_kbps: nil,
      sample_rate_hz: nil,
      channels: nil,
      duration_ms: nil,
      quality_issues: [],
      bpm_detected: nil,
      camelot_detected: nil,
      analyzed_at: nil,
      beat_times_ms: nil
    })
  end

  @doc "Preserve reviewed credits, source details and manual tag edits when reading a file again."
  @spec preserve_catalogue_fields(map(), t() | nil) :: map()
  def preserve_catalogue_fields(attrs, nil), do: attrs

  def preserve_catalogue_fields(attrs, track) do
    edited = Map.take(@editable_tags, track.manual_fields || [])

    attrs
    |> Map.put(:source_playlist, track.source_playlist || attrs.source_playlist)
    |> preserve_import(track)
    |> preserve_checked_duration(track)
    |> Map.drop(Map.values(edited))
  end

  # The integrity pass counts decoded samples. Probing an unchanged file
  # again only repeats what its short header claimed before that pass.
  defp preserve_checked_duration(
         %{content_sha256: sha, duration_ms: header} = attrs,
         %{content_sha256: sha, duration_ms: measured, integrity_status: :ok}
       )
       when is_binary(sha) and sha != "" and is_integer(measured) and
              (is_nil(header) or (is_integer(header) and measured > header + 1_000)),
       do: %{attrs | duration_ms: measured}

  defp preserve_checked_duration(attrs, _track), do: attrs

  # Reviewed credits, playlist membership and mix cut ranges live in the catalogue.
  defp preserve_import(attrs, %{source_playlist: source} = previous)
       when source in ["youtube", "import", "recorte"] do
    provenance =
      Map.filter(previous.raw_tags || %{}, fn {key, _} ->
        String.starts_with?(key, ["youtube_", "recorte_"])
      end)

    Map.merge(attrs, %{
      tag_title: previous.tag_title || attrs[:tag_title],
      tag_artist: previous.tag_artist || attrs[:tag_artist],
      raw_tags: Map.merge(attrs[:raw_tags] || previous.raw_tags || %{}, provenance)
    })
  end

  defp preserve_import(attrs, _), do: attrs

  @doc "Allowed `format` enum values."
  def formats, do: @formats

  @doc "Allowed `quality_issues` enum values."
  def quality_issues, do: @quality_issues

  @doc "Allowed `loudness_measurement_origin` enum values."
  def loudness_measurement_origins, do: @loudness_measurement_origins
  @doc "Unique in the running order, even for two appearances of one recording."
  def playback_id(%{playback_id: key}) when is_binary(key), do: key
  def playback_id(%{id: id}), do: id
  def playback_id(nil), do: nil
end
