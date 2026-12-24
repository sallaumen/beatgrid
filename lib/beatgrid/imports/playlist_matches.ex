defmodule Beatgrid.Imports.PlaylistMatches do
  @moduledoc "Finds playable files for a playlist by video ID, then by artist and title."
  alias Beatgrid.Imports.SpotifyMatches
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
      # The credit drops "Ao vivo" and other version marks the video title carries.
      with [file | _] <- Map.get(by_credit, signature(credit), []),
           true <- SpotifyMatches.same_version?(row.title, credit.title) do
        Map.put(acc, row.id, file.id)
      else
        _another_recording -> acc
      end
    end)
  end

  @spec by_video([String.t()]) :: %{String.t() => Ecto.UUID.t()}
  def by_video([]), do: %{}

  def by_video(ids) do
    ids
    |> Tracks.present_youtube_files()
    |> Enum.reduce(%{}, fn {video, file}, found ->
      if audio_present?(file), do: Map.put_new(found, video, file.id), else: found
    end)
  end

  @spec credits([map()]) :: %{tuple() => [map()]}
  def credits(rows) do
    rows
    |> Enum.map(&Normalize.normalize(&1.title))
    |> Enum.uniq()
    |> Tracks.present_title_matches()
    |> Enum.filter(
      &(&1.norm_artist not in [nil, ""] and &1.norm_title not in [nil, ""] and audio_present?(&1))
    )
    |> Enum.group_by(&{&1.norm_artist, &1.norm_title})
  end

  @spec signature(map()) :: {String.t(), String.t()}
  def signature(%{artist: artist, title: title}),
    do: {Normalize.normalize(artist), Normalize.normalize(title)}

  @doc "A reusable library track must still point to a nonempty regular audio file."
  @spec audio_present?(map() | nil) :: boolean()
  def audio_present?(nil), do: false

  def audio_present?(%{integrity_status: status}) when status in [:missing_file, :corrupt],
    do: false

  def audio_present?(track) do
    match?(
      {:ok, %{type: :regular, size: size}} when size > 0,
      File.stat(Path.join(Library.library_root(), track.rel_path))
    )
  end
end
