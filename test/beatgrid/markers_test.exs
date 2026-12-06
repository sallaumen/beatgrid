defmodule Beatgrid.MarkersTest do
  use Beatgrid.DataCase, async: true, oban: true

  import Beatgrid.Factory
  import Mox

  setup :verify_on_exit!

  alias Beatgrid.Library.{Marker, Tracks}
  alias Beatgrid.Markers
  alias Beatgrid.Workers.MarkerAnalyzeWorker

  defp auto(ms), do: %{"ms" => ms, "label" => nil, "type" => "intro", "source" => "auto"}
  defp manual(ms), do: %{"ms" => ms, "label" => "x", "type" => "cue", "source" => "manual"}

  test "detect writes intro/outro/section markers as auto, preserving manual ones" do
    track = insert(:track, status: :present, rel_path: "x.mp3")
    {:ok, track} = Tracks.add_marker(track, 40_000, "manual")

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _path ->
      {:ok, %{intro_ms: 5_000, outro_ms: 90_000, beat_ms: 500, bpm: 120.0, sections: [30_000]}}
    end)

    {:ok, updated} = Beatgrid.Markers.detect(track)
    by_ms = Map.new(updated.cue_points, &{&1["ms"], &1})

    assert Marker.type(by_ms[5_000]) == "intro"
    assert Marker.auto?(by_ms[5_000])
    assert Marker.type(by_ms[90_000]) == "outro"
    assert Marker.type(by_ms[30_000]) == "cue"
    assert Marker.auto?(by_ms[30_000])

    # The pre-existing manual marker is untouched.
    assert by_ms[40_000]["label"] == "manual"
    refute Marker.auto?(by_ms[40_000])
  end

  test "uses the first shared timed lyric at both launches and leaves unrelated manual cues alone" do
    lyrics =
      "[00:17.60]Abre a roda\n[01:01.35]Abre a roda\n[00:20.30]Vem dançar\n[01:04.10]Vem dançar"

    track = insert(:track, duration_ms: 100_000, raw_tags: %{"lyrics" => lyrics})
    {:ok, track} = Tracks.add_marker(track, 19_000, "Virada da zabumba")

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _path ->
      {:ok,
       %{
         intro_ms: 200,
         outro_ms: 90_000,
         beat_ms: 500,
         sections: [20_000],
         repeats: [%{"ms" => 18_000, "repeat_ms" => 61_700}]
       }}
    end)

    {:ok, updated} = Markers.detect(track)
    cue = Enum.find(updated.cue_points, &(&1["source"] == "auto" and &1["type"] == "cue"))
    assert %{"ms" => 17_600, "repeat_ms" => 61_350, "role" => "repeated_vocal"} = cue

    assert Enum.any?(
             updated.cue_points,
             &(&1["ms"] == 19_000 and &1["label"] == "Virada da zabumba")
           )

    refute Enum.any?(updated.cue_points, &(&1["ms"] == 20_000))
  end

  test "analysis finishing after a chorus review preserves co-located structural roles and one vocal" do
    track = insert(:track, cue_points: [Marker.vocal(1_000, "Vem")], duration_ms: 20_000)

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _ ->
      assert {:ok, _} = Markers.ChorusReview.confirm(track, nil, 1_000, origin: :user)
      {:ok, %{intro_ms: 1_000, outro_ms: 1_000, sections: [1_000]}}
    end)

    assert {:ok, updated} = Markers.detect(track)

    assert Enum.map(updated.cue_points, &{Marker.type(&1), Marker.source(&1)}) ==
             [{"cue", "manual"}, {"intro", "auto"}, {"outro", "auto"}]

    assert Enum.map(updated.cue_points, &Marker.vocal_label/1) == ["Vem", nil, nil]
    assert [%{"ms" => 1_000, "role" => "chorus"} | _] = updated.cue_points
  end

  test "a confirmed relocation suppresses its old automatic cue while retaining a co-located intro and a reviewed vocal" do
    corrected = %{
      "ms" => 12_000,
      "type" => "cue",
      "source" => "manual",
      "role" => "chorus",
      "detected_ms" => 14_000,
      "label" => "Refrão"
    }

    track = insert(:track, cue_points: [corrected, Marker.vocal(16_000, "Continua a voz")])

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _ ->
      {:ok,
       %{intro_ms: 14_000, beat_ms: 500, repeats: [%{"ms" => 14_000, "repeat_ms" => 40_000}]}}
    end)

    {:ok, updated} = Markers.detect(track)
    assert [^corrected, intro, vocal] = updated.cue_points
    assert intro["type"] == "intro"
    assert Marker.vocal_label(vocal) == "Continua a voz"
  end

  test "when the acoustic change is inside a sung passage the cue goes back to the first shared line" do
    lyrics =
      "[00:12.00]Primeiro verso\n[00:15.00]Chama meu bem\n[00:19.00]A roda girou\n" <>
        "[01:02.00]Outro verso\n[01:05.30]Chama meu bem\n[01:09.20]A roda girou"

    track = insert(:track, raw_tags: %{"lyrics" => lyrics}, duration_ms: 90_000)

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _ ->
      {:ok, %{beat_ms: 500, repeats: [%{"ms" => 19_200, "repeat_ms" => 69_400}]}}
    end)

    {:ok, updated} = Markers.detect(track)

    assert [%{"ms" => 15_000, "repeat_ms" => 65_300, "role" => "repeated_vocal"}] =
             updated.cue_points
  end

  test "with a transcript only a repeat sung with the same words at both launches is offered" do
    track = insert(:track, duration_ms: 120_000)

    heard =
      for {ms, label} <- [
            {10_000, "Primeiro verso"},
            {15_000, "Chama meu bem"},
            {19_000, "A roda girou"},
            {40_000, "Segundo verso"},
            {62_000, "Terceiro verso"},
            {65_300, "Chama meu bem"},
            {69_200, "A roda girou"}
          ],
          do: %{"ms" => ms, "end_ms" => ms + 2_000, "label" => label}

    {:ok, _} =
      Beatgrid.Lyrics.save_transcript(
        %{track_id: track.id, sha256: "abc", file: %{}, lines: heard},
        origin: :transcription
      )

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _ ->
      {:ok,
       %{
         beat_ms: 500,
         repeats: [
           # Same accompaniment under two different verses.
           %{"ms" => 10_200, "repeat_ms" => 40_100},
           %{"ms" => 19_200, "repeat_ms" => 69_400}
         ]
       }}
    end)

    {:ok, updated} = Markers.detect(track)

    assert [%{"ms" => 15_000, "repeat_ms" => 65_300, "role" => "repeated_vocal"}] =
             updated.cue_points
  end

  test "one matching timestamp and an untimed lyric cannot turn a structural repeat into a vocal cue" do
    track =
      insert(:track,
        duration_ms: 90_000,
        cue_points: [Marker.vocal(21_000, "Toca de novo")],
        raw_tags: %{"lyrics" => "Toca de novo\nToca de novo"}
      )

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _ ->
      {:ok, %{beat_ms: 500, repeats: [%{"ms" => 20_900, "repeat_ms" => 46_120}]}}
    end)

    {:ok, updated} = Markers.detect(track)
    assert [%{"ms" => 20_900, "role" => "repeated_section"}, vocal] = updated.cue_points
    assert Marker.vocal_label(vocal) == "Toca de novo"
  end

  test "a reviewed word added during analysis supplies both exact onsets" do
    track = insert(:track, cue_points: [Marker.vocal(15_000, "Balança")])

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _ ->
      {:ok, stored} = Tracks.add_marker(track, 35_100, "Balança")
      {:ok, _} = Tracks.set_marker_type(stored, 35_100, "vocal")
      {:ok, %{beat_ms: 500, repeats: [%{"ms" => 15_230, "repeat_ms" => 35_210}]}}
    end)

    {:ok, updated} = Markers.detect(track)
    assert [matched, preserved] = updated.cue_points
    assert %{"ms" => 15_000, "repeat_ms" => 35_100, "role" => "repeated_vocal"} = matched
    assert Marker.vocal_label(matched) == "Balança"
    assert Marker.vocal_label(preserved) == "Balança"
  end

  test "detect surfaces the port error" do
    track = insert(:track, status: :present, rel_path: "x.mp3")

    expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _path -> {:error, :boom} end)

    assert {:error, :boom} = Beatgrid.Markers.detect(track)
  end

  describe "bulk mapping" do
    test "unmapped tracks and progress follow marker origin and only include present files" do
      assert Markers.progress() == %{mapped: 0, total: 0}

      mixed = [manual(1000), auto(500), auto(1500)]

      legacy = [
        %{"ms" => 900},
        %{"source" => nil},
        %{"source" => ["auto"]},
        %{"source" => "AUTO"}
      ]

      insert(:track, status: :present, rel_path: "mapped.mp3", cue_points: mixed)
      manual = insert(:track, status: :present, rel_path: "z.mp3", cue_points: [manual(1000)])
      empty = insert(:track, status: :present, rel_path: "c.mp3", cue_points: [])
      old = insert(:track, status: :present, rel_path: "b.mp3", cue_points: legacy)
      unscanned = insert(:track, status: :present, rel_path: "a.mp3", cue_points: nil)
      insert(:track, status: :missing, rel_path: "missing.mp3", cue_points: [])
      insert(:track, status: :quarantined, rel_path: "quarantined.mp3", cue_points: mixed)

      assert Markers.unmapped_ids() == [unscanned.id, old.id, empty.id, manual.id]
      assert Markers.unmapped_count() == 4
      assert Markers.progress() == %{mapped: 1, total: 5}
    end

    test "detect broadcasts a progress tick for the Painel's live bar" do
      :ok = Markers.subscribe()
      track = insert(:track, status: :present, rel_path: "tick.mp3")

      expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _path ->
        {:ok, %{intro_ms: 1_000, outro_ms: 2_000, sections: []}}
      end)

      {:ok, _} = Markers.detect(track)
      assert_receive {:markers_tick}
    end

    test "a ghost track (file deleted outside the app) cancels the job, never retries" do
      track = insert(:track, status: :present, rel_path: "ghost.mp3")
      expect(Beatgrid.Audio.MarkerDetectorMock, :detect, fn _path -> {:error, :enoent} end)

      assert {:cancel, :file_missing} =
               MarkerAnalyzeWorker.perform(%Oban.Job{args: %{"track_id" => track.id}})
    end

    test "enqueue_unmapped enqueues one MarkerAnalyzeWorker per unmapped track" do
      t_1 = insert(:track, status: :present, rel_path: "a.mp3", cue_points: [])
      t_2 = insert(:track, status: :present, rel_path: "b.mp3", cue_points: [manual(1000)])
      _mapped = insert(:track, status: :present, rel_path: "c.mp3", cue_points: [auto(500)])

      assert {:ok, 2} = Markers.enqueue_unmapped()

      assert_enqueued(worker: MarkerAnalyzeWorker, args: %{track_id: t_1.id})
      assert_enqueued(worker: MarkerAnalyzeWorker, args: %{track_id: t_2.id})

      # still queued: asking again counts no new job
      assert {:ok, 0} = Markers.enqueue_unmapped()
      assert {:ok, 1} = Markers.enqueue_all()
    end

    test "enqueue_all re-enqueues every present track, mapped or not (detector rollout)" do
      fresh = insert(:track, status: :present, rel_path: "f.mp3", cue_points: [])
      mapped = insert(:track, status: :present, rel_path: "m.mp3", cue_points: [auto(500)])
      _absent = insert(:track, status: :quarantined, rel_path: "q.mp3", cue_points: [])

      assert {:ok, 2} = Markers.enqueue_all()

      assert_enqueued(worker: MarkerAnalyzeWorker, args: %{track_id: fresh.id})
      assert_enqueued(worker: MarkerAnalyzeWorker, args: %{track_id: mapped.id})
    end

    test "progress and queued_count feed the Painel's live bar" do
      insert(:track, status: :present, rel_path: "done.mp3", cue_points: [auto(500)])
      pending = insert(:track, status: :present, rel_path: "todo.mp3", cue_points: [])

      assert Markers.progress() == %{mapped: 1, total: 2}
      assert Markers.queued_count() == 0

      {:ok, _job} = MarkerAnalyzeWorker.enqueue(pending.id)
      assert Markers.queued_count() == 1
    end
  end
end
