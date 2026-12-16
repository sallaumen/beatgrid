defmodule Beatgrid.Sets.MusicalOpeningTest do
  use Beatgrid.DataCase, async: true
  import Beatgrid.Factory
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Markers
  alias Beatgrid.Sets.EntryCue

  test "verified silence can exceed the legacy cap, but a new file or unknown version cannot inherit it" do
    track =
      insert(:track,
        content_sha256: "recording",
        source_playlist: "youtube",
        duration_ms: 120_000
      )

    detection = %{
      intro_ms: 14_000,
      opening: %{"ms" => 12_400, "reason" => "silence", "beat_ms" => 14_000}
    }

    cues = Markers.auto_markers(detection, track)
    current = %{track | cue_points: cues}
    assert EntryCue.opening_ms(current) == 12_400
    assert EntryCue.opening_ms(%{current | content_sha256: "replacement"}) == 0

    assert EntryCue.opening_ms(%{
             current
             | cue_points: [put_in(hd(cues), ["opening", "version"], 0)]
           }) == 0

    assert EntryCue.opening_ms(%{
             current
             | cue_points: [%{"ms" => 4000, "source" => "auto", "type" => "intro"}]
           }) == 0

    assert {:ok, stored} = Tracks.replace_auto_markers(track, cues)
    assert {:ok, again} = Tracks.replace_auto_markers(stored, cues)
    assert stored.cue_points == again.cue_points
  end

  test "a change or earlier voice requires consent, a manual zero survives fresh evidence" do
    track =
      insert(:track, source_playlist: "youtube", content_sha256: "take", duration_ms: 90_000)

    for {reason, lines} <- [{"change", []}, {"silence", [%{"ms" => 500}]}] do
      evidence = %{"ms" => 4800, "beat_ms" => 5200, "reason" => reason}
      cues = Markers.auto_markers(%{intro_ms: 5200, opening: evidence}, track, lines)
      incoming = %{track | cue_points: cues}
      assert EntryCue.opening_ms(incoming) == 0
      assert %{suggested_ms: 4800, confidence: :review} = EntryCue.opening_info(incoming)
    end

    assert {:ok, manual} = Tracks.add_marker(track, 0, nil, "intro")

    assert {:ok, updated} =
             Tracks.replace_auto_markers(
               manual,
               Markers.auto_markers(
                 %{opening: %{"ms" => 4800, "reason" => "silence"}},
                 manual
               )
             )

    assert %{start_ms: 0, confidence: :manual} = EntryCue.opening_info(updated)
  end

  test "a later review never consumes the first verse or suppresses independent silence" do
    track =
      insert(:track, source_playlist: "youtube", content_sha256: "take", duration_ms: 80_000)

    point = %{"ms" => 9795, "reason" => "change", "silence_ms" => 4098, "beat_ms" => 10_263}

    opening = fn ms, lines ->
      marks = Markers.auto_markers(%{opening: %{point | "silence_ms" => ms}}, track, lines)
      %{track | cue_points: marks}
    end

    song = opening.(4098, [%{"ms" => 4300}])

    assert %{start_ms: 4098, suggested_ms: 9795, confidence: :review, reason: :voice} =
             EntryCue.opening_info(song)

    assert EntryCue.opening_ms(song) == 4098
    assert EntryCue.resolve(%{}, song, {nil, :record_end}, nil) == %{to_ms: 4098}
    assert EntryCue.opening_ms(opening.(4098, [%{"ms" => 3800}])) == 0

    for bad <- [nil, 499, -1, 9795, 11_000, "4098"] do
      assert EntryCue.opening_ms(opening.(bad, [])) == 0
    end

    assert EntryCue.opening_ms(%{song | content_sha256: "new"}) == 0
  end

  test "long video openings follow the file and preserve marks and earlier voices" do
    track =
      insert(:track, source_playlist: "youtube", content_sha256: "scene", duration_ms: 300_000)

    point = %{"ms" => 118_800, "beat_ms" => 119_304, "reason" => "video"}

    armed = fn input, lines ->
      %{track | cue_points: Markers.auto_markers(%{opening: input}, track, lines)}
    end

    song = armed.(point, [])
    assert %{confidence: :high, reason: :video, start_ms: 118_800} = EntryCue.opening_info(song)
    assert EntryCue.resolve(%{}, song, {nil, :record_end}, nil) == %{to_ms: 118_800}
    assert EntryCue.opening_ms(%{song | content_sha256: "another"}) == 0
    assert EntryCue.opening_ms(%{song | source_playlist: nil}) == 0
    assert EntryCue.opening_ms(armed.(%{point | "beat_ms" => nil}, [])) == 0
    assert EntryCue.opening_ms(armed.(%{point | "ms" => 185_000, "beat_ms" => 185_100}, [])) == 0
    assert EntryCue.opening_ms(armed.(%{point | "reason" => "silence"}, [])) == 118_800

    assert %{start_ms: 0, confidence: :review, reason: :voice} =
             EntryCue.opening_info(armed.(point, [%{"ms" => 82_000}]))

    manual = %{"type" => "intro", "source" => "manual", "ms" => 0}
    assert EntryCue.opening_ms(%{song | cue_points: [manual | song.cue_points]}) == 0
  end

  test "an old analysis cannot replace the markers of a newer recording" do
    old = insert(:track, content_sha256: "old")
    fresh = old |> Ecto.Changeset.change(content_sha256: "new") |> Repo.update!()
    assert {:ok, _} = Tracks.add_marker(fresh, 2000, nil, "intro")
    assert {:error, _} = Tracks.replace_auto_markers(old, [])
    assert [%{"ms" => 2000}] = Tracks.get(old.id).cue_points
  end
end
