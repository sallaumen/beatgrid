defmodule Beatgrid.Workers.MixAnalyzeWorker do
  @moduledoc """
  Analyzes a downloaded mix: parses the description tracklist (AI), determines
  segment boundaries (description timestamps when present, else audio detection),
  analyzes each segment's BPM/Camelot (librosa), matches names to the library, and
  persists the segments. Marks the mix `:ready` and schedules a cancelable 24h audio
  cleanup. Quota-free (local librosa + Claude-Max).
  """
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 3,
    unique: [
      period: 3600,
      keys: [:mix_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  require Logger

  alias Beatgrid.Mixes
  alias Beatgrid.Mixes.{MixQuery, TracklistAI}
  alias Beatgrid.Soundcharts.Camelot

  @segmenter Application.compile_env(
               :beatgrid,
               [Beatgrid.Audio.SetSegmenter, :adapter],
               Beatgrid.Audio.SetSegmenter.LibrosaCli
             )

  @spec enqueue(Beatgrid.Mixes.Mix.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Beatgrid.Mixes.Mix{id: id}, opts \\ []) do
    args = if opts[:free_djs], do: %{mix_id: id, free_djs: true}, else: %{mix_id: id}
    args |> new() |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mix_id" => mix_id}} = job) do
    case Mixes.get_mix(mix_id) do
      nil -> {:cancel, :mix_not_found}
      %{audio_path: nil} = mix -> cancel_without_audio(mix)
      mix -> run(job, mix)
    end
  end

  defp run(job, mix) do
    tracklist = TracklistAI.parse(mix.description)
    boundaries = boundaries_for(mix, tracklist)

    on_progress = fn p -> Mixes.broadcast(Map.put(p, :mix_id, mix.id)) end

    with {:ok, raw_segments} <-
           @segmenter.analyze(mix.audio_path, boundaries, on_progress: on_progress),
         {:ok, _n} <- Mixes.replace_segments(mix, build_segments(raw_segments, tracklist)),
         {:ok, _} <-
           Mixes.set_status(mix, :ready, %{
             analyzed_at: DateTime.utc_now() |> DateTime.truncate(:second),
             error: nil
           }) do
      Mixes.broadcast(%{mix_id: mix.id, status: :ready})
      maybe_free_djs(job, mix)
      :ok
    else
      {:error, reason} ->
        fail(mix, reason)
    end
  end

  defp maybe_free_djs(%Oban.Job{args: %{"free_djs" => true}}, mix) do
    # A manual division would refuse the result, so skip the audio pass for it.
    if mix.chapters in [nil, []] and not MixQuery.manual_dj_parts?(mix.id) do
      with {:ok, cands} <- @segmenter.dj_candidates(mix.audio_path),
           parts = Enum.map(cands, &%{start_ms: &1.start_ms, dj_name: nil}),
           {:ok, _n} <- Mixes.replace_dj_parts(mix, :audio, parts) do
        Mixes.broadcast(%{mix_id: mix.id, stage: "dj_audio", done: 1, total: 1})
      else
        {:error, :manual_present} ->
          :ok

        {:error, reason} ->
          # Optional enrichment must not invalidate a completed segment analysis,
          # nor announce that a DJ division was saved when it was not.
          Logger.warning("DJ audio division not applied: #{inspect(reason, limit: 5)}",
            mix_id: mix.id
          )
      end
    end

    :ok
  end

  defp maybe_free_djs(_job, _mix), do: :ok

  defp boundaries_for(mix, tracklist) do
    case boundaries_from(tracklist) do
      [] -> chapter_boundaries(mix)
      bs -> bs
    end
  end

  defp chapter_boundaries(%{chapters_role: :tracks, chapters: chapters}) when is_list(chapters) do
    chapters
    |> Enum.map(&Map.get(&1, "start_ms"))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  defp chapter_boundaries(_mix), do: []

  # Path A: tracklist has timestamps → use them. Else [] → segmenter auto-detects.
  defp boundaries_from(tracklist) do
    tracklist
    |> Enum.map(& &1.start_seconds)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&(&1 * 1000))
    |> Enum.sort()
  end

  defp build_segments(raw_segments, tracklist) do
    # With timestamps (Path A), names align to segments by START TIME — the
    # segmenter may prepend an unnamed intro segment at 0, so a plain zip-by-index
    # would shift every name down by one. Without timestamps (Path B), fall back to
    # zip-by-order.
    by_start =
      for e <- tracklist, e.start_seconds != nil, into: %{}, do: {e.start_seconds * 1000, e}

    raw_segments
    |> Enum.with_index()
    |> Enum.map(fn {seg, i} ->
      entry =
        if map_size(by_start) > 0,
          do: Map.get(by_start, seg.start_ms),
          else: Enum.at(tracklist, i)

      build_segment(seg, i, entry)
    end)
  end

  defp build_segment(seg, i, entry) do
    camelot = Camelot.from_key(seg.key, seg.mode)
    match = entry && Mixes.match_track(entry.artist, entry.title)
    named? = entry && (entry.artist || entry.title)

    %{
      position: i,
      start_ms: seg.start_ms,
      end_ms: seg.end_ms,
      bpm_detected: seg.bpm,
      camelot_detected: camelot,
      artist: entry && entry.artist,
      title: entry && entry.title,
      name_source: if(named?, do: :description, else: :audio),
      matched_track_id: match && match.track_id,
      match_confidence: match && match.confidence
    }
  end

  # No retry brings the audio back: record the failure once and stop.
  defp cancel_without_audio(mix) do
    {:error, reason} = fail(mix, :no_audio)
    {:cancel, reason}
  end

  defp fail(mix, reason) do
    Mixes.set_status(mix, :failed, %{error: failure_message(reason)})
    Mixes.broadcast(%{mix_id: mix.id, status: :failed})
    {:error, reason}
  end

  defp failure_message(%Ecto.Changeset{errors: errors}), do: failure_message(errors)

  # The mixes.error column is varchar(255); an unexpected analyzer error must
  # not crash the failure path while trying to record a long diagnostic.
  defp failure_message(reason) do
    reason
    |> inspect(limit: 10, printable_limit: 200)
    |> String.codepoints()
    |> Enum.take(255)
    |> Enum.join()
  end
end
