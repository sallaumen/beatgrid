defmodule Beatgrid.Mixes do
  @moduledoc """
  Online DJ sets ("mixes") imported for study: a `Mix` (the recorded set) and its
  ordered `Segment`s (the tracks within it). This module is the data/query boundary;
  download, audio analysis, and AI naming live in their own ports/workers.
  """
  # `from` only — reads live in `MixQuery`; the import serves the transactional
  # delete_all + reinsert mutations below.
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Beatgrid.Audio.MixCutter
  alias Beatgrid.Error
  alias Beatgrid.Integrations
  alias Beatgrid.Library
  alias Beatgrid.Library.{Filename, GenreFolders, Normalize, Preparation, Tracks}
  alias Beatgrid.Mixes.{DjPart, DjTimestamps, Mix, MixQuery, Segment}
  alias Beatgrid.Repo

  alias Beatgrid.Workers.{
    MixAnalyzeWorker,
    MixCutWorker,
    MixDjAudioWorker,
    MixDjVisionWorker,
    MixDownloadWorker,
    MixRecognizeWorker,
    MixWaveWorker
  }

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Mixes.Source, :adapter],
             Beatgrid.Mixes.Source.YtDlp
           )

  @min_cut_ms 5_000
  @max_cut_ms 15 * 60 * 1000
  @topic "mixes"

  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a mix-progress event (contract: `Beatgrid.Events`)."
  @spec broadcast(Beatgrid.Events.mix_progress()) :: :ok
  def broadcast(payload),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:mix_progress, payload})

  @doc "Announces a committed result without retrying completed work during a PubSub restart."
  @spec broadcast_completion(Beatgrid.Events.mix_progress()) :: :ok
  def broadcast_completion(%{mix_id: id, stage: stage} = payload) do
    broadcast(payload)
  rescue
    error in [ArgumentError, MatchError] ->
      Logger.warning(
        "Mix #{id} completed #{stage}, notification unavailable: #{Exception.message(error)}"
      )
  end

  @spec detect_source(String.t()) :: {:ok, String.t()} | {:error, :unsupported_source}
  def detect_source(url) when is_binary(url) do
    case URI.parse(url).host do
      nil -> {:error, :unsupported_source}
      host -> classify_host(String.downcase(host))
    end
  end

  def detect_source(_), do: {:error, :unsupported_source}

  defp classify_host(host) do
    cond do
      host in ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"] ->
        {:ok, "youtube"}

      host == "soundcloud.com" or String.ends_with?(host, ".soundcloud.com") ->
        {:ok, "soundcloud"}

      true ->
        {:error, :unsupported_source}
    end
  end

  @spec import_url(String.t()) ::
          {:ok, Mix.t()} | {:error, :unsupported_source | Ecto.Changeset.t()}
  def import_url(url) do
    Repo.transact(fn ->
      with {:ok, source} <- detect_source(url),
           {:ok, mix} <- create_mix(%{source: source, source_url: url, status: :downloading}),
           {:ok, _job} <- MixDownloadWorker.enqueue(mix) do
        {:ok, mix}
      end
    end)
  end

  @spec fetch_source(String.t(), String.t()) ::
          {:ok, Beatgrid.Mixes.Source.meta()} | {:error, term()}
  def fetch_source(url, dest_dir), do: @adapter.fetch(url, dest_dir)

  @spec update_mix(Mix.t(), map()) :: {:ok, Mix.t()} | {:error, Ecto.Changeset.t()}
  def update_mix(%Mix{} = mix, attrs), do: mix |> Mix.changeset(attrs) |> Repo.update()

  @spec create_mix(map()) :: {:ok, Mix.t()} | {:error, Ecto.Changeset.t()}
  def create_mix(attrs), do: %Mix{} |> Mix.changeset(attrs) |> Repo.insert()

  @spec get_mix(binary()) :: Mix.t() | nil
  defdelegate get_mix(id), to: MixQuery, as: :get

  @spec wave(binary()) :: binary() | nil
  defdelegate wave(id), to: MixQuery

  @spec wave?(binary()) :: boolean()
  defdelegate wave?(id), to: MixQuery

  @spec wave_version(binary()) :: String.t() | nil
  defdelegate wave_version(id), to: MixQuery

  @doc "Queue the first read of a recording. Playback can defer the mixes queue."
  @spec request_wave(Mix.t(), :open | :download) :: :ok | {:error, term()}
  def request_wave(mix, source \\ :open)

  def request_wave(%Mix{audio_path: path, audio_deleted_at: nil} = mix, source)
      when is_binary(path) do
    if wave?(mix.id) do
      :ok
    else
      with {:ok, _job} <- MixWaveWorker.enqueue(mix, source), do: :ok
    end
  end

  def request_wave(%Mix{}, _source), do: :ok

  @doc "A rename can replace a file without changing its path or size. Ignore read access time."
  @spec wave_source(String.t()) :: {:ok, map()} | {:error, :no_audio}
  def wave_source(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular} = stat} ->
        {:ok, Map.take(stat, [:major_device, :minor_device, :inode, :size, :mtime, :ctime])}

      _ ->
        {:error, :no_audio}
    end
  end

  @doc "Publish only for the cache that was decoded. The audio can be released during a read."
  @spec save_wave(binary(), String.t(), binary(), map() | nil) :: :ok | {:error, :audio_changed}
  def save_wave(id, path, levels, source \\ nil)
      when is_binary(path) and is_binary(levels) and byte_size(levels) > 0 do
    current =
      from m in Mix,
        where: m.id == ^id and m.audio_path == ^path and is_nil(m.audio_deleted_at),
        where: is_nil(m.wave)

    # Check the file again under the UPDATE lock. No lock is held during decoding.
    result =
      Repo.transact(fn ->
        with {1, _} <- Repo.update_all(current, set: [wave: levels]),
             true <- is_nil(source) or wave_source(path) == {:ok, source} do
          {:ok, :saved}
        else
          _ -> {:error, :audio_changed}
        end
      end)

    with {:ok, :saved} <- result, do: :ok
  end

  @spec get_with_segments(binary()) :: Mix.t() | nil
  defdelegate get_with_segments(id), to: MixQuery

  @spec list_mixes() :: [Mix.t()]
  defdelegate list_mixes, to: MixQuery, as: :list

  @spec create_segment(map()) :: {:ok, Segment.t()} | {:error, Ecto.Changeset.t()}
  def create_segment(attrs), do: %Segment{} |> Segment.changeset(attrs) |> Repo.insert()

  @doc "Saves the DJ's segment identification and updates its library match."
  @spec identify_segment_manually(Segment.t(), String.t(), String.t()) ::
          {:ok, Segment.t()} | {:error, Ecto.Changeset.t()}
  def identify_segment_manually(%Segment{} = segment, artist, title) do
    changeset = Segment.changeset(segment, %{artist: artist, title: title, name_source: :manual})

    with {:ok, identified} <- Ecto.Changeset.apply_action(changeset, :update) do
      match = match_track(identified.artist, identified.title)

      changeset
      |> Ecto.Changeset.change(%{
        matched_track_id: match && match.track_id,
        match_confidence: match && match.confidence
      })
      |> Repo.update()
    end
  end

  @spec update_segment(Segment.t(), map()) :: {:ok, Segment.t()} | {:error, Ecto.Changeset.t()}
  def update_segment(%Segment{} = segment, attrs),
    do: segment |> Segment.changeset(attrs) |> Repo.update()

  # ── Segment corrections: name, library link, AudD verdict, merge and split ────
  # All of these edit `mix_segments` rows only. The recording's audio file is
  # never read or written here.

  @min_split_ms 5_000
  @candidate_limit 6

  @typedoc "What `undo_segment_edit/2` needs: the rows an edit produced and the rows it replaced."
  @type segment_undo :: %{
          remove: [%{id: binary(), version: String.t()}],
          restore: [Segment.t()]
        }

  @doc """
  Reads the one-line identification the DJ types while reviewing:
  `"Artista - Título"`; text without a spaced dash is the title alone.
  """
  @spec parse_identification(String.t()) :: {String.t(), String.t()}
  def parse_identification(text) when is_binary(text) do
    # A trailing dash ("Marinês -") is an artist with the title still missing.
    case String.split(String.trim(text), ~r/\s+[-–—](\s+|$)/u, parts: 2) do
      [artist, title] -> {String.trim(artist), String.trim(title)}
      [title] -> {"", title}
    end
  end

  @doc "Up to six present library tracks matching the title being typed."
  @spec library_candidates(String.t()) :: [Library.Track.t()]
  def library_candidates(text) when is_binary(text) do
    case parse_identification(text) do
      {_artist, ""} -> []
      {_artist, title} -> Tracks.search_present(title, @candidate_limit)
    end
  end

  @doc """
  For titled, unlinked segments: how many present tracks share the title alone.
  A suggestion for the DJ to confirm; nothing is linked here.
  """
  @spec title_candidates([Segment.t()]) :: %{binary() => pos_integer()}
  def title_candidates(segments) do
    titles =
      for %Segment{matched_track_id: nil, title: title} = seg <- segments,
          norm = Normalize.normalize(title),
          norm != "",
          do: {seg.id, norm}

    counts = titles |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Tracks.present_title_counts()
    for {id, norm} <- titles, count = counts[norm], into: %{}, do: {id, count}
  end

  @doc "The DJ says this segment is that library track: its name and the match are saved together."
  @spec link_segment_to_track(Segment.t(), binary()) ::
          {:ok, Segment.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def link_segment_to_track(%Segment{} = segment, track_id) do
    case Ecto.UUID.cast(track_id) do
      {:ok, id} -> link_to(segment, Tracks.get(id))
      :error -> link_to(segment, nil)
    end
  end

  defp link_to(segment, %Library.Track{status: :present} = track) do
    update_segment(segment, %{
      artist: track.tag_artist,
      title: track.tag_title || Path.rootname(track.filename),
      name_source: :manual,
      matched_track_id: track.id,
      match_confidence: :high
    })
  end

  defp link_to(_segment, _missing),
    do: {:error, Error.new(:track_not_found, "The track is no longer present in the library")}

  @doc "Removes the library match and keeps the name."
  @spec unlink_segment(Segment.t()) :: {:ok, Segment.t()} | {:error, Ecto.Changeset.t()}
  def unlink_segment(%Segment{} = segment),
    do: update_segment(segment, %{matched_track_id: nil, match_confidence: nil})

  @doc """
  The DJ rejects a name AudD returned. The name and its match go; `audd_attempted_at`
  stays, because the query was paid for and a batch must not repeat it unasked.
  """
  @spec reject_recognition(Segment.t()) ::
          {:ok, Segment.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def reject_recognition(%Segment{name_source: :fingerprint} = segment) do
    update_segment(segment, %{
      artist: nil,
      title: nil,
      name_source: nil,
      matched_track_id: nil,
      match_confidence: nil
    })
  end

  def reject_recognition(%Segment{}),
    do: {:error, Error.new(:not_fingerprint, "This name did not come from AudD")}

  @doc "Identifies both rows as shown before a merge, including edits within one timestamp tick."
  @spec merge_version(Segment.t(), Segment.t()) :: String.t()
  def merge_version(%Segment{} = previous, %Segment{} = segment),
    do: edit_version([previous, segment])

  # Renumbering is derived from the audio windows. It can change a position
  # during the same transaction without changing the material being reviewed.
  defp edit_version(segments) do
    fields = Segment.__schema__(:fields) -- [:position]
    rows = Enum.map(segments, &Map.take(&1, fields))
    :sha256 |> :crypto.hash(:erlang.term_to_binary(rows)) |> Base.encode16()
  end

  @doc """
  Joins a segment into the one before it: the previous segment now ends where this
  one ended and this row is removed. The previous name and match win, unless it
  had no title. A segment that opens a DJ's part stays separate.
  """
  @spec merge_segments(Mix.t(), binary(), String.t() | :current) ::
          {:ok, %{segment: Segment.t(), undo: segment_undo()}}
          | {:error, Error.t() | Ecto.Changeset.t()}
  def merge_segments(%Mix{id: mix_id}, segment_id, version \\ :current) do
    with_locked_mix(mix_id, fn _mix ->
      with {:ok, {previous, segment}} <-
             merge_pair(MixQuery.lock_segments_by_start(mix_id), segment_id),
           :ok <- verify_pair(previous, segment, version),
           :ok <- refuse_dj_boundary(segment),
           {:ok, merged} <- update_segment(previous, merged_attrs(previous, segment)),
           {:ok, _deleted} <- Repo.delete(segment) do
        renumber_segments(mix_id)
        {:ok, %{segment: merged, undo: %{remove: [stamp(merged)], restore: [previous, segment]}}}
      end
    end)
  end

  defp verify_pair(_previous, _segment, :current), do: :ok

  defp verify_pair(previous, segment, version) do
    if merge_version(previous, segment) == version,
      do: :ok,
      else: {:error, Error.new(:merge_changed, "The reviewed pair changed")}
  end

  defp merge_pair(segments, segment_id) do
    case Enum.find_index(segments, &(&1.id == segment_id)) do
      nil -> {:error, Error.new(:segment_not_found, "Segment no longer exists")}
      0 -> {:error, Error.new(:first_segment, "The first segment has nothing before it")}
      index -> {:ok, {Enum.at(segments, index - 1), Enum.at(segments, index)}}
    end
  end

  defp refuse_dj_boundary(segment) do
    if MixQuery.dj_part_starts_at?(segment.mix_id, segment.start_ms),
      do: {:error, Error.new(:dj_boundary, "This segment opens a DJ's part")},
      else: :ok
  end

  defp merged_attrs(previous, segment) do
    name =
      if blank_to_nil(previous.title),
        do: %{},
        else:
          Map.take(segment, [:artist, :title, :name_source, :matched_track_id, :match_confidence])

    Map.merge(name, %{
      end_ms: segment.end_ms,
      audd_attempted_at: latest(previous.audd_attempted_at, segment.audd_attempted_at)
    })
  end

  defp latest(nil, other), do: other
  defp latest(one, nil), do: one
  defp latest(one, other), do: Enum.max([one, other], DateTime)

  @doc """
  Cuts a segment in two at `at_ms`, at least five seconds from either end. The first
  half keeps the name and match; the second starts untitled and carries the AudD
  stamp, so a batch never spends on audio that was already paid for.
  """
  @spec split_segment(Mix.t(), binary(), integer()) ::
          {:ok, %{segments: [Segment.t()], undo: segment_undo()}}
          | {:error, Error.t() | Ecto.Changeset.t()}
  def split_segment(%Mix{id: mix_id}, segment_id, at_ms) when is_integer(at_ms) do
    with_locked_mix(mix_id, fn mix ->
      with {:ok, segment} <- segment_of(mix_id, segment_id),
           :ok <- validate_split(segment, mix, at_ms),
           {:ok, first} <- update_segment(segment, %{end_ms: at_ms}),
           {:ok, second} <-
             create_segment(%{
               mix_id: mix_id,
               position: segment.position + 1,
               start_ms: at_ms,
               end_ms: segment.end_ms,
               audd_attempted_at: segment.audd_attempted_at
             }) do
        renumber_segments(mix_id)

        {:ok,
         %{
           segments: [first, second],
           undo: %{remove: [stamp(first), stamp(second)], restore: [segment]}
         }}
      end
    end)
  end

  defp segment_of(mix_id, segment_id) do
    case MixQuery.get_segment(segment_id) do
      %Segment{mix_id: ^mix_id} = segment -> {:ok, segment}
      _other -> {:error, Error.new(:segment_not_found, "Segment no longer exists")}
    end
  end

  defp validate_split(segment, mix, at_ms) do
    finish = segment.end_ms || mix.duration_ms

    if is_integer(finish) and at_ms >= segment.start_ms + @min_split_ms and
         at_ms <= finish - @min_split_ms,
       do: :ok,
       else:
         {:error,
          Error.new(:split_too_close, "A split needs five seconds on each side", %{at_ms: at_ms})}
  end

  @doc """
  Puts back the rows a merge or split replaced. Refused when the rows it produced
  were edited, replaced or used to start a new DJ part at the split point.
  """
  @spec undo_segment_edit(Mix.t(), segment_undo()) ::
          {:ok, non_neg_integer()} | {:error, Error.t() | Ecto.Changeset.t()}
  def undo_segment_edit(%Mix{id: mix_id}, %{remove: produced, restore: originals}) do
    with_locked_mix(mix_id, fn _mix ->
      with :ok <- validate_undo(mix_id, produced),
           ids = Enum.map(produced, & &1.id),
           {_deleted, nil} <- Repo.delete_all(from s in Segment, where: s.id in ^ids),
           {:ok, count} <- reinsert_segments(originals) do
        renumber_segments(mix_id)
        {:ok, count}
      end
    end)
  end

  defp validate_undo(mix_id, produced) do
    current = Map.new(MixQuery.lock_segments_by_start(mix_id), &{&1.id, &1})

    if Enum.all?(produced, &(stamp(current[&1.id]) == &1)),
      do: check_undo_boundary(produced, current),
      else: {:error, Error.new(:segment_changed, "The segments changed after this edit")}
  end

  # Undoing a split joins the two halves. The second start disappears, just
  # as it would in a direct merge. Undoing a merge only adds a start.
  defp check_undo_boundary([_first, second], current), do: refuse_dj_boundary(current[second.id])
  defp check_undo_boundary([_merged], _current), do: :ok

  defp reinsert_segments(originals) do
    fields = Segment.__schema__(:fields) -- [:id, :inserted_at, :updated_at]

    Enum.reduce_while(originals, {:ok, 0}, fn original, {:ok, count} ->
      case %Segment{id: original.id}
           |> Segment.changeset(Map.take(original, fields))
           |> Repo.insert() do
        {:ok, _segment} -> {:cont, {:ok, count + 1}}
        {:error, _changeset} = error -> {:halt, error}
      end
    end)
  end

  defp stamp(nil), do: nil
  defp stamp(segment), do: %{id: segment.id, version: edit_version([segment])}

  defp renumber_segments(mix_id) do
    mix_id
    |> MixQuery.segments_by_start()
    |> Enum.with_index()
    |> Enum.each(fn {segment, index} ->
      if segment.position != index do
        Repo.update_all(from(s in Segment, where: s.id == ^segment.id), set: [position: index])
      end
    end)
  end

  @doc "Titled segments with no library match, across every recording: the shopping list."
  @spec named_unmatched_segments() :: [Segment.t()]
  defdelegate named_unmatched_segments, to: MixQuery

  @spec set_status(Mix.t(), atom(), map()) :: {:ok, Mix.t()} | {:error, Ecto.Changeset.t()}
  def set_status(%Mix{} = mix, status, extra \\ %{}),
    do: update_mix(mix, Map.put(extra, :status, status))

  @doc "Records a failed mix and notifies open views after the database update."
  @spec mark_failed(Mix.t(), term()) :: :ok | {:error, Ecto.Changeset.t()}
  def mark_failed(%Mix{} = mix, reason) do
    # PostgreSQL counts codepoints, including combining marks, for varchar(255).
    message = reason |> failure_message() |> String.codepoints() |> Enum.take(255) |> Enum.join()

    with {:ok, _mix} <- set_status(mix, :failed, %{error: message}) do
      broadcast(%{mix_id: mix.id, status: :failed})
    end
  end

  defp failure_message(%Error{message: message}) when is_binary(message), do: message
  defp failure_message(%Ecto.Changeset{errors: errors}), do: failure_message(errors)
  defp failure_message(reason), do: inspect(reason, limit: 10, printable_limit: 200)

  @doc """
  Replaces all of a mix's segments with the given attrs (in a transaction).

  AudD is paid per call, so its result outlives a reanalysis: a new segment over
  exactly the same `start_ms`/`end_ms` keeps the old `audd_attempted_at`, and the
  fingerprint name when the new attrs bring none. A range that moved by even a
  millisecond is different audio and starts clean. Hand-typed names are not kept.
  """
  @spec replace_segments(Mix.t(), [map()]) ::
          {:ok, non_neg_integer()} | {:error, Ecto.Changeset.t() | Error.t()}
  def replace_segments(%Mix{id: mix_id}, segments) do
    with_locked_mix(mix_id, fn _mix ->
      paid = Map.new(MixQuery.audd_attempted_segments(mix_id), &{{&1.start_ms, &1.end_ms}, &1})
      Repo.delete_all(from s in Segment, where: s.mix_id == ^mix_id)
      segments |> Enum.map(&carry_audd(&1, paid)) |> insert_segments(mix_id)
    end)
  end

  @doc """
  Whether the segments on file are still the ones a request agreed to replace, named by
  `MixQuery.lock_segments_version/1`. Any name, link, merge, split or finished analysis
  since then refuses it.
  """
  @spec verify_segments(Mix.t(), String.t() | nil) :: :ok | {:error, Error.t()}
  def verify_segments(%Mix{id: id}, version) do
    if MixQuery.lock_segments_version(id) == version do
      :ok
    else
      {:error,
       Error.new(
         :segments_changed,
         "As faixas mudaram depois do pedido e nada foi substituído. Refaça a análise na página do set."
       )}
    end
  end

  @doc """
  Stores a finished analysis: the segments, the `:ready` status and the DJ pass the request
  asked for, together or not at all. `request` holds the job's args; `note` stays in `error`.
  """
  @spec save_analysis(Mix.t(), [map()], map(), String.t() | nil) ::
          {:ok, Mix.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def save_analysis(%Mix{id: id}, segments, request, note) do
    with_locked_mix(id, fn mix ->
      with :ok <- verify_segments(mix, request["replaces"]),
           {:ok, _count} <- replace_segments(mix, segments),
           {:ok, ready} <-
             set_status(mix, :ready, %{analyzed_at: DateTime.utc_now(:second), error: note}),
           {:ok, _job} <- request_dj_pass(ready, request["free_djs"]) do
        {:ok, ready}
      end
    end)
  end

  # Its own job, so an interruption repeats this pass and never the analysis before it.
  defp request_dj_pass(mix, free_djs?) do
    if free_djs? && audio_dj_analysis?(mix),
      do: MixDjAudioWorker.enqueue(mix),
      else: {:ok, nil}
  end

  @doc "Save a paid reply on its audio window, preserving any identification the DJ has made."
  @spec record_recognition(
          Segment.t(),
          String.t(),
          :no_match | %{artist: String.t(), title: String.t()}
        ) ::
          {:ok, :matched | :no_match | :skipped} | {:error, term()}
  def record_recognition(%Segment{} = segment, path, result) do
    with_locked_mix(segment.mix_id, fn mix ->
      with %Mix{audio_path: ^path, audio_deleted_at: nil} <- mix,
           %Segment{} = current <- MixQuery.lock_recognition_window(segment) do
        save_recognition(current, result)
      else
        _gone -> {:ok, :skipped}
      end
    end)
  end

  defp save_recognition(current, result) do
    {outcome, attrs} = recognition_attrs(current, result)
    stamped = Map.put(attrs, :audd_attempted_at, DateTime.utc_now(:second))
    with {:ok, _} <- update_segment(current, stamped), do: {:ok, outcome}
  end

  defp recognition_attrs(_current, :no_match), do: {:no_match, %{}}

  defp recognition_attrs(current, %{artist: artist, title: title}) do
    if Segment.named?(current) do
      {:skipped, %{}}
    else
      match = match_track(artist, title)

      {:matched,
       %{
         artist: artist,
         title: title,
         name_source: :fingerprint,
         matched_track_id: match && match.track_id,
         match_confidence: match && match.confidence
       }}
    end
  end

  defp carry_audd(attrs, paid) do
    case Map.get(paid, {attrs[:start_ms], attrs[:end_ms]}) do
      nil -> attrs
      old -> attrs |> Map.put(:audd_attempted_at, old.audd_attempted_at) |> carry_fingerprint(old)
    end
  end

  defp carry_fingerprint(attrs, %Segment{name_source: :fingerprint, artist: artist, title: title}) do
    if is_nil(attrs[:artist]) and is_nil(attrs[:title]) do
      match = match_track(artist, title)

      Map.merge(attrs, %{
        artist: artist,
        title: title,
        name_source: :fingerprint,
        matched_track_id: match && match.track_id,
        match_confidence: match && match.confidence
      })
    else
      attrs
    end
  end

  defp carry_fingerprint(attrs, _old), do: attrs

  defp insert_segments(segments, mix_id) do
    Enum.reduce_while(segments, {:ok, 0}, fn attrs, {:ok, count} ->
      case create_segment(Map.put(attrs, :mix_id, mix_id)) do
        {:ok, _segment} -> {:cont, {:ok, count + 1}}
        {:error, _changeset} = error -> {:halt, error}
      end
    end)
  end

  @doc "Shared cache root or the private destination for one download job and all its attempts."
  @spec audio_cache_dir(pos_integer() | nil) :: String.t()
  def audio_cache_dir(nil), do: Path.expand(Path.join(Library.library_root(), "_Mixes"))

  def audio_cache_dir(job_id) when is_integer(job_id),
    do: Path.join(audio_cache_dir(nil), "download-#{job_id}")

  @doc "Opaque identity of the cached copy offered for deletion."
  @spec audio_cache_id(Mix.t()) :: String.t() | nil
  def audio_cache_id(%Mix{audio_path: nil}), do: nil

  def audio_cache_id(%Mix{id: id, audio_path: path}),
    do: Base.url_encode64(:crypto.hash(:sha256, [id, 0, path]), padding: false)

  @doc "Releases the displayed audio, deleting a managed file when its last set releases it."
  @spec purge_audio(Mix.t()) :: {:ok, Mix.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def purge_audio(%Mix{} = mix), do: purge_audio(mix, audio_cache_id(mix))

  @spec purge_audio(Mix.t(), String.t() | nil) ::
          {:ok, Mix.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def purge_audio(%Mix{} = mix, expected_cache) do
    with {:ok, {updated, _disposition}} <- release_audio(mix, expected_cache), do: {:ok, updated}
  end

  @doc """
  Releases a confirmed cache and reports whether a second set still owns its file.
  Refused while a queued or running job of this mix still has to read the audio.
  """
  @spec release_audio(Mix.t(), String.t() | nil) ::
          {:ok, {Mix.t(), :removed | :shared}} | {:error, Error.t() | Ecto.Changeset.t()}
  def release_audio(%Mix{} = reviewed, expected_cache) do
    Repo.transact(fn ->
      {current, shared?} = MixQuery.lock_audio_owners(reviewed)

      with :ok <- verify_reviewed_audio(current, reviewed, expected_cache),
           :ok <- refuse_audio_in_use(current),
           {:ok, disposition} <- release_cache(current.audio_path, shared?),
           {:ok, updated} <-
             update_mix(current, %{
               audio_path: nil,
               cleanup_job_id: nil,
               audio_deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)
             }) do
        {:ok, {updated, disposition}}
      end
    end)
  end

  defp verify_reviewed_audio(nil, reviewed, _expected_cache),
    do: {:error, Error.new(:mix_not_found, "Mix no longer exists", %{id: reviewed.id})}

  defp verify_reviewed_audio(current, reviewed, expected_cache) do
    if current.audio_path == reviewed.audio_path and audio_cache_id(current) == expected_cache,
      do: :ok,
      else: {:error, Error.new(:mix_audio_changed, "The cached audio has changed")}
  end

  defp refuse_audio_in_use(mix) do
    if MixQuery.audio_in_use?(mix.id),
      do: {:error, Error.new(:mix_audio_in_use, "Unfinished work still reads this audio")},
      else: :ok
  end

  defp release_cache(_path, true), do: {:ok, :shared}

  defp release_cache(path, false) do
    with :ok <- remove_cached_audio(path), do: {:ok, :removed}
  end

  # The last set can release its file only after removal succeeds or the file is already gone.
  defp remove_cached_audio(nil), do: :ok

  defp remove_cached_audio(path) do
    result = if under_mixes_dir?(path), do: File.rm(path), else: check_external_cache(path)

    case result do
      result when result in [:ok, {:error, :enoent}] ->
        remove_empty_download_directory(path)
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:mix_audio_not_removed, "Could not delete the mix audio file", %{
           path: path,
           reason: reason
         })}
    end
  end

  defp remove_empty_download_directory(path) do
    directory = path |> Path.expand() |> Path.dirname()

    if Path.dirname(directory) == audio_cache_dir(nil) and
         Regex.match?(~r/\A(?:restore|download)-\d+\z/, Path.basename(directory)) do
      File.rmdir(directory)
    end
  end

  # The current library may differ from the one in which the mix was downloaded.
  defp check_external_cache(path) do
    case File.lstat(path) do
      {:ok, _stat} -> {:error, :outside_mix_cache}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Fetches the audio from its source again. A purged file is restored without re-analysis;
  a set whose first download never finished gets the whole import.
  """
  @spec redownload_audio(Mix.t()) :: {:ok, Mix.t()} | {:error, term()}
  def redownload_audio(%Mix{id: id}) do
    with_locked_mix(id, fn mix ->
      with {:ok, updated} <- set_status(mix, :downloading),
           {:ok, _job} <-
             MixDownloadWorker.enqueue(mix, restore_only: mix.audio_deleted_at != nil) do
        {:ok, updated}
      end
    end)
  end

  @spec get_with_dj_parts(binary()) :: Mix.t() | nil
  defdelegate get_with_dj_parts(id), to: MixQuery

  @spec group_by_dj([Segment.t()], [DjPart.t()]) :: [{DjPart.t() | nil, [Segment.t()]}]
  def group_by_dj(segments, dj_parts) do
    segments
    |> Enum.group_by(fn seg ->
      Enum.find(dj_parts, &(seg.start_ms >= &1.start_ms and seg.start_ms < &1.end_ms))
    end)
    |> Enum.sort_by(fn {part, _segs} -> if part, do: part.start_ms, else: :infinity end)
  end

  defp snap_start(b, []), do: b

  defp snap_start(b, segments),
    do: segments |> Enum.map(& &1.start_ms) |> Enum.min_by(&abs(&1 - b))

  @type dj_part_error :: :manual_present | Error.t() | Ecto.Changeset.t()

  @spec clear_dj_parts(Mix.t()) :: {non_neg_integer(), nil} | {:error, Error.t()}
  def clear_dj_parts(%Mix{id: id}) do
    with {:ok, deleted} <- with_locked_mix(id, &{:ok, delete_dj_parts(&1.id)}) do
      deleted
    end
  end

  @spec set_dj_parts_manual(Mix.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, dj_part_error()}
  def set_dj_parts_manual(%Mix{} = mix, text),
    do: replace_dj_parts(mix, :manual, DjTimestamps.parse(text))

  @spec replace_dj_parts(Mix.t(), atom(), [map()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, dj_part_error()}
  def replace_dj_parts(%Mix{id: id}, source, parts, opts \\ [])
      when source in [:manual, :chapter, :image, :audio] do
    with_locked_mix(id, &replace_locked_dj_parts(&1, source, parts, opts))
  end

  # Every writer of DJ division rows takes the same parent-row lock. The manual
  # guard and replacement are then one operation, not a stale check before deletion.
  defp with_locked_mix(id, edit) do
    Repo.transact(fn ->
      case MixQuery.lock(id) do
        nil -> {:error, Error.new(:mix_not_found, "Mix no longer exists", %{id: id})}
        mix -> edit.(mix)
      end
    end)
  end

  defp replace_locked_dj_parts(mix, source, parts, opts) do
    with :ok <- permit_dj_source(mix, source),
         :ok <- validate_dj_boundaries(parts) do
      segments = MixQuery.segments_by_start(mix.id)
      duration = mix.duration_ms || end_of(segments)
      rows = dj_part_rows(mix.id, source, parts, segments, duration, opts)

      delete_dj_parts(mix.id)
      insert_dj_parts(rows, mix.id)
    end
  end

  defp permit_dj_source(_mix, :manual), do: :ok

  defp permit_dj_source(mix, _source) do
    if MixQuery.manual_dj_parts?(mix.id), do: {:error, :manual_present}, else: :ok
  end

  # An empty list would replace every prior part with one blank "no DJ" part.
  defp validate_dj_boundaries(parts) do
    valid? = is_list(parts) and parts != [] and Enum.all?(parts, &valid_dj_boundary?/1)

    if valid?,
      do: :ok,
      else: {:error, Error.new(:invalid_dj_parts, "Invalid DJ boundary timestamps")}
  end

  defp valid_dj_boundary?(%{start_ms: start, dj_name: _name}),
    do: is_integer(start) and start in 0..2_147_483_647

  defp valid_dj_boundary?(_), do: false

  defp dj_part_rows(id, source, parts, segments, duration, opts) do
    snapped =
      parts
      |> Enum.sort_by(& &1.start_ms)
      |> Enum.map(fn p -> %{start_ms: snap_start(p.start_ms, segments), dj_name: p.dj_name} end)

    snapped =
      if Enum.any?(snapped, &(&1.start_ms == 0)),
        do: snapped,
        else: [%{start_ms: 0, dj_name: nil} | snapped]

    deduped =
      snapped
      |> Enum.group_by(& &1.start_ms)
      |> Enum.map(fn {_start, entries} -> Enum.find(entries, & &1.dj_name) || hd(entries) end)
      |> Enum.sort_by(& &1.start_ms)

    if length(deduped) < length(snapped) do
      Logger.info(
        "dj_parts: snapping collapsed #{length(snapped) - length(deduped)} overlapping part(s) for mix #{id}",
        mix_id: id
      )
    end

    # When OCR/audio detection covered only part of the set, mark the uncovered tail as
    # "no DJ" instead of stretching the last detected DJ across frames we never read.
    # Done AFTER dedup, snapping the boundary FORWARD, so it can never collapse onto the
    # last detected DJ's start and silently re-stretch it.
    deduped = maybe_append_coverage_tail(deduped, opts[:coverage_until_ms], segments, duration)

    rows_for_dj_parts(deduped, source, duration)
  end

  defp rows_for_dj_parts(parts, source, duration) do
    parts
    |> Enum.with_index()
    |> Enum.map(fn {%{start_ms: start, dj_name: name}, i} ->
      end_ms =
        case Enum.at(parts, i + 1) do
          nil -> duration
          next -> next.start_ms
        end

      %{position: i, start_ms: start, end_ms: end_ms, dj_name: name, source: source}
    end)
  end

  defp delete_dj_parts(id), do: Repo.delete_all(from p in DjPart, where: p.mix_id == ^id)

  defp insert_dj_parts(rows, mix_id) do
    Enum.reduce_while(rows, {:ok, 0}, fn attrs, {:ok, count} ->
      case %DjPart{} |> DjPart.changeset(Map.put(attrs, :mix_id, mix_id)) |> Repo.insert() do
        {:ok, _part} -> {:cont, {:ok, count + 1}}
        {:error, _changeset} = error -> {:halt, error}
      end
    end)
  end

  defp end_of([]), do: 0
  defp end_of(segments), do: segments |> List.last() |> Map.get(:end_ms) || 0

  defp maybe_append_coverage_tail(parts, cov, segments, duration)
       when is_integer(cov) and cov < duration do
    cov_snapped = snap_forward(cov, segments)
    last_start = parts |> List.last() |> Map.get(:start_ms)

    if cov_snapped > last_start and cov_snapped < duration do
      Enum.sort_by(parts ++ [%{start_ms: cov_snapped, dj_name: nil}], & &1.start_ms)
    else
      parts
    end
  end

  defp maybe_append_coverage_tail(parts, _cov, _segments, _duration), do: parts

  # Snap a coverage boundary to the nearest segment start at or after it (never backward
  # onto an already-detected part). Falls back to the raw boundary past the last segment.
  defp snap_forward(b, segments) do
    case segments |> Enum.map(& &1.start_ms) |> Enum.filter(&(&1 >= b)) do
      [] -> b
      forward -> Enum.min(forward)
    end
  end

  @spec rename_dj_part(binary() | DjPart.t(), String.t() | nil) ::
          {:ok, DjPart.t()} | {:error, term()}
  def rename_dj_part(%DjPart{id: id}, name), do: rename_dj_part(id, name)

  def rename_dj_part(id, name) when is_binary(id) do
    with_locked_dj_part(id, fn part ->
      part |> DjPart.changeset(%{dj_name: blank_to_nil(name)}) |> Repo.update()
    end)
  end

  @spec delete_dj_part(binary() | DjPart.t()) :: {:ok, DjPart.t()} | {:error, term()}
  def delete_dj_part(%DjPart{id: id}), do: delete_dj_part(id)
  def delete_dj_part(id) when is_binary(id), do: with_locked_dj_part(id, &Repo.delete/1)

  defp with_locked_dj_part(id, edit) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %DjPart{} = part <- MixQuery.get_dj_part(id) do
      with_locked_mix(part.mix_id, fn _mix -> reload_dj_part(id, edit) end)
    else
      _ -> {:error, :not_found}
    end
  end

  defp reload_dj_part(id, edit) do
    case MixQuery.get_dj_part(id) do
      nil -> {:error, :not_found}
      part -> edit.(part)
    end
  end

  defp blank_to_nil(s) when is_binary(s),
    do: if(String.trim(s) == "", do: nil, else: String.trim(s))

  defp blank_to_nil(_), do: nil

  defp under_mixes_dir?(path) do
    String.starts_with?(Path.expand(path), audio_cache_dir(nil) <> "/")
  end

  @spec set_dj_parts_from_chapters(Mix.t()) ::
          {:ok, non_neg_integer()} | {:error, :no_chapters | dj_part_error()}
  def set_dj_parts_from_chapters(%Mix{id: id}),
    do: with_locked_mix(id, &replace_chapter_dj_parts/1)

  defp replace_chapter_dj_parts(%Mix{chapters: chapters} = mix)
       when is_list(chapters) and chapters != [] do
    parts = Enum.map(chapters, fn c -> %{start_ms: c["start_ms"], dj_name: c["title"]} end)

    with {:ok, n} <- replace_locked_dj_parts(mix, :chapter, parts, []),
         {:ok, updated} <- update_mix(mix, %{chapters_role: :djs}) do
      case request_analysis_for_mix(updated, false) do
        {:ok, _analysis} -> {:ok, n}
        # The division stands on its own; only the track list needs the audio.
        {:error, :no_audio} -> {:ok, n}
        {:error, _reason} = error -> error
      end
    end
  end

  defp replace_chapter_dj_parts(_mix), do: {:error, :no_chapters}

  @doc "Request track analysis, preserving a broader analysis already queued."
  @spec reanalyze_tracks(Mix.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def reanalyze_tracks(%Mix{id: id}), do: request_analysis(id, false)

  @doc "Include audio DJ division when possible, promoting an analysis still in the queue."
  @spec analyze_all(Mix.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def analyze_all(%Mix{id: id}), do: request_analysis(id, true)

  @doc "Whether audio can supply a DJ division for this recording."
  @spec audio_dj_analysis?(Mix.t()) :: boolean()
  def audio_dj_analysis?(mix),
    do: mix.chapters in [nil, []] and not MixQuery.manual_dj_parts?(mix.id)

  @doc """
  Record freshly downloaded metadata and start the first track analysis together. An old
  download retried on a set that already has segments only brings the audio.
  """
  @spec analyze_download(Mix.t(), map()) :: {:ok, Mix.t()} | {:error, term()}
  def analyze_download(%Mix{id: id}, meta) do
    with_locked_mix(id, fn mix ->
      with {:ok, updated} <- update_mix(mix, Map.put(meta, :audio_deleted_at, nil)),
           do: analyze_first(updated, MixQuery.lock_segments_version(id))
    end)
  end

  defp analyze_first(mix, nil) do
    with {:ok, {_job, saved}} <- request_analysis_for_mix(mix, false), do: {:ok, saved}
  end

  defp analyze_first(mix, _segments), do: set_status(mix, :ready)

  defp request_analysis(id, free_djs?) do
    with_locked_mix(id, fn mix ->
      with {:ok, {job, _mix}} <- request_analysis_for_mix(mix, free_djs?), do: {:ok, job}
    end)
  end

  defp request_analysis_for_mix(%Mix{audio_path: path, audio_deleted_at: nil} = mix, free_djs?)
       when is_binary(path) do
    request_locked_analysis(MixQuery.lock_active_analysis(mix.id), mix, free_djs?)
  end

  defp request_analysis_for_mix(_mix, _free_djs?), do: {:error, :no_audio}

  # Oban has already handed the executing job its arguments.
  defp request_locked_analysis(%Oban.Job{state: "executing"} = job, mix, free_djs?) do
    if free_djs? and job.args["free_djs"] != true and audio_dj_analysis?(mix) do
      {:error,
       Error.new(:tracks_analysis_running, "Track analysis already started without DJ division")}
    else
      {:ok, {job, mix}}
    end
  end

  defp request_locked_analysis(pending, mix, free_djs?) do
    with {:ok, job} <- queue_analysis(pending, mix, free_djs?),
         {:ok, saved} <- set_status(mix, :analyzing) do
      {:ok, {job, saved}}
    end
  end

  defp queue_analysis(nil, mix, free_djs?) do
    case MixAnalyzeWorker.enqueue(mix, free_djs: free_djs?) do
      {:ok, %Oban.Job{conflict?: true}} ->
        {:error, Error.new(:analysis_busy, "Another request is submitting this analysis")}

      result ->
        result
    end
  end

  # The latest click is the one that agreed to lose the segments on file now.
  defp queue_analysis(job, mix, free_djs?) do
    args = MixAnalyzeWorker.args(mix, free_djs: free_djs? or job.args["free_djs"] == true)
    Oban.update_job(job, %{args: args})
  end

  # ── Recortes: a slice of the mix becomes a real library track ────────────────

  @doc """
  Validates and enqueues a recorte: the `[start_ms, end_ms]` slice of this
  mix's audio becomes a standalone tagged MP3 in the library, marked with its
  provenance (`source_playlist: "recorte"` + raw_tags pointing back at the
  mix) — for the songs that exist nowhere outside a recorded set. Asking again for
  a range still waiting corrects that cut's title, artist and folder.
  """
  @spec request_cut(Mix.t(), map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def request_cut(%Mix{id: id}, attrs) do
    # The lock `release_audio/2` takes: the file cannot go between this check and the job.
    with_locked_mix(id, fn mix ->
      with :ok <- audio_available(mix),
           {:ok, cut} <- validate_cut(mix, attrs) do
        queue_cut(MixQuery.lock_waiting_cut(id, cut), id, cut)
      end
    end)
  end

  defp queue_cut(nil, mix_id, cut), do: MixCutWorker.enqueue(mix_id, cut)

  defp queue_cut(job, mix_id, cut) do
    cut = %{cut | segment_id: cut.segment_id || job.args["segment_id"]}
    Oban.update_job(job, %{args: MixCutWorker.args(mix_id, cut)})
  end

  @doc """
  The exact bytes a recorte of this range would save, so the DJ can judge it by
  ear before committing. The browser's own seeking on a long VBR mp3 drifts by
  minutes; this is cut server-side, so it never lies. The temp file lives and
  dies here — callers get audio, not a path.
  """
  @spec preview_cut(Mix.t(), integer() | nil, integer() | nil) ::
          {:ok, binary()} | {:error, term()}
  def preview_cut(%Mix{} = mix, from_ms, to_ms) do
    cut = clamp_to_mix(mix, from_ms, to_ms)

    with :ok <- audio_available(mix),
         :ok <- validate_cut_range(mix, cut) do
      # Unique per call: two requests for the same range must not share (and delete) one file.
      unique = System.unique_integer([:positive])
      name = "recorte-preview-#{mix.id}-#{cut.start_ms}-#{cut.end_ms}-#{unique}.mp3"
      path = Path.join(System.tmp_dir!(), name)
      opts = [start_ms: cut.start_ms, end_ms: cut.end_ms, artist: "", title: "prévia"]

      try do
        with :ok <- MixCutter.cut(mix.audio_path, path, opts), do: File.read(path)
      after
        File.rm(path)
      end
    end
  end

  # A context preview asks for seconds around the cut that may fall outside the
  # set — trim to what exists instead of refusing to play.
  defp clamp_to_mix(%Mix{duration_ms: dur}, from_ms, to_ms)
       when is_integer(from_ms) and is_integer(to_ms) do
    ceiling = if is_integer(dur) and dur > 0, do: min(to_ms, dur), else: to_ms
    %{start_ms: max(from_ms, 0), end_ms: ceiling}
  end

  defp clamp_to_mix(_mix, from_ms, to_ms), do: %{start_ms: from_ms, end_ms: to_ms}

  @doc "Publishes a validated cut, its track and analysis jobs once per persisted Oban job."
  @spec cut_to_track(Mix.t(), map()) ::
          {:ok, Library.Track.t() | :already_published} | {:error, term()}
  def cut_to_track(%Mix{} = mix, cut) do
    with :ok <- audio_available(mix),
         {:ok, {_key, folder_dir}} <- cut_folder(cut.folder_key),
         {:ok, _filename} <- Filename.canonical(credit(mix, cut), cut.title, ".mp3", folder_dir) do
      dir = Path.join(Library.library_root(), folder_dir)
      stage = Path.join(dir, ".#{Uniq.UUID.uuid7()}.part")
      opts = [start_ms: cut.start_ms, end_ms: cut.end_ms, artist: cut.artist, title: cut.title]

      try do
        with :ok <- File.mkdir_p(dir),
             :ok <- MixCutter.cut(mix.audio_path, stage, opts),
             {:ok, %Library.Track{} = track} <- publish_cut(mix, cut, stage, folder_dir) do
          broadcast_completion(%{
            mix_id: mix.id,
            stage: "cut_done",
            track_id: track.id,
            title: cut.title
          })

          {:ok, track}
        end
      after
        File.rm(stage)
      end
    end
  end

  defp publish_cut(mix, cut, stage, folder_dir) do
    Library.transact_publication(fn ->
      with :ok <- claim_cut_publication(cut[:job_id]),
           {:ok, rel} <-
             Library.available_credit_path(credit(mix, cut), cut.title, ".mp3", folder_dir),
           {:ok, track} <- register_recorte(mix, cut, rel, stage),
           :ok <- File.rename(stage, Path.join(Library.library_root(), rel)) do
        {:ok, track}
      end
    end)
  end

  # The marker commits with the track and its queued analyses. A failed rename rolls it back.
  defp claim_cut_publication(nil), do: :ok

  defp claim_cut_publication(job_id) do
    claim =
      from(j in Oban.Job,
        where: j.id == ^job_id and is_nil(j.meta["cut_published"]),
        update: [set: [meta: fragment("jsonb_set(?, '{cut_published}', 'true')", j.meta)]]
      )

    case Repo.update_all(claim, []) do
      {1, _} -> :ok
      {0, _} -> {:ok, :already_published}
    end
  end

  defp audio_available(%Mix{audio_path: path, audio_deleted_at: deleted}) do
    if is_binary(path) and is_nil(deleted) and File.exists?(path),
      do: :ok,
      else: {:error, :no_audio}
  end

  defp validate_cut(mix, attrs) do
    cut = %{
      start_ms: attrs[:start_ms],
      end_ms: attrs[:end_ms],
      artist: attrs[:artist] |> to_string() |> String.trim(),
      title: attrs[:title] |> to_string() |> String.trim(),
      folder_key: attrs[:folder_key],
      segment_id: attrs[:segment_id]
    }

    with :ok <- validate_cut_name(cut),
         :ok <- validate_cut_range(mix, cut),
         {:ok, {key, _dir}} <- cut_folder(cut.folder_key) do
      {:ok, %{cut | folder_key: key}}
    end
  end

  defp validate_cut_name(%{title: ""}), do: {:error, :title_required}
  defp validate_cut_name(_cut), do: :ok

  defp validate_cut_range(mix, %{start_ms: start_ms, end_ms: end_ms})
       when is_integer(start_ms) and is_integer(end_ms) and start_ms >= 0 and end_ms > start_ms do
    cond do
      is_integer(mix.duration_ms) and end_ms > mix.duration_ms -> {:error, :invalid_range}
      end_ms - start_ms < @min_cut_ms -> {:error, :too_short}
      end_ms - start_ms > @max_cut_ms -> {:error, :too_long}
      true -> :ok
    end
  end

  defp validate_cut_range(_mix, _cut), do: {:error, :invalid_range}

  defp cut_folder(key) do
    case GenreFolders.destination_dir(key) do
      {:ok, dir} -> {:ok, {key, dir}}
      {:error, :unknown_folder} -> {:ok, {nil, "_Inbox"}}
      {:error, :unsafe_folder} = error -> error
    end
  end

  # Filename credit: the artist he typed, else the mix's DJ, else "Recorte".
  defp credit(_mix, %{artist: artist}) when artist != "", do: artist
  defp credit(%Mix{dj: dj}, _cut) when is_binary(dj) and dj != "", do: dj
  defp credit(_mix, _cut), do: "Recorte"

  defp register_recorte(mix, cut, rel, abs) do
    with {:ok, track} <- Tracks.upsert_by_path(recorte_attrs(mix, cut, rel, abs)),
         :ok <- Preparation.start(track),
         :ok <- link_segment(mix, cut, track) do
      {:ok, track}
    end
  end

  # A cut born from a detected segment closes the loop: the segment matches the
  # new track (coverage goes up, "não tenho" becomes "tenho") and inherits the
  # name the DJ just typed when it had none.
  defp link_segment(%Mix{id: mix_id}, %{segment_id: seg_id} = cut, track)
       when is_binary(seg_id) do
    case Repo.get_by(Segment, id: seg_id, mix_id: mix_id) do
      nil ->
        :ok

      seg ->
        match = %{matched_track_id: track.id, match_confidence: :high}

        name =
          if is_nil(seg.title),
            do: %{artist: presence(cut.artist), title: cut.title, name_source: :manual},
            else: %{}

        with {:ok, _seg} <- update_segment(seg, Map.merge(match, name)), do: :ok
    end
  end

  defp link_segment(_mix, _cut, _track), do: :ok

  # Facts we know exactly (duration = the range; format mp3 by construction);
  # the periodic scan enriches the rest (bitrate/sample rate/sha) later.
  defp recorte_attrs(mix, cut, rel, abs) do
    %{
      rel_path: rel,
      filename: Path.basename(rel),
      status: :present,
      source_playlist: "recorte",
      genre_folder: cut.folder_key,
      duration_ms: cut.end_ms - cut.start_ms,
      file_size_bytes: file_size(abs),
      format: "mp3",
      last_scanned_at: DateTime.truncate(DateTime.utc_now(), :second),
      tag_artist: presence(cut.artist),
      tag_title: cut.title,
      raw_tags: %{
        "recorte_mix_id" => mix.id,
        "recorte_mix_title" => mix.title,
        "recorte_source_url" => mix.source_url,
        "recorte_start_ms" => cut.start_ms,
        "recorte_end_ms" => cut.end_ms
      }
    }
  end

  defp file_size(abs) do
    case File.stat(abs) do
      {:ok, %{size: size}} -> size
      _missing -> nil
    end
  end

  defp presence(""), do: nil
  defp presence(value), do: value

  @spec detect_djs_by_audio(Mix.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def detect_djs_by_audio(%Mix{} = mix), do: MixDjAudioWorker.enqueue(mix)

  @spec detect_djs_by_image(Mix.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def detect_djs_by_image(%Mix{} = mix), do: MixDjVisionWorker.enqueue(mix)

  @spec recognize_unnamed(Mix.t(), boolean()) :: {:ok, Oban.Job.t()} | {:error, :no_credentials}
  def recognize_unnamed(%Mix{} = mix, retry_all \\ false) do
    if Integrations.configured?(:audd),
      do: MixRecognizeWorker.enqueue(mix, retry_all: retry_all),
      else: {:error, :no_credentials}
  end

  @spec recognize_segment(Segment.t()) :: {:ok, Oban.Job.t()} | {:error, :no_credentials}
  def recognize_segment(%Segment{} = seg) do
    if Integrations.configured?(:audd),
      do: MixRecognizeWorker.enqueue(seg),
      else: {:error, :no_credentials}
  end

  @spec match_track(String.t() | nil, String.t() | nil) ::
          %{track_id: binary(), confidence: :high} | nil
  def match_track(artist, title) do
    na = Normalize.normalize(artist)
    nt = Normalize.normalize(title)

    if na != "" and nt != "" do
      case Tracks.present_by_normalized_pair(na, nt) do
        nil -> nil
        track -> %{track_id: track.id, confidence: :high}
      end
    end
  end
end
