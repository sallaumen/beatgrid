defmodule Beatgrid.Markers.ChorusReviewTest do
  use Beatgrid.DataCase, async: true
  import Beatgrid.Factory
  alias Beatgrid.{Error, Markers.ChorusReview, Playback}
  alias Beatgrid.Library.{Marker, Tracks}

  test "retimes the audio boundary but leaves both sung syllables at their recorded times" do
    old = %{
      "type" => "cue",
      "source" => "auto",
      "ms" => 40_000,
      "role" => "repeated_section",
      "repeat_ms" => 72_000
    }

    old = Marker.with_vocal(old, "Volta")
    prior = Marker.vocal(35_000, "Fica")
    track = insert(:track, cue_points: [prior, old], duration_ms: 90_000)
    Playback.subscribe_markers()
    assert {:ok, updated} = ChorusReview.confirm(track, old, 35_000, origin: :user)
    assert [chorus, voice] = updated.cue_points

    assert %{
             "role" => "chorus",
             "type" => "cue",
             "source" => "manual",
             "ms" => 35_000,
             "detected_ms" => 40_000
           } = chorus

    refute Map.has_key?(chorus, "repeat_ms")
    assert Marker.vocal_label(chorus) == "Fica"
    assert voice == Marker.vocal(40_000, "Volta")
    assert_receive {:markers_changed, _}
    assert {:ok, remapped} = Tracks.replace_auto_markers(updated, [])
    assert remapped.cue_points == updated.cue_points
  end

  test "allows a new chorus when detection abstained, including the first sample" do
    track = insert(:track, cue_points: [], duration_ms: 100_000)
    assert {:ok, updated} = ChorusReview.confirm(track, nil, 0, origin: :user)
    assert [%{"source" => "manual", "role" => "chorus", "ms" => 0}] = updated.cue_points

    assert {:error, %Error{code: :invalid_position}} =
             ChorusReview.confirm(updated, nil, 100_000, origin: :user)
  end

  test "placing or moving a chorus onto an intro or outro preserves the boundary and its vocal" do
    for type <- ["intro", "outro"], source <- ["manual", "auto"] do
      structural =
        Marker.with_vocal(
          %{"ms" => 1_000, "type" => type, "source" => source, "label" => "Virada"},
          "Vem"
        )

      track = insert(:track, cue_points: [structural], duration_ms: 3_000)
      assert {:ok, first} = ChorusReview.confirm(track, nil, 1_000, origin: :user)
      chorus = Enum.find(first.cue_points, &(&1["role"] == "chorus"))
      assert %{"ms" => 1_000, "source" => "manual"} = chorus
      assert structural in first.cue_points

      assert {:ok, shifted} = ChorusReview.confirm(first, chorus, 1_250, origin: :user)
      assert [^structural, %{"ms" => 1_250, "role" => "chorus"}] = shifted.cue_points
    end
  end

  test "an unlabelled vocal mark stays on the track when the DJ marks a chorus there" do
    vocal = %{"type" => "vocal", "ms" => 2_000, "source" => "manual", "label" => nil}
    track = insert(:track, cue_points: [vocal])
    assert {:ok, updated} = ChorusReview.confirm(track, nil, 2_000, origin: :user)
    assert vocal in updated.cue_points
    assert Enum.any?(updated.cue_points, &(&1["role"] == "chorus" and &1["ms"] == 2_000))
  end

  test "a stale review or occupied cue never overwrites another edit" do
    cue = %{"ms" => 2_000, "type" => "cue", "source" => "manual", "label" => "Meu ponto"}
    other = %{"ms" => 1_000, "type" => "cue", "source" => "manual"}
    track = insert(:track, cue_points: [other, cue], duration_ms: 3_000)

    assert {:error, %Error{code: :marker_conflict}} =
             ChorusReview.confirm(track, cue, 1_000, origin: :user)

    assert {:ok, _} = Tracks.rename_marker(track, 2_000, "Outra decisão")

    assert {:error, %Error{code: :preview_changed}} =
             ChorusReview.confirm(track, cue, 1_500, origin: :user)

    assert [^other, %{"ms" => 2_000, "label" => "Outra decisão"}] =
             Tracks.get(track.id).cue_points
  end
end
