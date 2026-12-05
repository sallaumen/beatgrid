defmodule Beatgrid.Imports.SpotifySetPreview do
  @moduledoc "Reviews local recordings and YouTube alternatives for an entire Spotify playlist."
  alias Beatgrid.Error
  alias Beatgrid.Imports.PlaylistMatches
  alias Beatgrid.YouTube.{Link, Preview}

  @spec prepare([map()]) :: [map()]
  def prepare(tracks) do
    matches = PlaylistMatches.credits(tracks)

    tracks
    |> Enum.uniq_by(&{&1.artist, &1.title})
    |> Task.async_stream(&review(&1, matches), max_concurrency: 2, timeout: :infinity)
    |> Enum.map(fn {:ok, row} -> row end)
  end

  @spec select([map()], map()) :: {:ok, [map()]} | {:error, Error.t()}
  def select(rows, choices) when is_map(choices) do
    rows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, selected} ->
      case select_row(row, choices[Integer.to_string(index)]) do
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

  def select(_rows, _choices),
    do: {:error, Error.new(:invalid_selection, "Confira as versões escolhidas.")}

  defp select_row(%{local_options: options} = row, id) do
    if Enum.any?(options, &(&1.id == id)), do: %{row | library_id: id}
  end

  defp select_row(%{library_id: id} = row, _) when is_binary(id), do: row

  defp select_row(%{versions: [], title: title}, url) when is_binary(url) do
    case Link.parse(String.trim(url)) do
      {:video, id} = video -> %{id: id, url: Link.url(video), title: title}
      _ -> nil
    end
  end

  defp select_row(row, id), do: Enum.find(row.versions, &(&1.id == id))

  defp review(track, matches) do
    case Map.get(matches, PlaylistMatches.signature(track), []) do
      [] ->
        search(track)

      [file] ->
        Map.merge(track, %{library_id: file.id, versions: []})

      [first | _] = options ->
        Map.merge(track, %{library_id: first.id, versions: [], local_options: options})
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
