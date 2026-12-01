defmodule Beatgrid.Lyrics do
  @moduledoc """
  The stored lyric lines of a recording: reading them, saving a transcript over
  them and the DJ's corrections. `Beatgrid.Library.TrackLyrics` says what a line
  is and how corrections survive a new transcript; this module applies those
  rules to the stored row.

  Every write takes the track row lock, so a transcript and a correction never
  overwrite each other, and announces `{:lyrics_changed, track_id}`
  (`t:Beatgrid.Events.lyrics_changed/0`).

  When the recognizer runs, whether stored lines still match the file and which
  line becomes a vocal cue belong to `Beatgrid.VocalReview`.
  """
  alias Beatgrid.{Error, Playback, Repo}
  alias Beatgrid.Library.{Marker, Track, TrackLyrics, TrackLyricsQuery, TrackQuery, Tracks}

  @topic "lyrics"

  @doc "Subscribe the caller to `{:lyrics_changed, track_id}` after lyrics are saved."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  defdelegate for_track(track_id), to: TrackLyricsQuery
  defdelegate files_for(track_ids), to: TrackLyricsQuery

  @doc "Stored lines per track id, for several tracks in one read."
  defdelegate lines_for(track_ids), to: TrackLyricsQuery
  defdelegate present_with_lyrics_file(), to: TrackLyricsQuery

  @doc """
  Stored lyric lines for the booth, `[]` when the track was never transcribed.

  shortcut: this ignores which file version the lines were heard in — a gain write
  moves no words — so a recording replaced in place shows its old lines until
  re-transcribed.
  """
  @spec lines(Track.t() | Ecto.UUID.t() | nil) :: [TrackLyrics.line()]
  def lines(nil), do: []
  def lines(%Track{id: id}), do: lines(id)

  def lines(id) when is_binary(id) do
    case for_track(id) do
      %{lines: lines} -> lines
      nil -> []
    end
  end

  @doc """
  Saves a transcript of the file version named by `sha256` and `file` as the
  track's lyrics, replacing the stored row. The DJ's corrections in that row are
  put back into the new lines (`TrackLyrics.carry_edits/3`).

  The stored row is read under the track row lock, the one `correct_line/4`
  takes: a correction made while the recognizer ran is carried, not overwritten.
  Every save is announced, including an empty transcript.
  """
  @spec save_transcript(
          %{
            track_id: Ecto.UUID.t(),
            sha256: String.t(),
            file: map(),
            lines: [TrackLyrics.line()]
          },
          keyword()
        ) :: {:ok, TrackLyrics.t()} | {:error, Ecto.Changeset.t()}
  def save_transcript(%{track_id: track_id, lines: heard} = attrs, origin: :transcription) do
    Repo.transact(fn ->
      _ = TrackQuery.locked_cues(track_id)
      stored = for_track(track_id) || %TrackLyrics{}
      duration_ms = with %Track{duration_ms: ms} <- Tracks.get(track_id), do: ms
      lines = TrackLyrics.carry_edits(heard, stored.lines, duration_ms)

      %TrackLyrics{}
      |> TrackLyrics.changeset(%{attrs | lines: lines})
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

  @doc """
  Replaces the words of the stored line starting at `ms` with the DJ's, under the
  track row lock. The line keeps its timing, is marked `"edited"`, which every
  later transcript honors (`save_transcript/2`), and remembers what the recognizer
  `"heard"` for `revert_line/3`.

  Only the words change: a line's start is its identity (the confirmed cue, the
  booth's current row and the search hit all point at it) and its ends are measured.

  A vocal cue confirmed from the old words is rewritten in the same transaction, so
  the booth never shows a cue and a line that disagree. A cue the DJ reworded or
  moved on its own no longer matches the line and is left alone.
  """
  @spec correct_line(Track.t(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, TrackLyrics.t()} | {:error, Error.t()}
  def correct_line(%Track{} = track, ms, label, origin: :user)
      when is_integer(ms) and is_binary(label) do
    edit_line(track, ms, fn %{"label" => was} = line ->
      edit = %{"label" => label, "edited" => true, "heard" => line["heard"] || was}

      case TrackLyrics.normalize_lines([Map.merge(line, edit)], nil) do
        [%{"label" => ^was}] -> :unchanged
        [corrected] -> {:ok, corrected}
        [] -> invalid_line(label)
      end
    end)
  end

  def correct_line(%Track{}, _ms, _label, _opts), do: changed()

  @doc """
  Gives the corrected line starting at `ms` back the words the recognizer heard
  and drops its `"edited"` mark, so the next transcript may reword it. A cue that
  followed the correction follows it back. A line never corrected is left as is.

  shortcut: a correction saved before lines kept `"heard"` has nothing to go back
  to and is refused with `:original_unknown`.
  """
  @spec revert_line(Track.t(), non_neg_integer(), keyword()) ::
          {:ok, TrackLyrics.t()} | {:error, Error.t()}
  def revert_line(%Track{} = track, ms, origin: :user) when is_integer(ms) do
    edit_line(track, ms, fn
      %{"edited" => true, "heard" => heard} = line ->
        {:ok, line |> Map.drop(["edited", "heard"]) |> Map.put("label", heard)}

      %{"edited" => true} ->
        {:error, Error.new(:original_unknown, "O texto ouvido desta frase não foi guardado.")}

      _never_corrected ->
        :unchanged
    end)
  end

  def revert_line(%Track{}, _ms, _opts), do: changed()

  # Rewrites the stored line starting at `ms` with `rewrite`, takes the cue made
  # from its words along and announces what changed.
  defp edit_line(track, ms, rewrite) do
    with {:ok, {lyrics, changed}} <- Repo.transact(fn -> edit_locked(track, ms, rewrite) end) do
      if :lyrics in changed, do: broadcast_lyrics_changed(track.id)
      if :markers in changed, do: Playback.broadcast_markers_changed(track.id)
      {:ok, lyrics}
    end
  end

  defp edit_locked(track, ms, rewrite) do
    with %Track{} = current <- Tracks.lock_at_path(track.id, track.rel_path),
         %TrackLyrics{} = lyrics <- for_track(track.id),
         # A row stored under older line rules is settled into today's shape, or the
         # changeset would refuse the whole row for a line this edit never touched.
         lines = TrackLyrics.normalize_lines(lyrics.lines, nil),
         %{} = line <- Enum.find(lines, &(&1["ms"] == ms)) do
      case rewrite.(line) do
        :unchanged -> {:ok, {lyrics, []}}
        {:ok, rewritten} -> save_line(current, lyrics, lines, line, rewritten)
        {:error, %Error{}} = error -> error
      end
    else
      _ -> changed()
    end
  end

  defp save_line(track, lyrics, lines, %{"ms" => ms, "label" => was}, %{"label" => label} = line) do
    lines = Enum.map(lines, &if(&1["ms"] == ms, do: line, else: &1))

    with {:ok, saved} <- lyrics |> TrackLyrics.changeset(%{lines: lines}) |> Repo.update(),
         {:ok, markers} <- follow_cue(track, ms, was, label) do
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
        reworded = List.update_at(cues, index, &Marker.with_vocal(&1, label))

        case track |> Track.changeset(%{cue_points: reworded}) |> Repo.update() do
          {:ok, _} ->
            {:ok, [:markers]}

          {:error, _} ->
            {:error, Error.new(:review_failed, "Não foi possível guardar a marca vocal.")}
        end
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

  defp broadcast_lyrics_changed(track_id),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:lyrics_changed, track_id})

  defp changed, do: {:error, Error.new(:preview_changed, "A faixa ou a prévia mudou.")}
end
