defmodule Beatgrid.Library.HealthQuery do
  @moduledoc """
  All reads for `Beatgrid.Library.Health`: one row of health facts per track,
  in a single query whatever the number of tracks.
  """

  import Ecto.Query

  alias Beatgrid.Dedup.{DuplicateGroup, DuplicateMember}
  alias Beatgrid.Library.{RenameSuggestion, Track, TrackLyrics}
  alias Beatgrid.Organization.MoveSuggestion
  alias Beatgrid.Repo

  @doc "One scalar for the menu. A missing file and corruption are distinct problems."
  @spec blocked_count() :: non_neg_integer()
  def blocked_count do
    from(t in Track,
      where: t.status == :present,
      select:
        filter(count(), t.integrity_status == :missing_file) +
          filter(count(), t.integrity_status == :corrupt or :corrupt in t.quality_issues)
    )
    |> Repo.one()
  end

  @type scope :: :present | [Ecto.UUID.t()]

  @doc "The facts `Health` judges, for the present library or for the given ids."
  @spec facts(scope()) :: [map()]
  def facts([]), do: []

  def facts(scope) do
    # A transcription that heard no voice still counts: the recording was listened to.
    transcribed =
      from l in TrackLyrics, where: l.track_id == parent_as(:track).id

    move =
      from m in MoveSuggestion,
        where: m.track_id == parent_as(:track).id and m.status == :pending

    rename =
      from r in RenameSuggestion,
        where: r.track_id == parent_as(:track).id and r.status == :pending

    duplicate =
      from m in DuplicateMember,
        join: g in DuplicateGroup,
        on: g.id == m.group_id,
        where: m.track_id == parent_as(:track).id and g.status == :pending

    from(t in Track, as: :track)
    |> scoped(scope)
    |> join(:left, [t], s in assoc(t, :soundcharts_song))
    |> select([t, s], %{
      id: t.id,
      status: t.status,
      integrity_status: t.integrity_status,
      quality_issues: t.quality_issues,
      tags: t.tags,
      tag_title: t.tag_title,
      filename: t.filename,
      duration_ms: t.duration_ms,
      cue_points: t.cue_points,
      sacred_ending: t.sacred_ending,
      loudness_lufs: t.loudness_lufs,
      true_peak_dbtp: t.true_peak_dbtp,
      gain_applied_at: t.gain_applied_at,
      # Same precedence as `Beatgrid.Library.effective/1`.
      bpm: coalesce(coalesce(t.bpm_manual, s.tempo_bpm), t.bpm_detected),
      transcribed?: exists(transcribed),
      move_pending?: exists(move),
      rename_pending?: exists(rename),
      duplicate_suspect?: exists(duplicate)
    })
    |> Repo.all()
  end

  defp scoped(query, :present), do: where(query, [t], t.status == :present)
  defp scoped(query, ids) when is_list(ids), do: where(query, [t], t.id in ^ids)
end
