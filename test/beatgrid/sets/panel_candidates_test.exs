defmodule Beatgrid.Sets.PanelCandidatesTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Sets

  test "panel scores, deduplication and presentation match full candidates without the beat arrays" do
    {:ok, set} = Sets.create("Baile")
    song = insert(:soundcharts_song, tempo_bpm: 110.0, camelot: "8A", energy: 0.5)

    attrs = [
      bpm_manual: 113.0,
      tag_title: "Noite",
      tag_artist: "Trio",
      soundcharts_song: song,
      content_sha256: "same",
      beat_times_ms: [0, 530, 1060],
      sc_art_trusted: true
    ]

    best = insert(:track, attrs ++ [rating: 10])
    insert(:track, attrs ++ [rating: 2])
    insert(:track, bpm_detected: 80.0)
    opts = [bpm_min: 108, bpm_max: 114]
    assert [full] = Sets.next_candidates(set, opts)
    assert full.track.id == best.id
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:beatgrid, :repo, :query], &__MODULE__.capture/4, {self(), ref})
    on_exit(fn -> :telemetry.detach(ref) end)
    assert [panel] = Sets.panel_candidates(set, opts)
    assert_received {^ref, query}
    refute query =~ "beat_times_ms"
    refute query =~ "cue_points"
    assert Map.delete(full, :track) == Map.delete(panel, :track)

    fields = [
      :id,
      :filename,
      :rel_path,
      :tag_title,
      :tag_artist,
      :genre_folder,
      :sc_art_trusted,
      :sc_match_confidence,
      :soundcharts_song
    ]

    assert Map.take(full.track, fields) == Map.take(panel.track, fields)
    refute panel.track.beat_times_ms == full.track.beat_times_ms
  end

  @doc false
  def capture(_, _, %{source: "tracks", query: query}, {owner, ref}) when owner == self() do
    if query =~ ~s("bpm_detected" IS NULL), do: send(owner, {ref, query})
  end

  def capture(_, _, _, _), do: :ok
end
