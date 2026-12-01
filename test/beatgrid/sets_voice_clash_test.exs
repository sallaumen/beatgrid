defmodule Beatgrid.SetsVoiceClashTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.Library.TrackLyrics
  alias Beatgrid.Repo
  alias Beatgrid.Sets

  defp track(title, lines) do
    track =
      insert(:track,
        status: :present,
        tag_title: title,
        bpm_manual: 120.0,
        duration_ms: 200_000,
        cue_points: [%{"ms" => 150_000, "type" => "outro", "source" => "auto"}]
      )

    if lines,
      do: Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "x", file: %{}, lines: lines})

    track
  end

  defp set_of(tracks) do
    {:ok, set} = Sets.create("Baile")
    for track <- tracks, do: {:ok, _} = Sets.append(set, track)
    set
  end

  @exit_verse [%{"ms" => 151_000, "end_ms" => 157_000, "label" => "Adeus, meu bem"}]
  @entry_verse [%{"ms" => 1_000, "end_ms" => 9_000, "label" => "Cheguei agora"}]

  test "a blend over two sung stretches clashes at the positions the booth will use" do
    [a, b] = tracks = [track("Sai", @exit_verse), track("Entra", @entry_verse)]
    set = set_of(tracks)
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})

    assert %{status: :clash, ms: 6_000, spans: [span]} =
             Sets.voice_clashes(Sets.entries(set))[b.id]

    assert %{out_ms: 151_000, in_ms: 1_000, out_label: "Adeus, meu bem"} = span

    hint = Sets.entry_after(set.id, a.id)

    assert Sets.voice_clash(hd(Sets.entries(set)).track, hint) ==
             Sets.voice_clashes(Sets.entries(set))[b.id]
  end

  test "two beats of the outgoing tempo are tolerated" do
    brief = [%{"ms" => 151_000, "end_ms" => 152_000, "label" => "ê"}]
    [_a, b] = tracks = [track("Sai", brief), track("Entra", @entry_verse)]
    set = set_of(tracks)
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})

    # 120 BPM: two beats are one second, and the voices share exactly that.
    assert %{status: :clear, ms: 1_000} = Sets.voice_clashes(Sets.entries(set))[b.id]
  end

  test "a breather, a cut and a sequential pair keep the voices apart" do
    [_a, b, c, d] =
      tracks = for title <- ~w(A B C D), do: track(title, @exit_verse ++ @entry_verse)

    set = set_of(tracks)
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade", "breather" => true})
    {:ok, _} = Sets.connect(set, c, %{"type" => "cut", "breather" => false})

    clashes = Sets.voice_clashes(Sets.entries(set))
    assert %{status: :apart} = clashes[b.id]
    assert %{status: :apart} = clashes[c.id]
    assert %{status: :apart} = clashes[d.id]
  end

  test "a record that was never transcribed leaves the blend unknown" do
    [_a, b] = tracks = [track("Sai", @exit_verse), track("Entra", nil)]
    set = set_of(tracks)
    {:ok, _} = Sets.connect(set, b, %{"type" => "fade", "breather" => false})

    assert %{status: :unknown} = Sets.voice_clashes(Sets.entries(set))[b.id]
  end
end
