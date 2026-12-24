defmodule Beatgrid.Workers.MixAnalyzeWorker do
  @moduledoc """
  Analyzes a downloaded mix: parses the description tracklist (AI), determines
  segment boundaries (description timestamps when present, else audio detection),
  analyzes each segment's BPM/Camelot (librosa), matches names to the library, and
  persists the segments with the `:ready` status. Quota-free (local librosa + Claude-Max).

  Replacing segments discards the names and links on them, so `args["replaces"]` carries the
  version of the segments the DJ agreed to lose. A run that finds other segments changes
  nothing, whether it is late, retried or repeated after an interruption.
  """
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 3,
    unique: [
      period: 3600,
      keys: [:mix_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Beatgrid.{Error, Mixes}
  alias Beatgrid.Mixes.{MixQuery, TracklistAI}
  alias Beatgrid.Soundcharts.Camelot

  @segmenter Application.compile_env(
               :beatgrid,
               [Beatgrid.Audio.SetSegmenter, :adapter],
               Beatgrid.Audio.SetSegmenter.LibrosaCli
             )

  @spec enqueue(Beatgrid.Mixes.Mix.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Beatgrid.Mixes.Mix{} = mix, opts \\ []),
    do: mix |> args(opts) |> new() |> Oban.insert()

  @doc "What a request made now asks for. A set without segments has nothing to replace."
  @spec args(Beatgrid.Mixes.Mix.t(), keyword()) :: map()
  def args(%Beatgrid.Mixes.Mix{id: id}, opts) do
    %{mix_id: id, free_djs: opts[:free_djs], replaces: MixQuery.lock_segments_version(id)}
    |> Map.reject(fn {_key, value} -> value in [nil, false] end)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mix_id" => mix_id}} = job) do
    case Mixes.get_mix(mix_id) do
      nil -> {:cancel, :mix_not_found}
      %{audio_path: nil, status: :analyzing} = mix -> fail(mix, :no_audio, :cancel)
      # A repeated job must not turn a finished set whose audio was deleted into a failed one.
      %{audio_path: nil} -> {:cancel, :no_audio}
      mix -> run(job, mix)
    end
  end

  defp run(%Oban.Job{args: args} = job, mix) do
    on_progress = fn p -> Mixes.broadcast(Map.put(p, :mix_id, mix.id)) end

    with :ok <- Mixes.verify_segments(mix, args["replaces"]),
         {:ok, tracklist, note} <- read_tracklist(mix, job),
         boundaries = boundaries_for(mix, tracklist),
         {:ok, raw_segments} <-
           @segmenter.analyze(mix.audio_path, boundaries, on_progress: on_progress),
         {:ok, _mix} <-
           Mixes.save_analysis(mix, build_segments(raw_segments, tracklist), args, note) do
      Mixes.broadcast(%{mix_id: mix.id, status: :ready})
    else
      {:error, %Error{code: :segments_changed} = reason} -> keep(mix, reason)
      {:error, reason} -> fail(mix, reason)
    end
  end

  # The tracklist carries the names. While Claude does not answer, a set that already has
  # segments keeps them; a new one is still split by its audio, and says the names are missing.
  defp read_tracklist(mix, %Oban.Job{args: args, attempt: attempt, max_attempts: max}) do
    case TracklistAI.parse(mix.description) do
      {:ok, entries} ->
        {:ok, entries, nil}

      {:error, _reason} when attempt >= max and not is_map_key(args, "replaces") ->
        {:ok, [], "tracklist_unread"}

      {:error, _reason} = error ->
        error
    end
  end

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

  defp keep(mix, reason) do
    with {:ok, _mix} <- Mixes.set_status(mix, :ready) do
      Mixes.broadcast(%{mix_id: mix.id, status: :ready, stage: "analysis_kept"})
      {:cancel, reason}
    end
  end

  defp fail(mix, reason, outcome \\ :error) do
    with :ok <- Mixes.mark_failed(mix, reason), do: {outcome, reason}
  end
end
