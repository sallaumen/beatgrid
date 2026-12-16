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

  test "an old analysis cannot replace the markers of a newer recording" do
    old = insert(:track, content_sha256: "old")
    fresh = old |> Ecto.Changeset.change(content_sha256: "new") |> Repo.update!()
    assert {:ok, _} = Tracks.add_marker(fresh, 2000, nil, "intro")
    assert {:error, _} = Tracks.replace_auto_markers(old, [])
    assert [%{"ms" => 2000}] = Tracks.get(old.id).cue_points
  end
end
