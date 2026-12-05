defmodule Beatgrid.Imports.PlaylistMatches do
  @moduledoc "Finds playable files for a playlist by video ID, then by artist and title."
  alias Beatgrid.Library
  alias Beatgrid.Library.{Normalize, Tracks}
  alias Beatgrid.YouTube.TitleParser

  @spec videos([map()]) :: %{String.t() => Ecto.UUID.t()}
  def videos([]), do: %{}

  def videos(rows) do
    exact = by_video(Enum.map(rows, & &1.id))
    missing = Enum.reject(rows, &Map.has_key?(exact, &1.id))
    credits = Enum.map(missing, &TitleParser.parse(&1.title))
    by_credit = credits(credits)

    Enum.zip(missing, credits)
    |> Enum.reduce(exact, fn {row, credit}, acc ->
      case Map.get(by_credit, signature(credit), []) do
        [id | _] -> Map.put(acc, row.id, id)
        [] -> acc
      end
    end)
  end

  @spec by_video([String.t()]) :: %{String.t() => Ecto.UUID.t()}
  def by_video([]), do: %{}

  def by_video(ids) do
    ids
    |> Tracks.present_youtube_files()
    |> Enum.reduce(%{}, fn {video, file}, found ->
      if playable?(file), do: Map.put_new(found, video, file.id), else: found
    end)
  end

  @spec credits([map()]) :: %{tuple() => [Ecto.UUID.t()]}
  def credits(rows) do
    rows
    |> Enum.map(&Normalize.normalize(&1.title))
    |> Enum.uniq()
    |> Tracks.present_title_matches()
    |> Enum.filter(
      &(&1.norm_artist not in [nil, ""] and &1.norm_title not in [nil, ""] and playable?(&1))
    )
    |> Enum.group_by(&{&1.norm_artist, &1.norm_title}, & &1.id)
  end

  @spec signature(map()) :: {String.t(), String.t()}
  def signature(%{artist: artist, title: title}),
    do: {Normalize.normalize(artist), Normalize.normalize(title)}

  defp playable?(track), do: File.regular?(Path.join(Library.library_root(), track.rel_path))
end
