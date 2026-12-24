defmodule Beatgrid.Workers.DownloadBackoff do
  @moduledoc "Retry delay for track and mix downloads performed by yt-dlp."

  alias Beatgrid.{Error, YtDlpError}
  alias Oban.{Job, PerformError, Worker}

  @spec backoff(Job.t()) :: non_neg_integer()
  def backoff(%Job{} = job) do
    # Oban's delay doubles per attempt; the cap acts only past the tenth, which limits can reach.
    if rate_limited?(job), do: limit_delay(job), else: min(Worker.backoff(job), 600)
  end

  # YouTube can limit a connection for an hour. A recorded set spends an attempt per refusal, so
  # its nine waits add up to 75 minutes. `DownloadWorker` gets the attempt back and asks sooner.
  defp limit_delay(%Job{queue: "mixes", attempt: attempt}),
    do: min(30 * Integer.pow(2, attempt - 1), 900)

  defp limit_delay(%Job{attempt: attempt}), do: min(30 * attempt, 300)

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
