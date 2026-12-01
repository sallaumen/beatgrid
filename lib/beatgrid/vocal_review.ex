defmodule Beatgrid.VocalReview do
  @moduledoc """
  Runs local speech recognition on request, one recording or a whole batch at
  a time. Transcribed lines are kept per file version in `track_lyrics`, so a
  booth can show them long after the job is gone. Only a DJ's reviewed line is
  added to the track's manual vocal cues.
  """
  alias Beatgrid.Audio.LyricTranscriber
  alias Beatgrid.{Error, Jobs, Library, Playback, Repo}

  alias Beatgrid.Library.{
    FileInfo,
    Marker,
    Track,
    TrackLyrics,
    TrackLyricsQuery,
    TrackQuery,
    Tracks
  }

  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Workers.VocalReviewWorker

  @permanent ~w(file_missing missing_audio missing_executable missing_model track_too_long decode_failed invalid_transcript preview_changed)a
  # The recording itself is the problem: retrying the same bytes cannot help.
  @unusable ~w(track_too_long decode_failed invalid_transcript)a
  @error_codes Map.new(
                 @permanent ++ ~w(timeout transcription_failed workspace_error)a,
                 &{Atom.to_string(&1), &1}
               )
  @topic "lyrics"

  @doc "Subscribe the caller to `{:lyrics_changed, track_id}` after lyrics are saved."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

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

  @doc """
  Queues every present recording in `tracks` whose lyrics are missing or stale.
  An `:enqueue_failed` error carries `%{queued: n, failed: n}` in its details.
  """
  @spec enqueue_tracks([Track.t()]) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def enqueue_tracks(tracks) do
    present = Enum.filter(tracks, &(&1.status == :present))
    files = TrackLyricsQuery.files_for(Enum.map(present, & &1.id))

    present
    |> Enum.filter(&pending?(%{rel_path: &1.rel_path, file: Map.get(files, &1.id)}))
    |> enqueue_all()
  end

  @doc """
  Queues every present recording whose lyrics are missing or were made from an
  older file (a gain write, a replacement). Same bytes under a new stat reuse the
  stored lines without running the recognizer. Fails like `enqueue_tracks/1`.
  """
  @spec enqueue_pending() :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def enqueue_pending do
    TrackLyricsQuery.present_with_lyrics_file()
    |> Enum.filter(&pending?/1)
    |> enqueue_all()
  end

  @doc "Present recordings, and how many have lyrics made from their current file."
  @spec progress() :: %{transcribed: non_neg_integer(), total: non_neg_integer()}
  def progress do
    rows = TrackLyricsQuery.present_with_lyrics_file()
    %{transcribed: Enum.count(rows, &current?/1), total: length(rows)}
  end

  # A recording without a readable file cannot be transcribed, so it is never pending.
  defp pending?(row) do
    case signature(row) do
      nil -> false
      file -> file != row.file
    end
  end

  defp current?(%{file: nil}), do: false
  defp current?(row), do: row.file == signature(row)

  defp enqueue_all(tracks) do
    results = Enum.map(tracks, &VocalReviewWorker.enqueue(&1.id))
    queued = Enum.count(results, &match?({:ok, _}, &1))

    case length(results) - queued do
      0 ->
        {:ok, queued}

      failed ->
        message =
          "#{failed} faixa(s) não entraram na fila de letras (#{queued} entraram). " <>
            "Tente de novo ou consulte a fila de tarefas."

        {:error, Error.new(:enqueue_failed, message, %{queued: queued, failed: failed})}
    end
  end

  @doc """
  Stored lyric lines for the booth, `[]` when the track was never transcribed.

  shortcut: unlike `status/1` this ignores the stat signature — a gain write moves
  no words — so a recording replaced in place shows its old lines until re-transcribed.
  """
  @spec lyrics(Track.t() | Ecto.UUID.t() | nil) :: [map()]
  def lyrics(nil), do: []
  def lyrics(%Track{id: id}), do: lyrics(id)

  def lyrics(id) when is_binary(id) do
    case TrackLyricsQuery.for_track(id) do
      %{lines: lines} -> lines
      nil -> []
    end
  end

  @spec status(Track.t()) :: :idle | :running | {:ready, [map()]} | {:error, Error.t()}
  def status(%Track{} = track) do
    lyrics = TrackLyricsQuery.for_track(track.id)

    if lyrics && lyrics.file == signature(track),
      do: ready(lyrics.lines, Jobs.vocal_review(track.id)),
      else: describe_job(Jobs.vocal_review(track.id), lyrics)
  end

  # A row can be settled for bytes the recognizer refused (`settled/2`), with or
  # without older lines; its cancelled job still says why.
  defp ready(_lines, %{state: "cancelled", meta: %{"failure" => code}} = job)
       when code in unquote(Enum.map(@unusable, &Atom.to_string/1)),
       do: describe_job(job, nil)

  defp ready(lines, _job), do: {:ready, lines}

  defp describe_job(nil, nil), do: :idle
  defp describe_job(nil, _stale), do: changed()
  defp describe_job(%{state: "completed"}, _lyrics), do: changed()

  defp describe_job(job, _lyrics) do
    if Jobs.active_state?(job.state) do
      :running
    else
      code = Map.get(@error_codes, job.meta["failure"], :review_failed)
      {:error, Error.new(code, "A transcrição não foi concluída.")}
    end
  end

  @doc "Transcribes one Oban request into the track's stored lyrics without changing its cues."
  @spec transcribe(Oban.Job.t()) ::
          :ok | {:error, atom()} | {:cancel, atom()} | {:snooze, pos_integer()}
  def transcribe(%Oban.Job{} = job) do
    with {:ok, attrs} <- QuietMode.run_analysis(fn -> prepare_preview(job) end),
         {:ok, _lyrics} <- save_lyrics(attrs) do
      :ok
    else
      {:settle, attrs, code} ->
        # Settled as "no lyrics" for these bytes, so a batch does not decode them again.
        _ = save_lyrics(attrs)
        fail_job(job, code)

      {:error, :playback_active} ->
        {:snooze, 10}

      {:error, %Error{code: code}} ->
        fail_job(job, code)

      {:error, _} ->
        fail_job(job, :workspace_error)
    end
  end

  defp prepare_preview(%Oban.Job{args: %{"track_id" => id}}) do
    with %Track{status: :present} = track <- Tracks.get(id),
         file when is_map(file) <- signature(track),
         digest when is_binary(digest) <- FileInfo.sha256(path(track)) do
      preview(TrackLyricsQuery.for_track(id), track, digest, file)
    else
      _ -> missing()
    end
  end

  # A recording settled without lyrics under this very stat is skipped by every
  # batch, so the job is the DJ asking again: the recognizer gets another go.
  defp preview(%TrackLyrics{sha256: digest, file: file, lines: []}, track, digest, file),
    do: recognize(track, digest, file, nil)

  # Same bytes under a new stat (touch, copy-on-write): the heard lines still hold.
  defp preview(%TrackLyrics{sha256: digest} = lyrics, _track, digest, file),
    do:
      {:ok,
       %{
         track_id: lyrics.track_id,
         sha256: digest,
         file: file,
         # A row stored before the line rules tightened is settled into today's shape.
         lines: TrackLyrics.normalize_lines(lyrics.lines, nil)
       }}

  defp preview(lyrics, track, digest, file), do: recognize(track, digest, file, lyrics)

  defp recognize(track, digest, file, stored) do
    attrs = %{track_id: track.id, sha256: digest, file: file}

    with {:ok, lines} <- LyricTranscriber.transcribe(path(track)),
         ^digest <- FileInfo.sha256(path(track)),
         ^file <- signature(track) do
      {:ok, Map.put(attrs, :lines, TrackLyrics.normalize_lines(lines, track.duration_ms))}
    else
      {:error, %Error{code: code}} when code in @unusable ->
        {:settle, settled(attrs, stored), code}

      {:error, _} = error ->
        error

      _ ->
        changed()
    end
  end

  # Bytes the recognizer refuses never cost lines already heard. The row takes the
  # new stat, so no batch decodes this file again, and keeps the digest the lines
  # were heard in: `confirm/4` refuses them for these bytes and a DJ's retry, seeing
  # another digest, runs the recognizer for real.
  # shortcut: once Oban prunes the cancelled job, `status/1` shows such lines as
  # ready; stamp the refusal on the row (new column) if that ever misleads.
  defp settled(attrs, %TrackLyrics{lines: [_ | _] = lines, sha256: heard_in}),
    do: %{attrs | sha256: heard_in} |> Map.put(:lines, TrackLyrics.normalize_lines(lines, nil))

  defp settled(attrs, _stored), do: Map.put(attrs, :lines, [])

  # Every save is announced, including an unusable recording settled as `[]`.
  # The track row lock is the one `correct_line/4` takes, and the stored row is read
  # under it: a correction made while the recognizer ran is carried, not overwritten.
  defp save_lyrics(attrs) do
    Repo.transact(fn ->
      _ = TrackQuery.locked_cues(attrs.track_id)
      stored = TrackLyricsQuery.for_track(attrs.track_id) || %TrackLyrics{}

      %TrackLyrics{}
      |> TrackLyrics.changeset(%{
        attrs
        | lines: TrackLyrics.carry_edits(attrs.lines, stored.lines)
      })
      |> Repo.insert(
        on_conflict: {:replace, [:sha256, :file, :lines, :updated_at]},
        conflict_target: :track_id
      )
    end)
    |> tap(fn
      {:ok, lyrics} -> broadcast_lyrics_changed(lyrics.track_id)
      {:error, _} -> :ok
    end)
  end

  defp broadcast_lyrics_changed(track_id),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:lyrics_changed, track_id})

  defp fail_job(job, code) do
    case Oban.update_job(job, %{meta: %{"failure" => Atom.to_string(code)}}) do
      {:ok, _} when code in @permanent -> {:cancel, code}
      {:ok, _} -> {:error, code}
      {:error, _} -> {:error, :workspace_error}
    end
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
         %TrackLyrics{lines: lines, sha256: digest} <- TrackLyricsQuery.for_track(track.id),
         true <- Enum.any?(lines, &(&1["ms"] == ms and &1["label"] == label)),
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

  @doc """
  Replaces the words of the stored line starting at `ms` with the DJ's, under the
  track row lock. The line keeps its timing and is marked `"edited"`, which every
  later transcription honors (`TrackLyrics.carry_edits/2`).

  Only the words change: a line's start is its identity (the confirmed cue, the
  booth's current row and the search hit all point at it) and its ends are measured.

  A vocal cue confirmed from the old words is rewritten in the same transaction, so
  the booth never shows a cue and a line that disagree. A cue the DJ reworded on
  its own already differs from the line and is left alone.
  """
  @spec correct_line(Track.t(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, TrackLyrics.t()} | {:error, Error.t()}
  def correct_line(%Track{} = track, ms, label, origin: :user)
      when is_integer(ms) and is_binary(label) do
    with {:ok, {lyrics, changed}} <- Repo.transact(fn -> correct_locked(track, ms, label) end) do
      if :lyrics in changed, do: broadcast_lyrics_changed(track.id)
      if :markers in changed, do: Playback.broadcast_markers_changed(track.id)
      {:ok, lyrics}
    end
  end

  def correct_line(%Track{}, _ms, _label, _opts), do: changed()

  defp correct_locked(track, ms, label) do
    with %Track{} = current <- Tracks.lock_at_path(track.id, track.rel_path),
         %TrackLyrics{} = lyrics <- TrackLyricsQuery.for_track(track.id),
         %{"label" => heard} = line <- Enum.find(lyrics.lines, &(&1["ms"] == ms)) do
      case TrackLyrics.normalize_lines(
             [Map.merge(line, %{"label" => label, "edited" => true})],
             nil
           ) do
        [%{"label" => ^heard}] -> {:ok, {lyrics, []}}
        [corrected] -> save_correction(current, lyrics, heard, corrected)
        [] -> invalid_line(label)
      end
    else
      _ -> changed()
    end
  end

  defp save_correction(track, lyrics, heard, %{"ms" => ms, "label" => label} = corrected) do
    lines = Enum.map(lyrics.lines, &if(&1["ms"] == ms, do: corrected, else: &1))

    with {:ok, saved} <- lyrics |> TrackLyrics.changeset(%{lines: lines}) |> Repo.update(),
         {:ok, markers} <- follow_cue(track, ms, heard, label) do
      {:ok, {saved, [:lyrics | markers]}}
    else
      {:error, %Error{}} = error -> error
      {:error, _} -> {:error, Error.new(:review_failed, "Não foi possível guardar a correção.")}
    end
  end

  defp follow_cue(track, ms, heard, label) do
    cues = track.cue_points || []

    case Enum.find_index(cues, &(&1["ms"] == ms and Marker.vocal_label(&1) == heard)) do
      nil ->
        {:ok, []}

      index ->
        with {:ok, _} <-
               save_cues(track, List.update_at(cues, index, &Marker.with_vocal(&1, label))),
             do: {:ok, [:markers]}
    end
  end

  # `TrackLyrics` decides what a storable line is; this only words the refusal.
  defp invalid_line(label) do
    message =
      if String.trim(label) == "",
        do: "A frase não pode ficar vazia.",
        else: "A frase ficou longa demais. Encurte o trecho."

    {:error, Error.new(:invalid_line, message)}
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
