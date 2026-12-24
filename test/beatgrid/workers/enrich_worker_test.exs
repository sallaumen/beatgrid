defmodule Beatgrid.Workers.EnrichWorkerTest do
  use Beatgrid.DataCase, async: true, oban: true

  import Mox

  alias Beatgrid.Library.{NameSync, Tracks}
  alias Beatgrid.Organization
  alias Beatgrid.Repo
  alias Beatgrid.Soundcharts.{ApiCall, Response}
  alias Beatgrid.Workers.EnrichWorker
  alias Beatgrid.YouTube

  defp song_attrs do
    %{
      sc_uuid: "u1",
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

  defp matching_track(attrs \\ []) do
    insert(
      :track,
      Keyword.merge(
        [
          status: :present,
          genre_folder: nil,
          soundcharts_song_id: nil,
          tag_artist: "Casuarina",
          tag_title: "Disritmia",
          norm_artist: "casuarina",
          norm_title: "disritmia",
          filename: "abc.mp3",
          rel_path: "_Inbox/abc.mp3"
        ],
        attrs
      )
    )
  end

  defp stub_resolve_match(track_count \\ 1) do
    expect(Beatgrid.Soundcharts.Mock, :search_song, track_count, fn _term ->
      {:ok,
       %Response{
         data: [%{uuid: "u1", name: "Disritmia", credit_name: "Casuarina", release_date: nil}],
         quota_remaining: 999,
         status: 200
       }}
    end)

    expect(Beatgrid.Soundcharts.Mock, :get_song, fn "u1" ->
      {:ok, %Response{data: song_attrs(), quota_remaining: 998, status: 200}}
    end)
  end

  defp stub_ai do
    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.6, "rationale" => "r"}
         ],
         "resolutions" => [
           %{
             "index" => 1,
             "same_recording" => true,
             "artist" => "Casuarina",
             "title" => "Disritmia",
             "confidence" => 0.9,
             "rationale" => "ok"
           }
         ]
       }}
    end)
  end

  setup do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "d")
    :ok
  end

  test "scope track broadcasts running then done and creates review suggestions" do
    track = matching_track()
    stub_resolve_match()
    stub_ai()

    YouTube.subscribe_enrich()

    assert :ok =
             perform_job(EnrichWorker, %{
               "scope" => "track",
               "id" => track.id,
               "batch_id" => "b1"
             })

    track_id = track.id
    assert_receive {:enrich_progress, %{status: :running, scope: "track", id: ^track_id}}

    assert_receive {:enrich_progress,
                    %{status: :done, scope: "track", id: ^track_id, resolved: 1} = done}

    assert done.budget_exhausted == false
    assert done.total == 1

    assert Tracks.get(track.id).soundcharts_song_id
    assert [_rename] = NameSync.list_by(status: :pending)
    assert [move] = Organization.list_by(status: :pending, source: :claude)
    assert move.track_id == track.id
  end

  test "scope pending enriches all pending tracks and reports total" do
    t_1 = matching_track(filename: "a.mp3", rel_path: "_Inbox/a.mp3")
    t_2 = matching_track(filename: "b.mp3", rel_path: "_Inbox/b.mp3")

    stub_resolve_match(2)
    stub_ai()

    YouTube.subscribe_enrich()

    assert :ok = perform_job(EnrichWorker, %{"scope" => "pending", "batch_id" => "b2"})

    assert_receive {:enrich_progress, %{status: :running, scope: "pending", total: 2, done: 0}}

    assert_receive {:enrich_progress,
                    %{status: :done, scope: "pending", total: 2, done: 2} = done}

    assert done.budget_exhausted == false

    assert song_id = Tracks.get(t_1.id).soundcharts_song_id
    assert Tracks.get(t_2.id).soundcharts_song_id == song_id
  end

  @tag :capture_log
  test "a song the app cannot take does not hold back the tracks after it" do
    bad = matching_track(filename: "a.mp3", rel_path: "_Inbox/a.mp3", tag_title: "Vazia")
    good = matching_track(filename: "b.mp3", rel_path: "_Inbox/b.mp3")
    stub_ai()

    expect(Beatgrid.Soundcharts.Mock, :search_song, 2, fn term ->
      uuid = if term =~ "Vazia", do: "empty", else: "u1"
      item = %{uuid: uuid, name: "Disritmia", credit_name: "Casuarina", release_date: nil}
      {:ok, %Response{data: [item], quota_remaining: 999, status: 200}}
    end)

    # The adapter returns no attributes for a 200 without a song in it.
    expect(Beatgrid.Soundcharts.Mock, :get_song, 2, fn uuid ->
      data = if uuid == "empty", do: %{}, else: song_attrs()
      {:ok, %Response{data: data, quota_remaining: 998, status: 200}}
    end)

    YouTube.subscribe_enrich()

    assert :ok = perform_job(EnrichWorker, %{"scope" => "pending", "batch_id" => "b4"})
    assert_receive {:enrich_progress, %{status: :done, total: 2, done: 2, resolved: 1}}

    refute Tracks.get(bad.id).soundcharts_song_id
    assert Tracks.get(good.id).soundcharts_song_id
  end

  test "budget exhausted returns :ok, halts further calls, and flags the final broadcast" do
    # Drive the budget below the floor via the DB header ONLY — NOT a global
    # Application.put_env(:beatgrid, Soundcharts, ...). request_cap/budget_floor are
    # global config; mutating them here leaked into concurrent async tests (their
    # check_budget read the tiny cap), making SoundchartsTest flake. A recorded
    # quota_remaining of 0 makes check_budget refuse (0 > floor is false) and is
    # fully isolated to this test's sandbox transaction.
    %ApiCall{}
    |> ApiCall.changeset(%{
      provider: "soundcharts",
      endpoint: "song/get",
      success: true,
      quota_remaining: 0,
      occurred_at: DateTime.truncate(DateTime.utc_now(), :second)
    })
    |> Repo.insert!()

    track = matching_track()

    # No Mox expectations on Soundcharts — if a call leaked past the halt, the
    # Mock would raise. (AI is never reached because nothing is processed.)
    YouTube.subscribe_enrich()

    assert :ok =
             perform_job(EnrichWorker, %{
               "scope" => "track",
               "id" => track.id,
               "batch_id" => "b3"
             })

    assert_receive {:enrich_progress, %{status: :done, budget_exhausted: true, done: 0}}

    refute Tracks.get(track.id).soundcharts_song_id
    assert NameSync.list_by(status: :pending) == []
    assert Organization.list_by(status: :pending, source: :claude) == []
  end

  test "scope rare roda fallback sem chamar Soundcharts" do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    rare =
      matching_track(
        filename: "r.mp3",
        rel_path: "_Inbox/r.mp3",
        sc_attempted_at: now,
        bpm_detected: nil
      )

    # SEM expectativas no Soundcharts.Mock — se chamar, o Mock levanta.
    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.3, "rationale" => "r"}
         ]
       }}
    end)

    assert :ok = perform_job(EnrichWorker, %{"scope" => "rare", "batch_id" => "rb"})
    assert_enqueued(worker: Beatgrid.Workers.AnalyzeWorker, args: %{track_id: rare.id})
  end

  describe "unique (dedup)" do
    test "não empilha um segundo job 'pending' enquanto um está em voo" do
      assert {:ok, _} = Oban.insert(EnrichWorker.new(%{"scope" => "pending", "batch_id" => "a"}))

      assert {:ok, job_2} =
               Oban.insert(EnrichWorker.new(%{"scope" => "pending", "batch_id" => "b"}))

      assert job_2.conflict?
      assert [_] = all_enqueued(worker: EnrichWorker)
    end

    test "a request made during a pending run queues one more run, and only one" do
      {:ok, running} = EnrichWorker.enqueue("pending")
      set_job(running, state: "executing")

      assert {:ok, %{conflict?: false} = next} = EnrichWorker.enqueue("pending")
      assert {:ok, %{conflict?: true, id: id}} = EnrichWorker.enqueue("pending")
      assert id == next.id
    end

    test "a waiting or running job still answers for its scope after a minute" do
      long_ago = DateTime.add(DateTime.utc_now(), -2, :hour)

      for {scope, state} <- [
            {"pending", "available"},
            {"track", "available"},
            {"track", "executing"},
            {"rare", "executing"}
          ] do
        {:ok, first} = EnrichWorker.enqueue(scope, id: scope <> state)
        set_job(first, state: state, inserted_at: long_ago)

        assert {:ok, %{conflict?: true}} = EnrichWorker.enqueue(scope, id: scope <> state)
      end
    end

    defp set_job(job, changes), do: job |> Ecto.Changeset.change(changes) |> Repo.update!()

    test "jobs 'track' de faixas diferentes coexistem" do
      assert {:ok, _} =
               Oban.insert(
                 EnrichWorker.new(%{"scope" => "track", "id" => "t1", "batch_id" => "a"})
               )

      assert {:ok, j_2} =
               Oban.insert(
                 EnrichWorker.new(%{"scope" => "track", "id" => "t2", "batch_id" => "b"})
               )

      refute j_2.conflict?
      assert [_, _] = all_enqueued(worker: EnrichWorker)
    end
  end

  describe "missing tracks" do
    test "a track hard-deleted between enqueue and perform is skipped, not a crash" do
      job = %Oban.Job{
        args: %{"scope" => "track", "id" => Uniq.UUID.uuid7(), "batch_id" => "gone"}
      }

      assert :ok = EnrichWorker.perform(job)
    end
  end
end
