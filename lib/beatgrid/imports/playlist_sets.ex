defmodule Beatgrid.Imports.PlaylistSets do
  @moduledoc "Creates a regular set from a reviewed playlist and seats missing recordings as downloads finish."
  alias Beatgrid.{Error, Jobs, Library, Repo, Sets}
  alias Beatgrid.Imports.{PlaylistImport, PlaylistImportQuery, PlaylistMatches, SpotifyMatches}
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Sets.RecSetQuery
  alias Beatgrid.YouTube.{Link, Preview}

  defdelegate for_source(url), to: PlaylistImportQuery
  defdelegate linked_sources(urls), to: PlaylistImportQuery
  defdelegate receipt(set_id), to: PlaylistImportQuery
  defdelegate get(set_id), to: PlaylistImportQuery

  @spec import(String.t(), String.t(), [map()]) :: {:ok, Sets.RecSet.t()} | {:error, term()}
  def import(url, name, [_ | _] = entries) do
    result =
      Repo.transact(fn ->
        PlaylistImportQuery.lock_source(url)

        case for_source(url) do
          nil -> create(url, name, entries)
          set -> {:ok, {:existing, set}}
        end
      end)

    case result do
      {:ok, {:created, set}} -> Sets.announce_created(set)
      {:ok, {:existing, set}} -> {:ok, set}
      error -> error
    end
  end

  def import(_, _, []), do: {:error, Error.new(:empty_playlist, "A playlist está vazia.")}

  defp create(url, name, entries) do
    videos = for %{id: _} = video <- entries, do: video
    Jobs.lock_download_urls(Enum.map(videos, & &1.url))

    matches =
      case Link.parse(url) do
        {:playlist, _} -> PlaylistMatches.videos(videos)
        _ -> SpotifyMatches.videos(videos)
      end

    rows =
      entries
      |> Enum.map(&slot(&1, matches))
      |> Enum.uniq()

    local_ids = for %{"track_id" => id} <- rows, do: id
    files = Tracks.list_by(ids: local_ids, status: :present) |> Map.new(&{&1.id, &1})
    tracks = Enum.map(local_ids, &files[&1])

    if Enum.all?(tracks, &PlaylistMatches.audio_present?/1) do
      with {:ok, set} <- Sets.insert_with_tracks_quiet(name, tracks),
           {:ok, _} <-
             Repo.insert(%PlaylistImport{
               set_id: set.id,
               source_url: url,
               manifest: %{"rows" => rows}
             }),
           {:ok, _} <- enqueue_missing(videos, matches, set, url) do
        {:ok, {:created, set}}
      end
    else
      {:error, Error.new(:missing_audio, "Uma faixa local mudou. Confira a playlist novamente.")}
    end
  end

  defp slot(%{library_id: id}, _) when is_binary(id), do: %{"track_id" => id}

  defp slot(%{id: video}, matches) do
    case matches[video] do
      nil -> %{"video_id" => video}
      id -> %{"track_id" => id}
    end
  end

  defp enqueue_missing(videos, matches, set, url) do
    youtube? = match?({:playlist, _}, Link.parse(url))

    rows =
      for {video, index} <- Enum.with_index(videos, 1), not Map.has_key?(matches, video.id) do
        Map.merge(video, %{
          playlist_url: if(youtube?, do: url),
          playlist_title: if(youtube?, do: set.name),
          playlist_index: if(youtube?, do: video[:playlist_index] || index)
        })
      end

    Preview.enqueue_rows(Enum.uniq_by(rows, & &1.id), set.id, true, nil)
  end

  @doc "Completes every set awaiting the ingested video. Safe when downloads finish out of order or are retried."
  @spec complete(String.t(), Library.Track.t()) :: :ok | {:error, term()}
  def complete(url, track) do
    case Link.parse(url) do
      {:video, video} ->
        finish_video(video, track)

      _ ->
        :ok
    end
  end

  defp finish_video(video, track) do
    with {:ok, ids} <- Repo.transact(fn -> complete_waiters(video, track) end) do
      Enum.each(ids, &Sets.broadcast_set_changed/1)
    end
  end

  defp complete_waiters(video, track) do
    Jobs.lock_download_urls([Link.url({:video, video})])
    ids = PlaylistImportQuery.waiting(video)

    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, changed} ->
      case complete_set(RecSetQuery.lock(id), video, track) do
        {:ok, _} -> {:cont, {:ok, [id | changed]}}
        error -> {:halt, error}
      end
    end)
  end

  defp complete_set(nil, _, _), do: {:ok, :deleted}

  defp complete_set(set, video, track) do
    record = get(set.id)
    rows = record.manifest["rows"]
    {earlier, rest} = Enum.split_while(rows, &(&1["video_id"] != video))

    case rest do
      [] ->
        {:ok, :already_completed}

      [_ | later] ->
        previous = for %{"track_id" => id} <- earlier, do: id
        resolved = Enum.uniq(earlier ++ [%{"track_id" => track.id} | later])

        with {:ok, _} <- Sets.insert_playlist_member(set, track, previous) do
          record |> Ecto.Changeset.change(manifest: %{"rows" => resolved}) |> Repo.update()
        end
    end
  end
end
