defmodule Beatgrid.Dedup.ImportMatch do
  @moduledoc """
  Review-only matches between a song title and a credit-heavy video import.
  Only tracks left over from the stricter passes participate. This is metadata
  and beat alignment, never proof that the recordings are interchangeable.
  """
  alias Beatgrid.Library.{MusicalOpening, Normalize, Track, Version}

  @window 6_000
  @spec groups([Track.t()]) :: [{String.t(), [Track.t()]}]
  def groups(tracks) do
    candidates =
      tracks
      |> Enum.filter(&(is_integer(&1.duration_ms) and &1.duration_ms > 0))
      |> Enum.map(&describe/1)
      |> Enum.sort_by(&{&1.track.duration_ms, &1.track.id})

    collect(candidates, [])
  end

  # Require pairwise agreement, never join distant recordings via an intermediate one.
  defp collect([], groups), do: Enum.reverse(groups)

  defp collect([head | rest], groups) do
    {near, far} =
      Enum.split_while(rest, &(&1.track.duration_ms <= head.track.duration_ms + @window))

    {cluster, unused} = Enum.reduce(near, {[head], []}, &place/2)

    case cluster do
      [_] ->
        collect(rest, groups)

      _ ->
        members = Enum.map(cluster, & &1.track)

        signature =
          "import/" <>
            (members
             |> Enum.map(& &1.id)
             |> Enum.sort()
             |> Enum.join("/")
             |> then(&:crypto.hash(:sha256, &1))
             |> Base.encode16(case: :lower))

        collect(Enum.reverse(unused, far), [{signature, members} | groups])
    end
  end

  defp place(item, {cluster, unused}) do
    if Enum.all?(cluster, &match_pair?(item, &1)),
      do: {[item | cluster], unused},
      else: {cluster, [item | unused]}
  end

  defp describe(track) do
    title = track.tag_title || track.norm_title || ""
    artist = track.tag_artist || track.norm_artist || ""
    segments = String.split(title, ~r/\s+[-–—|]\s+/u)
    names = [artist | segments] |> Enum.map(&base/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    %{
      track: track,
      video: MusicalOpening.youtube?(track),
      title: base(title),
      artist: artist |> String.split(~r/[,\/;&]/u) |> hd() |> Normalize.normalize(),
      names: names,
      credits: Normalize.normalize(artist <> " " <> title),
      version: Version.label(title) || Version.label(artist)
    }
  end

  defp base(name) do
    name |> String.replace(~r/\s*[(\[][^)\]]*[)\]]/u, " ") |> Normalize.normalize()
  end

  defp match_pair?(a, b) do
    a.version == b.version and (a.video or b.video) and
      (matches_title?(a, b) or matches_title?(b, a))
  end

  defp matches_title?(song, video) do
    video.video and byte_size(song.title) >= 5 and
      (credit_match?(song, video) or timed_match?(song, video))
  end

  # A complete title segment plus the primary artist in the credits.
  defp credit_match?(song, video) do
    song.title in video.names and byte_size(song.artist) >= 5 and
      song.title != song.artist and
      String.contains?(" " <> video.credits <> " ", " " <> song.artist <> " ") and
      compatible_timing?(song.track, video.track)
  end

  defp compatible_timing?(a, b) do
    if is_number(a.bpm_detected) and is_number(b.bpm_detected),
      do: same_tempo?(a, b),
      else: abs(a.duration_ms - b.duration_ms) <= 3000
  end

  defp timed_match?(song, video) do
    same_tempo?(song.track, video.track) and
      Enum.any?(video.names, &close_name?(song.title, &1)) and
      aligned?(song.track.beat_times_ms || [], video.track.beat_times_ms || [])
  end

  defp close_name?(a, b) do
    a == b or
      (byte_size(a) >= 10 and abs(byte_size(a) - byte_size(b)) <= 2 and
         String.jaro_distance(a, b) >= 0.94)
  end

  defp same_tempo?(%{bpm_detected: a}, %{bpm_detected: b}),
    do: is_number(a) and is_number(b) and a > 0 and b > 0 and abs(a - b) < 0.5

  # Compare tracked beats, allowing a fixed offset and a few untracked pickups.
  defp aligned?(a, b) do
    n = min(length(a), length(b))

    n >= 80 and n >= max(length(a), length(b)) * 0.9 and
      Enum.any?(-4..4, fn k ->
        offsets = Enum.zip_with(Enum.drop(a, max(0, k)), Enum.drop(b, max(0, -k)), &Kernel.-/2)
        median = offsets |> Enum.sort() |> Enum.at(div(length(offsets), 2))

        abs(median) <= @window and
          Enum.count(offsets, &(abs(&1 - median) <= 32)) >= length(offsets) * 0.9
      end)
  end
end
