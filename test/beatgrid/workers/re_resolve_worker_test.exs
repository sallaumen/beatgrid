defmodule Beatgrid.Workers.ReResolveWorkerTest do
  use Beatgrid.DataCase, async: true, oban: true

  import Mox
  import Beatgrid.Factory

  alias Beatgrid.Library.{NameSync, Tracks}
  alias Beatgrid.Review
  alias Beatgrid.Soundcharts.{ApiCall, Mock, Response}
  alias Beatgrid.Workers.ReResolveWorker

  setup :verify_on_exit!

  defp song_attrs do
    %{
      sc_uuid: "uuid-1",
      name: "Disritmia",
      credit_name: "Casuarina",
      isrc: "BRKMM0900046",
      release_date: ~D[2010-01-05],
      genres: [],
      tempo_bpm: 120.0,
      music_key: 11,
      music_mode: 0,
      energy: 0.6,
      raw: %{}
    }
  end

  defp flagged_suggestion do
    {:ok, _} = NameSync.propose()
    [s] = NameSync.list_by(status: :pending)
    {:ok, flagged} = NameSync.set_reason(s, "[audit:wrong_song] suspect")
    flagged
  end

  test "matches: rejects the suspect, re-proposes, and broadcasts :resolved" do
    track =
      insert(:track,
        tag_title: "Disritmia",
        tag_artist: "Casuarina",
        norm_title: "disritmia",
        norm_artist: "casuarina",
        filename: "old.mp3",
        rel_path: "MPB/old.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "Wrong", name: "Song"),
        sc_match_confidence: :low
      )

    flagged = flagged_suggestion()

    expect(Mock, :search_song, fn _term ->
      {:ok,
       %Response{
         data: [%{uuid: "uuid-1", name: "Disritmia", credit_name: "Casuarina", release_date: nil}],
         quota_remaining: 999,
         status: 200
       }}
    end)

    expect(Mock, :get_song, fn "uuid-1" ->
      {:ok, %Response{data: song_attrs(), quota_remaining: 998, status: 200}}
    end)

    Review.subscribe()

    assert :ok = perform_job(ReResolveWorker, %{"suggestion_id" => flagged.id})

    sid = flagged.id
    assert_receive {:re_resolve_done, %{suggestion_id: ^sid, outcome: :resolved}}

    assert NameSync.get(flagged.id).status == :rejected
    assert Tracks.get_with_song(track.id).soundcharts_song.credit_name == "Casuarina"
    assert [fresh] = NameSync.list_by(status: :pending)
    assert fresh.to_filename == "Casuarina - Disritmia.mp3"
  end

  test "no match: rejects the suspect and broadcasts :no_match" do
    track =
      insert(:track,
        tag_title: "Obscure",
        tag_artist: "Nobody",
        norm_title: "obscure",
        norm_artist: "nobody",
        filename: "old.mp3",
        rel_path: "MPB/old.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "Wrong", name: "Song"),
        sc_match_confidence: :low
      )

    flagged = flagged_suggestion()

    expect(Mock, :search_song, fn _term ->
      {:ok, %Response{data: [], quota_remaining: 999, status: 200}}
    end)

    Review.subscribe()

    assert :ok = perform_job(ReResolveWorker, %{"suggestion_id" => flagged.id})

    assert_receive {:re_resolve_done, %{outcome: :no_match}}
    assert NameSync.get(flagged.id).status == :rejected
    assert Tracks.get(track.id).soundcharts_song_id == nil
  end

  test "without quota: snoozes and leaves the track and the suggestion as they were" do
    song = insert(:soundcharts_song, credit_name: "Wrong", name: "Song", tempo_bpm: 98.0)

    track = insert(:track, filename: "old.mp3", rel_path: "MPB/old.mp3", soundcharts_song: song)
    flagged = flagged_suggestion()

    %ApiCall{}
    |> ApiCall.changeset(%{
      provider: "soundcharts",
      endpoint: "song/get",
      success: true,
      quota_remaining: 0,
      occurred_at: DateTime.truncate(DateTime.utc_now(), :second)
    })
    |> Repo.insert!()

    Review.subscribe()

    assert {:snooze, 3600} = perform_job(ReResolveWorker, %{"suggestion_id" => flagged.id})

    assert_receive {:re_resolve_done, %{outcome: :budget_exhausted}}
    assert NameSync.get(flagged.id).status == :pending
    assert Tracks.get_with_song(track.id).soundcharts_song.tempo_bpm == 98.0
  end

  test "a click while the first request still waits does not pay for a second search" do
    id = Ecto.UUID.generate()
    {:ok, waiting} = ReResolveWorker.enqueue(id)
    long_ago = DateTime.add(DateTime.utc_now(), -2, :hour)

    waiting
    |> Ecto.Changeset.change(state: "scheduled", inserted_at: long_ago)
    |> Repo.update!()

    assert {:ok, %{conflict?: true}} = ReResolveWorker.enqueue(id)
  end

  test "cancels when the suggestion no longer exists" do
    assert {:cancel, :not_found} =
             perform_job(ReResolveWorker, %{"suggestion_id" => Ecto.UUID.generate()})
  end
end
