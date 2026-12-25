defmodule Beatgrid.Imports.SpotifySetPreview do
  @moduledoc "Reviews local recordings and YouTube alternatives for an entire Spotify playlist."
  alias Beatgrid.Error
  alias Beatgrid.Imports.SpotifyMatches
  alias Beatgrid.YouTube.{Link, Preview}

  @spec prepare([map()]) :: [map()]
  def prepare(tracks) do
    matches = SpotifyMatches.find(tracks)

    tracks
    |> Enum.uniq_by(&SpotifyMatches.identity/1)
    |> Task.async_stream(&review(&1, matches), max_concurrency: 2, timeout: :infinity)
    |> Enum.map(fn {:ok, row} -> row end)
  end

  @spec select([map()], map(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def select(rows, choices, links \\ %{})

  def select(rows, choices, links) when is_map(choices) and is_map(links) do
    latest = rows |> Enum.filter(&is_nil(&1.library_id)) |> SpotifyMatches.find()

    rows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, selected} ->
      key = Integer.to_string(index)
      entry = choose(row, choices[key], links[key])

      case recheck(row, entry, latest) do
        :changed ->
          {:halt,
           {:error,
            Error.new(:library_changed, "A biblioteca mudou. Confira a playlist novamente.")}}

        nil ->
          {:halt, {:error, Error.new(:missing_version, "Confira a versão de “#{row.title}”.")}}

        entry ->
          {:cont, {:ok, [entry | selected]}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  def select(_rows, _choices, _links),
    do: {:error, Error.new(:invalid_selection, "Confira as versões escolhidas.")}

  defp choose(row, choice, link) when link in [nil, ""], do: select_row(row, choice)

  defp choose(%{library_review: true, local_options: _} = row, choice, link)
       when choice in [nil, ""] and is_binary(link), do: from_link(link, row.title)

  defp choose(%{library_id: nil, versions: [_ | _]} = row, "link", link)
       when is_binary(link), do: from_link(link, row.title)

  defp choose(_, _, _), do: nil

  # A pasted link carries the Spotify title as a label. Only the exact
  # video can stand in for it, checked by SpotifyMatches.videos/1 at import.
  defp recheck(_, %{explicit_link?: true} = video, _), do: video

  # Provider titles can omit the credits. Check the original Spotify row
  # again after validating the submitted choice.
  defp recheck(%{library_id: nil} = row, %{id: _} = video, latest) do
    case Map.get(latest, SpotifyMatches.identity(row), []) do
      [] ->
        video

      [%{review?: false} = file] ->
        if SpotifyMatches.same_version?(video.title, row.title),
          do: %{row | library_id: file.id, versions: []},
          else: video

      _ ->
        :changed
    end
  end

  defp recheck(_, entry, _), do: entry

  defp select_row(%{local_options: options} = row, id) do
    if Enum.any?(options, &(&1.id == id)), do: %{row | library_id: id}
  end

  defp select_row(%{library_id: id} = row, _) when is_binary(id), do: row

  defp select_row(%{versions: [], title: title}, url) when is_binary(url),
    do: from_link(url, title)

  defp select_row(row, id), do: Enum.find(row.versions, &(&1.id == id))

  defp from_link(url, title) do
    case Link.parse(String.trim(url)) do
      {:video, id} = video -> %{id: id, url: Link.url(video), title: title, explicit_link?: true}
      _ -> nil
    end
  end

  defp review(track, matches) do
    # A partial match in the earlier catalogue may have gone away.
    track = Map.delete(track, :library_review)

    case Map.get(matches, SpotifyMatches.identity(track), []) do
      [] ->
        search(track)

      [%{review?: false} = file] ->
        Map.merge(track, %{library_id: file.id, local_path: file.rel_path, versions: []})

      [first | _] = options ->
        Map.merge(track, %{
          library_id: first.id,
          versions: [],
          local_options: options,
          library_review: first.review?
        })
    end
  end

  defp search(track) do
    versions =
      case Preview.search(track.artist <> " " <> track.title) do
        {:ok, versions} -> versions
        {:error, _} -> []
      end

    Map.merge(track, %{library_id: nil, versions: versions})
  end
end
