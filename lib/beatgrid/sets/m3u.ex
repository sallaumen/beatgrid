defmodule Beatgrid.Sets.M3u do
  @moduledoc """
  Pure `.m3u` rendering for a set's tracks — body text and a filesystem-safe
  filename. `Beatgrid.Sets.export_m3u/1` owns the disk write.
  """

  @unsafe ~r/[\/\\:*?"<>|]/u

  @doc "The playlist body: `#EXTM3U` and one `#EXTINF`/local recording pair per track."
  @spec body([map()], Path.t()) :: String.t()
  def body(tracks, root), do: render(tracks, root).body

  @doc "Renders the playlist and reports whether any path needed a local file URI."
  @spec render([map()], Path.t()) :: %{body: binary(), uses_file_uri?: boolean()}
  def render(tracks, root) do
    {entries, uses_file_uri?} =
      Enum.map_reduce(tracks, false, fn track, used? ->
        {path, uri?} = path_line(Path.join(root, track.rel_path))
        {extinf(track, path), used? or uri?}
      end)

    %{body: IO.iodata_to_binary(["#EXTM3U\n", entries]), uses_file_uri?: uses_file_uri?}
  end

  # A literal CR or LF can turn one local recording into multiple playlist entries.
  defp path_line(path) do
    if String.contains?(path, ["\r", "\n"]) do
      encoded = URI.encode(Path.expand(path), &(&1 == ?/ or URI.char_unreserved?(&1)))
      {"file://" <> encoded, true}
    else
      {path, false}
    end
  end

  @doc "Sanitized `<name>.m3u` (path-hostile characters swapped for dashes)."
  @spec filename(String.t() | nil) :: String.t()
  def filename(name) do
    sanitized = (name || "set") |> String.replace(@unsafe, "-") |> String.trim()

    cond do
      sanitized == "" ->
        "set.m3u"

      byte_size(sanitized) <= 251 ->
        sanitized <> ".m3u"

      true ->
        digest =
          :sha256 |> :crypto.hash(sanitized) |> Base.encode16(case: :lower) |> binary_part(0, 12)

        String.byte_slice(sanitized, 0, 238) <> "-" <> digest <> ".m3u"
    end
  end

  @doc "Picks a playlist filename without taking another set's plain or ID-suffixed name."
  @spec export_filename(Ecto.UUID.t(), String.t(), [{Ecto.UUID.t(), String.t()}]) :: String.t()
  def export_filename(id, name, others) do
    {plain, short, full} = export_candidates(id, name)
    plain_key = filename_key(plain)
    short_key = filename_key(short)

    # A newly named set can spell the filename that an older homonym already exported.
    reserved =
      Enum.map(others, fn {other_id, other_name} ->
        {base, brief, long} = export_candidates(other_id, other_name)
        {filename_key(base), filename_key(brief), filename_key(long)}
      end)

    cond do
      Enum.all?(reserved, fn {base, brief, long} -> plain_key not in [base, brief, long] end) ->
        plain

      Enum.any?(reserved, fn {_base, brief, long} -> short_key in [brief, long] end) ->
        full

      true ->
        short
    end
  end

  defp export_candidates(id, name) do
    plain = filename(name)
    short = filename("#{name} · #{String.slice(id, -6, 6)}")
    suffix = " · #{id}.m3u"
    stem = plain |> Path.rootname(".m3u") |> String.byte_slice(0, 255 - byte_size(suffix))
    {plain, short, stem <> suffix}
  end

  # The DJ's filesystem treats case and canonically equivalent spellings as the same path.
  defp filename_key(filename), do: filename |> :string.casefold() |> String.normalize(:nfc)

  defp extinf(track, path) do
    secs = if track.duration_ms, do: div(track.duration_ms, 1000), else: -1
    artist = display_text(track.tag_artist, "—")
    title = display_text(track.tag_title, track.filename)
    ["#EXTINF:#{secs},#{artist} - #{title}\n", path, "\n"]
  end

  defp display_text(value, fallback) do
    value = String.trim(value || "")
    String.replace(if(value == "", do: fallback, else: value), ~r/[\r\n]+/u, " ")
  end
end
