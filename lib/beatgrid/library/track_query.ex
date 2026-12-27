defmodule Beatgrid.Library.TrackQuery do
  @moduledoc "All reads for `Beatgrid.Library.Track`."

  import Ecto.Query

  alias Beatgrid.Dedup.DuplicateMember
  alias Beatgrid.Library.{Health, Marker, Normalize, TempoReference, Track, TrackLyricsQuery}
  alias Beatgrid.Repo
  alias Beatgrid.Soundcharts.Camelot
  alias Beatgrid.YouTube.Link

  @type list_opt ::
          {:ids, [Ecto.UUID.t()]}
          | {:status, atom()}
          | {:genre_folder, String.t() | nil}
          | {:with_quality_issues, boolean()}
          | {:resolved, boolean()}
          | {:analyzed, boolean()}
          | {:beats_tracked, boolean()}
          | {:playable, boolean()}
          | {:loudness, boolean()}
          | {:loudness_attempted, boolean()}
          | {:sc_attempted, boolean()}
          | {:inserted_after, DateTime.t()}
          | {:order_by, term()}

  defmacrop has_cue(points, marker) do
    quote do
      fragment(
        "EXISTS (SELECT 1 FROM unnest(?) AS cue WHERE cue @> ?)",
        unquote(points),
        type(^unquote(marker), :map)
      )
    end
  end

  # The file is gone or does not decode: no audio job can do anything with it.
  @unplayable [:missing_file, :corrupt]

  @spec list_by([list_opt()]) :: [Track.t()]
  def list_by(opts \\ []) do
    opts
    |> Keyword.put_new(:order_by, asc: :rel_path)
    |> Enum.reduce(Track, &reduce_opt/2)
    |> Repo.all()
  end

  @spec present_paths_except([String.t()]) :: [String.t()]
  def present_paths_except(observed) do
    Repo.all(
      from t in Track,
        where: t.status == :present and t.rel_path not in ^observed,
        select: t.rel_path
    )
  end

  @doc "Tracks with these exact bytes, except copies the DJ replaced in Duplicatas."
  @spec movable_copies(String.t()) :: [Track.t()]
  def movable_copies(sha) do
    Repo.all(
      from t in Track,
        where: t.content_sha256 == ^sha,
        where: is_nil(fragment("?->'dedup_replacement'", t.raw_tags))
    )
  end

  @doc "Whether these exact bytes are catalogued as another track."
  @spec bytes_elsewhere?(Ecto.UUID.t(), String.t()) :: boolean()
  def bytes_elsewhere?(id, sha) do
    Repo.exists?(
      from t in Track,
        where: t.id != ^id,
        where: t.content_sha256 == ^sha or t.written_sha256 == ^sha
    )
  end

  @doc "Count present recordings with at least one automatic cue and the total in the library."
  @spec marker_progress() :: %{mapped: non_neg_integer(), total: non_neg_integer()}
  def marker_progress do
    from(t in subquery(present_marker_statuses()),
      select: %{mapped: filter(count(), t.mapped), total: count()}
    )
    |> Repo.one()
  end

  @doc "Present recordings to map, preserving the library path order used by the queue."
  @spec marker_track_ids(:all | :unmapped) :: [Ecto.UUID.t()]
  def marker_track_ids(scope) do
    candidates =
      case scope do
        :all -> from t in Track, where: t.status == :present
        :unmapped -> from t in subquery(present_marker_statuses()), where: not t.mapped
      end

    from(t in candidates, order_by: t.rel_path, select: t.id) |> Repo.all()
  end

  defp present_marker_statuses do
    origin = Marker.auto_origin()

    from(t in Track,
      where: t.status == :present,
      select: %{
        id: t.id,
        rel_path: t.rel_path,
        mapped:
          type(
            fragment(
              "EXISTS (SELECT 1 FROM unnest(?) AS cue WHERE cue @> ?)",
              t.cue_points,
              type(^origin, :map)
            ),
            :boolean
          )
      }
    )
  end

  @doc "Unapplied, present tracks with a loudness reading, or just the measurements for progress."
  @spec gain_candidates(:tracks) :: [Track.t()]
  @spec gain_candidates(:readings) :: [%{loudness_lufs: float(), true_peak_dbtp: float() | nil}]
  def gain_candidates(projection) do
    candidates =
      from t in Track,
        where: t.status == :present and not is_nil(t.loudness_lufs) and is_nil(t.gain_applied_at),
        where: t.integrity_status not in ^@unplayable

    case projection do
      :tracks -> order_by(candidates, [t], asc: t.rel_path)
      :readings -> select(candidates, [t], map(t, [:loudness_lufs, :true_peak_dbtp]))
    end
    |> Repo.all()
  end

  @doc """
  The measured library: loudness readings of every measured present track whose
  file can be read. Every loudness census (Ajustes, Manutenção) counts these rows.
  """
  @spec loudness_readings() :: [map()]
  def loudness_readings do
    from(t in Track,
      where: t.status == :present and not is_nil(t.loudness_lufs),
      where: t.integrity_status not in ^@unplayable,
      order_by: t.rel_path,
      select:
        map(
          t,
          ~w(id rel_path filename tag_title tag_artist genre_folder loudness_lufs true_peak_dbtp gain_applied_at gain_applied_db)a
        )
    )
    |> Repo.all()
  end

  @doc "How many present recordings carry each kind of automatic cue, and how many a manual one."
  @spec marker_coverage() :: %{
          intro: non_neg_integer(),
          section: non_neg_integer(),
          outro: non_neg_integer(),
          manual: non_neg_integer(),
          total: non_neg_integer()
        }
  def marker_coverage do
    from(t in Track,
      where: t.status == :present,
      select: %{
        intro: filter(count(), has_cue(t.cue_points, %{"source" => "auto", "type" => "intro"})),
        section: filter(count(), has_cue(t.cue_points, %{"source" => "auto", "type" => "cue"})),
        outro: filter(count(), has_cue(t.cue_points, %{"source" => "auto", "type" => "outro"})),
        manual:
          filter(
            count(),
            fragment(
              "EXISTS (SELECT 1 FROM unnest(?) AS cue WHERE NOT cue @> ?)",
              t.cue_points,
              type(^Marker.auto_origin(), :map)
            )
          ),
        total: count()
      }
    )
    |> Repo.one()
  end

  @doc "Lightweight credit candidates, including reversed and decorated video titles."
  @spec playlist_candidates([String.t()]) :: [map()]
  def playlist_candidates([]), do: []

  def playlist_candidates(titles) do
    patterns = Enum.map(titles, &(&1 <> " %"))

    from(t in Track,
      where: t.status == :present and t.integrity_status not in ^@unplayable,
      where:
        t.norm_title in ^titles or
          fragment("? LIKE ANY(?)", t.norm_title, type(^patterns, {:array, :string})) or
          (t.source_playlist == "youtube" and
             (t.norm_artist in ^titles or fragment("? ~ ?", t.tag_title, " [-–—|] "))),
      select:
        map(t, [
          :id,
          :rel_path,
          :norm_artist,
          :norm_title,
          :tag_artist,
          :tag_title,
          :source_playlist,
          :integrity_status
        ]),
      select_merge: %{youtube_title: fragment("?->>'youtube_title'", t.raw_tags)}
    )
    |> Repo.all()
  end

  @doc "Narrow candidates for displayed recording identities; the caller checks the exact pairs."
  @spec present_recording_matches([{String.t(), String.t()}]) :: [map()]
  def present_recording_matches([]), do: []

  def present_recording_matches(keys) do
    {titles, artists} = Enum.unzip(keys)
    artists = Enum.uniq(artists)
    titles = Enum.uniq(titles)

    # norm_title is tag-only. Fold the displayed label for untagged files
    # and older rows that have not had their normalized fields populated.
    label = TrackLyricsQuery.folded(dynamic([t], coalesce(t.tag_title, t.filename)))

    matches =
      dynamic(
        [t],
        t.norm_title in ^titles or
          ((is_nil(t.norm_title) or is_nil(t.tag_title)) and
             fragment("btrim(regexp_replace(?, '[^a-z0-9]+', ' ', 'g'))", ^label) in ^titles)
      )

    from(t in Track,
      where: t.status == :present and (is_nil(t.norm_artist) or t.norm_artist in ^artists),
      where: ^matches,
      select: map(t, [:id, :tag_title, :tag_artist, :filename])
    )
    |> Repo.all()
  end

  @spec present_title_matches([String.t()]) :: [map()]
  def present_title_matches(titles) do
    from(t in Track,
      where: t.status == :present and t.norm_title in ^titles,
      order_by: t.rel_path,
      select: map(t, [:id, :rel_path, :norm_artist, :norm_title, :integrity_status])
    )
    |> Repo.all()
  end

  @doc "Present tracks imported from these exact bytes, whether or not their file still plays."
  @spec present_by_hash(String.t()) :: [Track.t()]
  def present_by_hash(sha) do
    Repo.all(
      from t in Track,
        where: t.status == :present and t.content_sha256 == ^sha,
        order_by: t.rel_path
    )
  end

  @doc "Present track IDs grouped by exact content hash, including ambiguous copies."
  @spec present_track_ids_by_hashes([String.t()]) :: %{String.t() => [Ecto.UUID.t()]}
  def present_track_ids_by_hashes([]), do: %{}

  def present_track_ids_by_hashes(hashes) do
    from(t in Track,
      where: t.status == :present and t.content_sha256 in ^hashes,
      select: {t.content_sha256, t.id}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Present YouTube import IDs grouped by canonical video ID, including ambiguous copies."
  @spec present_youtube_track_ids([String.t()]) :: %{String.t() => [Ecto.UUID.t()]}
  def present_youtube_track_ids(video_ids) do
    video_ids
    |> present_youtube_files()
    |> Enum.group_by(&elem(&1, 0), fn {_, file} -> file.id end)
  end

  @doc "Present YouTube candidates in stable library path order for on-disk verification."
  @spec present_youtube_files([String.t()]) :: [{String.t(), map()}]
  def present_youtube_files(video_ids) do
    ids = for id <- Enum.uniq(video_ids), Link.video(id) != :invalid, do: id
    youtube_files(ids)
  end

  defp youtube_files([]), do: []

  defp youtube_files(ids) do
    # Prefilter candidate provenance URLs in one query; parse them afterwards to
    # accept URL variants without mistaking another query parameter for a video ID.
    patterns = Enum.map(ids, &"%#{&1}%")

    candidates =
      from(t in Track,
        where: t.status == :present and t.source_playlist == "youtube",
        where:
          fragment(
            "(?->>'youtube_url') LIKE ANY(?)",
            t.raw_tags,
            type(^patterns, {:array, :string})
          ),
        order_by: t.rel_path,
        select:
          {fragment("?->>'youtube_url'", t.raw_tags), map(t, [:id, :rel_path, :integrity_status])}
      )
      |> Repo.all()

    ids = MapSet.new(ids)

    # Prefer a present original over a replacement. An ignored group, an undo,
    # or a different recording occupying the same library row cannot redirect a video.
    for {url, file} <- candidates ++ replacements(patterns),
        {:video, id} <- [Link.parse(url)],
        MapSet.member?(ids, id),
        uniq: true,
        do: {id, file}
  end

  defp replacements(patterns) do
    from(m in DuplicateMember,
      join: source in assoc(m, :track),
      join: group in assoc(m, :group),
      join: keeper in assoc(group, :keeper_track),
      where: source.status == :quarantined and source.source_playlist == "youtube",
      where: group.status == :resolved and m.is_keeper == false and keeper.status == :present,
      where: keeper.integrity_status not in ^@unplayable,
      where:
        fragment(
          "(?->>'youtube_url') LIKE ANY(?)",
          source.raw_tags,
          type(^patterns, {:array, :string})
        ),
      where: fragment("?->'dedup_replacement'->>'group' = ?::text", source.raw_tags, group.id),
      where: fragment("?->'dedup_replacement'->>'id' = ?::text", source.raw_tags, keeper.id),
      where:
        fragment("?->'dedup_replacement'->>'sha' = ?", source.raw_tags, keeper.content_sha256),
      order_by: keeper.rel_path,
      select:
        {fragment("?->>'youtube_url'", source.raw_tags),
         map(keeper, [:id, :rel_path, :integrity_status])}
    )
    |> Repo.all()
  end

  @spec get(Ecto.UUID.t()) :: Track.t() | nil
  def get(id), do: Repo.get(Track, id)

  @doc "Locks the track if it still occupies the expected path for a disk operation."
  @spec lock_at_path(Ecto.UUID.t(), String.t()) :: Track.t() | nil
  def lock_at_path(id, rel_path) do
    Repo.one(from t in Track, where: t.id == ^id and t.rel_path == ^rel_path, lock: "FOR UPDATE")
  end

  @doc "Reads and locks the cue list and recording version for a marker edit within a transaction."
  @spec locked_cues(Ecto.UUID.t()) ::
          %{cue_points: list() | nil, content_sha256: String.t() | nil} | nil
  def locked_cues(id) do
    Repo.one(
      from t in Track,
        where: t.id == ^id,
        select: map(t, [:cue_points, :content_sha256]),
        lock: "FOR UPDATE"
    )
  end

  @spec get_with_song(Ecto.UUID.t()) :: Track.t() | nil
  def get_with_song(id) do
    case Repo.get(Track, id) do
      nil -> nil
      track -> Repo.preload(track, :soundcharts_song)
    end
  end

  @doc "Lock an existing catalogue entry while merging fresh file facts."
  @spec lock_by_path(String.t()) :: Track.t() | nil
  def lock_by_path(rel_path) do
    Repo.one(from t in Track, where: t.rel_path == ^rel_path, lock: "FOR UPDATE")
  end

  @spec get_by_path(String.t()) :: Track.t() | nil
  def get_by_path(rel_path), do: Repo.get_by(Track, rel_path: rel_path)

  @doc """
  Tracks whose path names the same file as `rel` on a disk that ignores letter case and how
  an accent is written, such as the DJ's Mac.
  """
  @spec list_at_path(String.t()) :: [Track.t()]
  def list_at_path(rel) do
    Repo.all(
      from t in Track,
        where: fragment("lower(normalize(?, NFC)) = lower(normalize(?, NFC))", t.rel_path, ^rel)
    )
  end

  @doc """
  All distinct, non-blank tags across PRESENT tracks, sorted — for autocomplete +
  filters. Scoped to `:present` so a tag that only survives on a quarantined/missing
  track never shows up as a filter chip that matches zero visible rows.
  """
  @spec all_tags() :: [String.t()]
  def all_tags do
    Track
    |> where([t], t.status == :present)
    |> select([t], fragment("unnest(?)", t.tags))
    |> distinct(true)
    |> Repo.all()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.sort()
  end

  @doc """
  Library browse query: present tracks with the song preloaded, filtered by a map
  of optional filters and sorted by an optional `:sort` `{field, dir}`. Paginated
  with optional `:limit` + `:offset` (the Biblioteca loads 100 at a time and
  appends on scroll).

  Filters: `artist` (exact tag value), `genre_folder`, `rating_min`, `rating_max`, `confidence`, `tag`,
  `bpm_min`/`bpm_max` (literal bounds on the manual, catalogue or detected BPM),
  `bpm_reference` ({reference BPM, pitch percentage} at half, ordinary and double time),
  `energy_min`/`energy_max` (Soundcharts energy on the UI's 0–100 scale),
  `camelot` (+ `camelot_compatible` to widen to the harmonic neighbors),
  `unclassified` (no genre folder), `search` (the phrase as
  typed, or its words in any order, each starting a word of the artist, the title
  or the original YouTube title). Used by the Biblioteca screen.

  With `lyrics: true` the search also finds a track by a sung phrase, and each
  track found that way carries the matching lines in `lyric_hits`; `lyric_only`
  says the phrase is not in its title, artist or file name.
  """
  @spec library(map()) :: [Track.t()]
  def library(filters \\ %{}) do
    {base, hits} = library_matches(filters)
    library_rows(base, filters, hits)
  end

  @doc "Count and page the same matches, resolving sung phrases only once."
  @spec library_page(map()) :: %{tracks: [Track.t()], total: non_neg_integer()}
  def library_page(filters) do
    {base, hits} = library_matches(filters)
    count = select(base, [t], count(t.id))

    # The page and its total must see the same committed edits. A scalar
    # count keeps the full track and beat data out of a window over all rows.
    rows =
      base
      |> library_page_query(filters)
      |> select([t], {t, subquery(count)})
      |> Repo.all()

    case rows do
      [] ->
        # A stale offset or a zero limit can hide all rows carrying the count.
        total =
          if filters[:limit] == 0 or (filters[:offset] || 0) > 0, do: Repo.one(count), else: 0

        %{tracks: [], total: total}

      [{_, total} | _] ->
        tracks = rows |> Enum.map(&elem(&1, 0)) |> with_lyric_hits(hits, filters)
        %{tracks: tracks, total: total}
    end
  end

  defp library_rows(base, filters, hits) do
    base |> library_page_query(filters) |> Repo.all() |> with_lyric_hits(hits, filters)
  end

  defp library_page_query(base, filters) do
    base
    |> order_by(^library_order(filters))
    |> paginate(filters)
    |> preload([song: s], soundcharts_song: s)
  end

  defp with_lyric_hits(tracks, hits, _filters) when map_size(hits) == 0, do: tracks

  defp with_lyric_hits(tracks, hits, %{search: phrase}) do
    sung = for t <- tracks, Map.has_key?(hits, t.id), do: t.id

    by_text =
      Track
      |> where([t], t.id in ^sung)
      |> where(^text_match(String.trim(phrase)))
      |> select([t], t.id)
      |> Repo.all()
      |> MapSet.new()

    Enum.map(tracks, fn t ->
      lines = Map.get(hits, t.id, [])
      %{t | lyric_hits: lines, lyric_only: lines != [] and not MapSet.member?(by_text, t.id)}
    end)
  end

  defp lyric_hits(%{lyrics: true, search: phrase}, candidates) when is_binary(phrase),
    do: TrackLyricsQuery.matching_lines(phrase, candidates)

  defp lyric_hits(_filters, _candidates), do: %{}

  @doc "Zero-based position of a matching track in the complete filtered, sorted library."
  @spec library_position(Ecto.UUID.t(), map()) :: non_neg_integer() | nil
  def library_position(id, filters) do
    # Rank in the same query order before narrowing to the target; only its
    # index crosses the database boundary, regardless of library size.
    ranked =
      filters
      |> library_window()
      |> select([t], %{id: t.id, position: over(row_number(), :library_order)})

    Repo.one(from t in subquery(ranked), where: t.id == ^id, select: t.position - 1)
  end

  @doc "Immediate neighbors in Library order. A track outside the filtered results returns nil."
  @spec library_neighbors(Ecto.UUID.t(), map()) ::
          %{previous: Ecto.UUID.t() | nil, next: Ecto.UUID.t() | nil} | nil
  def library_neighbors(id, filters) do
    ordered =
      filters
      |> library_window()
      |> select([t], %{
        id: t.id,
        previous: over(lag(t.id), :library_order),
        next: over(lead(t.id), :library_order)
      })

    # Window functions expose raw UUIDs through the subquery. Load both as
    # printed UUIDs just like the schema's primary key.
    Repo.one(
      from t in subquery(ordered),
        where: t.id == ^id,
        select: %{previous: type(t.previous, Ecto.UUID), next: type(t.next, Ecto.UUID)}
    )
  end

  defp library_window(filters) do
    filters
    |> library_base()
    |> windows([t], library_order: [order_by: ^library_order(filters)])
  end

  @doc "Total present tracks matching the same filters (ignores limit/offset) — for the header count + has-more."
  @spec count_library(map()) :: non_neg_integer()
  def count_library(filters \\ %{}) do
    filters |> library_base() |> Repo.aggregate(:count, :id)
  end

  @doc "Every present track id matching the filters (ignores limit/offset); optional :ids restricts an existing selection."
  @spec library_ids(map()) :: [Ecto.UUID.t()]
  def library_ids(filters \\ %{}) do
    filters |> library_base() |> select([t], t.id) |> Repo.all()
  end

  @doc "Present tracks grouped by positive effective BPM in buckets of the given width."
  @spec bpm_histogram(pos_integer()) :: %{integer() => non_neg_integer()}
  def bpm_histogram(bucket) do
    tempos = library_base(%{}) |> select(^%{bpm: effective_bpm()})

    from(t in subquery(tempos),
      where: t.bpm > 0,
      select:
        {selected_as(fragment("(floor(? / ?) * ?)::int", t.bpm, ^bucket, ^bucket), :bucket),
         count()},
      group_by: selected_as(:bucket)
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Filed present tracks by genre folder and positive effective BPM bucket."
  @spec tempo_map(pos_integer()) :: %{{String.t(), integer()} => pos_integer()}
  def tempo_map(bucket) do
    tempos =
      library_base(%{})
      |> where([t], not is_nil(t.genre_folder))
      |> select([t], %{folder: t.genre_folder})
      |> select_merge(^%{bpm: effective_bpm()})

    from(t in subquery(tempos),
      where: t.bpm > 0,
      select:
        {{t.folder,
          selected_as(fragment("(floor(? / ?) * ?)::int", t.bpm, ^bucket, ^bucket), :bucket)},
         count()},
      group_by: [t.folder, selected_as(:bucket)]
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  What `Beatgrid.Library.Health` contributes to a library read: `:problem_ids`, the
  tracks behind the `:problema` filter, and `:state_order`, the unhealthy tracks
  gravest first for the `:state` sort. Health judges the present library in memory,
  so a screen that pages resolves this once per load and merges it into its filters;
  a read without it resolves its own.
  """
  @spec health_scope(map()) :: %{
          optional(:problem_ids) => [Ecto.UUID.t()],
          optional(:state_order) => [Ecto.UUID.t()]
        }
  def health_scope(filters) do
    %{}
    |> put_problem_ids(filters)
    |> put_state_order(filters)
  end

  defp put_problem_ids(scope, %{problem_ids: ids}) when is_list(ids),
    do: Map.put(scope, :problem_ids, ids)

  defp put_problem_ids(scope, filters) do
    wanted = filters[:problema] || filters["problema"]

    case Enum.find(Health.problems(), &(Atom.to_string(&1) == wanted)) do
      nil -> scope
      problem -> Map.put(scope, :problem_ids, Health.track_ids(problem))
    end
  end

  defp put_state_order(scope, %{state_order: ids}) when is_list(ids),
    do: Map.put(scope, :state_order, ids)

  defp put_state_order(scope, filters) do
    case filters[:sort] || filters["sort"] do
      {:state, _dir} -> Map.put(scope, :state_order, state_order())
      _ -> scope
    end
  end

  defp state_order do
    rank = Health.problems() |> Enum.with_index() |> Map.new()

    health =
      Track
      |> where([t], t.status == :present)
      |> select([t], t.id)
      |> Repo.all()
      |> Health.for_tracks()

    for({id, [gravest | _] = problems} <- health, do: {rank[gravest], -length(problems), id})
    |> Enum.sort()
    |> Enum.map(&elem(&1, 2))
  end

  # The shared filtered base (join + WHERE chain), without sort/pagination/preload —
  # so list, count, and ids all share one filter definition.
  defp library_base(filters), do: elem(library_matches(filters), 0)

  defp library_matches(filters) do
    candidates = library_candidates(filters)
    hits = lyric_hits(filters, candidates)
    {search(candidates, Map.put(filters, :lyric_ids, Map.keys(hits))), hits}
  end

  defp library_candidates(filters) do
    Track
    |> join(:left, [t], s in assoc(t, :soundcharts_song), as: :song)
    |> where([t], t.status == :present)
    |> filter(:ids, filters)
    |> filter(:problem_ids, health_scope(filters))
    |> filter(:genre_folder, filters)
    |> filter(:artist, filters)
    |> filter(:rating_min, filters)
    |> filter(:rating_max, filters)
    |> filter(:confidence, filters)
    |> filter(:tag, filters)
    |> filter(:bpm_min, filters)
    |> filter(:bpm_max, filters)
    |> filter(:bpm_reference, filters)
    |> filter(:energy_min, filters)
    |> filter(:energy_max, filters)
    |> camelot_filter(filters)
    |> gold_filter(filters)
    |> filter(:unclassified, filters)
    |> filter(:gain, filters)
    |> filter(:quality_issue, filters)
  end

  # A sung phrase widens the text search; every other filter still applies.
  defp search(q, %{lyric_ids: [_ | _] = ids, search: phrase}),
    do: where(q, ^dynamic([t], ^search_match(String.trim(phrase)) or t.id in ^ids))

  defp search(q, filters), do: filter(q, :search, filters)

  defp paginate(query, filters) do
    case filters[:limit] do
      limit when is_integer(limit) -> query |> limit(^limit) |> offset(^(filters[:offset] || 0))
      _ -> query
    end
  end

  defp filter(query, key, filters) do
    case Map.get(filters, key) || Map.get(filters, to_string(key)) do
      nil -> query
      "" -> query
      value -> apply_filter(query, key, value)
    end
  end

  defp apply_filter(q, :ids, ids) when is_list(ids), do: where(q, [t], t.id in ^ids)
  defp apply_filter(q, :problem_ids, ids) when is_list(ids), do: where(q, [t], t.id in ^ids)
  defp apply_filter(q, :artist, v), do: where(q, [t], t.tag_artist == ^v)
  defp apply_filter(q, :genre_folder, v), do: where(q, [t], t.genre_folder == ^v)

  defp apply_filter(q, :rating_min, v) do
    case to_int(v) do
      nil -> q
      n -> where(q, [t], t.rating >= ^n)
    end
  end

  defp apply_filter(q, :rating_max, v) do
    case to_int(v) do
      nil -> q
      n -> where(q, [t], t.rating <= ^n)
    end
  end

  defp apply_filter(q, :confidence, v), do: where(q, [t], t.sc_match_confidence == ^to_atom(v))
  defp apply_filter(q, :tag, v), do: where(q, [t], fragment("? = ANY(?)", ^v, t.tags))

  defp apply_filter(q, :bpm_min, v) do
    case to_num(v) do
      nil -> q
      n -> where(q, ^dynamic(^effective_bpm() >= ^n))
    end
  end

  defp apply_filter(q, :bpm_max, v) do
    case to_num(v) do
      nil -> q
      n -> where(q, ^dynamic(^effective_bpm() <= ^n))
    end
  end

  defp apply_filter(q, :bpm_reference, {bpm, percent})
       when is_number(bpm) and bpm > 0 and is_integer(percent) and percent > 0 do
    accepted =
      for %{center: center, reach: reach} <- TempoReference.bands(bpm, percent),
          reduce: dynamic(false) do
        previous ->
          dynamic(
            ^previous or
              (^effective_bpm() >= ^(center - reach) and ^effective_bpm() <= ^(center + reach))
          )
      end

    where(q, ^accepted)
  end

  defp apply_filter(q, :bpm_reference, _invalid), do: q

  defp apply_filter(q, :energy_min, v) do
    case to_num(v) do
      nil -> q
      n -> where(q, [song: s], s.energy >= ^(n / 100))
    end
  end

  defp apply_filter(q, :energy_max, v) do
    case to_num(v) do
      nil -> q
      n -> where(q, [song: s], s.energy <= ^(n / 100))
    end
  end

  defp apply_filter(q, :unclassified, _v), do: where(q, [t], is_nil(t.genre_folder))

  # Mirrors Beatgrid.Loudness.target_reach/2's `below_with_headroom`: quieter than
  # the target by the tolerance or more, with that much room under the peak
  # ceiling. Read-only; whether a track is eligible for gain is decided elsewhere.
  defp apply_filter(q, :gain, "below_target") do
    target = Beatgrid.Loudness.target_lufs()
    tolerance = Beatgrid.Loudness.gain_tolerance_db()
    ceiling = Beatgrid.Loudness.ceiling_dbtp()

    where(
      q,
      [t],
      t.integrity_status not in ^@unplayable and
        ^target - t.loudness_lufs >= ^tolerance and
        (is_nil(t.true_peak_dbtp) or ^ceiling - t.true_peak_dbtp >= ^tolerance)
    )
  end

  defp apply_filter(q, :gain, _other), do: q

  defp apply_filter(q, :quality_issue, v) when is_binary(v),
    do: where(q, [t], fragment("? = ANY(?)", ^v, t.quality_issues))

  defp apply_filter(q, :search, v) do
    term = String.trim(v)

    case Ecto.UUID.cast(term) do
      # Ecto also casts any 16-byte binary; only a printed UUID is an id here.
      {:ok, id} when byte_size(term) == 36 -> where(q, [t], t.id == ^id)
      _ when term == "" -> q
      _ -> where(q, ^search_match(term))
    end
  end

  # What the DJ types is rarely the whole name. `lyric_only` keeps asking
  # `text_match/1`, so a loose hit never hides that the phrase is a sung verse.
  defp search_match(term) do
    case term |> latin_term() |> String.split() do
      [] ->
        text_match(term)

      words ->
        loose =
          words |> Enum.map(&word_start/1) |> Enum.reduce(fn w, all -> dynamic(^all and ^w) end)

        dynamic(^text_match(term) or ^loose)
    end
  end

  # An "Artista | Música" download is titled after the artist; only the original
  # YouTube title still names the song.
  defp word_start(word) do
    youtube =
      TrackLyricsQuery.folded(dynamic([t], fragment("?->>'youtube_title'", t.raw_tags)))

    names =
      dynamic(
        [t],
        fragment(
          "concat_ws(' ', '', ?, ?, regexp_replace(?, '[^a-z0-9]+', ' ', 'g'))",
          t.norm_artist,
          t.norm_title,
          ^youtube
        )
      )

    dynamic(ilike(^names, ^"% #{word}%"))
  end

  defp text_match(term) do
    literal =
      dynamic(
        [t],
        fragment("strpos(lower(?), lower(?)) > 0", t.tag_artist, ^term) or
          fragment("strpos(lower(coalesce(?, ?)), lower(?)) > 0", t.tag_title, t.filename, ^term)
      )

    case latin_term(term) do
      "" -> literal
      normalized -> dynamic(^literal or ^normalized_match(normalized))
    end
  end

  # The dedup normalizer drops non-Latin letters. Keep those searches literal.
  defp latin_term(term) do
    if Regex.match?(~r/(?!\p{Latin})\p{L}/u, term), do: "", else: Normalize.normalize(term)
  end

  # Preserve substrings within each field. Across the artist/title boundary,
  # start on a word so "Osmar" + "Deus" cannot steal a "mar de" lyric cue.
  defp normalized_match(term) do
    pattern = "%#{term}%"
    single = dynamic([t], ilike(t.norm_artist, ^pattern) or ilike(t.norm_title, ^pattern))

    if String.contains?(term, " ") do
      phrase = "% #{term}%"

      dynamic(
        [t],
        ^single or
          ilike(fragment("' ' || ? || ' ' || ?", t.norm_artist, t.norm_title), ^phrase) or
          ilike(fragment("' ' || ? || ' ' || ?", t.norm_title, t.norm_artist), ^phrase)
      )
    else
      single
    end
  end

  # Camelot needs BOTH keys (`:camelot` + `:camelot_compatible`), so it gets a
  # dedicated step rather than the generic single-key `filter/2`.
  defp camelot_filter(q, filters) do
    case filters[:camelot] || filters["camelot"] do
      nil ->
        q

      "" ->
        q

      code ->
        codes =
          if truthy(filters[:camelot_compatible] || filters["camelot_compatible"]),
            do: Camelot.neighbors(code),
            else: [code]

        where(q, ^dynamic(^effective_camelot() in ^codes))
    end
  end

  # Effective values: manual override → Soundcharts → locally detected. Shared by
  # the range filters and the BPM sort so the three never drift apart.
  defp effective_bpm do
    dynamic(
      [t, song: s],
      fragment("coalesce(?, ?, ?)", t.bpm_manual, s.tempo_bpm, t.bpm_detected)
    )
  end

  defp effective_camelot do
    dynamic(
      [t, song: s],
      fragment("coalesce(?, ?, ?)", t.camelot_manual, s.camelot, t.camelot_detected)
    )
  end

  # Selo Ouro = manual true OU (sem override manual E (eixo raro setado OU views >= limiar)),
  # sempre excluindo manual=false. Espelha Beatgrid.Gold.effective/1 — inclusive lendo o
  # limiar em RUNTIME, para que os dois nunca divirjam se a config mudar sem recompilar.
  defp gold_filter(q, filters) do
    if truthy(filters[:gold] || filters["gold"]) do
      threshold = Beatgrid.Gold.view_threshold()

      where(
        q,
        [t],
        t.gold_manual == true or
          (is_nil(t.gold_manual) and
             (not is_nil(t.gold_status) or t.youtube_views >= ^threshold))
      )
    else
      q
    end
  end

  @doc """
  Faixas vindas do YouTube (`source_playlist == "youtube"`), preload da song, com
  filtros rápidos (`:unfiled`, `:unresolved`, `:gold`) e ordenação
  (`:recent` default, `:views`, `:published`). Usada pela tela /importados.
  """
  @spec youtube_imports(map()) :: [Track.t()]
  def youtube_imports(filters \\ %{}) do
    Track
    |> join(:left, [t], s in assoc(t, :soundcharts_song), as: :song)
    |> where([t], t.status == :present and t.source_playlist == "youtube")
    |> imports_filter(:unfiled, filters)
    |> imports_filter(:unresolved, filters)
    |> gold_filter(filters)
    |> imports_sort(filters)
    |> preload([song: s], soundcharts_song: s)
    |> Repo.all()
  end

  defp imports_filter(q, :unfiled, filters) do
    if truthy(filters[:unfiled] || filters["unfiled"]),
      do: where(q, [t], is_nil(t.genre_folder)),
      else: q
  end

  defp imports_filter(q, :unresolved, filters) do
    if truthy(filters[:unresolved] || filters["unresolved"]),
      do: where(q, [t], is_nil(t.soundcharts_song_id)),
      else: q
  end

  defp imports_sort(q, filters) do
    case filters[:sort] || filters["sort"] do
      :views -> order_by(q, [t], desc_nulls_last: t.youtube_views)
      "views" -> order_by(q, [t], desc_nulls_last: t.youtube_views)
      :published -> order_by(q, [t], desc_nulls_last: t.youtube_published_at)
      "published" -> order_by(q, [t], desc_nulls_last: t.youtube_published_at)
      _ -> order_by(q, [t], desc: t.inserted_at)
    end
  end

  defp truthy(v), do: v in [true, "true", "on", "1"]

  @doc "Present tracks by the same normalized artist (excluding `except_id`), song preloaded."
  @spec present_by_artist(String.t(), Ecto.UUID.t()) :: [Track.t()]
  def present_by_artist(norm_artist, except_id) do
    Track
    |> where([t], t.status == :present and t.norm_artist == ^norm_artist)
    |> where([t], t.id != ^except_id)
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc "Present tracks whose normalized title contains `fragment` (excluding `except_id`), song preloaded."
  @spec present_by_title_fragment(String.t(), Ecto.UUID.t()) :: [Track.t()]
  def present_by_title_fragment(fragment, except_id) do
    like = "%#{fragment}%"

    Track
    |> where([t], t.status == :present and t.id != ^except_id)
    |> where([t], ilike(t.norm_title, ^like))
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc "Every track already linked to a Soundcharts song, song preloaded — the backfill input."
  @spec resolved_with_song() :: [Track.t()]
  def resolved_with_song do
    Track
    |> where([t], not is_nil(t.soundcharts_song_id))
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc "Present tracks linked to a Soundcharts song, song preloaded — the rename-propose input."
  @spec present_resolved_with_song() :: [Track.t()]
  def present_resolved_with_song do
    Track
    |> where([t], t.status == :present and not is_nil(t.soundcharts_song_id))
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc "Present tracks with no Soundcharts link — the tag-based rename-propose input."
  @spec present_unmatched() :: [Track.t()]
  def present_unmatched do
    Track
    |> where([t], t.status == :present and is_nil(t.soundcharts_song_id))
    |> Repo.all()
  end

  @doc "How many present tracks the “Menos vozes” floor `min` lets through, of those with an analysis."
  @spec instrumental_counts(number()) :: %{
          present: non_neg_integer(),
          analyzed: non_neg_integer(),
          pass: non_neg_integer()
        }
  def instrumental_counts(min) do
    Repo.one(
      from t in Track,
        left_join: s in assoc(t, :soundcharts_song),
        where: t.status == :present,
        select: %{
          present: count(t.id),
          analyzed: count(s.instrumentalness),
          pass: filter(count(t.id), s.instrumentalness >= ^min)
        }
    )
  end

  @doc "How many present tracks reach `threshold` YouTube views, of those with a view count."
  @spec view_counts(integer()) :: %{
          present: non_neg_integer(),
          with_views: non_neg_integer(),
          popular: non_neg_integer()
        }
  def view_counts(threshold) do
    Repo.one(
      from t in Track,
        where: t.status == :present,
        select: %{
          present: count(t.id),
          with_views: count(t.youtube_views),
          popular: filter(count(t.id), t.youtube_views >= ^threshold)
        }
    )
  end

  @doc """
  Candidates for the set scorer: present, playable (nothing `Health` calls blocking),
  not in `exclude`, carrying at least one
  mixing signal (Soundcharts match, manual or detected key/BPM), optionally gated
  by `:min_rating` / `:exclude_styles`, with the song preloaded.
  """
  @spec mixing_candidates([Ecto.UUID.t()], keyword()) :: [Track.t()]
  def mixing_candidates(exclude, opts \\ []) do
    Track
    |> join(:left, [t], s in assoc(t, :soundcharts_song), as: :song)
    |> where([t], t.status == :present)
    |> where([t], t.integrity_status not in ^@unplayable and :corrupt not in t.quality_issues)
    |> where([t], t.id not in ^exclude)
    |> where(
      [t],
      not is_nil(t.soundcharts_song_id) or not is_nil(t.camelot_manual) or
        not is_nil(t.bpm_manual) or not is_nil(t.camelot_detected) or not is_nil(t.bpm_detected)
    )
    |> bpm_window(opts[:bpm_min], opts[:bpm_max])
    |> min_rating(opts[:min_rating])
    |> allow_styles(opts[:allow_styles])
    |> exclude_styles(opts[:exclude_styles])
    |> gold_filter(%{gold: opts[:gold_only]})
    |> less_vocals(opts[:less_vocals])
    |> restrict_pool(opts[:restrict_ids], opts[:escape_styles] || [])
    |> preload([t, song: s], soundcharts_song: s)
    |> candidate_fields(opts[:projection])
    |> Repo.all()
  end

  # Scoring, recording identity and the set panel only. Planning and
  # playback still need complete tracks, including timing arrays and cues.
  defp candidate_fields(query, :set_panel) do
    fields = ~w(id rel_path filename content_sha256 genre_folder rating
                tag_title tag_artist soundcharts_song_id sc_art_trusted sc_match_confidence
                bpm_manual bpm_detected camelot_manual camelot_detected)a
    select(query, [t], struct(t, ^fields))
  end

  defp candidate_fields(query, _), do: query

  # The set scorer's BPM range, on the same effective-BPM SQL the library filters
  # use (manual → Soundcharts → detected). nil bounds are open; a track with no
  # BPM signal at all only survives when no window is set.
  defp bpm_window(q, nil, nil), do: q

  defp bpm_window(q, min, max) do
    q
    |> then(fn q -> if min, do: where(q, ^dynamic(^effective_bpm() >= ^min)), else: q end)
    |> then(fn q -> if max, do: where(q, ^dynamic(^effective_bpm() <= ^max)), else: q end)
  end

  # Reference-set pool: keep only tracks that are members of the reference set
  # (`restrict_ids`) OR whose style "escapes" to the whole library. nil = no
  # restriction (the whole library). An empty escape list makes it members-only.
  defp restrict_pool(q, nil, _escape), do: q

  defp restrict_pool(q, ids, escape),
    do: where(q, [t], t.id in ^ids or t.genre_folder in ^escape)

  # "Menos vozes": only tracks whose song is instrumental enough. The default was
  # calibrated on the real library (2026-07): forró is sung — the median
  # instrumentalness is 0.0 and >= 0.1 captures the top ~10% "mais musicais"
  # (mostly psicodélico + roots). That calibration drifts as imports land, so the
  # floor reads Settings at runtime like its sibling knobs (gold_view_threshold).
  # Tracks without a Soundcharts match can't prove it, so they're out.
  @instrumental_min_default 0.1
  defp less_vocals(q, true) do
    min = instrumental_min()

    # On the shared LEFT :song join a NULL comparison drops the row, keeping the
    # old inner-join semantics: no match, no proof of instrumentalness.
    where(q, [t, song: s], s.instrumentalness >= ^min)
  end

  defp less_vocals(q, _), do: q

  @doc "Instrumentalness floor for \"Menos vozes\" (Settings em runtime; default calibrado)."
  @spec instrumental_min() :: float()
  def instrumental_min, do: Beatgrid.Settings.get(:instrumental_min, @instrumental_min_default)

  # Nil-tolerant on purpose: the DJ's ratings are sparse, so the floor only cuts
  # tracks he actively rated BELOW it — an unrated track still gets its chance.
  defp min_rating(q, n) when is_integer(n),
    do: where(q, [t], is_nil(t.rating) or t.rating >= ^n)

  defp min_rating(q, _), do: q

  # Whitelist: keep only these genre folders. Empty/nil = no restriction.
  defp allow_styles(q, [_ | _] = keys), do: where(q, [t], t.genre_folder in ^keys)
  defp allow_styles(q, _), do: q

  defp exclude_styles(q, [_ | _] = keys),
    do: where(q, [t], is_nil(t.genre_folder) or t.genre_folder not in ^keys)

  defp exclude_styles(q, _), do: q

  @doc "The oldest present track exactly matching a normalized artist + title pair."
  @spec present_by_normalized_pair(String.t(), String.t()) :: Track.t() | nil
  def present_by_normalized_pair(norm_artist, norm_title) do
    Track
    |> where([t], t.status == :present)
    |> where([t], t.norm_artist == ^norm_artist and t.norm_title == ^norm_title)
    |> order_by([t], asc: t.inserted_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc "Present tracks whose artist or title contains `term`, by title, at most `limit`."
  @spec search_present(String.t(), pos_integer()) :: [Track.t()]
  def search_present(term, limit) do
    Track
    |> where([t], t.status == :present)
    |> where(^text_match(term))
    |> order_by([t], asc: t.tag_title, asc: t.tag_artist, asc: t.id)
    |> limit(^limit)
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc """
  Present tracks matching every word of `term` in the artist, the title or the original
  YouTube title, at most `limit`. A title that starts with the term comes first.
  """
  @spec find_present(String.t(), pos_integer()) :: [Track.t()]
  def find_present(term, limit) do
    term
    |> String.split()
    |> Enum.reduce(where(Track, [t], t.status == :present), &where(&2, ^search_match(&1)))
    |> order_by([t],
      desc:
        fragment("strpos(lower(coalesce(?, ?)), lower(?)) = 1", t.tag_title, t.filename, ^term),
      asc: t.tag_title,
      asc: t.tag_artist,
      asc: t.id
    )
    |> limit(^limit)
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc "The present tracks that entered the library last, newest first."
  @spec latest_present(pos_integer()) :: [Track.t()]
  def latest_present(limit) do
    Track
    |> where([t], t.status == :present)
    |> order_by([t], desc: t.inserted_at, desc: t.id)
    |> limit(^limit)
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  @doc "How many present tracks carry each normalized title."
  @spec present_title_counts([String.t()]) :: %{String.t() => pos_integer()}
  def present_title_counts([]), do: %{}

  def present_title_counts(norm_titles) do
    Track
    |> where([t], t.status == :present and t.norm_title in ^norm_titles)
    |> group_by([t], t.norm_title)
    |> select([t], {t.norm_title, count(t.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc "Average duration (ms) of present tracks outside `excluded_styles` — set-length planning."
  @spec avg_present_duration_ms([String.t()]) :: number() | Decimal.t() | nil
  def avg_present_duration_ms(excluded_styles) do
    Track
    |> where([t], t.status == :present)
    |> where([t], not is_nil(t.duration_ms) and t.duration_ms > 0)
    |> exclude_styles(excluded_styles)
    |> select([t], avg(t.duration_ms))
    |> Repo.one()
  end

  defp library_order(filters) do
    terms =
      case filters[:sort] || filters["sort"] do
        {:state, dir} -> state_terms(health_scope(filters)[:state_order], dir)
        {field, dir} -> order_terms(field, dir)
        _ -> order_terms(:artist, :asc)
      end

    terms ++ [asc: dynamic([t], t.id)]
  end

  # Gravest problem first; a healthy track has no rank and stays last either way.
  defp state_terms(ids, d) do
    [
      {nulls(d),
       dynamic([t], fragment("array_position(?, ?)", type(^ids, {:array, Ecto.UUID}), t.id))}
      | order_terms(:artist, :asc)
    ]
  end

  # A track without an artist goes last in both directions, so the first screen
  # is never a run of rows with half their identity missing.
  defp order_terms(:artist, d),
    do: [
      {nulls(d), dynamic([t], fragment("nullif(?, '')", t.norm_artist))},
      {d, dynamic([t], t.norm_title)}
    ]

  defp order_terms(:title, d),
    do: [{nulls(d), dynamic([t], fragment("nullif(?, '')", t.norm_title))}]

  defp order_terms(:duration, d),
    do: [
      {nulls(d),
       dynamic([t], fragment("CASE WHEN ? > 0 THEN ? END", t.duration_ms, t.duration_ms))}
    ]

  defp order_terms(:added, d), do: [{nulls(d), dynamic([t], t.inserted_at)}]
  defp order_terms(:folder, d), do: [{nulls(d), dynamic([t], t.genre_folder)}]
  defp order_terms(:rating, d), do: [{nulls(d), dynamic([t], t.rating)}]
  defp order_terms(:confidence, d), do: [{nulls(d), dynamic([t], t.sc_match_confidence)}]
  defp order_terms(:energy, d), do: [{nulls(d), dynamic([_t, song: s], s.energy)}]
  # The "Vol." column DISPLAYS the suggested gain (≈ target − LUFS), which is inverse
  # to LUFS — so ascending gain = descending LUFS. Flip the direction so the visible
  # numbers sort the way the arrow implies; nulls (unmeasured) always last.
  defp order_terms(:loudness, :asc), do: [{nulls(:desc), dynamic([t], t.loudness_lufs)}]
  defp order_terms(:loudness, :desc), do: [{nulls(:asc), dynamic([t], t.loudness_lufs)}]

  defp order_terms(:bpm, d), do: [{nulls(d), effective_bpm()}]

  # Sort the "Tom" column by the Camelot wheel, not lexically (else "10A" sorts
  # before "2A"). Order by the numeric part (1–12) extracted in SQL, then the A/B
  # letter ("A" < "B"). A nil/malformed code yields a nil number → nulls-last.
  defp order_terms(:key, d),
    do: [
      {nulls(d),
       dynamic(
         [t, song: s],
         fragment(
           "(substring(coalesce(?, ?, ?) from '^[0-9]+'))::integer",
           t.camelot_manual,
           s.camelot,
           t.camelot_detected
         )
       )},
      {nulls(d),
       dynamic(
         [t, song: s],
         fragment(
           "upper(right(coalesce(?, ?, ?), 1))",
           t.camelot_manual,
           s.camelot,
           t.camelot_detected
         )
       )}
    ]

  defp order_terms(_other, d), do: order_terms(:artist, d)

  defp nulls(:asc), do: :asc_nulls_last
  defp nulls(:desc), do: :desc_nulls_last

  # Parse user-supplied filter inputs defensively — a `type=number` field can still
  # post "12.5", ".", or "" and must not crash the LiveView. nil means "skip filter".
  defp to_int(v) when is_integer(v), do: v

  defp to_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp to_num(v) when is_number(v), do: v

  defp to_num(v) when is_binary(v) do
    case Float.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp to_atom(v) when is_atom(v), do: v
  defp to_atom(v) when is_binary(v), do: String.to_existing_atom(v)

  @spec count([list_opt()]) :: non_neg_integer()
  def count(opts \\ []) do
    opts
    |> Enum.reduce(Track, &reduce_opt/2)
    |> Repo.aggregate(:count, :id)
  end

  defp reduce_opt({:ids, ids}, q), do: where(q, [t], t.id in ^ids)
  defp reduce_opt({:status, status}, q), do: where(q, [t], t.status == ^status)
  defp reduce_opt({:inserted_after, at}, q), do: where(q, [t], t.inserted_at > ^at)
  defp reduce_opt({:genre_folder, nil}, q), do: where(q, [t], is_nil(t.genre_folder))
  defp reduce_opt({:genre_folder, folder}, q), do: where(q, [t], t.genre_folder == ^folder)
  defp reduce_opt({:with_quality_issues, true}, q), do: where(q, [t], t.quality_issues != ^[])
  defp reduce_opt({:with_quality_issues, false}, q), do: where(q, [t], t.quality_issues == ^[])
  defp reduce_opt({:resolved, true}, q), do: where(q, [t], not is_nil(t.soundcharts_song_id))
  defp reduce_opt({:resolved, false}, q), do: where(q, [t], is_nil(t.soundcharts_song_id))
  defp reduce_opt({:analyzed, true}, q), do: where(q, [t], not is_nil(t.analyzed_at))
  defp reduce_opt({:analyzed, false}, q), do: where(q, [t], is_nil(t.analyzed_at))
  defp reduce_opt({:beats_tracked, true}, q), do: where(q, [t], not is_nil(t.beat_times_ms))
  defp reduce_opt({:beats_tracked, false}, q), do: where(q, [t], is_nil(t.beat_times_ms))

  defp reduce_opt({:playable, true}, q),
    do: where(q, [t], t.integrity_status not in ^@unplayable)

  defp reduce_opt({:playable, false}, q), do: where(q, [t], t.integrity_status in ^@unplayable)
  defp reduce_opt({:loudness, true}, q), do: where(q, [t], not is_nil(t.loudness_lufs))
  defp reduce_opt({:loudness, false}, q), do: where(q, [t], is_nil(t.loudness_lufs))

  defp reduce_opt({:loudness_attempted, true}, q),
    do: where(q, [t], not is_nil(t.loudness_attempted_at))

  defp reduce_opt({:loudness_attempted, false}, q),
    do: where(q, [t], is_nil(t.loudness_attempted_at))

  defp reduce_opt({:sc_attempted, true}, q),
    do: where(q, [t], not is_nil(t.sc_attempted_at))

  defp reduce_opt({:sc_attempted, false}, q),
    do: where(q, [t], is_nil(t.sc_attempted_at))

  defp reduce_opt({:order_by, order}, q), do: order_by(q, ^order)

  defp reduce_opt({opt, value}, _q),
    do: raise(Beatgrid.Query.FilterError, field: opt, value: value)
end
