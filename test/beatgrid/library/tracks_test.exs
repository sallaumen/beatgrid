defmodule Beatgrid.Library.TracksTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Library.{Health, Marker, Tracks}
  alias Beatgrid.Playback

  test "single ratings apply to the chosen record and reject stale Library rows" do
    track = insert(:track, rating: 3)
    other = insert(:track, rating: 9)
    assert {:ok, 0} = Tracks.set_rating(track.id, 0, origin: :library)
    assert {:ok, nil} = Tracks.set_rating(track.id, nil, origin: :library)
    assert is_nil(Tracks.get(track.id).rating)
    assert Tracks.get(other.id).rating == 9

    assert {:ok, _} = Tracks.update(track, %{status: :quarantined})

    assert {:error, %{code: :track_unavailable}} =
             Tracks.set_rating(track.id, 8, origin: :library)

    assert {:ok, 8} = Tracks.set_rating(track.id, 8, origin: :track_detail)

    assert {:error, %{code: :invalid_rating}} =
             Tracks.set_rating(track.id, 11, origin: :track_detail)

    assert Tracks.get(track.id).rating == 8

    for id <- ["invalid", Ecto.UUID.generate()] do
      assert {:error, %{code: :track_unavailable}} = Tracks.set_rating(id, 6, origin: :library)
    end
  end

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{rel_path: "MPB/song.mp3", filename: "song.mp3", format: :mp3},
      overrides
    )
  end

  describe "upsert_by_path/1" do
    test "inserts a track and derives normalized artist/title" do
      assert {:ok, t} =
               Tracks.upsert_by_path(
                 attrs(%{tag_title: "Construção", tag_artist: "Chico Buarque"})
               )

      assert t.norm_title == "construcao"
      assert t.norm_artist == "chico buarque"
      assert t.status == :present
      assert t.quality_issues == []
    end

    test "updates the existing track with the same rel_path (idempotent re-scan)" do
      {:ok, _} = Tracks.upsert_by_path(attrs(%{bitrate_kbps: 128}))
      {:ok, t} = Tracks.upsert_by_path(attrs(%{bitrate_kbps: 320}))

      assert t.bitrate_kbps == 320
      assert Tracks.count() == 1
    end

    test "requires rel_path and filename" do
      assert {:error, changeset} = Tracks.upsert_by_path(%{format: :mp3})
      errors = errors_on(changeset)
      assert errors.rel_path != []
      assert errors.filename != []
    end

    test "rejects an out-of-range rating" do
      assert {:error, changeset} = Tracks.upsert_by_path(attrs(%{rating: 99}))
      assert errors_on(changeset).rating != []
    end

    test "stores quality issues as a list" do
      assert {:ok, t} =
               Tracks.upsert_by_path(attrs(%{quality_issues: [:missing_tags, :low_bitrate]}))

      assert t.quality_issues == [:missing_tags, :low_bitrate]
    end
  end

  describe "get_by_path/1" do
    test "fetches by relative path or returns nil" do
      {:ok, _} = Tracks.upsert_by_path(attrs())
      assert %{rel_path: "MPB/song.mp3"} = Tracks.get_by_path("MPB/song.mp3")
      assert Tracks.get_by_path("nope.mp3") == nil
    end
  end

  describe "all_tags/0" do
    test "returns distinct, sorted, non-blank tags across the library" do
      {:ok, _} =
        Tracks.upsert_by_path(
          attrs(%{rel_path: "a.mp3", filename: "a.mp3", tags: ["forró", "abertura"]})
        )

      {:ok, _} =
        Tracks.upsert_by_path(
          attrs(%{rel_path: "b.mp3", filename: "b.mp3", tags: ["forró", "fechamento", ""]})
        )

      {:ok, _} = Tracks.upsert_by_path(attrs(%{rel_path: "c.mp3", filename: "c.mp3", tags: []}))

      assert Tracks.all_tags() == ["abertura", "fechamento", "forró"]
    end

    test "returns an empty list when no track has tags" do
      {:ok, _} = Tracks.upsert_by_path(attrs())
      assert Tracks.all_tags() == []
    end
  end

  describe "library reads" do
    test "browses a sorted page but counts and selects the entire matching result" do
      first = insert(:track, status: :present, genre_folder: "mpb", rating: 9)
      second = insert(:track, status: :present, genre_folder: "mpb", rating: 6)
      other = insert(:track, status: :present, genre_folder: "forro_roots", rating: 8)
      insert(:track, status: :missing, genre_folder: "mpb", rating: 10)

      assert MapSet.new(Enum.map(Tracks.library(), & &1.id)) ==
               MapSet.new([first.id, second.id, other.id])

      assert Tracks.count_library() == 3
      assert MapSet.new(Tracks.library_ids()) == MapSet.new([first.id, second.id, other.id])

      filters = %{genre_folder: "mpb", sort: {:rating, :desc}, limit: 1, offset: 1}

      assert [track] = Tracks.library(filters)
      assert track.id == second.id
      assert Ecto.assoc_loaded?(track.soundcharts_song)
      assert Tracks.count_library(filters) == 2
      assert MapSet.new(Tracks.library_ids(filters)) == MapSet.new([first.id, second.id])
    end

    test "lists present YouTube imports with optional filters and sorting" do
      filed =
        insert(:track,
          status: :present,
          source_playlist: "youtube",
          genre_folder: "mpb",
          youtube_views: 999
        )

      unfiled =
        insert(:track,
          status: :present,
          source_playlist: "youtube",
          genre_folder: nil,
          youtube_views: 10
        )

      insert(:track, status: :present, source_playlist: "import")
      insert(:track, status: :missing, source_playlist: "youtube")

      assert MapSet.new(Enum.map(Tracks.youtube_imports(), & &1.id)) ==
               MapSet.new([filed.id, unfiled.id])

      assert Enum.map(Tracks.youtube_imports(%{sort: :views}), & &1.id) == [filed.id, unfiled.id]
      assert Enum.map(Tracks.youtube_imports(%{unfiled: true}), & &1.id) == [unfiled.id]
    end
  end

  describe "planning and enrichment reads" do
    test "mixing candidates keep the song preload and apply effective BPM and exclusions" do
      resolved =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 125.0)
        )

      detected = insert(:track, status: :present, bpm_detected: 122.0)
      excluded = insert(:track, status: :present, bpm_detected: 123.0)
      outside = insert(:track, status: :present, bpm_manual: 90.0, bpm_detected: 125.0)
      insert(:track, status: :missing, bpm_detected: 125.0)

      all = Tracks.mixing_candidates([excluded.id])

      assert MapSet.new(Enum.map(all, & &1.id)) ==
               MapSet.new([resolved.id, detected.id, outside.id])

      filtered = Tracks.mixing_candidates([excluded.id], bpm_min: 120, bpm_max: 130)
      assert MapSet.new(Enum.map(filtered, & &1.id)) == MapSet.new([resolved.id, detected.id])
      assert Enum.all?(filtered, &Ecto.assoc_loaded?(&1.soundcharts_song))
    end

    test "enrichment backfill reads every linked track, including missing files" do
      present = insert(:track, status: :present, soundcharts_song: build(:soundcharts_song))
      missing = insert(:track, status: :missing, soundcharts_song: build(:soundcharts_song))
      insert(:track, status: :present)

      tracks = Tracks.resolved_with_song()
      assert MapSet.new(Enum.map(tracks, & &1.id)) == MapSet.new([present.id, missing.id])
      assert Enum.all?(tracks, &match?(%Beatgrid.Soundcharts.Song{}, &1.soundcharts_song))
    end
  end

  describe "gold transitions" do
    test "a Soundcharts match clears the rare axis and no match confirms it" do
      matched = insert(:track, gold_status: :candidate)

      assert {:ok, cleared} =
               Tracks.apply_gold_resolve_result(matched, {:ok, %Beatgrid.Soundcharts.Song{}})

      assert is_nil(Tracks.get(cleared.id).gold_status)

      unmatched = insert(:track, gold_status: :candidate)
      assert {:ok, confirmed} = Tracks.apply_gold_resolve_result(unmatched, {:error, :no_match})
      assert Tracks.get(confirmed.id).gold_status == :confirmed
    end

    test "already-linked and other resolution outcomes do not change the track" do
      track = insert(:track, gold_status: :candidate)
      assert {:ok, ^track} = Tracks.apply_gold_resolve_result(track, {:ok, :already_linked})
      assert :ok = Tracks.apply_gold_resolve_result(track, {:error, :budget_exhausted})
      assert :ok = Tracks.apply_gold_resolve_result(track, {:error, :timeout})
      assert Tracks.get(track.id).gold_status == :candidate
    end

    test "marks candidates and preserves an existing automatic or manual decision" do
      track = insert(:track, source_playlist: "youtube", tag_isrc: nil)
      assert {:ok, candidate} = Tracks.maybe_mark_gold_candidate(track)
      assert Tracks.get(track.id).gold_status == :candidate
      assert {:ok, ^candidate} = Tracks.maybe_mark_gold_candidate(candidate)

      confirmed = insert(:track, source_playlist: "youtube", gold_status: :confirmed)
      manual = insert(:track, source_playlist: "youtube", gold_manual: false)
      assert {:ok, ^confirmed} = Tracks.maybe_mark_gold_candidate(confirmed)
      assert {:ok, ^manual} = Tracks.maybe_mark_gold_candidate(manual)
      assert Tracks.get(confirmed.id).gold_status == :confirmed
      assert is_nil(Tracks.get(manual.id).gold_status)
    end
  end

  describe "versions_of/1" do
    test "finds same-song versions across artists by title base" do
      reference =
        insert(:track,
          status: :present,
          tag_artist: "Luiz Gonzaga",
          tag_title: "Asa Branca",
          norm_artist: "luiz gonzaga",
          norm_title: "asa branca",
          content_sha256: "original"
        )

      cover =
        insert(:track,
          status: :present,
          tag_artist: "Dominguinhos",
          tag_title: "Asa Branca (Ao Vivo)",
          norm_artist: "dominguinhos",
          norm_title: "asa branca ao vivo",
          content_sha256: "cover"
        )

      exact_dup =
        insert(:track,
          status: :present,
          tag_artist: "Luiz Gonzaga",
          tag_title: "Asa Branca",
          norm_artist: "luiz gonzaga",
          norm_title: "asa branca",
          content_sha256: "original"
        )

      unrelated =
        insert(:track,
          status: :present,
          tag_artist: "Dominguinhos",
          tag_title: "Qui Nem Jiló",
          norm_artist: "dominguinhos",
          norm_title: "qui nem jilo",
          content_sha256: "other"
        )

      ids = reference |> Tracks.same_song_versions_of() |> Enum.map(& &1.id)

      assert cover.id in ids
      refute reference.id in ids
      refute exact_dup.id in ids
      refute unrelated.id in ids
    end

    test "links different versions of the same song, excluding exact dups + other songs" do
      studio =
        insert(:track,
          status: :present,
          tag_artist: "Gonzaga",
          tag_title: "Asa Branca",
          norm_artist: "gonzaga",
          norm_title: "asa branca",
          content_sha256: "aaa"
        )

      live =
        insert(:track,
          status: :present,
          tag_artist: "Gonzaga",
          tag_title: "Asa Branca (Ao Vivo)",
          norm_artist: "gonzaga",
          norm_title: "asa branca ao vivo",
          content_sha256: "bbb"
        )

      # exact-content dup of the studio (same hash) → belongs in dedup, not versions
      insert(:track,
        status: :present,
        tag_artist: "Gonzaga",
        tag_title: "Asa Branca",
        norm_artist: "gonzaga",
        norm_title: "asa branca",
        content_sha256: "aaa"
      )

      other =
        insert(:track,
          status: :present,
          tag_artist: "Gonzaga",
          tag_title: "Qui Nem Jiló",
          norm_artist: "gonzaga",
          norm_title: "qui nem jilo"
        )

      ids = studio |> Tracks.versions_of() |> Enum.map(& &1.id)

      assert live.id in ids
      refute studio.id in ids
      refute other.id in ids
      # the exact dup (same hash + same norm_title) is not a "version"
      assert [_] = ids
    end

    test "links versions even when the title lives only in the filename (tag_title nil)" do
      studio =
        insert(:track,
          status: :present,
          tag_artist: "Gonzaga",
          tag_title: nil,
          norm_artist: "gonzaga",
          filename: "Gonzaga - Asa Branca.mp3",
          content_sha256: "a"
        )

      live =
        insert(:track,
          status: :present,
          tag_artist: "Gonzaga",
          tag_title: nil,
          norm_artist: "gonzaga",
          filename: "Gonzaga - Asa Branca (Ao Vivo).mp3",
          content_sha256: "b"
        )

      assert [%{id: id}] = Tracks.versions_of(studio)
      assert id == live.id
    end

    test "returns nothing for a track with no artist (avoids the blank-artist bucket)" do
      a = insert(:track, status: :present, tag_artist: nil, norm_artist: "", tag_title: "X")
      insert(:track, status: :present, tag_artist: nil, norm_artist: "", tag_title: "Y")

      assert Tracks.versions_of(a) == []
    end
  end

  describe "markers" do
    test "every edit tells the screens that hold the track, and a refused one says nothing" do
      Playback.subscribe_markers()
      %{id: id} = track = insert(:track, cue_points: [], duration_ms: 200_000)

      edits = [
        &Tracks.add_marker(&1, 30_000),
        &Tracks.set_marker_type(&1, 30_000, "outro"),
        &Tracks.rename_marker(&1, 30_000, "Saída"),
        &Tracks.move_marker(&1, 30_000, 40_000),
        &Tracks.remove_marker(&1, 40_000),
        &Tracks.set_sacred_ending(&1, true, origin: :track_detail)
      ]

      Enum.reduce(edits, track, fn edit, track ->
        assert {:ok, track} = edit.(track)
        assert_received {:markers_changed, ^id}
        track
      end)

      assert {:error, _} = Tracks.add_marker(%{track | content_sha256: "another file"}, 30_000)
      refute_received {:markers_changed, ^id}
    end

    test "add_marker appends a cue point (sorted by position); remove_marker drops it" do
      {:ok, track} = Tracks.upsert_by_path(attrs())

      {:ok, t_1} = Tracks.add_marker(track, 90_000, "refrão")
      {:ok, t_2} = Tracks.add_marker(t_1, 20_000)

      assert Enum.map(t_2.cue_points, & &1["ms"]) == [20_000, 90_000]
      assert Enum.find(t_2.cue_points, &(&1["ms"] == 90_000))["label"] == "refrão"

      {:ok, t_3} = Tracks.remove_marker(t_2, 20_000)
      assert Enum.map(t_3.cue_points, & &1["ms"]) == [90_000]
    end

    test "rename_marker sets the label of the marker at a position (blank clears it)" do
      {:ok, track} = Tracks.upsert_by_path(attrs())
      {:ok, t_1} = Tracks.add_marker(track, 30_000)

      {:ok, t_2} = Tracks.rename_marker(t_1, 30_000, "  drop  ")
      assert [%{"ms" => 30_000, "label" => "drop"}] = t_2.cue_points

      {:ok, t_3} = Tracks.rename_marker(t_2, 30_000, "   ")
      assert [%{"ms" => 30_000, "label" => nil}] = t_3.cue_points

      # An unknown position is a no-op (no crash, list unchanged).
      {:ok, t_4} = Tracks.rename_marker(t_3, 999_999, "x")
      assert Enum.map(t_4.cue_points, & &1["ms"]) == [30_000]
    end

    test "set_marker_type sets the (coerced) type of the marker at a position" do
      {:ok, track} = Tracks.upsert_by_path(attrs())
      {:ok, t_1} = Tracks.add_marker(track, 30_000)

      {:ok, t_2} = Tracks.set_marker_type(t_1, 30_000, "intro")
      assert [%{"ms" => 30_000, "type" => "intro"}] = t_2.cue_points

      {:ok, t_3} = Tracks.set_marker_type(t_2, 30_000, "bogus")
      assert [%{"ms" => 30_000, "type" => "cue"}] = t_3.cue_points

      {:ok, t_4} = Tracks.set_marker_type(t_3, 999_999, "intro")
      assert Enum.map(t_4.cue_points, & &1["ms"]) == [30_000]
    end

    test "replace_auto_markers swaps auto markers but keeps manual ones" do
      {:ok, track} = Tracks.upsert_by_path(attrs())
      {:ok, t_1} = Tracks.add_marker(track, 40_000, "manual")

      auto = fn ms -> %{"ms" => ms, "type" => "intro", "source" => "auto", "label" => nil} end

      {:ok, t_2} = Tracks.replace_auto_markers(t_1, [auto.(5_000)])
      assert Enum.map(t_2.cue_points, & &1["ms"]) == [5_000, 40_000]

      # Re-detecting drops the old auto (5_000) but keeps the manual cue (40_000).
      {:ok, t_3} = Tracks.replace_auto_markers(t_2, [auto.(8_000)])
      assert Enum.map(t_3.cue_points, & &1["ms"]) == [8_000, 40_000]
      assert Enum.find(t_3.cue_points, &(&1["ms"] == 40_000))["label"] == "manual"
    end
  end

  describe "the DJ's own markers" do
    setup do
      {:ok, track} = Tracks.upsert_by_path(Map.put(attrs(), :duration_ms, 200_000))
      %{track: track}
    end

    test "add_marker marks the position with the chosen type", %{track: track} do
      {:ok, track} = Tracks.add_marker(track, 9_000, nil, "outro")
      {:ok, track} = Tracks.add_marker(track, 1_000, nil, "nonsense")

      assert [%{"ms" => 1_000} = cue, %{"ms" => 9_000, "type" => "outro"} = outro] =
               track.cue_points

      assert Marker.type(cue) == "cue"
      refute Marker.auto?(outro)
    end

    test "set_sacred_ending protects and releases the ending", %{track: track} do
      assert {:ok, %{sacred_ending: true} = track} =
               Tracks.set_sacred_ending(track, true, origin: :track_detail)

      assert {:ok, %{sacred_ending: false}} =
               Tracks.set_sacred_ending(track, false, origin: :track_detail)
    end

    test "move_marker keeps the name, makes the marker the DJ's and forgets the old measurement",
         %{track: track} do
      outro = %{
        "ms" => 180_000,
        "type" => "outro",
        "source" => "auto",
        "label" => "Fim",
        "drop_db" => 7.1
      }

      {:ok, track} = Tracks.replace_auto_markers(track, [outro])
      {:ok, track} = Tracks.add_marker(track, 190_000, "depois")
      {:ok, moved} = Tracks.move_marker(track, 180_000, 195_000)

      assert [
               %{"ms" => 190_000},
               %{
                 "ms" => 195_000,
                 "label" => "Fim",
                 "source" => "manual",
                 "detected_ms" => 180_000
               } =
                 point
             ] = moved.cue_points

      refute Map.has_key?(point, "drop_db")

      assert {:error, %Beatgrid.Error{code: :invalid_position}} =
               Tracks.move_marker(moved, 195_000, 200_000)

      assert Tracks.get(track.id).cue_points == moved.cue_points
    end

    test "confirm_marker keeps the position and is a no-op on a manual marker", %{track: track} do
      intro = %{"ms" => 600, "type" => "intro", "source" => "auto", "label" => nil}
      {:ok, track} = Tracks.replace_auto_markers(track, [intro])
      {:ok, track} = Tracks.confirm_marker(track, 600)

      assert [%{"ms" => 600, "source" => "manual", "detected_ms" => 600} = point] =
               track.cue_points

      assert {:ok, %{cue_points: [^point]}} = Tracks.confirm_marker(track, 600)
    end

    test "a remap never overwrites, duplicates or resurrects what the DJ marked, moved or confirmed",
         %{track: track} do
      auto = fn ms, type -> %{"ms" => ms, "type" => type, "source" => "auto", "label" => nil} end
      detection = [auto.(600, "intro"), auto.(60_000, "cue"), auto.(180_000, "outro")]

      {:ok, track} = Tracks.replace_auto_markers(track, detection)
      {:ok, track} = Tracks.confirm_marker(track, 600)
      {:ok, track} = Tracks.move_marker(track, 180_000, 185_000)
      {:ok, track} = Tracks.add_marker(track, 90_000, "meu", "vocal")
      mine = Enum.reject(track.cue_points, &Marker.auto?/1)
      assert length(mine) == 3

      # The detector finds the same three points again, plus a new cue.
      {:ok, remapped} = Tracks.replace_auto_markers(track, detection ++ [auto.(120_000, "cue")])

      assert Enum.reject(remapped.cue_points, &Marker.auto?/1) == mine

      assert remapped.cue_points |> Enum.filter(&Marker.auto?/1) |> Enum.map(& &1["ms"]) ==
               [60_000, 120_000]
    end
  end

  describe "rate_many/2" do
    test "rates the whole selection in one write (batch, not per-track)" do
      a = insert(:track, rating: nil)
      b = insert(:track, rating: 2)
      untouched = insert(:track, rating: 3)
      %{updated_at: stamp_before} = Repo.reload!(a)

      assert {:ok, 2} = Tracks.rate_many([a.id, b.id, Uniq.UUID.uuid7()], 8)

      assert %{rating: 8, updated_at: stamp_after} = Repo.reload!(a)
      assert %{rating: 8} = Repo.reload!(b)
      assert %{rating: 3} = Repo.reload!(untouched)
      assert DateTime.compare(stamp_after, stamp_before) != :lt
      assert {:ok, 0} = Tracks.rate_many([], 5)
    end

    test "refuses a rating outside the 0..10 scale" do
      track = insert(:track)

      assert_raise FunctionClauseError, fn -> Tracks.rate_many([track.id], 11) end
      assert_raise FunctionClauseError, fn -> Tracks.rate_many([track.id], -1) end
    end
  end

  test "marker edits and redetection preserve changes made from another copy of the track" do
    {:ok, original} = Tracks.upsert_by_path(attrs())
    {:ok, _} = Tracks.add_marker(original, 1200, "Entrada")
    {:ok, _} = Tracks.add_marker(original, 8200, "Refrão")
    {:ok, _} = Tracks.rename_marker(original, 1200, "Voz")
    {:ok, updated} = Tracks.replace_auto_markers(original, [%{"ms" => 9000, "source" => "auto"}])

    assert Enum.map(updated.cue_points, &{&1["ms"], &1["label"]}) == [
             {1200, "Voz"},
             {8200, "Refrão"},
             {9000, nil}
           ]

    {:ok, _} = Tracks.remove_marker(original, 8200)
    assert Enum.map(Tracks.get(original.id).cue_points, & &1["ms"]) == [1200, 9000]
  end

  test "redetection keeps an automatic cue explicitly renamed by the DJ only once" do
    {:ok, track} = Tracks.upsert_by_path(attrs())
    intro = %{"type" => "intro", "ms" => 3000, "source" => "auto"}
    {:ok, detected} = Tracks.replace_auto_markers(track, [intro])
    {:ok, _} = Tracks.rename_marker(detected, 3000, "Minha entrada")
    {:ok, again} = Tracks.replace_auto_markers(track, [intro])
    assert [%{"ms" => 3000, "label" => "Minha entrada", "type" => "intro"}] = again.cue_points
    {:ok, _} = Tracks.set_marker_type(again, 3000, "outro")
    {:ok, revised} = Tracks.replace_auto_markers(track, [])
    assert [%{"type" => "outro", "source" => "manual"}] = revised.cue_points
  end

  test "promoting an attached phrase to a standalone vocal keeps one editable label" do
    marker = %{
      "ms" => 0,
      "type" => "intro",
      "source" => "auto",
      "label" => "Cabeça",
      "vocal_source" => "manual",
      "vocal_label" => "Deixa girar"
    }

    track = insert(:track, cue_points: [marker])

    {:ok, vocal} = Tracks.set_marker_type(track, 0, "vocal")
    assert [point] = vocal.cue_points

    assert point == %{
             "ms" => 0,
             "type" => "vocal",
             "source" => "manual",
             "label" => "Deixa girar"
           }

    {:ok, renamed} = Tracks.rename_marker(vocal, 0, "Deixa tocar")
    assert Marker.vocal_label(hd(renamed.cue_points)) == "Deixa tocar"

    {:ok, intro} = Tracks.set_marker_type(renamed, 0, "intro")
    assert [point] = intro.cue_points
    assert Marker.type(point) == "intro"
    assert Marker.vocal_label(point) == "Deixa tocar"
  end

  test "toggle_defect/1 puts the defect mark on and takes every spelling of it off" do
    track = insert(:track, tags: ["Pico da Pista"])

    assert {:ok, marked} = Tracks.toggle_defect(track)
    assert marked.tags == ["Pico da Pista", Health.defect_tag()]
    assert :defective in Health.for_track(marked)

    assert {:ok, %{tags: ["Pico da Pista"]}} = Tracks.toggle_defect(marked)
    assert {:ok, %{tags: []}} = Tracks.toggle_defect(insert(:track, tags: [" Com Defeito "]))
  end
end
