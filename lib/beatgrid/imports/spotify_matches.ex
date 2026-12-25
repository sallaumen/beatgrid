defmodule Beatgrid.Imports.SpotifyMatches do
  @moduledoc """
  Resolve Spotify credits against playable local files before any video search.
  Exact credits win over displaced video credits. Partial artist lists are
  suggestions only and never automatically choose a recording.
  """
  alias Beatgrid.Imports.PlaylistMatches
  alias Beatgrid.Library.{Normalize, Tracks, Version}
  alias Beatgrid.YouTube.TitleParser

  @separator ~r/\s+[-–—|]\s+/u
  @artists ~r/\s*[,;\/&]\s*|\s+(?:feat\.?|ft\.?|featuring|part\.?|com participação de)\s+/iu
  @guest ~r/\s*[(\[]\s*(?:feat\.?|ft\.?|featuring|part\.?)\s+([^\]\)]+)[\]\)]\s*$/iu
  @noise ~r/\s*[(\[]\s*(?:official (?:video|audio|music video)|(?:vídeo|video|clipe|áudio|audio) oficial|lyrics?|letra|hd|4k)\s*[\]\)]\s*$/iu

  @doc "Keep exact video IDs and accept only unambiguous, version-preserving title matches."
  @spec videos([map()]) :: %{String.t() => Ecto.UUID.t()}
  def videos(rows) do
    exact = PlaylistMatches.by_video(Enum.map(rows, & &1.id))
    explicit = for %{id: id, explicit_link?: true} <- rows, into: MapSet.new(), do: id

    parsed =
      for row <- rows,
          not Map.has_key?(exact, row.id),
          not MapSet.member?(explicit, row.id),
          credit = TitleParser.parse(row.title),
          is_binary(credit.artist),
          same_version?(row.title, credit.title),
          do: {row.id, credit}

    files = find(Enum.map(parsed, &elem(&1, 1)))

    for {id, credit} <- parsed,
        [%{review?: false} = file] <- [files[identity(credit)]],
        into: exact,
        do: {id, file.id}
  end

  @spec same_version?(String.t(), String.t()) :: boolean()
  def same_version?(a, b), do: version(a) == version(b)

  @spec identity(map()) :: map()
  def identity(row) do
    song = credits(row.artist, row.title)

    if song.names == [] or song.title == "",
      do: Map.put(song, :original, {row.artist, row.title}),
      else: song
  end

  @spec find([map()]) :: %{map() => [map()]}
  def find([]), do: %{}

  def find(rows) do
    songs = rows |> Enum.map(&identity/1) |> Enum.uniq()
    titles = songs |> Enum.map(& &1.title) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    index =
      titles
      |> Tracks.playlist_candidates()
      |> Enum.flat_map(&descriptions/1)
      |> Enum.group_by(& &1.title)

    Map.new(songs, fn song ->
      {song, best_files(song, Map.get(index, song.title, []))}
    end)
  end

  defp best_files(song, candidates) do
    candidates
    |> Enum.map(&{rank(song, &1), &1.file})
    |> Enum.reject(&(elem(&1, 0) == :none))
    |> Enum.sort_by(fn {rank, file} -> {rank, file.rel_path} end)
    |> Enum.uniq_by(fn {_, file} -> file.id end)
    |> Enum.filter(fn {_, file} -> PlaylistMatches.audio_present?(file) end)
    |> best_tier()
  end

  defp best_tier([]), do: []

  defp best_tier([{rank, _} | _] = ranked) do
    for {^rank, file} <- ranked, do: Map.put(file, :review?, rank == 2)
  end

  defp rank(song, candidate) do
    cond do
      song.names == [] or candidate.names == [] or song.version != candidate.version -> :none
      song.names == candidate.names -> candidate.tier
      subset?(song.names, candidate.names) -> 2
      true -> :none
    end
  end

  defp subset?(a, b) do
    {short, long} = if length(a) < length(b), do: {a, b}, else: {b, a}
    short -- long == [] and Enum.any?(short, &(byte_size(&1) >= 4))
  end

  defp descriptions(file) do
    artist = file.tag_artist || file.norm_artist || ""
    title = file.tag_title || file.norm_title || ""
    direct = credits(artist, title)
    main = Map.merge(direct, %{file: file, tier: 0})

    if file.source_playlist == "youtube" do
      marker = version(file.youtube_title)

      [main | video_credits(artist, title, file)]
      |> Enum.filter(&(is_nil(marker) or &1.version == marker))
    else
      [main]
    end
  end

  # Only complete delimited segments qualify. Do not reduce a medley to
  # its first song or strip live, remix or remaster qualifiers.
  defp video_credits(artist, title, file) do
    parts = String.split(title, @separator)

    pairs =
      case parts do
        [song, names] -> [{song, names}, {names, song}]
        [_] -> [{artist, title}]
        _ -> []
      end

    for {song, names} <- pairs, is_nil(version(names)) do
      names =
        if String.contains?(names, "@"),
          do: String.replace(names, ~r/\s*\([^()]*\)\s*$/u, ""),
          else: names

      names = String.replace(names, ~r/\s+e\s+(?=@)/iu, ", ")
      Map.merge(credits(names, song), %{file: file, tier: 1})
    end
  end

  defp credits(artist, title) do
    title = String.replace(title || "", @noise, "")

    {artists, title} =
      case Regex.run(@guest, title) do
        [_, guest] -> {Enum.join([artist, guest], ","), String.replace(title, @guest, "")}
        _ -> {artist || "", title}
      end

    names =
      artists
      |> String.split(@artists)
      |> Enum.map(&name/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.sort()

    %{title: Normalize.normalize(title), names: names, version: version(title)}
  end

  defp version(title) do
    if Regex.match?(~r/\bcover\b/iu, title || ""), do: "cover", else: Version.label(title)
  end

  defp name("@" <> handle),
    do: handle |> String.replace(~r/[._-]?(?:oficial|official)$/iu, "") |> name()

  defp name(text), do: Normalize.normalize(text)
end
