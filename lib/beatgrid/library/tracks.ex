defmodule Beatgrid.Library.Tracks do
  @moduledoc """
  Context for tracks — the physical audio files in the library. Reads are
  delegated to `Beatgrid.Library.TrackQuery`; mutations live here.
  """
  import Ecto.Query, only: [from: 2, select: 3, update: 3, where: 3]

  alias Beatgrid.Error
  alias Beatgrid.Gold
  alias Beatgrid.Library.{Health, Marker, Normalize, Track, TrackQuery, Version}
  alias Beatgrid.Playback
  alias Beatgrid.Repo

  @ratings_topic "track_ratings"

  @doc "Subscribes to successful single-track and bulk ratings from other processes."
  @spec subscribe_ratings() :: :ok | {:error, term()}
  def subscribe_ratings, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @ratings_topic)

  defdelegate get(id), to: TrackQuery
  defdelegate lock_at_path(id, rel_path), to: TrackQuery
  defdelegate get_with_song(id), to: TrackQuery
  defdelegate playlist_candidates(titles), to: TrackQuery
  defdelegate present_recording_matches(keys), to: TrackQuery
  defdelegate present_title_matches(titles), to: TrackQuery
  defdelegate present_by_hash(sha), to: TrackQuery
  defdelegate present_track_ids_by_hashes(hashes), to: TrackQuery
  defdelegate present_youtube_files(video_ids), to: TrackQuery
  defdelegate present_youtube_track_ids(video_ids), to: TrackQuery
  defdelegate get_by_path(rel_path), to: TrackQuery
  defdelegate list_at_path(rel), to: TrackQuery
  defdelegate all_tags(), to: TrackQuery
  defdelegate gain_candidates(projection), to: TrackQuery
  defdelegate loudness_readings(), to: TrackQuery
  defdelegate instrumental_counts(min), to: TrackQuery
  defdelegate view_counts(threshold), to: TrackQuery
  defdelegate marker_progress(), to: TrackQuery
  defdelegate marker_coverage(), to: TrackQuery
  defdelegate marker_track_ids(scope), to: TrackQuery

  @doc "Present library tracks with their song preloaded, filtered, sorted and optionally paginated."
  @spec library(map()) :: [Track.t()]
  defdelegate library(filters \\ %{}), to: TrackQuery
  defdelegate health_scope(filters), to: TrackQuery

  @doc "One `lyric_hits` line cut around the searched words, as `{before, match, rest}`."
  defdelegate lyric_split(label, phrase), to: Beatgrid.Library.TrackLyricsQuery, as: :split

  @doc "Library results and total matching the same search and filters."
  @spec library_page(map()) :: %{tracks: [Track.t()], total: non_neg_integer()}
  defdelegate library_page(filters), to: TrackQuery

  @doc "Zero-based position in the complete filtered, sorted library, or nil if not a result."
  @spec library_position(Ecto.UUID.t(), map()) :: non_neg_integer() | nil
  defdelegate library_position(id, filters), to: TrackQuery

  @doc "Adjacent track IDs in the filtered Library order, with nil at either end."
  @spec library_neighbors(Ecto.UUID.t(), map()) ::
          %{previous: Ecto.UUID.t() | nil, next: Ecto.UUID.t() | nil} | nil
  defdelegate library_neighbors(id, filters), to: TrackQuery

  @doc "Count of present tracks matching library filters, regardless of pagination."
  @spec count_library(map()) :: non_neg_integer()
  defdelegate count_library(filters \\ %{}), to: TrackQuery

  @doc "All matching library track IDs, regardless of pagination; optionally restricted to selected IDs."
  @spec library_ids(map()) :: [Ecto.UUID.t()]
  defdelegate library_ids(filters \\ %{}), to: TrackQuery

  @doc "Present YouTube imports with songs preloaded and optional filters and sorting."
  @spec youtube_imports(map()) :: [Track.t()]
  defdelegate youtube_imports(filters \\ %{}), to: TrackQuery

  @doc "Present tracks with mixing signals, optionally hard-filtered, with the song preloaded."
  @spec mixing_candidates([Ecto.UUID.t()], keyword()) :: [Track.t()]
  defdelegate mixing_candidates(exclude, opts \\ []), to: TrackQuery

  @doc "Instrumentalness floor for the optional less-vocals candidate filter."
  @spec instrumental_min() :: float()
  defdelegate instrumental_min(), to: TrackQuery

  @doc "The oldest present track matching a normalized artist and title exactly."
  @spec present_by_normalized_pair(String.t(), String.t()) :: Track.t() | nil
  defdelegate present_by_normalized_pair(norm_artist, norm_title), to: TrackQuery

  @doc "Present tracks whose artist or title contains the term, at most `limit`."
  @spec search_present(String.t(), pos_integer()) :: [Track.t()]
  defdelegate search_present(term, limit), to: TrackQuery

  @doc "Present tracks matching every word of the term in the artist or title, at most `limit`."
  @spec find_present(String.t(), pos_integer()) :: [Track.t()]
  defdelegate find_present(term, limit), to: TrackQuery

  @doc "The present tracks that entered the library last, newest first."
  @spec latest_present(pos_integer()) :: [Track.t()]
  defdelegate latest_present(limit), to: TrackQuery

  @doc "How many present tracks carry each normalized title."
  @spec present_title_counts([String.t()]) :: %{String.t() => pos_integer()}
  defdelegate present_title_counts(norm_titles), to: TrackQuery

  @doc "Average positive duration (ms) of present tracks outside the excluded styles."
  @spec avg_present_duration_ms([String.t()]) :: number() | Decimal.t() | nil
  defdelegate avg_present_duration_ms(excluded_styles), to: TrackQuery

  @doc "Every linked track with the cached Soundcharts song preloaded, for enrichment backfill."
  @spec resolved_with_song() :: [Track.t()]
  defdelegate resolved_with_song(), to: TrackQuery

  @doc "Present tracks grouped by positive effective BPM in buckets of the given width."
  @spec bpm_histogram(pos_integer()) :: %{integer() => non_neg_integer()}
  defdelegate bpm_histogram(bucket), to: TrackQuery

  @spec tempo_map(pos_integer()) :: %{{String.t(), integer()} => pos_integer()}
  defdelegate tempo_map(bucket), to: TrackQuery

  @spec list_by(keyword()) :: [Track.t()]
  def list_by(opts \\ []), do: TrackQuery.list_by(opts)

  @doc """
  Other present tracks that are *different versions* of the same song — same
  artist + base title (markers stripped) but a different version rendering. Excludes
  the track itself and exact-content duplicates (those belong in dedup, not here).
  Returns each with its `soundcharts_song` preloaded, sorted by title.
  """
  @spec versions_of(Track.t()) :: [Track.t()]
  def versions_of(%Track{} = track) do
    if present?(track.norm_artist) do
      base = Version.base_key(track.tag_artist, version_title(track))
      self_norm = Normalize.normalize(version_title(track))

      track.norm_artist
      |> TrackQuery.present_by_artist(track.id)
      |> Enum.filter(fn t ->
        # A "different version" must render differently — compare the SAME
        # (filename-aware) title source base_key uses, not the tag-only norm_title.
        Version.base_key(t.tag_artist, version_title(t)) == base and
          Normalize.normalize(version_title(t)) != self_norm and
          not exact_dup?(t, track)
      end)
      |> Enum.sort_by(&version_title/1)
    else
      []
    end
  end

  @doc """
  Present tracks that look like the same song in another recording or version.

  This is intentionally broader than `versions_of/1`: it matches by normalized
  title base and can return covers/re-recordings by other artists. Exact-content
  duplicates are excluded because those belong in dedup review.
  """
  @spec same_song_versions_of(Track.t()) :: [Track.t()]
  def same_song_versions_of(%Track{} = track) do
    base = Version.base_title(version_title(track))

    if String.length(base) >= 4 do
      base
      |> TrackQuery.present_by_title_fragment(track.id)
      |> Enum.filter(fn t ->
        Version.base_title(version_title(t)) == base and not exact_dup?(t, track)
      end)
      |> Enum.sort_by(fn t -> {version_title(t), t.tag_artist || ""} end)
    else
      []
    end
  end

  defp version_title(track), do: track.tag_title || Path.rootname(track.filename || "")

  defp exact_dup?(%{content_sha256: a}, %{content_sha256: b})
       when is_binary(a) and is_binary(b),
       do: a == b

  defp exact_dup?(_a, _b), do: false

  @doc """
  Fuzzy signatures (`"norm_artist|norm_title"`) of every present track that has
  both fields, as a `MapSet`. Used to flag import near-duplicates (same artist +
  title) before importing. Blank-field tracks are excluded.
  """
  @spec present_signatures() :: MapSet.t(String.t())
  def present_signatures do
    list_by(status: :present)
    |> Enum.reduce(MapSet.new(), fn t, acc ->
      case signature(t.norm_artist, t.norm_title) do
        nil -> acc
        sig -> MapSet.put(acc, sig)
      end
    end)
  end

  @doc "Fuzzy signature `\"norm_artist|norm_title\"`, or nil if either part is blank."
  @spec signature(String.t() | nil, String.t() | nil) :: String.t() | nil
  def signature(norm_artist, norm_title) do
    if present?(norm_artist) and present?(norm_title), do: "#{norm_artist}|#{norm_title}"
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @spec update(Track.t(), map()) :: {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def update(track, attrs), do: track |> Track.changeset(attrs) |> Repo.update()

  @doc """
  Puts the DJ's defect mark on a recording, or takes it off. The mark is the tag
  `Beatgrid.Library.Health.defect_tag/0`, so every screen reads the same thing.
  """
  @spec toggle_defect(Track.t()) :: {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def toggle_defect(%Track{} = track) do
    tags = track.tags || []
    kept = Enum.reject(tags, &Health.defect_tag?/1)
    update(track, %{tags: if(kept == tags, do: tags ++ [Health.defect_tag()], else: kept)})
  end

  @doc "Applies the rare-axis transition decided from a Soundcharts resolution result."
  @spec apply_gold_resolve_result(Track.t(), term()) :: {:ok, Track.t()} | :ok
  def apply_gold_resolve_result(track, result) do
    case Gold.resolve_transition(result) do
      {:set, status} -> set_gold_status(track, status)
      :keep -> {:ok, track}
      :ignore -> :ok
    end
  end

  @doc "Marks a rare candidate without overriding an existing automatic or manual decision."
  @spec maybe_mark_gold_candidate(Track.t()) :: {:ok, Track.t()}
  def maybe_mark_gold_candidate(%Track{} = track) do
    case Gold.candidate_transition(track) do
      {:set, status} -> set_gold_status(track, status)
      :keep -> {:ok, track}
    end
  end

  defp set_gold_status(track, status) do
    {:ok, _} = update(track, %{gold_status: status})
  end

  @doc """
  Changes one track's rating. Library rows must still be present when the write
  occurs. A detail can also curate a missing or quarantined track.
  """
  @spec set_rating(Ecto.UUID.t(), 0..10 | nil, origin: :library | :track_detail) ::
          {:ok, 0..10 | nil} | {:error, Error.t()}
  def set_rating(id, rating, origin: origin)
      when origin in [:library, :track_detail] and (rating in 0..10 or is_nil(rating)) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {1, _} <- write_rating(rating_scope(uuid, origin), rating) do
      {:ok, rating}
    else
      _unavailable -> {:error, Error.new(:track_unavailable, "Track is no longer available")}
    end
  end

  def set_rating(_id, _rating, origin: origin) when origin in [:library, :track_detail],
    do: {:error, Error.new(:invalid_rating, "Rating must be an integer from 0 to 10 or nil")}

  @doc "Rates a whole selection in one write."
  @spec rate_many([Ecto.UUID.t()], 0..10) :: {:ok, non_neg_integer()}
  def rate_many(ids, rating) when is_list(ids) and is_integer(rating) and rating in 0..10 do
    {count, _} = Track |> where([t], t.id in ^ids) |> write_rating(rating)
    {:ok, count}
  end

  @doc "Adds one tag to every present track of a selection; tracks that carry it are left alone."
  @spec tag_many([Ecto.UUID.t()], String.t()) :: {:ok, non_neg_integer()}
  def tag_many(ids, tag) when is_list(ids) and is_binary(tag) do
    case String.trim(tag) do
      "" ->
        {:ok, 0}

      tag ->
        {count, _} =
          Track
          |> where([t], t.id in ^ids and t.status == :present)
          |> where([t], fragment("NOT (? = ANY(?))", ^tag, t.tags))
          |> Repo.update_all(
            set: [updated_at: DateTime.utc_now(:second)],
            push: [tags: tag]
          )

        {:ok, count}
    end
  end

  @doc "Adds one tag to a track of any status, keeping what other screens tagged meanwhile."
  @spec add_tag(Ecto.UUID.t(), String.t()) :: :ok
  def add_tag(id, tag) when is_binary(tag) do
    Track
    |> where([t], t.id == ^id and fragment("NOT (? = ANY(COALESCE(?, '{}')))", ^tag, t.tags))
    |> update([t],
      set: [
        tags: fragment("array_append(COALESCE(?, '{}'), ?)", t.tags, ^tag),
        updated_at: ^DateTime.utc_now(:second)
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  @doc "Removes one tag from a track, keeping the others as they are now."
  @spec remove_tag(Ecto.UUID.t(), String.t()) :: :ok
  def remove_tag(id, tag) when is_binary(tag) do
    Track
    |> where([t], t.id == ^id)
    |> Repo.update_all(pull: [tags: tag], set: [updated_at: DateTime.utc_now(:second)])

    :ok
  end

  @doc """
  Fills the credits an AI read from a raw title. They were asked for minutes ago, so the
  row is read again: a field the DJ typed, or an artist found meanwhile, stays.
  """
  @spec fill_credits(Ecto.UUID.t(), %{artist: String.t(), title: String.t()}) ::
          {:ok, Track.t()} | {:error, :already_credited | Ecto.Changeset.t()}
  def fill_credits(id, %{artist: artist, title: title}) do
    Repo.transact(fn ->
      case Repo.one(from t in Track, where: t.id == ^id, lock: "FOR UPDATE") do
        %{tag_artist: nil} = track ->
          typed = track.manual_fields || []
          credits = %{"artist" => {:tag_artist, artist}, "title" => {:tag_title, title}}
          update(track, credits |> Map.drop(typed) |> Map.values() |> Map.new())

        _credited ->
          {:error, :already_credited}
      end
    end)
  end

  @doc """
  Saves what was read from a file, unless the track got other bytes meanwhile: another
  recording, or the same one written again by the app or taken in by the DJ.
  """
  @spec update_reading(Track.t(), map()) ::
          {:ok, Track.t()} | {:error, :recording_changed | Ecto.Changeset.t()}
  def update_reading(%Track{id: id, content_sha256: sha, written_sha256: written}, reading) do
    Repo.transact(fn ->
      case Repo.one(from t in Track, where: t.id == ^id, lock: "FOR UPDATE") do
        %{content_sha256: ^sha, written_sha256: ^written} = current -> update(current, reading)
        _changed -> {:error, :recording_changed}
      end
    end)
  end

  defp rating_scope(id, origin) do
    query = where(Track, [t], t.id == ^id)
    if origin == :library, do: where(query, [t], t.status == :present), else: query
  end

  defp write_rating(query, value) do
    {count, ids} =
      query
      |> select([t], t.id)
      |> Repo.update_all(set: [rating: value, updated_at: DateTime.utc_now(:second)])

    if count > 0, do: broadcast_ratings(ids)
    {count, ids}
  end

  @spec broadcast_ratings(Beatgrid.Events.rated_track_ids()) :: :ok | {:error, term()}
  defp broadcast_ratings(ids) do
    Phoenix.PubSub.broadcast_from(
      Beatgrid.PubSub,
      self(),
      @ratings_topic,
      {:ratings_changed, ids}
    )
  end

  @doc "Remove permanentemente o REGISTRO da faixa (o arquivo é tratado por Library.hard_delete/1)."
  @spec delete(Track.t()) :: {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def delete(%Track{} = track), do: Repo.delete(track)

  @doc "Protects (or releases) the ending the floor waits for; Auto never mixes out of it early."
  @spec set_sacred_ending(Track.t(), boolean(), origin: :track_detail) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def set_sacred_ending(%Track{} = track, sacred?, origin: :track_detail)
      when is_boolean(sacred?),
      do: track |> update(%{sacred_ending: sacred?}) |> announce_markers()

  @doc """
  Adds a manual marker of `type` at `position_ms` (optional label), kept sorted
  by position. A plain cue keeps the legacy shape without a `type` key.
  """
  @spec add_marker(Track.t(), non_neg_integer(), String.t() | nil, String.t()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def add_marker(track, position_ms, label \\ nil, type \\ "cue") do
    marker =
      case Marker.normalize_type(type) do
        "cue" -> %{"ms" => position_ms, "label" => label}
        known -> %{"ms" => position_ms, "label" => label, "type" => known}
      end

    edit_cues(track, fn cues -> Enum.sort_by([marker | cues], & &1["ms"]) end)
  end

  @doc """
  Moves the selected marker to `ms`, keeping its name and phrase. The marker
  becomes the DJ's: a later detection neither replaces it nor restores the
  position it was detected at. Measurements taken at the old position are dropped.
  """
  @spec move_marker(Track.t(), Marker.target(), non_neg_integer()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def move_marker(%Track{duration_ms: duration} = track, target, ms)
      when is_integer(ms) and ms >= 0 and (is_nil(duration) or ms < duration) do
    edit_marker(track, target, fn
      %{"ms" => ^ms} = marker -> marker
      marker -> marker |> confirmed() |> Map.drop(["drop_db", "repeat_ms"]) |> Map.put("ms", ms)
    end)
  end

  def move_marker(%Track{}, _target, _ms),
    do: {:error, Error.new(:invalid_position, "Use uma posição dentro da faixa.")}

  @doc "Marks a detected marker as heard and kept by the DJ, without moving it."
  @spec confirm_marker(Track.t(), Marker.target()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def confirm_marker(track, target), do: edit_marker(track, target, &confirmed/1)

  # `detected_ms` records where the detector put it, so a remap does not bring it back.
  defp confirmed(marker) do
    if Marker.auto?(marker),
      do: marker |> Map.put("source", "manual") |> Map.put_new("detected_ms", marker["ms"]),
      else: marker
  end

  @doc "Removes the selected marker. An old position-only selection must be unambiguous."
  @spec remove_marker(Track.t(), Marker.target()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def remove_marker(track, target), do: edit_marker(track, target, fn _ -> nil end)

  @doc "Renames the selected marker. A blank label clears it."
  @spec rename_marker(Track.t(), Marker.target(), String.t() | nil) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def rename_marker(track, target, label) do
    edit_marker(track, target, &manual_edit(&1, "label", normalize_label(label)))
  end

  @doc "Changes the type of the selected marker."
  @spec set_marker_type(Track.t(), Marker.target(), String.t()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def set_marker_type(track, target, type) do
    edit_marker(track, target, &change_marker_type(&1, Marker.normalize_type(type)))
  end

  defp change_marker_type(marker, type) do
    if Marker.type(marker) == type do
      marker
    else
      changed =
        marker |> Map.drop(["role", "repeat_ms", "detected_ms"]) |> manual_edit("type", type)

      if phrase = Marker.vocal_label(marker),
        do: Marker.with_vocal(changed, phrase),
        else: changed
    end
  end

  @doc "Edits only the confirmed phrase. A blank phrase removes it."
  @spec rename_vocal_marker(Track.t(), Marker.target(), String.t()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def rename_vocal_marker(track, target, label) do
    case String.trim(label) do
      "" -> remove_vocal_marker(track, target)
      text -> edit_marker(track, target, &Marker.with_vocal(&1, text), &Marker.vocal_label/1)
    end
  end

  @doc "Removes only the vocal annotation, preserving any structural marker at its time."
  @spec remove_vocal_marker(Track.t(), Marker.target()) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def remove_vocal_marker(track, target),
    do: edit_marker(track, target, &Marker.without_vocal/1, &Marker.vocal_label/1)

  defp edit_marker(track, target, change, eligible? \\ fn _ -> true end) do
    {ms, key} = if is_tuple(target), do: target, else: {target, nil}

    edit_cues(track, fn cues ->
      matches =
        for {point, index} <- Enum.with_index(cues),
            point["ms"] == ms,
            eligible?.(point),
            is_nil(key) or Marker.edit_key(point) == key,
            do: index

      case matches do
        [index | rest] when rest == [] or is_binary(key) ->
          update_marker_at(cues, index, change)

        _ ->
          cues
      end
    end)
  end

  defp update_marker_at(cues, index, change) do
    case change.(Enum.at(cues, index)) do
      nil -> List.delete_at(cues, index)
      updated -> cues |> List.replace_at(index, updated) |> Enum.sort_by(& &1["ms"])
    end
  end

  @doc """
  Gives the track another recording: `facts` replace everything read from the old file and
  the automatic markers go. The DJ's markers, phrases, tempo and key stay.
  """
  @spec replace_recording(Track.t(), map()) :: {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def replace_recording(track, facts) do
    with {:ok, track} <- replace_auto_markers(track, []),
         do: update(track, Track.unread() |> Map.merge(facts) |> written())
  end

  defp written(facts), do: Map.put(facts, :written_sha256, facts.content_sha256)

  @doc "Refreshes detected structure while retaining manual structure and confirmed lyric positions."
  @spec replace_auto_markers(Track.t(), [map()] | ([map()] -> [map()])) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def replace_auto_markers(track, auto_markers) when is_list(auto_markers),
    do: replace_auto_markers(track, fn _cues -> auto_markers end)

  def replace_auto_markers(track, build) when is_function(build, 1) do
    edit_cues(track, fn cues ->
      {manual, replaceable} =
        Enum.split_with(cues, fn cue ->
          not Marker.auto?(cue) and
            not (Marker.type(cue) == "vocal" and is_binary(Marker.vocal_label(cue)))
        end)

      relocated =
        for %{"detected_ms" => ms} = cue <- manual, is_integer(ms), do: {ms, Marker.type(cue)}

      # A temporary choice is reversible, including after a new detection at the same time.
      edited =
        manual
        |> Enum.reject(& &1["opening_override"])
        |> MapSet.new(&{&1["ms"], Marker.type(&1)})

      suppressed = MapSet.union(edited, MapSet.new(relocated))

      detected =
        build.(cues)
        |> Enum.reject(&MapSet.member?(suppressed, {&1["ms"], Marker.type(&1)}))
        |> Enum.uniq()

      restore_vocals(manual ++ detected, replaceable)
    end)
  end

  defp restore_vocals(points, replaceable) do
    attached = MapSet.new(points, &{&1["ms"], Marker.vocal_label(&1)})

    pending =
      Map.new(Marker.vocal_labels(replaceable), fn {ms, labels} ->
        {ms, Enum.reject(labels, &MapSet.member?(attached, {ms, &1}))}
      end)

    {points, remaining} =
      Enum.map_reduce(points, pending, fn point, waiting ->
        ms = point["ms"]

        case {Marker.vocal_label(point), waiting[ms]} do
          {nil, [label | rest]} -> {Marker.with_vocal(point, label), Map.put(waiting, ms, rest)}
          _ -> {point, waiting}
        end
      end)

    standalone = for {ms, labels} <- remaining, label <- labels, do: Marker.vocal(ms, label)
    Enum.sort_by(points ++ standalone, & &1["ms"])
  end

  defp manual_edit(marker, field, value) do
    if marker[field] == value do
      marker
    else
      marker |> Map.put(field, value) |> Map.put("source", "manual")
    end
  end

  defp normalize_label(nil), do: nil

  defp normalize_label(label) when is_binary(label) do
    case String.trim(label) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp edit_cues(track, edit) do
    Repo.transact(fn ->
      case TrackQuery.locked_cues(track.id) do
        nil ->
          {:error,
           track |> Ecto.Changeset.change() |> Ecto.Changeset.add_error(:id, "is missing")}

        %{content_sha256: sha} when sha != track.content_sha256 ->
          {:error,
           track
           |> Ecto.Changeset.change()
           |> Ecto.Changeset.add_error(:content_sha256, "has changed")}

        %{cue_points: cues} ->
          # Keep associations the caller loaded; compare against the locked cue list.
          %{track | cue_points: cues}
          |> Track.changeset(%{cue_points: edit.(cues || [])})
          |> Repo.update()
      end
    end)
    |> announce_markers()
  end

  # The player, the track page and the booth hold copies of what they plan exits from.
  defp announce_markers({:ok, track} = saved) do
    Playback.broadcast_markers_changed(track.id)
    saved
  end

  defp announce_markers(refused), do: refused

  @spec count(keyword()) :: non_neg_integer()
  def count(opts \\ []), do: TrackQuery.count(opts)

  @doc """
  Inserts a track, or updates the existing one at the same `rel_path`
  (idempotent re-scan). Derives normalized matching fields.
  """
  @spec upsert_by_path(map()) :: {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def upsert_by_path(attrs) do
    rel_path = attrs[:rel_path] || attrs["rel_path"]
    existing = rel_path && TrackQuery.get_by_path(rel_path)

    persist_at_path(existing, attrs)
  end

  @doc "Merge file facts with the locked catalogue entry before inserting or refreshing its path."
  @spec upsert_by_path(map(), (map(), Track.t() | nil -> map())) ::
          {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def upsert_by_path(%{rel_path: rel_path} = attrs, merge) do
    Repo.transact(fn ->
      previous = TrackQuery.lock_by_path(rel_path)
      persist_at_path(previous, merge.(attrs, previous))
    end)
  end

  defp persist_at_path(previous, attrs) do
    (previous || %Track{}) |> Track.changeset(attrs) |> Repo.insert_or_update()
  end

  @doc "Present paths not observed when the scanner enumerated the library."
  @spec present_paths_except([String.t()]) :: [String.t()]
  defdelegate present_paths_except(observed), to: TrackQuery

  @doc "Tracks with these exact bytes whose file may have been moved outside the app."
  @spec movable_copies(String.t()) :: [Track.t()]
  defdelegate movable_copies(sha), to: TrackQuery

  @spec bytes_elsewhere?(Ecto.UUID.t(), String.t()) :: boolean()
  defdelegate bytes_elsewhere?(id, sha), to: TrackQuery

  @doc "Marks only confirmed absent paths whose tracks are still present in the catalogue."
  @spec mark_missing([String.t()]) :: non_neg_integer()
  def mark_missing([]), do: 0

  def mark_missing(paths) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {count, _} =
      Track
      |> where([t], t.status == :present and t.rel_path in ^paths)
      |> Repo.update_all(set: [status: :missing, updated_at: now])

    count
  end
end
