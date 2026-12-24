defmodule Beatgrid.Spotify.Playlist do
  @moduledoc "Read-only metadata and local matches for public Spotify tracks and playlists."
  alias Beatgrid.Imports.SpotifyMatches

  @typedoc """
  A playlist also says whether the preview may have stopped before its last track
  (`partial?`) and how many entries came without a title (`unread`).
  """
  @type tracks :: %{
          required(:title) => String.t(),
          required(:tracks) => [%{title: String.t(), artist: String.t()}],
          optional(:partial?) => boolean(),
          optional(:unread) => non_neg_integer()
        }
  @type catalog_ref :: String.t() | {:track, String.t()}
  @callback fetch(catalog_ref()) :: {:ok, tracks()} | {:error, Beatgrid.Error.t()}

  @adapter Application.compile_env!(:beatgrid, [__MODULE__, :adapter])

  @spec id(String.t()) :: {:ok, String.t()} | :invalid
  def id(input) do
    case source(input) do
      {:playlist, id} -> {:ok, id}
      _ -> :invalid
    end
  end

  @spec source(String.t()) :: {:track | :playlist, String.t()} | :invalid
  def source(input) do
    case URI.parse(input) do
      %URI{scheme: "https", host: "open.spotify.com", path: path} when is_binary(path) ->
        parse_path(path)

      %URI{scheme: "spotify", path: path} when is_binary(path) ->
        parse_path("/" <> String.replace(path, ":", "/"))

      _ ->
        :invalid
    end
  end

  defp parse_path(path) do
    case Regex.run(~r"\A/(?:intl-[a-zA-Z-]+/)?(track|playlist)/([A-Za-z0-9]{22})/?\z", path) do
      [_, "track", id] -> {:track, id}
      [_, "playlist", id] -> {:playlist, id}
      _ -> :invalid
    end
  end

  @spec preview(catalog_ref()) :: {:ok, map()} | {:error, Beatgrid.Error.t()}
  def preview(id) do
    with {:ok, catalog} <- @adapter.fetch(id) do
      matches = SpotifyMatches.find(catalog.tracks)

      tracks =
        Enum.map(catalog.tracks, fn track ->
          signature = SpotifyMatches.identity(track)

          files = Map.get(matches, signature, [])

          Map.merge(track, %{
            library_id: unique_match(files),
            library_match_count: length(files),
            library_review: Enum.any?(files, & &1.review?)
          })
        end)

      {:ok, %{catalog | tracks: tracks}}
    end
  end

  defp unique_match([%{review?: false} = file]), do: file.id
  defp unique_match(_ids), do: nil
end
