defmodule Beatgrid.VocalReview do
  @moduledoc """
  Runs local speech recognition on explicit request. Pending lines belong to
  the analysis job and expire with its history. Only a DJ's reviewed line is
  added to the track's manual vocal cues.
  """
  alias Beatgrid.Audio.LyricTranscriber
  alias Beatgrid.{Error, Jobs, Library, Playback, Repo}
  alias Beatgrid.Library.{FileInfo, Marker, Track, Tracks}
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Workers.VocalReviewWorker

  @permanent ~w(file_missing missing_audio missing_executable missing_model track_too_long decode_failed invalid_transcript preview_changed)a
  @error_codes Map.new(
                 @permanent ++ ~w(timeout transcription_failed workspace_error)a,
                 &{Atom.to_string(&1), &1}
               )
  @max_lines 500
  @max_label_bytes 240

  @spec enqueue(Track.t()) :: {:ok, Oban.Job.t()} | {:error, Error.t()}
  def enqueue(%Track{status: :present} = track) do
    if File.regular?(path(track)) do
      case VocalReviewWorker.enqueue(track.id) do
        {:ok, job} ->
          {:ok, job}

        {:error, _} ->
          {:error, Error.new(:enqueue_failed, "Não foi possível enfileirar a transcrição.")}
      end
    else
      missing()
    end
  end

  def enqueue(%Track{}), do: missing()

  @spec status(Track.t()) :: :idle | :running | {:ready, [map()]} | {:error, Error.t()}
  def status(%Track{} = track) do
    describe_job(Jobs.vocal_review(track.id), track)
  end

  defp describe_job(nil, _track), do: :idle

  defp describe_job(%{state: "completed", meta: %{"lines" => lines, "file" => file}}, track) do
    if signature(track) == file, do: {:ready, lines}, else: changed()
  end

  defp describe_job(job, _track) do
    if Jobs.active_state?(job.state) do
      :running
    else
      code = Map.get(@error_codes, job.meta["failure"], :review_failed)
      {:error, Error.new(code, "A transcrição não foi concluída.")}
    end
  end

  @doc "Builds a pending preview for one Oban request without changing its track."
  @spec transcribe(Oban.Job.t()) ::
          :ok | {:error, atom()} | {:cancel, atom()} | {:snooze, pos_integer()}
  def transcribe(%Oban.Job{} = job) do
    with {:ok, meta} <- QuietMode.run_analysis(fn -> prepare_preview(job) end),
         {:ok, _job} <- Oban.update_job(job, %{meta: meta}) do
      :ok
    else
      :cached -> :ok
      {:error, :playback_active} -> {:snooze, 10}
      {:error, %Error{code: code}} -> fail_job(job, code)
      {:error, _} -> fail_job(job, :workspace_error)
    end
  end

  defp prepare_preview(%Oban.Job{args: %{"track_id" => id}, meta: meta}) do
    with %Track{status: :present} = track <- Tracks.get(id),
         file when is_map(file) <- signature(track),
         digest when is_binary(digest) <- FileInfo.sha256(path(track)) do
      preview(meta, track, digest, file)
    else
      _ -> missing()
    end
  end

  defp preview(%{"sha256" => digest, "file" => file, "lines" => _}, _track, digest, file),
    do: :cached

  defp preview(_meta, track, digest, file) do
    with {:ok, lines} <- LyricTranscriber.transcribe(path(track)),
         ^digest <- FileInfo.sha256(path(track)),
         ^file <- signature(track) do
      {:ok,
       %{
         "sha256" => digest,
         "file" => file,
         "lines" => reviewable_lines(lines, track.duration_ms)
       }}
    else
      {:error, _} = error -> error
      _ -> changed()
    end
  end

  defp fail_job(job, code) do
    case Oban.update_job(job, %{meta: %{"failure" => Atom.to_string(code)}}) do
      {:ok, _} when code in @permanent -> {:cancel, code}
      {:ok, _} -> {:error, code}
      {:error, _} -> {:error, :workspace_error}
    end
  end

  defp reviewable_lines(lines, duration) do
    clean =
      for %{"ms" => ms, "label" => label} <- lines,
          is_integer(ms) and ms >= 0 and (is_nil(duration) or ms < duration),
          is_binary(label) and byte_size(label) <= @max_label_bytes,
          trimmed = String.trim(label),
          trimmed != "",
          do: %{"ms" => ms, "label" => trimmed}

    clean |> Enum.uniq_by(& &1["ms"]) |> Enum.sort_by(& &1["ms"]) |> Enum.take(@max_lines)
  end

  @doc "Confirms one exact pending line against the current recording under its track row lock."
  @spec confirm(Track.t(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, Track.t()} | {:error, Error.t()}
  def confirm(%Track{} = track, ms, label, origin: :user)
      when is_integer(ms) and is_binary(label) do
    with {:ok, updated} <- Repo.transact(fn -> confirm_locked(track, ms, label) end) do
      Playback.broadcast_markers_changed(updated.id)
      {:ok, updated}
    end
  end

  def confirm(%Track{}, _ms, _label, _opts), do: changed()

  defp confirm_locked(track, ms, label) do
    with %Track{status: :present} = current <- Tracks.lock_at_path(track.id, track.rel_path),
         %{state: "completed", meta: %{"lines" => lines, "sha256" => digest}} <-
           Jobs.vocal_review(track.id),
         true <- %{"ms" => ms, "label" => label} in lines,
         true <- File.regular?(path(current)),
         ^digest <- FileInfo.sha256(path(current)) do
      add_reviewed_cue(current, ms, label)
    else
      _ -> changed()
    end
  end

  defp add_reviewed_cue(track, ms, label) do
    cues = track.cue_points || []

    case Map.get(Marker.vocal_labels(cues), ms, []) do
      [] ->
        points =
          case Enum.find_index(cues, &(&1["ms"] == ms)) do
            nil -> Enum.sort_by([Marker.vocal(ms, label) | cues], & &1["ms"])
            index -> List.update_at(cues, index, &Marker.with_vocal(&1, label))
          end

        save_cues(track, points)

      labels ->
        if label in labels,
          do: {:ok, track},
          else:
            {:error, Error.new(:marker_conflict, "Já existe outra frase vocal nessa posição.")}
    end
  end

  defp save_cues(track, cues) do
    case track |> Track.changeset(%{cue_points: cues}) |> Repo.update() do
      {:ok, updated} ->
        {:ok, updated}

      {:error, _} ->
        {:error, Error.new(:review_failed, "Não foi possível guardar a marca vocal.")}
    end
  end

  defp signature(track) do
    case File.stat(path(track), time: :posix) do
      {:ok, %{type: :regular} = stat} ->
        %{"mtime" => stat.mtime, "inode" => stat.inode, "size" => stat.size}

      _ ->
        nil
    end
  end

  defp changed, do: {:error, Error.new(:preview_changed, "A faixa ou a prévia mudou.")}

  defp missing,
    do: {:error, Error.new(:file_missing, "O arquivo desta faixa não está disponível.")}

  defp path(track), do: Path.join(Library.library_root(), track.rel_path)
end
