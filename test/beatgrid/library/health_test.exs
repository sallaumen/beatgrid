defmodule Beatgrid.Library.HealthTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.Dedup.{DuplicateGroup, DuplicateMember}
  alias Beatgrid.Library.{Health, RenameSuggestion, TrackLyrics}
  alias Beatgrid.Loudness
  alias Beatgrid.Organization.MoveSuggestion
  alias Beatgrid.Repo

  # A track with nothing to report: lyrics, a trusted exit, a BPM, gain inside tolerance.
  defp healthy(attrs \\ []) do
    track =
      insert(
        :track,
        Keyword.merge(
          [
            integrity_status: :ok,
            duration_ms: 200_000,
            cue_points: [%{"ms" => 180_000, "type" => "outro", "label" => "Saída"}],
            bpm_detected: 120.0,
            loudness_lufs: Loudness.target_lufs(),
            true_peak_dbtp: -6.0
          ],
          attrs
        )
      )

    Repo.insert!(%TrackLyrics{
      track_id: track.id,
      sha256: "abc",
      file: %{},
      lines: [%{"ms" => 1_000, "label" => "Olha pro céu"}]
    })

    track
  end

  defp problems(track), do: Health.for_track(track)

  test "a prepared track has no problems" do
    assert problems(healthy()) == []
  end

  describe "blocking problems" do
    test "a track out of the library" do
      assert :not_in_library in problems(healthy(status: :quarantined))
      assert :not_in_library in problems(healthy(status: :missing))
    end

    test "a row whose file is gone" do
      assert problems(healthy(integrity_status: :missing_file)) == [:missing_file]
    end

    test "a file that does not decode, from either census" do
      assert problems(healthy(integrity_status: :corrupt)) == [:corrupt]
      assert problems(healthy(quality_issues: [:corrupt])) == [:corrupt]
    end
  end

  describe "preparation problems" do
    test "a recording shorter than the catalogue" do
      assert problems(healthy(quality_issues: [:truncated, :low_bitrate])) == [:truncated]
    end

    test "the DJ's manual defect tag, however it was typed" do
      assert problems(healthy(tags: ["pico", " Com Defeito "])) == [:defective]
      assert problems(healthy(tags: ["defeito de fabricação"])) == []
    end

    test "gain outside tolerance and not yet applied" do
      quiet = [loudness_lufs: Loudness.target_lufs() - 6.0, true_peak_dbtp: -10.0]

      assert problems(healthy(quiet)) == [:gain_pending]
      assert problems(healthy(quiet ++ [gain_applied_at: ~U[2026-12-01 10:00:00Z]])) == []
      assert problems(healthy(loudness_lufs: nil, true_peak_dbtp: nil)) == []
    end

    test "never transcribed" do
      never = healthy()
      Repo.delete_all(TrackLyrics)
      assert problems(never) == [:no_lyrics]

      # A transcription that heard no voice settles it: the recording is instrumental.
      Repo.insert!(%TrackLyrics{track_id: never.id, sha256: "abc", file: %{}, lines: []})
      assert problems(never) == []
    end

    test "an instrumental version is not missing its lyrics" do
      track = healthy(tag_title: "Forró do Sertão (Instrumental)")
      Repo.delete_all(TrackLyrics)
      assert problems(track) == []
    end

    test "no known end to leave from" do
      assert problems(healthy(cue_points: [], duration_ms: nil)) == [:no_exit]
      assert problems(healthy(duration_ms: nil)) == []
      # Without a trusted outro the automatic ending plays the record out: not a problem.
      assert problems(healthy(cue_points: [])) == []
      early = [%{"ms" => 20_000, "type" => "outro", "label" => "Saída"}]
      assert problems(healthy(cue_points: early)) == []
    end

    test "no effective BPM" do
      assert problems(healthy(bpm_detected: nil)) == [:no_bpm]
      assert problems(healthy(bpm_detected: nil, bpm_manual: 98.0)) == []

      song = build(:soundcharts_song, tempo_bpm: 110.0)
      assert problems(healthy(bpm_detected: nil, soundcharts_song: song)) == []
    end
  end

  describe "curation problems" do
    test "a pending folder suggestion, not a settled one" do
      track = healthy()
      settled = healthy()
      move(track, :pending)
      move(settled, :applied)

      assert problems(track) == [:move_pending]
      assert problems(settled) == []
    end

    test "a pending rename suggestion" do
      track = healthy()
      settled = healthy()
      rename(track, :pending)
      rename(settled, :rejected)

      assert problems(track) == [:rename_pending]
      assert problems(settled) == []
    end

    test "membership in a pending duplicate group" do
      track = healthy()
      settled = healthy()
      duplicate(track, :pending)
      duplicate(settled, :resolved)

      assert problems(track) == [:duplicate_suspect]
      assert problems(settled) == []
    end
  end

  test "problems come gravest first and every one has a severity" do
    track = healthy(integrity_status: :missing_file, tags: ["com defeito"], bpm_detected: nil)
    rename(track, :pending)

    assert problems(track) == [:missing_file, :defective, :no_bpm, :rename_pending]

    assert Enum.map(Health.problems(), &Health.severity/1) |> Enum.dedup() ==
             [:blocking, :preparation, :curation]
  end

  describe "for_tracks/1" do
    test "answers tracks and ids alike, healthy ones included, in a constant number of queries" do
      broken = healthy(integrity_status: :corrupt)
      fine = healthy()
      others = for _ <- 1..8, do: healthy(tags: ["com defeito"])

      {one, _} = count_queries(fn -> Health.for_tracks([broken]) end)

      {many, result} =
        count_queries(fn ->
          Health.for_tracks([broken, fine.id | others] ++ [Uniq.UUID.uuid7()])
        end)

      assert many == one
      assert result[broken.id] == [:corrupt]
      assert result[fine.id] == []
      assert map_size(result) == 10
    end

    test "no tracks, no query" do
      assert {0, %{}} = count_queries(fn -> Health.for_tracks([]) end)
    end
  end

  describe "the present library" do
    setup do
      absent = healthy(integrity_status: :missing_file)
      marked = healthy(tags: ["com defeito"], integrity_status: :missing_file)
      healthy(status: :quarantined, tags: ["com defeito"])
      healthy()
      %{absent: absent, marked: marked}
    end

    test "counts/0 counts each problem once per present track", ctx do
      counts = Health.counts()

      assert counts.missing_file == 2
      assert counts.defective == 1
      assert counts.not_in_library == 0
      assert Map.keys(counts) |> Enum.sort() == Enum.sort(Health.problems())
      assert ctx.absent
    end

    test "track_ids/1 names the present tracks behind a count", ctx do
      assert Enum.sort(Health.track_ids(:missing_file)) ==
               Enum.sort([ctx.absent.id, ctx.marked.id])

      assert Health.track_ids(:defective) == [ctx.marked.id]
      assert Health.track_ids(:corrupt) == []
    end
  end

  defp move(track, status) do
    Repo.insert!(%MoveSuggestion{
      track_id: track.id,
      from_rel_path: track.rel_path,
      to_genre_folder: "forro",
      source: hd(Ecto.Enum.values(MoveSuggestion, :source)),
      status: status
    })
  end

  defp rename(track, status) do
    Repo.insert!(%RenameSuggestion{
      track_id: track.id,
      from_rel_path: track.rel_path,
      from_filename: track.filename,
      to_filename: "novo.mp3",
      status: status
    })
  end

  defp duplicate(track, status) do
    group =
      Repo.insert!(%DuplicateGroup{
        match_type: :fuzzy_meta,
        signature: "sig-#{System.unique_integer([:positive])}",
        status: status
      })

    Repo.insert!(%DuplicateMember{group_id: group.id, track_id: track.id})
  end

  defp count_queries(fun) do
    ref = make_ref()
    me = self()

    :telemetry.attach(
      ref,
      [:beatgrid, :repo, :query],
      # The handler runs in whichever process queried; other async tests do not count.
      # Settings reads are skipped: the gain tolerance comes from a global cache that an
      # async test writing a setting can invalidate mid-count.
      fn _event, _measure, meta, _config ->
        if self() == me and meta[:source] != "settings", do: send(me, ref)
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(ref)
    {drain(ref, 0), result}
  end

  defp drain(ref, n) do
    receive do
      ^ref -> drain(ref, n + 1)
    after
      0 -> n
    end
  end
end
