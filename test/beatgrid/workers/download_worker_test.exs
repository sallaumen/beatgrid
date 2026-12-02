defmodule Beatgrid.Workers.DownloadWorkerTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Workers.DownloadWorker
  alias Beatgrid.YouTube.DownloaderMock
  alias Beatgrid.YtDlpError

  defp job(opts \\ []) do
    %Oban.Job{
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

  defp retry_delay(job, failure) do
    expect(DownloaderMock, :download, fn _, _ -> {:error, failure} end)
    assert %{failure: 1} = Oban.drain_queue(queue: :youtube, with_scheduled: true)

    job = Repo.get!(Oban.Job, job.id)
    %{"at" => failed_at} = List.last(job.errors)
    {:ok, failed_at, _offset} = DateTime.from_iso8601(failed_at)
    DateTime.diff(job.scheduled_at, failed_at, :millisecond) / 1000
  end
end
