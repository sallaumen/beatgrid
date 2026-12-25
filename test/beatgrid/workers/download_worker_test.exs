defmodule Beatgrid.Workers.DownloadWorkerTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Jobs
  alias Beatgrid.Workers.DownloadWorker
  alias Beatgrid.YouTube
  alias Beatgrid.YouTube.DownloaderMock
  alias Beatgrid.YtDlpError

  defp job(opts \\ []) do
    %Oban.Job{
      id: System.unique_integer([:positive]),
      args: %{"url" => "https://youtu.be/x"},
      attempt: Keyword.get(opts, :attempt, 1),
      errors: Keyword.get(opts, :errors, [])
    }
  end

  defp stub_download(result), do: stub(DownloaderMock, :download, fn _url, _dest -> result end)

  defp err(message), do: [%{"attempt" => 1, "error" => message}]

  # What the adapter actually returns now: the classified domain error.
  @rate_limited YtDlpError.from_exit(
                  1,
                  "WARNING: [youtube] Unable to download webpage: HTTP Error 429: Too Many Requests\n" <>
                    "ERROR: [youtube] x: Video unavailable. This video is not available\n"
                )

  @unavailable YtDlpError.from_exit(
                 1,
                 "ERROR: [youtube] x: Video unavailable. This video is not available\n"
               )

  @session_limited YtDlpError.from_exit(
                     1,
                     "ERROR: [youtube] x: Video unavailable. This content isn't available, " <>
                       "try again later. The current session has been rate-limited by YouTube " <>
                       "for up to an hour.\n"
                   )

  test "an unavailable video names the failed request on the arrivals topic only" do
    :ok = YouTube.subscribe_arrivals()
    stub_download({:error, @unavailable})
    request = job()
    id = request.id
    request = %{request | priority: 0, args: Map.put(request.args, "title", "Faixa de teste")}
    assert {:cancel, @unavailable} = DownloadWorker.perform(request)

    assert_receive {:download_failed,
                    %{
                      job_id: ^id,
                      title: "Faixa de teste",
                      code: :video_unavailable,
                      alone?: true
                    }}
  end

  test "retryable failures wait for the last attempt, including extensions for limits" do
    :ok = YouTube.subscribe_arrivals()
    {:ok, %{id: id}} = DownloadWorker.enqueue("https://youtu.be/x", bulk: true)
    stub_download({:error, @session_limited})
    assert %{failure: 1} = Oban.drain_queue(queue: :youtube)
    refute_received {:download_failed, %{job_id: ^id}}

    stub_download({:error, :timeout})
    assert %{failure: 1} = Oban.drain_queue(queue: :youtube, with_scheduled: true)
    refute_received {:download_failed, %{job_id: ^id}}

    current = Repo.get!(Oban.Job, id)
    current |> Ecto.Changeset.change(attempt: current.max_attempts - 1) |> Repo.update!()
    assert %{discard: 1} = Oban.drain_queue(queue: :youtube, with_scheduled: true)
    assert_receive {:download_failed, %{job_id: ^id, code: :exhausted, alone?: false}}
  end

  test "a 429 is retried even when yt-dlp also reports the video unavailable" do
    stub_download({:error, @rate_limited})
    assert {:error, @rate_limited} = DownloadWorker.perform(job())
  end

  test "a genuinely unavailable video (no 429) is cancelled, not retried" do
    stub_download({:error, @unavailable})
    assert {:cancel, @unavailable} = DownloadWorker.perform(job())
  end

  test "private / removed / age-gated videos are cancelled too" do
    for message <- [
          "ERROR: [youtube] x: Private video. Sign in if you've been granted access\n",
          "ERROR: [youtube] x: This video has been removed by the uploader\n",
          "ERROR: [youtube] x: Sign in to confirm your age. This video may be inappropriate\n"
        ] do
      reason = YtDlpError.from_exit(1, message)
      stub_download({:error, reason})
      assert {:cancel, ^reason} = DownloadWorker.perform(job())
    end
  end

  test "a video whose audio format yt-dlp cannot find is retried" do
    reason = YtDlpError.from_exit(1, "ERROR: [youtube] x: Requested format is not available.\n")
    stub_download({:error, reason})
    assert {:error, ^reason} = DownloadWorker.perform(job())
  end

  test "other transient errors are retried" do
    stub_download({:error, :timeout})
    assert {:error, :timeout} = DownloadWorker.perform(job())
  end

  test "backoff follows this attempt even when the preceding attempt had a different error" do
    rate_limit = Oban.PerformError.exception({DownloadWorker, {:error, @rate_limited}})
    timeout = Oban.PerformError.exception({DownloadWorker, {:error, :timeout}})

    assert DownloadWorker.backoff(%{job() | unsaved_error: %{reason: rate_limit}}) == 30

    previous_429 = job(errors: err("HTTP Error 429"))
    assert DownloadWorker.backoff(%{previous_429 | unsaved_error: %{reason: timeout}}) < 30
  end

  test "backoff waits 30s+ after a 429 and escalates with the attempt" do
    assert DownloadWorker.backoff(
             job(attempt: 1, errors: err("HTTP Error 429: Too Many Requests"))
           ) == 30

    assert DownloadWorker.backoff(job(attempt: 3, errors: err("HTTP Error 429"))) == 90
  end

  test "backoff also spots a 429 persisted in the Beatgrid.Error format" do
    persisted = "** (Beatgrid.Error) " <> @rate_limited.message

    assert DownloadWorker.backoff(job(attempt: 1, errors: err(persisted))) == 30
  end

  test "backoff falls back to the Oban default for non-429 errors" do
    value = DownloadWorker.backoff(job(attempt: 1, errors: err("** (RuntimeError) :timeout")))
    assert is_integer(value) and value < 30
  end

  test "a persisted error can contain 429 in the filename without a rate limit" do
    assert DownloadWorker.backoff(
             job(attempt: 1, errors: err("ERROR: cannot open /tmp/429/song.webm"))
           ) < 30
  end

  test "Oban schedules retries from the current failure even when the last failure contained 429" do
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/x")
    assert_in_delta retry_delay(job, @rate_limited), 30, 1

    path_error = YtDlpError.from_exit(1, "ERROR: unable to open /tmp/429/song.webm")
    assert retry_delay(job, path_error) < 30
    assert retry_delay(job, :timeout) < 30

    assert_in_delta retry_delay(job, @rate_limited), 120, 1
  end

  test "one song outlives an hour-long limit, asks again within five minutes, then gives up" do
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/x")
    delays = for _ <- 1..39, do: retry_delay(job, @session_limited)

    assert Enum.sum(delays) > 2 * 3600
    assert Enum.max(delays) < 301

    expect(DownloaderMock, :download, fn _, _ -> {:error, @session_limited} end)
    assert %{discard: 1} = Oban.drain_queue(queue: :youtube, with_scheduled: true)
  end

  test "an ordinary failure after a long limit neither waits for hours nor gains attempts" do
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/x")
    for _ <- 1..15, do: retry_delay(job, @session_limited)
    for _ <- 1..9, do: assert(retry_delay(job, :timeout) <= 600)

    expect(DownloaderMock, :download, fn _, _ -> {:error, :timeout} end)
    assert %{discard: 1} = Oban.drain_queue(queue: :youtube, with_scheduled: true)
  end

  test "a limited batch asks YouTube through one song while the others wait" do
    {:ok, single} = DownloadWorker.enqueue("https://youtu.be/pedido")
    single_due = DateTime.add(DateTime.utc_now(), 60)

    single
    |> Ecto.Changeset.change(state: "retryable", scheduled_at: single_due)
    |> Repo.update!()

    {:ok, [asked | others]} =
      DownloadWorker.enqueue_many(for id <- ~w(a b c), do: {"https://youtu.be/#{id}", bulk: true})

    expect(DownloaderMock, :download, fn _, _ -> {:error, @session_limited} end)
    # One slot: the other songs are still in the queue when YouTube refuses the first.
    assert %{failure: 1} = Oban.drain_queue(queue: :youtube, with_limit: 1)
    assert %{failure: 0, success: 0} = Oban.drain_queue(queue: :youtube)

    assert_in_delta due_in(asked), 30, 2
    for other <- others, do: assert_in_delta(due_in(other), 300, 2)
    assert Repo.get!(Oban.Job, single.id).scheduled_at == single_due

    # The DJ can still ask for one of them without waiting.
    :ok = Jobs.retry(hd(others).id)
    assert due_in(hd(others)) <= 0
  end

  defp due_in(job),
    do: DateTime.diff(Repo.get!(Oban.Job, job.id).scheduled_at, DateTime.utc_now())

  defp retry_delay(job, failure) do
    expect(DownloaderMock, :download, fn _, _ -> {:error, failure} end)
    assert %{failure: 1} = Oban.drain_queue(queue: :youtube, with_scheduled: true)

    job = Repo.get!(Oban.Job, job.id)
    %{"at" => failed_at} = List.last(job.errors)
    {:ok, failed_at, _offset} = DateTime.from_iso8601(failed_at)
    DateTime.diff(job.scheduled_at, failed_at, :millisecond) / 1000
  end
end
