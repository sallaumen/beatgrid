defmodule Beatgrid.Soundcharts do
  @moduledoc """
  Enriches tracks with Soundcharts metadata (BPM, key/Camelot, energy…).

  The free tier is a scarce ~1,000 requests, so every call goes through a budget
  guard and is logged to `api_calls`; every fetched song is cached in
  `soundcharts_songs` and never re-fetched. Resolution is idempotent: a track
  already linked to a song makes no API calls.
  """
  alias Beatgrid.Library.{Normalize, Track, Tracks}
  alias Beatgrid.Repo
  alias Beatgrid.Soundcharts.{Accounts, ApiCall, Camelot, Http, Response, Song, SongQuery}

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Soundcharts.Client, :adapter],
             Beatgrid.Soundcharts.Http
           )

  # A file shorter than this fraction of the cloud duration is a truncated download.
  @truncation_ratio 0.8

  # A medley/compilation title — never trustworthy enough to auto-rename a single file.
  @medley ~r{/|pout-?pourri|medley}iu

  @doc """
  Current request budget, aggregated across all configured accounts. Per-account
  `remaining` is the floor of our own successful-call count against the cap and the
  latest `x-quota-remaining` header — whichever is more conservative — and the
  `:accounts` key breaks it down per account. See `Beatgrid.Soundcharts.Accounts`.
  """
  @spec budget() :: %{
          cap: integer(),
          used: non_neg_integer(),
          header_remaining: integer() | nil,
          remaining: integer(),
          accounts: [map()]
        }
  defdelegate budget, to: Accounts

  @doc "Number of cached songs."
  @spec song_count() :: non_neg_integer()
  def song_count, do: SongQuery.count()

  @doc """
  Re-derives enrichment columns, match confidence and quality flags for every
  already-resolved track from cached data (`raw` + the linked song). Spends no
  quota — used to backfill after the schema/parser grows.
  """
  @spec backfill() :: %{songs: non_neg_integer(), tracks: non_neg_integer()}
  def backfill do
    Tracks.resolved_with_song()
    |> Enum.reduce(%{songs: 0, tracks: 0}, fn track, acc ->
      {:ok, song} = backfill_song(track.soundcharts_song)
      {:ok, {_item, confidence}} = pick_match([song_as_item(song)], track)

      {:ok, _track} =
        Tracks.update(track, %{
          sc_match_confidence: guard_confidence(confidence, song.name),
          quality_issues: quality_issues(track, song)
        })

      %{acc | songs: acc.songs + 1, tracks: acc.tracks + 1}
    end)
  end

  defp backfill_song(song), do: store_song(song, Http.attrs_from_object(song.raw))

  defp song_as_item(song),
    do: %{uuid: song.sc_uuid, name: song.name, credit_name: song.credit_name}

  @doc """
  Searches for a track, matches it by artist, and links it to the cached song.
  Fetches metadata on the first match for a UUID, subject to the budget floor.
  """
  @spec resolve_track(Track.t()) ::
          {:ok, Song.t()} | {:ok, :already_linked} | {:error, atom()}
  def resolve_track(%Track{soundcharts_song_id: id}) when not is_nil(id),
    do: {:ok, :already_linked}

  def resolve_track(%Track{} = track), do: match_and_link(track)

  defp match_and_link(track) do
    with :ok <- check_budget(),
         {:ok, items} <- search(track),
         {:ok, {match, confidence}} <- pick_match(items, track),
         {:ok, song} <- resolve_song(match.uuid),
         {:ok, _track} <-
           Tracks.update(track, %{
             soundcharts_song_id: song.id,
             sc_match_confidence: guard_confidence(confidence, song.name),
             quality_issues: quality_issues(track, song)
           }) do
      {:ok, song}
    end
  end

  @doc """
  Searches again for a track whose current match is suspect and links it to the new one.

  Only an answer changes the track: a definitive no-match unlinks the suspect song and
  counts as an attempt, so the batch flow does not pay for the same search again. Without
  quota or without a reply, the current match stays.
  """
  @spec re_resolve(Track.t()) :: {:ok, Song.t()} | {:error, term()}
  def re_resolve(%Track{} = track) do
    with {:error, :no_match} <- match_and_link(track),
         {:ok, _unlinked} <-
           Tracks.update(track, %{
             soundcharts_song_id: nil,
             sc_match_confidence: nil,
             quality_issues: (track.quality_issues || []) -- [:truncated],
             sc_attempted_at: DateTime.truncate(DateTime.utc_now(), :second)
           }) do
      {:error, :no_match}
    end
  end

  @doc """
  Resolves up to `limit` unresolved tracks, stopping early if the budget floor
  is reached. Returns a summary map.
  """
  @spec resolve_unresolved(pos_integer()) :: %{
          resolved: non_neg_integer(),
          no_match: non_neg_integer(),
          errors: non_neg_integer(),
          stopped: boolean()
        }
  def resolve_unresolved(limit \\ 50) do
    [status: :present, resolved: false]
    |> Tracks.list_by()
    |> Enum.take(limit)
    |> Enum.reduce_while(%{resolved: 0, no_match: 0, errors: 0, stopped: false}, fn track, acc ->
      case resolve_track(track) do
        {:ok, _} -> {:cont, Map.update!(acc, :resolved, &(&1 + 1))}
        {:error, :budget_exhausted} -> {:halt, %{acc | stopped: true}}
        {:error, :no_match} -> {:cont, Map.update!(acc, :no_match, &(&1 + 1))}
        {:error, _other} -> {:cont, Map.update!(acc, :errors, &(&1 + 1))}
      end
    end)
  end

  # --- internals ---

  # OK while some account still has quota above the floor; failover happens inside
  # `Accounts.active/0`, which the adapter also uses to pick the calling credentials.
  defp check_budget do
    if Accounts.active(), do: :ok, else: {:error, :budget_exhausted}
  end

  defp search(track) do
    term = search_term(track)
    call("song/search", %{term: term}, fn -> @adapter.search_song(term) end)
  end

  defp resolve_song(uuid) do
    case uuid && SongQuery.get_by_sc_uuid(uuid) do
      %Song{fetched_at: %DateTime{}} = song ->
        {:ok, song}

      _missing_or_unfetched ->
        with :ok <- check_budget(),
             {:ok, attrs} <- fetch_song(uuid) do
          cache_song(attrs)
        end
    end
  end

  defp fetch_song(uuid) do
    with {:ok, attrs} <- call("song/get", %{uuid: uuid}, fn -> @adapter.get_song(uuid) end) do
      {:ok, Map.put(attrs, :camelot, Camelot.from_key(attrs[:music_key], attrs[:music_mode]))}
    end
  end

  defp call(endpoint, params, fun) do
    # The account is resolved here for logging; the adapter resolves the same one
    # for credentials (the queue is serial, so the ledger can't shift between).
    account = Accounts.active() || %{id: "1"}
    occurred_at = DateTime.truncate(DateTime.utc_now(), :second)

    case fun.() do
      {:ok, %Response{} = r} ->
        log_call(
          endpoint,
          params,
          r.account || account.id,
          r.status,
          r.quota_remaining,
          true,
          nil,
          occurred_at
        )

        {:ok, r.data}

      {:error, reason} ->
        log_call(
          endpoint,
          params,
          account.id,
          nil,
          nil,
          false,
          %{reason: inspect(reason)},
          occurred_at
        )

        {:error, reason}
    end
  end

  defp log_call(endpoint, params, account, status, quota, success?, error, occurred_at) do
    %ApiCall{}
    |> ApiCall.changeset(%{
      provider: "soundcharts",
      account: account,
      endpoint: endpoint,
      method: "GET",
      request_params: params,
      http_status: status,
      quota_remaining: quota,
      success: success?,
      error: error,
      occurred_at: occurred_at
    })
    |> Repo.insert!()
  end

  defp pick_match([], _track), do: {:error, :no_match}

  defp pick_match(items, track) do
    artist_known? = track.norm_artist not in [nil, ""]
    title_known? = track.norm_title not in [nil, ""]

    scored =
      Enum.map(items, fn item ->
        artist? = artist_known? and Normalize.normalize(item.credit_name) == track.norm_artist
        title? = title_known? and Normalize.normalize(item.name) == track.norm_title
        {item, artist?, title?}
      end)

    {:ok, best_match(scored, artist_known?, hd(items))}
  end

  # Prefer artist+title (high), then artist-only (medium), then — only when the
  # file has no artist tag — title-only (medium). Else the top hit, low confidence.
  defp best_match(scored, artist_known?, fallback) do
    high = Enum.find(scored, fn {_item, artist?, title?} -> artist? and title? end)
    artist = Enum.find(scored, fn {_item, artist?, _title?} -> artist? end)
    title = Enum.find(scored, fn {_item, _artist?, title?} -> title? end)

    cond do
      high -> {elem(high, 0), :high}
      artist -> {elem(artist, 0), :medium}
      title && not artist_known? -> {elem(title, 0), :medium}
      true -> {fallback, :low}
    end
  end

  # A medley name can match artist+title (→ high) yet must never auto-rename a
  # single-track file, so cap its confidence at :medium.
  defp guard_confidence(:high, name) when is_binary(name) do
    if Regex.match?(@medley, name), do: :medium, else: :high
  end

  defp guard_confidence(confidence, _name), do: confidence

  # `:truncated` only ever comes from a match, so each new match decides it again.
  defp quality_issues(track, song) do
    issues = (track.quality_issues || []) -- [:truncated]
    if truncated?(track, song), do: [:truncated | issues], else: issues
  end

  defp truncated?(%{duration_ms: ms}, %{duration_seconds: secs})
       when is_integer(ms) and is_integer(secs) and secs > 0,
       do: ms / 1000 < secs * @truncation_ratio

  defp truncated?(_track, _song), do: false

  defp cache_song(attrs) do
    attrs = Map.put(attrs, :fetched_at, DateTime.truncate(DateTime.utc_now(), :second))

    store_song(SongQuery.get_by_sc_uuid(attrs.sc_uuid) || %Song{}, attrs)
  end

  # `raw` is the paid answer and the columns only mirror it. When PostgreSQL refuses a
  # text longer than its column, the mirror is cut and the answer is still kept.
  defp store_song(song, attrs) do
    song |> Song.changeset(attrs) |> Repo.insert_or_update()
  rescue
    Postgrex.Error ->
      clipped = Map.new(attrs, fn {key, value} -> {key, clip(value)} end)
      song |> Song.changeset(clipped) |> Repo.insert_or_update()
  end

  # PostgreSQL counts codepoints in varchar columns.
  defp clip(text) when is_binary(text),
    do: text |> String.codepoints() |> Enum.take(255) |> Enum.join()

  defp clip(other), do: other

  # Search by "artist title" when an artist tag is present — title-only search
  # mismatches on common/short titles and on artist-name collisions.
  defp search_term(%Track{tag_artist: artist, tag_title: title})
       when is_binary(artist) and artist != "" and is_binary(title) and title != "",
       do: "#{artist} #{title}"

  defp search_term(%Track{tag_title: title}) when is_binary(title) and title != "", do: title
  defp search_term(%Track{filename: filename}), do: Path.rootname(filename)
end
