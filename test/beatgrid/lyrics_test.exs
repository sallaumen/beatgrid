defmodule Beatgrid.LyricsTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.LyricTranscriberMock
  alias Beatgrid.{Error, Lyrics, Playback, Repo, VocalReview}
  alias Beatgrid.Library.{Marker, TrackLyricsQuery, Tracks}

  @moduletag :tmp_dir
  setup :isolate_library_root

  setup %{tmp_dir: root} do
    track = insert(:track, rel_path: "ensaio.wav", duration_ms: 90_000)
    path = Path.join(root, track.rel_path)
    File.write!(path, "primeira gravação")
    %{track: track, path: path}
  end

  test "lines/1 is empty for no track and for one never transcribed", %{track: track} do
    assert Lyrics.lines(nil) == []
    assert Lyrics.lines(track) == []
    assert Lyrics.lines(track.id) == []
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
      :ok = Lyrics.subscribe()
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
               Lyrics.correct_line(track, 9_000, "  Luz no salão ", origin: :user)

      corrected =
        Map.merge(second, %{
          "label" => "Luz no salão",
          "edited" => true,
          "heard" => "Lua no salão"
        })

      assert lyrics.lines == [first, corrected]
      assert Lyrics.lines(track) == [first, corrected]
      assert {:ready, [^first, ^corrected]} = VocalReview.status(track)
      assert_receive {:lyrics_changed, ^track_id}
      refute_received {:markers_changed, ^track_id}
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
                 Lyrics.correct_line(track, 9_000, text, origin: :user)
      end

      assert {:error, %Error{code: :preview_changed}} =
               Lyrics.correct_line(track, 9_001, "Luz no salão", origin: :user)

      assert {:error, %Error{code: :preview_changed}} =
               Lyrics.correct_line(track, 9_000, "Luz no salão", [])

      moved = %{track | rel_path: "outra.wav"}

      assert {:error, %Error{code: :preview_changed}} =
               Lyrics.correct_line(moved, 9_000, "Luz no salão", origin: :user)

      assert Lyrics.lines(track) == lines
      refute_received {:lyrics_changed, _}
    end

    test "saving the same words is not a correction", %{track: track, lines: lines} do
      assert {:ok, %{lines: ^lines}} =
               Lyrics.correct_line(track, 9_000, "Lua no salão", origin: :user)

      refute_received {:lyrics_changed, _}
    end

    test "a cue confirmed from the misheard words follows the correction", %{track: track} do
      track_id = track.id
      {:ok, _} = VocalReview.confirm(track, 9_000, "Lua no salão", origin: :user)
      assert_receive {:markers_changed, ^track_id}

      assert {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)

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
      track_id = track.id
      intro = %{"ms" => 9_000, "type" => "intro", "source" => "manual"}
      track = track |> Ecto.Changeset.change(cue_points: [intro]) |> Repo.update!()
      {:ok, confirmed} = VocalReview.confirm(track, 9_000, "Lua no salão", origin: :user)
      {:ok, renamed} = Tracks.rename_vocal_marker(confirmed, 9_000, "Refrão da luz")
      # The DJ confirmed it and then renamed it: two edits, each announced.
      assert_receive {:markers_changed, ^track_id}
      assert_receive {:markers_changed, ^track_id}

      assert {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)
      assert Tracks.get(track.id).cue_points == renamed.cue_points
      refute_received {:markers_changed, ^track_id}

      # A phrase riding a structural point follows too, and the point keeps its role.
      {:ok, _} = VocalReview.confirm(track, 4_000, "Vem dançar", origin: :user)
      {:ok, shared} = Tracks.set_marker_type(Tracks.get(track.id), 4_000, "outro")
      assert {:ok, _} = Lyrics.correct_line(shared, 4_000, "Vem dançar forró", origin: :user)
      point = Enum.find(Tracks.get(track.id).cue_points, &(&1["ms"] == 4_000))
      assert {"outro", "Vem dançar forró"} = {point["type"], Marker.vocal_label(point)}
    end

    # Pinned, not wanted: the cue is matched by start and words, so one the DJ moved
    # off the line keeps the misheard words, and confirming the line adds a second cue.
    test "a cue moved off its line does not follow the correction", %{track: track} do
      moved = Marker.vocal(9_100, "Lua no salão")
      track |> Ecto.Changeset.change(cue_points: [moved]) |> Repo.update!()

      assert {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)

      assert Tracks.get(track.id).cue_points == [moved]
      track_id = track.id
      refute_received {:markers_changed, ^track_id}
    end

    test "a row stored under older line rules does not block a correction", %{track: track} do
      old = [
        %{"ms" => 4_000, "end_ms" => 4_000, "label" => " Vem dançar "},
        %{"ms" => 9_000, "label" => "Lua no salão"},
        %{"ms" => 9_000, "label" => "Lua"}
      ]

      Repo.update_all(Beatgrid.Library.TrackLyrics, set: [lines: old])

      assert {:ok, %{lines: lines}} =
               Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)

      assert lines == [
               %{"ms" => 4_000, "label" => "Vem dançar"},
               %{
                 "ms" => 9_000,
                 "label" => "Luz no salão",
                 "edited" => true,
                 "heard" => "Lua no salão"
               }
             ]
    end

    test "a correction past the end of a shorter recording is not carried into it", %{
      track: track,
      path: path
    } do
      {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)

      track |> Ecto.Changeset.change(duration_ms: 8_000) |> Repo.update!()
      File.write!(path, "versão curta")
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, []} end)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

      assert Lyrics.lines(track) == []
    end

    test "a correction survives a new transcription of a changed file", %{
      track: track,
      path: path
    } do
      {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)
      {:ok, _} = Lyrics.correct_line(track, 4_000, "Vem dançar forró", origin: :user)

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
               Enum.map(Lyrics.lines(track), & &1["label"])
    end

    test "a correction made while the recognizer runs is not overwritten by its result", %{
      track: track,
      path: path,
      lines: lines
    } do
      File.write!(path, "gravação com ganho")

      expect(LyricTranscriberMock, :transcribe, fn _ ->
        {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)
        {:ok, lines}
      end)

      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)

      assert [_, %{"ms" => 9_000, "label" => "Luz no salão", "edited" => true}] =
               Lyrics.lines(track)
    end
  end

  describe "revert_line/3" do
    setup %{track: track} do
      lines = [%{"ms" => 9_000, "end_ms" => 12_000, "label" => "Lua no salão"}]
      expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, lines} end)
      {:ok, _} = VocalReview.enqueue(track)
      assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
      {:ok, _} = VocalReview.confirm(track, 9_000, "Lua no salão", origin: :user)
      {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão", origin: :user)
      {:ok, _} = Lyrics.correct_line(track, 9_000, "Luz no salão azul", origin: :user)
      :ok = Lyrics.subscribe()
      :ok = Playback.subscribe_markers()
      %{lines: lines}
    end

    test "the line and its cue go back to what the recognizer first heard", %{
      track: track,
      lines: lines
    } do
      track_id = track.id

      assert {:ok, %{lines: ^lines}} = Lyrics.revert_line(track, 9_000, origin: :user)

      assert Lyrics.lines(track) == lines
      assert [%{"ms" => 9_000, "label" => "Lua no salão"}] = Tracks.get(track_id).cue_points
      assert_receive {:lyrics_changed, ^track_id}
      assert_receive {:markers_changed, ^track_id}

      # Nothing is left to revert.
      assert {:ok, %{lines: ^lines}} = Lyrics.revert_line(track, 9_000, origin: :user)
      refute_received {:lyrics_changed, _}
    end

    test "an unknown line, a missing origin and a correction with no heard words are refused",
         %{track: track} do
      assert {:error, %Error{code: :preview_changed}} =
               Lyrics.revert_line(track, 9_001, origin: :user)

      assert {:error, %Error{code: :preview_changed}} = Lyrics.revert_line(track, 9_000, [])

      # A correction saved before the heard words were kept.
      legacy = [%{"ms" => 9_000, "label" => "Luz no salão", "edited" => true}]
      Repo.update_all(Beatgrid.Library.TrackLyrics, set: [lines: legacy])

      assert {:error, %Error{code: :original_unknown}} =
               Lyrics.revert_line(track, 9_000, origin: :user)

      assert Lyrics.lines(track) == legacy
      refute_received {:lyrics_changed, _}
    end
  end
end
