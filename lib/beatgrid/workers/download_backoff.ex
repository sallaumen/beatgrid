defmodule Beatgrid.Workers.DownloadBackoff do
  @moduledoc "Retry delay for track and mix downloads performed by yt-dlp."

  alias Beatgrid.{Error, YtDlpError}
  alias Oban.{Job, PerformError, Worker}

  @spec backoff(Job.t()) :: non_neg_integer()
  def backoff(%Job{} = job) do
    if rate_limited?(job), do: min(30 * job.attempt, 300), else: Worker.backoff(job)
  end

  # Oban supplies the current perform result before appending it to the job's history.
  defp rate_limited?(%Job{unsaved_error: %{reason: %PerformError{reason: {:error, error}}}}),
    do: match?(%Error{code: :rate_limited}, error)

  # A job loaded for inspection only has formatted errors.
  defp rate_limited?(%Job{unsaved_error: nil, errors: errors}) do
    case List.last(errors || []) do
      %{"error" => message} when is_binary(message) -> YtDlpError.persisted_rate_limit?(message)
      _ -> false
    end
  end

  defp rate_limited?(_job), do: false
end
