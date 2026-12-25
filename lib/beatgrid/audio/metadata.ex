defmodule Beatgrid.Audio.Metadata do
  @moduledoc """
  Normalized audio metadata parsed from `ffprobe -print_format json` output.
  """

  # Normalized measurements and track numbers are PostgreSQL integer columns.
  @max_integer 2_147_483_647

  @type t :: %__MODULE__{
          duration_ms: non_neg_integer() | nil,
          bitrate_kbps: non_neg_integer() | nil,
          sample_rate_hz: non_neg_integer() | nil,
          channels: non_neg_integer() | nil,
          format_name: String.t() | nil,
          title: String.t() | nil,
          artist: String.t() | nil,
          album: String.t() | nil,
          album_artist: String.t() | nil,
          year: integer() | nil,
          track_no: integer() | nil,
          isrc: String.t() | nil,
          genre: String.t() | nil,
          comment: String.t() | nil,
          raw_tags: map()
        }

  defstruct duration_ms: nil,
            bitrate_kbps: nil,
            sample_rate_hz: nil,
            channels: nil,
            format_name: nil,
            title: nil,
            artist: nil,
            album: nil,
            album_artist: nil,
            year: nil,
            track_no: nil,
            isrc: nil,
            genre: nil,
            comment: nil,
            raw_tags: %{}

  @doc """
  Builds a `Metadata` from a parsed `ffprobe` JSON map. Returns
  `{:error, :not_audio}` when the file has no audio stream and
  `{:error, :ffprobe_bad_output}` for malformed probe data.
  """
  @spec from_ffprobe(term()) :: {:ok, t()} | {:error, :not_audio | :ffprobe_bad_output}
  def from_ffprobe(%{"streams" => streams} = json) when is_list(streams) do
    format = Map.get(json, "format", %{})

    with true <- Enum.all?(streams, &is_map/1),
         true <- is_map(format),
         true <- is_nil(format["format_name"]) or is_binary(format["format_name"]),
         tags = Map.get(format, "tags", %{}),
         true <- valid_tags?(tags),
         %{} = audio <- Enum.find(streams, &(&1["codec_type"] == "audio")) do
      build(format, audio, tags)
    else
      nil -> {:error, :not_audio}
      false -> {:error, :ffprobe_bad_output}
    end
  end

  def from_ffprobe(_), do: {:error, :ffprobe_bad_output}

  defp valid_tags?(tags) do
    is_map(tags) and Enum.all?(tags, fn {key, value} -> is_binary(key) and is_binary(value) end)
  end

  defp build(format, audio, tags) do
    {:ok,
     %__MODULE__{
       duration_ms: parse_duration_ms(audio["duration"]) || parse_duration_ms(format["duration"]),
       bitrate_kbps: parse_bitrate_kbps(format["bit_rate"] || audio["bit_rate"]),
       sample_rate_hz: parse_int(audio["sample_rate"]),
       channels: parse_int(audio["channels"]),
       format_name: format["format_name"],
       title: tag(tags, ~w(title)),
       artist: tag(tags, ~w(artist)),
       album: tag(tags, ~w(album)),
       album_artist: tag(tags, ~w(album_artist albumartist)),
       year: parse_year(tag(tags, ~w(date year originalyear))),
       track_no: parse_track_no(tag(tags, ~w(track))),
       isrc: tag(tags, ~w(isrc tsrc)),
       genre: tag(tags, ~w(genre)),
       comment: tag(tags, ~w(comment)),
       raw_tags: tags
     }}
  end

  # Case-insensitive tag lookup over a list of candidate keys (given lowercase).
  defp tag(tags, candidates) do
    downcased = Map.new(tags, fn {k, v} -> {String.downcase(k), v} end)
    Enum.find_value(candidates, fn key -> presence(downcased[key]) end)
  end

  defp presence(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp presence(v), do: v

  defp parse_duration_ms(str) when is_binary(str) do
    case Float.parse(str) do
      {seconds, ""} when seconds >= 0 and seconds <= @max_integer / 1000 -> round(seconds * 1000)
      _ -> nil
    end
  end

  defp parse_duration_ms(_), do: nil

  defp parse_bitrate_kbps(value) do
    case parse_int(value) do
      nil -> nil
      bits -> div(bits, 1000)
    end
  end

  defp parse_int(n) when is_integer(n) and n in 0..@max_integer, do: n

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, ""} when n in 0..@max_integer -> n
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  defp parse_year(str) when is_binary(str) do
    case Regex.run(~r/\d{4}/, str) do
      [year] -> String.to_integer(year)
      _ -> nil
    end
  end

  defp parse_year(_), do: nil

  # "3/12" -> 3
  defp parse_track_no(value) when is_binary(value) do
    value |> String.split("/", parts: 2) |> hd() |> String.trim() |> parse_int()
  end

  defp parse_track_no(_), do: nil
end
