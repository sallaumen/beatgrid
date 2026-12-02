defmodule Beatgrid.Workers.MixRecognizeWorker do
  @moduledoc """
  Identifies unnamed segments of a mix via the Recognition port (AudD). Button-triggered, paid.

  Recognition is rate-limited and matches poorly on live sets, so the batch path is careful:
  it targets only segments never attempted before (unless `retry_all`), calls AudD serially
  with a throttle, retries transient failures with backoff, stamps `audd_attempted_at` on a
  no-match so it is not re-paid for next time, and broadcasts a matched/no_match/error tally.
  """
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 3,
    unique: [
      period: 3600,
      keys: [:mix_id, :segment_id, :retry_all],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  require Logger

  alias Beatgrid.{Integrations, Mixes}
  alias Beatgrid.Mixes.{MixQuery, Segment}

  @recognizer Application.compile_env(
                :beatgrid,
                [Beatgrid.Recognition, :adapter],
                Beatgrid.Recognition.Audd
              )

  @spec enqueue(Beatgrid.Mixes.Mix.t() | Segment.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(target, opts \\ [])

  def enqueue(%Beatgrid.Mixes.Mix{id: id}, opts) do
    retry_all = opts[:retry_all] == true
    args = %{mix_id: id, retry_all: retry_all}
    meta = if retry_all, do: observed_attempts(MixQuery.audd_attempted_segments(id)), else: %{}
    args |> new(meta: meta) |> Oban.insert()
  end

  def enqueue(%Segment{} = seg, _opts) do
    %{mix_id: seg.mix_id, segment_id: seg.id}
    |> new(meta: observed_attempts([seg]))
    |> Oban.insert()
  end

  # The click may wait in Oban while another job recognizes the same window.
  # Capture what the DJ was retrying, including attempts on IDs replaced by analysis.
  defp observed_attempts(segments) do
    %{attempts: Map.new(segments, &{window_key(&1), attempt_time(&1)})}
  end

  defp window_key(seg), do: Enum.join([seg.start_ms, seg.end_ms], "/")
  defp attempt_time(%{audd_attempted_at: nil}), do: nil
  defp attempt_time(seg), do: DateTime.to_iso8601(seg.audd_attempted_at)

  defp observed?(%{"attempts" => attempts}, seg),
    do: attempts[window_key(seg)] == attempt_time(seg)

  defp observed?(_legacy_or_default, _seg), do: true

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, meta: meta}) do
    if Integrations.configured?(:audd), do: run(args, meta), else: {:cancel, :no_credentials}
  end

  # A later explicit click retries a previous no-match. Overlapping clicks share the attempt.
  defp run(%{"segment_id" => sid}, meta) when is_binary(sid) do
    case MixQuery.get_segment_with_mix(sid) do
      %Segment{mix: %{audio_path: path, audio_deleted_at: nil} = mix} = seg
      when is_binary(path) ->
        if observed?(meta, seg), do: attempt(seg, path, true)
        Mixes.broadcast(%{mix_id: mix.id, status: :recognized})
        :ok

      _ ->
        {:cancel, :audio_unavailable}
    end
  end

  defp run(%{"mix_id" => mix_id} = args, meta) do
    case Mixes.get_with_segments(mix_id) do
      %{audio_path: path, audio_deleted_at: nil} = mix when is_binary(path) ->
        retry_all = args["retry_all"] == true
        targets = Enum.filter(mix.segments, &(target?(&1, retry_all) and observed?(meta, &1)))
        total = length(targets)

        tally =
          targets
          |> Enum.with_index(1)
          |> Enum.reduce(
            %{matched: 0, no_match: 0, error: 0},
            &recognize_one(&1, path, total, mix_id, retry_all, &2)
          )

        Logger.info(
          "recognize mix #{mix_id}: matched=#{tally.matched} no_match=#{tally.no_match} error=#{tally.error} of #{total}",
          mix_id: mix_id
        )

        Mixes.broadcast(%{
          mix_id: mix_id,
          stage: "recognize_done",
          matched: tally.matched,
          no_match: tally.no_match,
          error: tally.error,
          total: total
        })

        :ok

      _ ->
        {:cancel, :audio_unavailable}
    end
  end

  defp recognize_one({seg, i}, path, total, mix_id, retry_all, acc) do
    acc =
      case attempt(seg, path, retry_all) do
        outcome when outcome in [:matched, :no_match, :error] ->
          Map.update!(acc, outcome, &(&1 + 1))

        :skipped ->
          acc
      end

    Mixes.broadcast(%{mix_id: mix_id, stage: "recognize", done: i, total: total})
    acc
  end

  # The two mix workers can overlap. Share one provider slot across all windows,
  # re-checking the target after the wait, with no DB connection held during HTTP.
  defp attempt(seg, path, retry_all) do
    :global.trans({__MODULE__, self()}, fn -> attempt_if_current(seg, path, retry_all) end, [
      node()
    ])
  end

  defp attempt_if_current(seg, path, retry_all) do
    wait_for_distinct_attempt(seg.audd_attempted_at)

    case still_target(seg, retry_all) do
      nil ->
        :skipped

      current ->
        outcome = identify_segment(current, path)
        throttle()
        outcome
    end
  end

  # Attempts are stored to whole seconds. An immediate intentional retry must get
  # a new real timestamp so already queued clicks can tell it has been settled.
  defp wait_for_distinct_attempt(nil), do: :ok

  defp wait_for_distinct_attempt(at) do
    now = System.system_time(:millisecond)
    if DateTime.to_unix(at) == div(now, 1000), do: Process.sleep(1000 - rem(now, 1000))
  end

  # The targets were read when the batch started, minutes ago on a long set. A
  # single-segment job or a reanalysis may have named, stamped or deleted this one
  # since, so read it again right before paying AudD for it.
  defp still_target(seg, retry_all) do
    case MixQuery.get_segment(seg.id) do
      %Segment{audd_attempted_at: at} = fresh when at == seg.audd_attempted_at ->
        if target?(fresh, retry_all), do: fresh

      _changed_or_gone ->
        nil
    end
  end

  # A segment is a target when it has no name and either we're forcing a full retry or it has
  # never been attempted — so re-clicking doesn't re-pay AudD for known no-matches.
  defp target?(seg, retry_all),
    do: not Segment.named?(seg) and (retry_all or is_nil(seg.audd_attempted_at))

  defp identify_segment(seg, path) do
    with {:ok, result} <-
           identify_with_retry(path, seg.start_ms, seg.end_ms || seg.start_ms, max_retries()),
         {:ok, outcome} <- Mixes.record_recognition(seg, path, result) do
      outcome
    else
      {:error, reason} ->
        Logger.warning("recognize segment #{seg.id} failed (giving up): #{inspect(reason)}",
          segment_id: seg.id
        )

        :error
    end
  end

  defp identify_with_retry(path, start_ms, end_ms, retries) do
    case @recognizer.identify(path, start_ms, end_ms) do
      {:error, reason} when retries > 0 ->
        if transient?(reason) do
          retry_sleep(max_retries() - retries + 1)
          identify_with_retry(path, start_ms, end_ms, retries - 1)
        else
          {:error, reason}
        end

      result ->
        result
    end
  end

  # Worth retrying: HTTP 429 / 5xx, transport/timeout exceptions, and AudD rate-limit
  # envelopes. Domain errors (Beatgrid.Error) are matched by code BEFORE the generic
  # is_exception clause — they are exceptions structurally, but only these codes are
  # transient; the rest (unexpected shape, unreadable snippet…) must not burn retries.
  defp transient?(%Beatgrid.Error{code: :audd_http, details: %{status: status}}),
    do: status == 429 or status in 500..599

  defp transient?(%Beatgrid.Error{code: :audd_error, details: %{error: msg}})
       when is_binary(msg),
       do: String.contains?(String.downcase(msg), ["limit", "rate", "too many"])

  defp transient?(%Beatgrid.Error{}), do: false
  defp transient?(reason) when is_exception(reason), do: true
  defp transient?(_), do: false

  defp throttle, do: sleep(config(:throttle_ms, 2_500))
  defp retry_sleep(attempt), do: sleep(config(:retry_backoff_ms, 2_000) * attempt)
  defp sleep(0), do: :ok
  defp sleep(ms), do: Process.sleep(ms)

  defp max_retries, do: config(:max_retries, 4)

  defp config(key, default),
    do: :beatgrid |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
end
