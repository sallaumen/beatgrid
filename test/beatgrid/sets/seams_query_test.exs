defmodule Beatgrid.Sets.SeamsQueryTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.{Lyrics, Sets}

  test "one lyric read covers the reference and a hundred candidates, including an authored exit" do
    reference =
      insert(:track,
        duration_ms: 180_000,
        bpm_manual: 120.0,
        soundcharts_song: nil,
        cue_points: [%{"type" => "outro", "ms" => 175_000, "source" => "manual"}]
      )

    tracks =
      for _ <- 1..100,
          do: insert(:track, duration_ms: 180_000, bpm_manual: 100.0, soundcharts_song: nil)

    candidate = List.last(tracks)
    save_line(reference, %{"ms" => 167_000, "voice_end_ms" => 170_000})
    save_line(candidate, %{"ms" => 7_200})

    ref = make_ref()

    :ok =
      :telemetry.attach(ref, [:beatgrid, :repo, :query], &__MODULE__.count_reads/4, {self(), ref})

    on_exit(fn -> :telemetry.detach(ref) end)

    rows = Sets.seams(reference, tracks)
    assert map_size(rows) == 101
    assert rows[reference.id].out_beats == 10.0
    assert rows[candidate.id].gap_beats == 22
    assert is_nil(rows[hd(tracks).id].gap_beats)
    assert_received {^ref, "track_lyrics"}
    refute_received {^ref, _}
  end

  def count_reads(_event, _measurements, meta, {owner, ref}) do
    if self() == owner, do: send(owner, {ref, meta.source})
  end

  defp save_line(track, line) do
    attrs = %{
      track_id: track.id,
      sha256: "fixture",
      file: %{},
      lines: [Map.put(line, "label", "x")]
    }

    assert {:ok, _} = Lyrics.save_transcript(attrs, origin: :transcription)
  end
end
