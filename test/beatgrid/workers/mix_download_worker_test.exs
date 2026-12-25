defmodule Beatgrid.Workers.MixDownloadWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox

  setup :verify_on_exit!
  setup :set_mox_global

  alias Beatgrid.Mixes
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Workers.{MixAnalyzeWorker, MixDownloadWorker, MixWaveWorker}

  setup :isolate_library_root

  # Like yt-dlp: converts onto the final name and accepts a file already there.
  defp fetched(dir, meta, bytes \\ "the whole set") do
    path = Path.join(dir, "abc.mp3")
    unless File.exists?(path), do: File.write!(path, bytes)
    {:ok, Map.put(meta, :audio_path, path)}
  end

  @tag :tmp_dir
  test "downloads, fills metadata, sets :analyzing, and enqueues MixAnalyzeWorker" do
    mix = insert(:mix, status: :downloading, title: nil, audio_path: nil)

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, dir ->
      fetched(dir, %{
        title: "Live Set",
        dj: "DJ X",
        duration_ms: 3_600_000,
        description: "00:00 A - B"
      })
    end)

    assert :ok = perform_job(MixDownloadWorker, %{mix_id: mix.id})

    reloaded = Mixes.get_mix(mix.id)
    assert reloaded.status == :analyzing
    assert reloaded.title == "Live Set"
    assert Path.basename(reloaded.audio_path) == "abc.mp3"
    assert File.read!(reloaded.audio_path) == "the whole set"
    assert reloaded.duration_ms == 3_600_000
    assert_enqueued(worker: MixAnalyzeWorker, args: %{mix_id: mix.id})
    assert_enqueued(worker: MixWaveWorker, args: %{mix_id: mix.id})
  end

  @tag :tmp_dir
  test "a second restore during a long set reuses the pending download", context do
    isolate_library_root(context)

    mix =
      insert(:mix, status: :ready, audio_path: nil, audio_deleted_at: DateTime.utc_now(:second))

    args = %{mix_id: mix.id, restore_only: true}
    jobs = fn -> all_enqueued(worker: MixDownloadWorker, args: args) end
    :ok = QuietMode.activate()

    try do
      assert {:ok, _} = Mixes.redownload_audio(mix)
      assert [first] = jobs.()
      first |> change(inserted_at: DateTime.add(first.inserted_at, -2, :hour)) |> Repo.update!()

      assert {:ok, _} = Mixes.redownload_audio(mix)
      assert Enum.map(jobs.(), & &1.id) == [first.id]
    after
      QuietMode.deactivate()
    end

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _, dir ->
      path = Path.join(dir, "set.mp3")
      File.mkdir_p!(dir)
      File.write!(path, "restored cache")
      {:ok, %{audio_path: path}}
    end)

    assert %{success: 1} = Oban.drain_queue(queue: :mixes)
    assert {:ok, purged} = Mixes.purge_audio(Mixes.get_mix(mix.id))
    assert {:ok, _} = Mixes.redownload_audio(purged)
    assert [_new_download] = jobs.()
  end

  test "a download that cannot start analysis keeps metadata atomic and marks a final failure" do
    mix = insert(:mix, status: :downloading, audio_path: nil, title: nil)
    stub(Beatgrid.Mixes.SourceMock, :fetch, fn _, _ -> {:ok, %{title: "Incomplete download"}} end)

    assert {:error, :no_audio} = perform_job(MixDownloadWorker, %{mix_id: mix.id}, attempt: 9)
    assert %{status: :downloading, title: nil} = Mixes.get_mix(mix.id)

    assert {:error, :no_audio} = perform_job(MixDownloadWorker, %{mix_id: mix.id}, attempt: 10)
    assert %{status: :failed, title: nil} = Mixes.get_mix(mix.id)
    refute_enqueued(worker: MixAnalyzeWorker)
  end

  @tag :tmp_dir
  test "persists chapters from source meta onto the mix" do
    mix = insert(:mix, status: :downloading, title: nil, audio_path: nil)

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, dir ->
      fetched(dir, %{
        title: "Live Set",
        dj: "DJ X",
        duration_ms: 3_600_000,
        description: "00:00 A - B",
        chapters: [%{start_ms: 0, title: "DJ A"}]
      })
    end)

    assert :ok = perform_job(MixDownloadWorker, %{mix_id: mix.id})

    reloaded = Mixes.get_mix(mix.id)
    assert reloaded.chapters == [%{"start_ms" => 0, "title" => "DJ A"}]
  end

  test "Oban delays the first mix download retry for a rate limit" do
    mix = insert(:mix, status: :downloading)

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, _dest ->
      {:error, Beatgrid.YtDlpError.from_exit(1, "HTTP Error 429: Too Many Requests")}
    end)

    assert {:ok, job} = MixDownloadWorker.enqueue(mix)
    before_run = DateTime.utc_now()
    assert %{failure: 1} = Oban.drain_queue(queue: :mixes)
    assert %Oban.Job{state: "retryable", scheduled_at: due} = Repo.get!(Oban.Job, job.id)
    assert DateTime.diff(due, before_run) >= 29
    assert DateTime.diff(due, DateTime.utc_now()) <= 30
  end

  test "the nine waits of a rate-limited set outlive YouTube's one-hour limit" do
    limited = [%{"attempt" => 1, "error" => "HTTP Error 429: Too Many Requests"}]

    waits =
      for attempt <- 1..9 do
        MixDownloadWorker.backoff(%Oban.Job{queue: "mixes", attempt: attempt, errors: limited})
      end

    assert Enum.sum(waits) > 3600
    assert Enum.max(waits) <= 900
  end

  @tag :tmp_dir
  test "a conversion cut by the deadline is never the audio of the next attempt" do
    mix = insert(:mix, status: :downloading, audio_path: nil)
    {:ok, job} = MixDownloadWorker.enqueue(mix)
    job = Repo.reload!(job)

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, dir ->
      fetched(dir, %{}, "half")
      {:error, :timeout}
    end)

    assert {:error, :timeout} = MixDownloadWorker.perform(job)
    refute File.exists?(Mixes.audio_cache_dir(job.id))

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, dir -> fetched(dir, %{}) end)
    assert :ok = MixDownloadWorker.perform(job)
    assert %{audio_path: path} = Mixes.get_mix(mix.id)
    assert File.read!(path) == "the whole set"
    assert File.ls!(Path.dirname(path)) == ["abc.mp3"]
  end

  test "a permanent failure cancels and marks the mix failed" do
    mix = insert(:mix, status: :downloading)

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, _dest ->
      {:error, Beatgrid.YtDlpError.from_exit(1, "This track is not available")}
    end)

    assert {:cancel, _} = perform_job(MixDownloadWorker, %{mix_id: mix.id})
    assert Mixes.get_mix(mix.id).status == :failed
  end

  test "a long downloader diagnostic cannot leave a permanent refusal downloading" do
    mix = insert(:mix, status: :downloading)
    output = "This track is not available\n" <> String.duplicate("detalhes de áudio ", 60)
    reason = Beatgrid.YtDlpError.from_exit(1, output)
    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, _dest -> {:error, reason} end)
    :ok = Mixes.subscribe()

    assert {:cancel, ^reason} = perform_job(MixDownloadWorker, %{mix_id: mix.id})
    assert %{status: :failed, error: message} = Mixes.get_mix(mix.id)
    assert message == reason.message
    assert_receive {:mix_progress, %{mix_id: id, status: :failed}}
    assert id == mix.id
  end

  test "the final retry records a bounded diagnostic for a long adapter error" do
    mix = insert(:mix, status: :downloading)
    reason = {:downloader_exit, String.duplicate("á", 650)}
    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _, _ -> {:error, reason} end)

    assert {:error, ^reason} = perform_job(MixDownloadWorker, %{mix_id: mix.id}, attempt: 10)
    assert %{status: :failed, error: message} = Mixes.get_mix(mix.id)
    assert message =~ "downloader_exit"
    assert length(String.codepoints(message)) <= 255
  end

  test "every permanent refusal cancels and marks the mix failed" do
    for code <- [:verification_required, :invalid_link] do
      mix = insert(:mix, status: :downloading)

      expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, _dest ->
        {:error, Beatgrid.Error.new(code, "refused")}
      end)

      assert {:cancel, _} = perform_job(MixDownloadWorker, %{mix_id: mix.id})
      assert Mixes.get_mix(mix.id).status == :failed
    end
  end

  test "a transient failure keeps downloading until the last attempt, then marks the mix failed" do
    mix = insert(:mix, status: :downloading)
    stub(Beatgrid.Mixes.SourceMock, :fetch, fn _url, _dest -> {:error, :timeout} end)

    assert {:error, :timeout} = perform_job(MixDownloadWorker, %{mix_id: mix.id}, attempt: 9)
    assert Mixes.get_mix(mix.id).status == :downloading

    assert {:error, :timeout} = perform_job(MixDownloadWorker, %{mix_id: mix.id}, attempt: 10)
    assert Mixes.get_mix(mix.id).status == :failed
  end

  @tag :tmp_dir
  test "restore_only re-fetches audio, clears audio_deleted_at, readies, and does NOT analyze" do
    mix =
      insert(:mix,
        status: :downloading,
        title: "Live Set",
        audio_path: nil,
        wave: <<1, 2>>,
        audio_deleted_at: ~U[2026-06-30 00:00:00Z]
      )

    expect(Beatgrid.Mixes.SourceMock, :fetch, fn _url, dir ->
      fetched(dir, %{title: "Live Set", dj: "DJ X", duration_ms: 3_600_000})
    end)

    assert :ok = perform_job(MixDownloadWorker, %{mix_id: mix.id, restore_only: true})

    reloaded = Mixes.get_mix(mix.id)
    assert reloaded.status == :ready
    assert Path.basename(reloaded.audio_path) == "abc.mp3"
    assert File.read!(reloaded.audio_path) == "the whole set"
    assert reloaded.audio_deleted_at == nil
    refute Mixes.wave?(mix.id)
    assert_enqueued(worker: MixWaveWorker, args: %{mix_id: mix.id})
    refute_enqueued(worker: MixAnalyzeWorker)
  end
end
