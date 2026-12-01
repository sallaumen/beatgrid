defmodule Beatgrid.VocalReviewTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.LyricTranscriberMock
  alias Beatgrid.{Error, Playback, Repo}
  alias Beatgrid.Library.{Marker, TrackLyricsQuery, Tracks}
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.VocalReview
  alias Beatgrid.Workers.VocalReviewWorker

  @moduletag :tmp_dir
  setup :isolate_library_root

  setup %{tmp_dir: root} do
    track = insert(:track, rel_path: "ensaio.wav", duration_ms: 90_000)
    path = Path.join(root, track.rel_path)
    File.write!(path, "primeira gravação")
    %{track: track, path: path}
  end

  test "a review begins only on request and two requests share one unfinished job", %{
    track: track
  } do
    assert :idle = VocalReview.status(track)
    assert {:ok, job} = VocalReview.enqueue(track)
    assert {:ok, again} = VocalReview.enqueue(track)
    assert again.id == job.id
    assert :running = VocalReview.status(track)
  end

  test "completed recognition stays pending until the DJ confirms the exact timed line", %{
    track: track,
    path: path
  } do
    line = %{"ms" => 9_000, "label" => "Luz no salão"}
    expect(LyricTranscriberMock, :transcribe, fn ^path -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    assert {:ready, [^line]} = VocalReview.status(Tracks.get(track.id))
    assert Tracks.get(track.id).cue_points == []

    assert {:error, %{code: :preview_changed}} =
             VocalReview.confirm(track, 9_000, "Outra frase", origin: :user)

    assert {:ok, updated} = VocalReview.confirm(track, 9_000, "Luz no salão", origin: :user)

    assert [%{"type" => "vocal", "ms" => 9_000, "label" => "Luz no salão", "source" => "manual"}] =
             updated.cue_points

    assert {:ok, repeated} = VocalReview.confirm(track, 9_000, "Luz no salão", origin: :user)
    assert repeated.cue_points == updated.cue_points
    assert File.read!(path) == "primeira gravação"
  end

  test "a reviewed line on the first downbeat shares the detected intro and survives a new analysis",
       %{track: track} do
    intro = %{"ms" => 0, "label" => "Entrada", "type" => "intro", "source" => "auto"}
    {:ok, _} = Tracks.replace_auto_markers(track, [intro])
    line = %{"ms" => 0, "label" => "Luz no salão"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    assert {:ok, updated} = VocalReview.confirm(track, 0, "Luz no salão", origin: :user)
    assert [joined] = updated.cue_points
    assert Map.take(joined, Map.keys(intro)) == intro
    assert Marker.vocal_label(joined) == "Luz no salão"

    section = Map.put(intro, "type", "cue")
    assert {:ok, same} = Tracks.replace_auto_markers(updated, [intro, section])
    assert same.cue_points == [joined, section]
    assert {:ok, edited} = Tracks.rename_vocal_marker(same, 0, "O sol do salão")
    assert {:ok, shifted} = Tracks.replace_auto_markers(edited, [Map.put(intro, "ms", 4000)])

    assert [
             %{"type" => "vocal", "source" => "manual", "label" => "O sol do salão", "ms" => 0},
             %{"type" => "intro", "ms" => 4000}
           ] = shifted.cue_points

    assert {:ok, reunited} = Tracks.replace_auto_markers(shifted, [intro])
    assert [again] = reunited.cue_points
    assert Marker.vocal_label(again) == "O sol do salão"
    assert {:ok, removed} = Tracks.remove_vocal_marker(reunited, 0)
    assert removed.cue_points == [intro]
  end

  test "a coincident boundary cannot hide a previously confirmed vocal from a retry", %{
    track: track
  } do
    intro = %{"ms" => 9000, "type" => "intro", "source" => "manual"}

    chorus =
      Marker.with_vocal(
        %{"ms" => 9000, "type" => "cue", "role" => "chorus", "source" => "manual"},
        "Primeira voz"
      )

    track = track |> Ecto.Changeset.change(cue_points: [intro, chorus]) |> Repo.update!()
    line = %{"ms" => 9000, "label" => "Outra frase"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    assert {:error, %{code: :marker_conflict}} =
             VocalReview.confirm(track, 9000, "Outra frase", origin: :user)

    assert Tracks.get(track.id).cue_points == [intro, chorus]
  end

  test "an occupied position and a replaced recording cannot receive a pending cue", %{
    track: track,
    path: path
  } do
    line = %{"ms" => 9_000, "label" => "Luz no salão"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    {:ok, first} = Tracks.add_marker(track, 9_000, "Virada")
    {:ok, occupied} = Tracks.set_marker_type(first, 9_000, "vocal")

    assert {:error, %{code: :marker_conflict}} =
             VocalReview.confirm(track, 9_000, "Luz no salão", origin: :user)

    assert Tracks.get(track.id).cue_points == occupied.cue_points

    {:ok, _} = Tracks.remove_marker(track, 9_000)
    timestamp = File.stat!(path, time: :posix).mtime
    old_size = File.stat!(path).size
    File.write!(path, String.duplicate("x", old_size))
    File.touch!(path, timestamp)

    assert {:error, %{code: :preview_changed}} =
             VocalReview.confirm(track, 9_000, "Luz no salão", origin: :user)

    assert Tracks.get(track.id).cue_points == []
  end

  test "a replacement during recognition invalidates every pending line", %{
    track: track,
    path: path
  } do
    expect(LyricTranscriberMock, :transcribe, fn _ ->
      File.write!(path, "outra gravação")
      {:ok, [%{"ms" => 9_000, "label" => "Luz no salão"}]}
    end)

    {:ok, _} = VocalReview.enqueue(track)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:error, %{code: :preview_changed}} = VocalReview.status(track)
  end

  test "missing setup cancels without storing adapter output in job errors", %{track: track} do
    expect(LyricTranscriberMock, :transcribe, fn _ ->
      {:error, Error.new(:missing_model, "texto reservado", %{stderr: "texto reservado"})}
    end)

    {:ok, job} = VocalReview.enqueue(track)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:error, %{code: :missing_model}} = VocalReview.status(track)
    refute inspect(Repo.reload!(job).errors) =~ "texto reservado"
  end

  test "oversize, out-of-track and duplicate candidates do not leak into the pending preview", %{
    track: track
  } do
    valid = %{"ms" => 4000, "label" => "De manhã"}

    expect(LyricTranscriberMock, :transcribe, fn _ ->
      {:ok,
       [
         %{"ms" => -10, "label" => "Antes"},
         valid,
         %{"ms" => 4000, "label" => "Ambíguo"},
         %{"ms" => 10, "label" => String.duplicate("x", 1000)},
         %{"ms" => 20, "label" => "  "},
         %{"ms" => 90_000, "label" => "Depois"}
       ]}
    end)

    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, [^valid]} = VocalReview.status(track)
  end

  test "an in-flight transcription yields to playback and another track waits for the recognizer",
       %{track: track, path: path} do
    caller = self()

    expect(LyricTranscriberMock, :transcribe, fn _ ->
      send(caller, {:transcribing, self()})

      receive do
        :finish -> {:ok, []}
      end
    end)

    {:ok, job} = VocalReview.enqueue(track)
    other = insert(:track, rel_path: "outro-ensaio.wav")
    File.cp!(path, Path.join(Path.dirname(path), other.rel_path))
    {:ok, next_job} = VocalReview.enqueue(other)
    next_job = Repo.reload!(next_job)
    persisted = Repo.reload!(job)
    executing = Task.async(fn -> VocalReviewWorker.perform(persisted) end)
    assert_receive {:transcribing, pid}, 2_000
    ref = Process.monitor(pid)
    assert {:snooze, _} = VocalReviewWorker.perform(next_job)
    :ok = QuietMode.activate()

    try do
      assert {:snooze, _} = Task.await(executing, 2_000)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      assert {:snooze, _} = VocalReviewWorker.perform(next_job)
    after
      QuietMode.deactivate()
    end
  end

  test "saved lyrics are announced so a loaded booth deck can show them", %{track: track} do
    line = %{"ms" => 9_000, "label" => "Luz no salão"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    :ok = VocalReview.subscribe()
    {:ok, _} = VocalReview.enqueue(track)
    track_id = track.id
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    assert_receive {:lyrics_changed, ^track_id}
    assert [^line] = VocalReview.lyrics(track_id)
  end

  test "stored lines keep where the singer stops and how long the voice rests", %{track: track} do
    sung = %{
      "ms" => 9_000,
      "end_ms" => 11_500,
      "voice_end_ms" => 11_200,
      "gap_ms" => 1_400,
      "label" => "Luz no salão"
    }

    odd = %{
      "ms" => 20_000,
      "end_ms" => 21_000,
      "voice_end_ms" => 19_000,
      "gap_ms" => -3,
      "label" => "Fim"
    }

    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [sung, odd]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    assert [^sung, %{"ms" => 20_000, "end_ms" => 21_000, "label" => "Fim"} = kept] =
             VocalReview.lyrics(track)

    refute Map.has_key?(kept, "voice_end_ms") or Map.has_key?(kept, "gap_ms")
  end

  test "transcribed lyrics outlive the job history and keep each line's end", %{track: track} do
    line = %{"ms" => 9_000, "end_ms" => 11_500, "label" => "Luz no salão"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    Repo.delete_all(Oban.Job)

    assert {:ready, [^line]} = VocalReview.status(track)
    assert {:ok, updated} = VocalReview.confirm(track, 9_000, "Luz no salão", origin: :user)
    assert [%{"type" => "vocal", "ms" => 9_000}] = updated.cue_points
  end

  test "a retry over the same recording reuses its lyrics without running the recognizer", %{
    track: track,
    path: path
  } do
    line = %{"ms" => 4_000, "label" => "De manhã"}
    expect(LyricTranscriberMock, :transcribe, 1, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    File.touch!(path, File.stat!(path, time: :posix).mtime + 60)
    assert {:error, %{code: :preview_changed}} = VocalReview.status(track)

    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, [^line]} = VocalReview.status(track)
  end

  test "the booth reads stored lyrics even after the recording is touched", %{
    track: track,
    path: path
  } do
    assert VocalReview.lyrics(track) == []
    assert VocalReview.lyrics(nil) == []

    line = %{"ms" => 2_000, "end_ms" => 4_000, "label" => "Vem dançar"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    # A gain write changes the stat signature but not where the words fall.
    File.touch!(path, File.stat!(path, time: :posix).mtime + 60)
    assert VocalReview.lyrics(track) == [line]
  end

  test "a batch queues only present recordings that still need lyrics", %{
    track: done,
    tmp_dir: root
  } do
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, []} end)
    {:ok, _} = VocalReview.enqueue(done)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

    waiting = insert(:track, rel_path: "espera.wav")
    File.write!(Path.join(root, waiting.rel_path), "outra gravação")
    missing = insert(:track, rel_path: "sumiu.wav", status: :missing)
    absent = insert(:track, rel_path: "sem-arquivo.wav")

    assert {:ok, 1} = VocalReview.enqueue_tracks([done, waiting, missing, absent])
    assert :running = VocalReview.status(waiting)
    assert {:ok, 1} = VocalReview.enqueue_pending()
    assert %{transcribed: 1, total: 3} = VocalReview.progress()
  end

  test "a set batch reads the stored files in one query, however many recordings", %{
    track: first,
    tmp_dir: root
  } do
    others =
      for n <- 1..3 do
        track = insert(:track, rel_path: "lote-#{n}.wav")
        File.write!(Path.join(root, track.rel_path), "gravação #{n}")
        track
      end

    test_pid = self()
    handler_id = "lyrics-batch-query-count-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:beatgrid, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if self() == test_pid and meta.source == "track_lyrics",
            do: send(test_pid, :lyrics_query)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, 4} = VocalReview.enqueue_tracks([first | others])
    assert_received :lyrics_query
    refute_received :lyrics_query
  end

  test "a batch that could not queue every recording says how many stayed out", %{
    track: first,
    tmp_dir: root
  } do
    second = insert(:track, rel_path: "recusada.wav")
    File.write!(Path.join(root, second.rel_path), "outra gravação")
    refused = second.id

    Mimic.stub(VocalReviewWorker, :enqueue, fn
      ^refused -> {:error, :refused}
      id -> Mimic.call_original(VocalReviewWorker, :enqueue, [id])
    end)

    for result <- [VocalReview.enqueue_tracks([first, second]), VocalReview.enqueue_pending()] do
      assert {:error, %Error{code: :enqueue_failed, details: %{queued: 1, failed: 1}} = error} =
               result

      assert error.message =~ "1 faixa(s) não entraram na fila de letras"
    end

    assert :running = VocalReview.status(first)
  end

  test "the library batch also queues lyrics made from an older file", %{
    track: track,
    path: path
  } do
    old = %{"ms" => 1_000, "label" => "Antes do ganho"}
    new = %{"ms" => 1_000, "label" => "Depois do ganho"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [old]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ok, 0} = VocalReview.enqueue_pending()
    assert %{transcribed: 1, total: 1} = VocalReview.progress()

    # A gain write rewrites the bytes: the stored lines can no longer be confirmed.
    File.write!(path, "primeira gravação com ganho")
    assert %{transcribed: 0, total: 1} = VocalReview.progress()
    assert {:ok, 1} = VocalReview.enqueue_pending()

    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [new]} end)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, [^new]} = VocalReview.status(track)
    assert %{transcribed: 1, total: 1} = VocalReview.progress()
  end

  test "a recording the recognizer cannot use is settled until its file changes", %{
    track: track,
    path: path
  } do
    :ok = VocalReview.subscribe()
    track_id = track.id

    for code <- ~w(track_too_long decode_failed invalid_transcript)a do
      File.write!(path, "gravação #{code}")
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:error, Error.new(code, "x")} end)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{cancelled: 1} = Oban.drain_queue(queue: :lyrics)
      # A deck holding stale lines drops them; Manutenção counts the track as settled.
      assert_receive {:lyrics_changed, ^track_id}

      assert {:error, %{code: ^code}} = VocalReview.status(track)
      assert VocalReview.lyrics(track) == []

      assert {:error, %{code: :preview_changed}} =
               VocalReview.confirm(track, 0, "x", origin: :user)

      assert {:ok, 0} = VocalReview.enqueue_pending()
      assert {:ok, 0} = VocalReview.enqueue_tracks([track])
      assert %{transcribed: 1, total: 1} = VocalReview.progress()
    end

    # Same bytes under a new stat: the retry settles again without the recognizer.
    File.touch!(path, File.stat!(path, time: :posix).mtime + 60)
    assert {:ok, 1} = VocalReview.enqueue_pending()
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, []} = VocalReview.status(track)

    File.write!(path, "gravação consertada")
    assert {:ok, 1} = VocalReview.enqueue_pending()
  end

  test "new bytes the recognizer cannot use keep the heard lines and settle that file", %{
    track: track,
    path: path
  } do
    line = %{"ms" => 2_000, "label" => "Vem dançar"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    {:ok, _} = VocalReview.correct_line(track, 2_000, "Vem dançar forró", origin: :user)
    kept = [%{"ms" => 2_000, "label" => "Vem dançar forró", "edited" => true}]

    for code <- ~w(decode_failed invalid_transcript)a do
      # A gain write changes the bytes; the recognizer then refuses them.
      File.write!(path, "gravação com ganho #{code}")
      assert %{transcribed: 0, total: 1} = VocalReview.progress()
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:error, Error.new(code, "x")} end)
      assert {:ok, 1} = VocalReview.enqueue_pending()
      assert %{cancelled: 1} = Oban.drain_queue(queue: :lyrics)

      assert VocalReview.lyrics(track) == kept
      assert {:error, %{code: ^code}} = VocalReview.status(track)

      # Settled for this file: a batch neither decodes it again nor waits for it.
      assert %{transcribed: 1, total: 1} = VocalReview.progress()
      assert {:ok, 0} = VocalReview.enqueue_pending()
      assert {:ok, 0} = VocalReview.enqueue_tracks([track])

      # The lines were heard in other bytes, so none becomes a cue of these.
      assert {:error, %{code: :preview_changed}} =
               VocalReview.confirm(track, 2_000, "Vem dançar forró", origin: :user)
    end

    # The DJ asking again is a real retry, and the correction rides the new transcript.
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, ^kept} = VocalReview.status(track)
    assert {:ok, _} = VocalReview.confirm(track, 2_000, "Vem dançar forró", origin: :user)
  end

  test "a passing failure keeps the heard lines and leaves the new file pending", %{
    track: track,
    path: path
  } do
    line = %{"ms" => 2_000, "label" => "Vem dançar"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    :ok = VocalReview.subscribe()

    File.write!(path, "gravação com ganho")
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:error, Error.new(:timeout, "x")} end)
    {:ok, _} = VocalReview.enqueue(track)
    Oban.drain_queue(queue: :lyrics)

    assert VocalReview.lyrics(track) == [line]
    refute_received {:lyrics_changed, _}
    assert %{transcribed: 0, total: 1} = VocalReview.progress()
  end

  test "asking again for a recording settled without lyrics runs the recognizer again", %{
    track: track
  } do
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:error, Error.new(:decode_failed, "x")} end)

    {:ok, _} = VocalReview.enqueue(track)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :lyrics)
    assert VocalReview.lyrics(track) == []
    # The batch leaves a settled recording alone; only the DJ's own request retries it.
    assert {:ok, 0} = VocalReview.enqueue_pending()

    line = %{"ms" => 2_000, "label" => "Vem dançar"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, [^line]} = VocalReview.status(track)
  end

  test "a setup or timing failure leaves the recording pending", %{track: track} do
    {:ok, job} = VocalReview.enqueue(track)
    job = Repo.reload!(job)

    for code <- ~w(missing_executable missing_model timeout workspace_error)a do
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:error, Error.new(code, "x")} end)
      assert {_, ^code} = VocalReview.transcribe(job)
    end

    Repo.delete_all(Oban.Job)

    assert VocalReview.lyrics(track) == []
    assert %{transcribed: 0, total: 1} = VocalReview.progress()
    assert {:ok, 1} = VocalReview.enqueue_pending()
  end

  test "a line that ends where it starts keeps no end", %{track: track} do
    expect(LyricTranscriberMock, :transcribe, fn _ ->
      {:ok, [%{"ms" => 5_000, "end_ms" => 5_000, "label" => "Ê"}]}
    end)

    {:ok, _} = VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert {:ready, [line]} = VocalReview.status(track)
    assert line == %{"ms" => 5_000, "label" => "Ê"}
  end

  describe "correct_line/4" do
    setup %{track: track} do
      lines = [
        %{"ms" => 4_000, "end_ms" => 7_000, "label" => "Vem dançar"},
        %{"ms" => 9_000, "end_ms" => 12_000, "voice_end_ms" => 11_500, "label" => "Lua no salão"}
      ]

      expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, lines} end)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
      :ok = VocalReview.subscribe()
      :ok = Playback.subscribe_markers()
      %{lines: lines}
    end

    test "the DJ's words replace the heard ones, keep the timing and reach the booth", %{
      track: track,
      path: path,
      lines: [first, second]
    } do
      track_id = track.id

      assert {:ok, lyrics} =
               VocalReview.correct_line(track, 9_000, "  Luz no salão ", origin: :user)

      corrected = Map.merge(second, %{"label" => "Luz no salão", "edited" => true})
      assert lyrics.lines == [first, corrected]
      assert VocalReview.lyrics(track) == [first, corrected]
      assert {:ready, [^first, ^corrected]} = VocalReview.status(track)
      assert_receive {:lyrics_changed, ^track_id}
      refute_received {:markers_changed, _}
      assert File.read!(path) == "primeira gravação"

      assert %{^track_id => [%{ms: 9_000, label: "Luz no salão"}]} =
               TrackLyricsQuery.matching_lines("luz no salao")
    end

    test "a blank or oversize phrase, an unknown line and a missing origin change nothing", %{
      track: track,
      lines: lines
    } do
      for text <- ["   ", String.duplicate("a", 241)] do
        assert {:error, %Error{code: :invalid_line}} =
                 VocalReview.correct_line(track, 9_000, text, origin: :user)
      end

      assert {:error, %Error{code: :preview_changed}} =
               VocalReview.correct_line(track, 9_001, "Luz no salão", origin: :user)

      assert {:error, %Error{code: :preview_changed}} =
               VocalReview.correct_line(track, 9_000, "Luz no salão", [])

      moved = %{track | rel_path: "outra.wav"}

      assert {:error, %Error{code: :preview_changed}} =
               VocalReview.correct_line(moved, 9_000, "Luz no salão", origin: :user)

      assert VocalReview.lyrics(track) == lines
      refute_received {:lyrics_changed, _}
    end

    test "saving the same words is not a correction", %{track: track, lines: lines} do
      assert {:ok, %{lines: ^lines}} =
               VocalReview.correct_line(track, 9_000, "Lua no salão", origin: :user)

      refute_received {:lyrics_changed, _}
    end

    test "a cue confirmed from the misheard words follows the correction", %{track: track} do
      track_id = track.id
      {:ok, _} = VocalReview.confirm(track, 9_000, "Lua no salão", origin: :user)
      assert_receive {:markers_changed, ^track_id}

      assert {:ok, _} = VocalReview.correct_line(track, 9_000, "Luz no salão", origin: :user)

      assert [
               %{
                 "type" => "vocal",
                 "ms" => 9_000,
                 "label" => "Luz no salão",
                 "source" => "manual"
               }
             ] =
               Tracks.get(track_id).cue_points

      assert_receive {:markers_changed, ^track_id}
      assert_receive {:lyrics_changed, ^track_id}
    end

    test "a cue the DJ already reworded keeps its own words", %{track: track} do
      intro = %{"ms" => 9_000, "type" => "intro", "source" => "manual"}
      track = track |> Ecto.Changeset.change(cue_points: [intro]) |> Repo.update!()
      {:ok, confirmed} = VocalReview.confirm(track, 9_000, "Lua no salão", origin: :user)
      {:ok, renamed} = Tracks.rename_vocal_marker(confirmed, 9_000, "Refrão da luz")
      assert_receive {:markers_changed, _}

      assert {:ok, _} = VocalReview.correct_line(track, 9_000, "Luz no salão", origin: :user)
      assert Tracks.get(track.id).cue_points == renamed.cue_points
      refute_received {:markers_changed, _}

      # A phrase riding a structural point follows too, and the point keeps its role.
      {:ok, _} = VocalReview.confirm(track, 4_000, "Vem dançar", origin: :user)
      {:ok, shared} = Tracks.set_marker_type(Tracks.get(track.id), 4_000, "outro")
      assert {:ok, _} = VocalReview.correct_line(shared, 4_000, "Vem dançar forró", origin: :user)
      point = Enum.find(Tracks.get(track.id).cue_points, &(&1["ms"] == 4_000))
      assert {"outro", "Vem dançar forró"} = {point["type"], Marker.vocal_label(point)}
    end

    test "a correction survives a new transcription of a changed file", %{
      track: track,
      path: path
    } do
      {:ok, _} = VocalReview.correct_line(track, 9_000, "Luz no salão", origin: :user)
      {:ok, _} = VocalReview.correct_line(track, 4_000, "Vem dançar forró", origin: :user)

      # A gain write: new bytes, the recognizer shifts one line a little and misses the other.
      File.write!(path, "gravação com ganho")
      heard = [%{"ms" => 9_240, "end_ms" => 12_300, "label" => "Lua no salão"}]
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, heard} end)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

      assert {:ready,
              [
                %{
                  "ms" => 4_000,
                  "end_ms" => 7_000,
                  "label" => "Vem dançar forró",
                  "edited" => true
                },
                %{"ms" => 9_240, "end_ms" => 12_300, "label" => "Luz no salão", "edited" => true}
              ]} = VocalReview.status(track)

      # Same bytes under a new stat reuse the stored lines, corrections included.
      File.touch!(path, File.stat!(path, time: :posix).mtime + 60)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
      assert {:ready, [%{"edited" => true}, %{"edited" => true}]} = VocalReview.status(track)

      # A new transcript that hears nothing still keeps what the DJ wrote.
      File.write!(path, "outra gravação")
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, []} end)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

      assert ["Vem dançar forró", "Luz no salão"] =
               Enum.map(VocalReview.lyrics(track), & &1["label"])
    end

    test "a correction made while the recognizer runs is not overwritten by its result", %{
      track: track,
      path: path,
      lines: lines
    } do
      File.write!(path, "gravação com ganho")

      expect(LyricTranscriberMock, :transcribe, fn _ ->
        {:ok, _} = VocalReview.correct_line(track, 9_000, "Luz no salão", origin: :user)
        {:ok, lines}
      end)

      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

      assert [_, %{"ms" => 9_000, "label" => "Luz no salão", "edited" => true}] =
               VocalReview.lyrics(track)
    end
  end
end
