defmodule Beatgrid.Spotify.Embed do
  @moduledoc "Reads track credits and visible playlist entries from Spotify’s public embed."
  @behaviour Beatgrid.Spotify.Playlist
  alias Beatgrid.Error

  @impl true
  def fetch(reference, options \\ []) do
    {kind, id} =
      case reference do
        {:track, id} -> {:track, id}
        id when is_binary(id) -> {:playlist, id}
      end

    options = Keyword.merge([retry: false, receive_timeout: 10_000], options)
    url = "https://open.spotify.com/embed/#{kind}/" <> URI.encode_www_form(id)

    with {:ok, %{status: 200, body: html}} when is_binary(html) <- Req.get(url, options),
         [_, json] <- Regex.run(~r{<script\b[^>]*\bid="__NEXT_DATA__"[^>]*>(.*?)</script>}s, html),
         {:ok, state} <- Jason.decode(json),
         {:ok, catalog} <- catalog(kind, get_in(state, ~w(props pageProps state data entity))) do
      {:ok, catalog}
    else
      _ -> {:error, Error.new(:spotify_unavailable, unavailable_message(kind))}
    end
  end

  defp catalog(:playlist, %{"title" => title, "trackList" => entries}) when is_list(entries) do
    tracks =
      for %{"title" => title, "subtitle" => artist} <- entries,
          is_binary(title) and is_binary(artist),
          do: %{title: title, artist: artist}

    {:ok, %{title: title, tracks: tracks}}
  end

  defp catalog(:track, %{"type" => "track", "title" => title, "artists" => artists})
       when is_binary(title) and title != "" and is_list(artists) do
    names = for %{"name" => name} <- artists, is_binary(name) and name != "", do: name

    case names do
      [] -> :unavailable
      _ -> {:ok, %{title: title, tracks: [%{title: title, artist: Enum.join(names, ", ")}]}}
    end
  end

  defp catalog(_, _), do: :unavailable

  defp unavailable_message(:track),
    do: "Não foi possível ler a faixa no Spotify. Confira o link e tente novamente."

  defp unavailable_message(:playlist),
    do: "Não foi possível ler a playlist. Confira se ela está pública e tente novamente."
end
