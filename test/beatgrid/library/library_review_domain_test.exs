defmodule Beatgrid.Library.LibraryReviewDomainTest do
  @moduledoc "Domain pieces behind the Biblioteca's health filter, state sort and bulk fixes."
  use Beatgrid.DataCase, async: true
  use Oban.Testing, repo: Beatgrid.Repo

  import Beatgrid.Factory

  alias Beatgrid.{Analysis, Loudness, Markers, Organization, Rescue}
  alias Beatgrid.Library.{TrackQuery, Tracks}
  alias Beatgrid.Organization.MoveSuggestion
  alias Beatgrid.Repo

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    GainApplyWorker,
    IntegrityCheckWorker,
    MarkerAnalyzeWorker
  }

  defp ids(tracks), do: Enum.map(tracks, & &1.id)

  test "the artist order leaves tracks without an artist for last, in both directions" do
    blank = insert(:track, norm_artist: "", norm_title: "a")
    none = insert(:track, norm_artist: nil, norm_title: "b")
    named = insert(:track, norm_artist: "zeca", norm_title: "c")

    assert ids(TrackQuery.library(%{sort: {:artist, :asc}})) |> hd() == named.id
    assert ids(TrackQuery.library(%{sort: {:artist, :desc}})) |> hd() == named.id
    assert MapSet.new([blank.id, none.id]) == MapSet.new(tl(ids(TrackQuery.library(%{}))))
  end

  test "the problema filter keeps the tracks Health reports, cached or not" do
    gone = insert(:track, integrity_status: :missing_file)
    _fine = insert(:track, integrity_status: :ok)
    filters = %{problema: "missing_file"}

    assert ids(TrackQuery.library(filters)) == [gone.id]
    assert TrackQuery.count_library(filters) == 1
    assert %{problem_ids: [id]} = scope = TrackQuery.health_scope(filters)
    assert id == gone.id
    assert ids(TrackQuery.library(Map.merge(filters, scope))) == [gone.id]
    assert TrackQuery.health_scope(%{problema: "drop table"}) == %{}
    assert TrackQuery.count_library(%{problema: "drop table"}) == 2
  end

  test "the state sort lists the gravest problem first and healthy tracks last" do
    tagged = insert(:track, norm_artist: "a", tags: ["com defeito"])
    gone = insert(:track, norm_artist: "b", integrity_status: :missing_file)

    assert [first, second] = ids(TrackQuery.library(%{sort: {:state, :asc}}))
    assert {first, second} == {gone.id, tagged.id}
    assert TrackQuery.library_position(tagged.id, %{sort: {:state, :asc}}) == 1
  end

  test "tag_many adds a tag once to the present tracks of a selection" do
    plain = insert(:track, tags: [])
    tagged = insert(:track, tags: ["pico"])
    away = insert(:track, status: :quarantined, tags: [])

    assert {:ok, 1} = Tracks.tag_many([plain.id, tagged.id, away.id], " pico ")
    assert Tracks.get(plain.id).tags == ["pico"]
    assert Tracks.get(tagged.id).tags == ["pico"]
    assert Tracks.get(away.id).tags == []
    assert {:ok, 0} = Tracks.tag_many([plain.id], "  ")
  end

  test "gain is queued only for the selected tracks outside tolerance" do
    attrs = [loudness_attempted_at: ~U[2026-01-01 00:00:00Z], true_peak_dbtp: -8.0]
    loud = insert(:track, [loudness_lufs: -20.0] ++ attrs)
    _unselected = insert(:track, [loudness_lufs: -20.0] ++ attrs)
    level = insert(:track, [loudness_lufs: Loudness.target_lufs()] ++ attrs)

    assert {:ok, 1, batch_id} = Loudness.enqueue_apply_for([loud.id, level.id])
    assert [job] = all_enqueued(worker: GainApplyWorker)
    assert job.args == %{"track_id" => loud.id, "batch_id" => batch_id}
  end

  test "markers, analysis and integrity checks are queued for the given tracks" do
    [a, b] = insert_pair(:track)

    assert {:ok, 2} = Markers.enqueue_tracks([a.id, b.id])
    assert {:ok, 1} = Analysis.enqueue_tracks([a.id])
    assert {:ok, 1} = Rescue.enqueue_checks([b.id])
    assert length(all_enqueued(worker: MarkerAnalyzeWorker)) == 2
    assert [%{args: %{"track_id" => analysed}}] = all_enqueued(worker: AnalyzeWorker)
    assert [%{args: %{"track_id" => checked}}] = all_enqueued(worker: IntegrityCheckWorker)
    assert {analysed, checked} == {a.id, b.id}
  end

  test "pending move suggestions are found by track" do
    [a, b] = insert_pair(:track)

    for track <- [a, b] do
      Repo.insert!(%MoveSuggestion{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: "mpb",
        source: :claude,
        status: :pending
      })
    end

    assert [%{track_id: found}] = Organization.list_by(status: :pending, track_ids: [a.id])
    assert found == a.id
  end
end
