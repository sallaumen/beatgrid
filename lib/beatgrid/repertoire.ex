defmodule Beatgrid.Repertoire do
  @moduledoc """
  Analytics over the library — the numbers behind the dashboard (counts,
  distributions and histograms) — plus persisted AI recommendations: CRUD over
  `Recommendation` rows, a `"recommendations"` PubSub topic, and the YouTube
  search URL for a suggestion. The analytics half stays read-only.
  """
  import Ecto.Query

  alias Beatgrid.Library.{GenreFolder, Track, Tracks}
  alias Beatgrid.Repertoire.{Recommendation, RecommendationQuery}
  alias Beatgrid.Repo

  @rec_topic "recommendations"

  @doc "Headline dashboard counts."
  @spec overview() :: %{
          total: non_neg_integer(),
          resolved: non_neg_integer(),
          unresolved: non_neg_integer(),
          truncated: non_neg_integer(),
          by_confidence: %{atom() => non_neg_integer()}
        }
  def overview do
    %{
      total: count(present()),
      resolved: count(where(present(), [t], not is_nil(t.soundcharts_song_id))),
      unresolved: count(where(present(), [t], is_nil(t.soundcharts_song_id))),
      truncated: count(where(present(), [t], fragment("? = ANY(quality_issues)", "truncated"))),
      by_confidence: by_confidence()
    }
  end

  @doc "Present-track counts per nonblank genre folder, including former catalog keys."
  @spec genre_distribution() :: %{String.t() => non_neg_integer()}
  def genre_distribution do
    present()
    |> where([t], not is_nil(t.genre_folder))
    |> group_by([t], t.genre_folder)
    |> select([t], {t.genre_folder, count(t.id)})
    |> Repo.all()
    |> Enum.reject(fn {key, _count} -> String.trim(key) == "" end)
    |> Map.new()
  end

  @doc """
  Per-folder census of present tracks, with the unfiled ones under `nil`: how
  many there are, how many are truncated or low-bitrate, and how many carry an
  ID3 genre other than the folder's name.
  """
  @spec folder_health() :: %{
          (String.t() | nil) => %{
            tracks: non_neg_integer(),
            truncated: non_neg_integer(),
            low_bitrate: non_neg_integer(),
            tag_mismatch: non_neg_integer()
          }
        }
  def folder_health do
    present()
    |> join(:left, [t], f in GenreFolder, on: f.key == t.genre_folder)
    |> group_by([t], t.genre_folder)
    |> select([t, f], {
      t.genre_folder,
      %{
        tracks: count(t.id),
        truncated: filter(count(t.id), fragment("? = ANY(?)", "truncated", t.quality_issues)),
        low_bitrate: filter(count(t.id), fragment("? = ANY(?)", "low_bitrate", t.quality_issues)),
        tag_mismatch:
          filter(
            count(t.id),
            not is_nil(f.id) and fragment("coalesce(?, '') <> ?", t.tag_genre, f.display_name)
          )
      }
    })
    |> Repo.all()
    |> Map.new()
  end

  # Unicode White_Space beyond ASCII. POSIX space alone varies with the
  # database locale; unnamed ID3 credits must never take a ranking slot.
  @named_artist "[^[:space:]\u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]"

  @doc "Top artists by present-track count."
  @spec top_artists(pos_integer()) :: [{String.t(), non_neg_integer()}]
  def top_artists(limit \\ 20) do
    present()
    |> where([t], fragment("? ~ ?", t.tag_artist, ^@named_artist))
    |> group_by([t], t.tag_artist)
    |> select([t], {t.tag_artist, count(t.id)})
    |> order_by([t], desc: count(t.id), asc: t.tag_artist)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc "Present-track counts by effective BPM (default bucket width 5)."
  @spec bpm_histogram(pos_integer()) :: %{integer() => non_neg_integer()}
  defdelegate bpm_histogram(bucket \\ 5), to: Tracks

  @doc "Filed present tracks by folder and effective BPM bucket (default width 5)."
  @spec tempo_map(pos_integer()) :: %{{String.t(), integer()} => pos_integer()}
  defdelegate tempo_map(bucket \\ 5), to: Tracks

  @doc "Present resolved-track counts bucketed by release decade."
  @spec decade_distribution() :: %{integer() => non_neg_integer()}
  def decade_distribution do
    present()
    |> join(:inner, [t], s in assoc(t, :soundcharts_song))
    |> where([t, s], not is_nil(s.release_date))
    |> select(
      [t, s],
      {selected_as(
         fragment("((extract(year from ?)::int / 10) * 10)::int", s.release_date),
         :decade
       ), count(t.id)}
    )
    |> group_by([t, s], selected_as(:decade))
    |> Repo.all()
    |> Map.new()
  end

  # --- persisted AI recommendations ---

  @doc "Lists recommendations (see `RecommendationQuery` for filter opts)."
  def list_recommendations(opts \\ []), do: RecommendationQuery.list_by(opts)

  @doc "Counts recommendations matching the given filter opts."
  def count_recommendations(opts \\ []), do: RecommendationQuery.count(opts)

  @doc "Fetches a recommendation by id, or nil."
  def get_recommendation(id), do: Repo.get(Recommendation, id)

  @doc "Persists a new recommendation."
  @spec create_recommendation(map()) :: {:ok, Recommendation.t()} | {:error, Ecto.Changeset.t()}
  def create_recommendation(attrs) do
    %Recommendation{} |> Recommendation.changeset(attrs) |> Repo.insert()
  end

  @doc "Sets a recommendation's status (`:new` / `:dismissed` / `:imported`)."
  @spec set_recommendation_status(Recommendation.t(), atom()) ::
          {:ok, Recommendation.t()} | {:error, Ecto.Changeset.t()}
  def set_recommendation_status(%Recommendation{} = rec, status) do
    rec |> Recommendation.changeset(%{status: status}) |> Repo.update()
  end

  @doc "Mark pending recommendations as imported when a confirmed download succeeds."
  @spec mark_recommendations_imported([Ecto.UUID.t()]) :: :ok
  def mark_recommendations_imported([]), do: :ok

  def mark_recommendations_imported(ids) do
    now = DateTime.utc_now(:second)

    Recommendation
    |> where([r], r.id in ^ids and r.status == :new)
    |> Repo.update_all(set: [status: :imported, updated_at: now])

    :ok
  end

  @doc "The YouTube search URL for a recommendation's query."
  @spec youtube_search_url(Recommendation.t()) :: String.t()
  def youtube_search_url(%Recommendation{youtube_query: q}),
    do: "https://www.youtube.com/results?search_query=" <> URI.encode_www_form(q || "")

  @doc "Subscribes the caller to the recommendations PubSub topic."
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @rec_topic)

  @doc "Broadcasts recommendation progress to subscribers (contract: `Beatgrid.Events`)."
  @spec broadcast_recommend(Beatgrid.Events.recommend_progress()) :: :ok
  def broadcast_recommend(payload),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @rec_topic, {:recommend_progress, payload})

  defp present, do: from(t in Track, where: t.status == :present)
  defp count(query), do: Repo.aggregate(query, :count, :id)

  defp by_confidence do
    present()
    |> where([t], not is_nil(t.sc_match_confidence))
    |> group_by([t], t.sc_match_confidence)
    |> select([t], {t.sc_match_confidence, count(t.id)})
    |> Repo.all()
    |> Map.new()
  end
end
