defmodule Beatgrid.Library.Marker do
  @moduledoc """
  Cue-point marker vocabulary. Markers are plain JSON maps stored in
  `tracks.cue_points` (`%{"ms", "label", "type", "source"}`). Legacy markers lack
  `type`/`source`, so every getter defaults safely (`cue` / `manual`). The
  `intro`/`outro` selectors pick the entry/exit points the set-transition engine
  wires (exit of A → entry of B).
  """
  @auto_origin %{"source" => "auto"}
  @types ~w(cue intro outro vocal)
  @colors %{"cue" => "#ffb020", "intro" => "#5ad1a0", "outro" => "#ff5d6c", "vocal" => "#a594f5"}

  @doc "Marker type (`cue` | `intro` | `outro` | `vocal`); legacy/unknown → `cue`."
  def type(%{"type" => t}) when t in @types, do: t
  def type(_marker), do: "cue"

  @doc "The persisted fields that identify an automatically detected cue."
  @spec auto_origin() :: map()
  def auto_origin, do: @auto_origin

  @doc "Marker origin (`manual` | `auto`); anything but `auto` → `manual`."
  def source(@auto_origin), do: "auto"
  def source(_marker), do: "manual"

  @doc "True when the marker was placed by audio analysis."
  def source_auto?(marker), do: source(marker) == "auto"
  def auto?(marker), do: source(marker) == "auto"

  @doc "The explicitly confirmed vocal phrase, including annotations on a structural point."
  @spec vocal_label(map()) :: String.t() | nil
  def vocal_label(%{"vocal_source" => "manual", "vocal_label" => text})
      when is_binary(text) and text != "", do: text

  def vocal_label(%{"type" => "vocal", "source" => "manual", "label" => text})
      when is_binary(text) and text != "", do: text

  def vocal_label(_), do: nil

  @doc "Reviewed phrases by source millisecond, including phrases attached to a boundary."
  @spec vocal_labels([map()]) :: %{optional(non_neg_integer()) => [String.t()]}
  def vocal_labels(points) do
    for(point <- points, label = vocal_label(point), uniq: true, do: {point["ms"], label})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @type target :: non_neg_integer() | {non_neg_integer(), String.t()}

  @doc "Identifies the exact version of a marker shown to the DJ, including its annotations."
  @spec edit_key(map()) :: String.t()
  def edit_key(point) do
    :crypto.hash(:sha256, :erlang.term_to_binary(point, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  @doc "Attaches a reviewed phrase while retaining the point's structural role and provenance."
  @spec with_vocal(map(), String.t()) :: map()
  def with_vocal(%{"type" => "vocal"} = point, label) do
    point
    |> Map.drop(["vocal_label", "vocal_source"])
    |> Map.put("label", label)
    |> Map.put("source", "manual")
  end

  def with_vocal(point, label),
    do: Map.merge(point, %{"vocal_label" => label, "vocal_source" => "manual"})

  @doc "A vocal point at a source position with no coincident structural marker."
  def vocal(ms, label), do: with_vocal(%{"ms" => ms, "type" => "vocal"}, label)

  @doc "Removes the vocal annotation; a point which only carried that annotation disappears."
  @spec without_vocal(map()) :: map() | nil
  def without_vocal(%{"type" => "vocal"}), do: nil
  def without_vocal(point), do: Map.drop(point, ["vocal_label", "vocal_source"])

  @doc "Hex color for a marker, by type."
  def color(marker), do: Map.fetch!(@colors, type(marker))

  @doc "The known marker types, in display order."
  def types, do: @types

  @doc "Coerce a client-supplied type to a known one (`cue` fallback)."
  def normalize_type(t) when t in @types, do: t
  def normalize_type(_t), do: "cue"

  @doc "Coerce a client-supplied source (`manual` fallback)."
  def normalize_source("auto"), do: "auto"
  def normalize_source(_s), do: "manual"

  @doc "Converts a player position to nonnegative milliseconds."
  @spec parse_position(term()) :: {:ok, non_neg_integer()} | :error
  def parse_position(ms) when is_number(ms) and ms >= 0, do: {:ok, trunc(ms)}

  def parse_position(ms) when is_binary(ms) do
    case Integer.parse(ms) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  def parse_position(_ms), do: :error

  @doc "Earliest `intro` marker of a track (nil if none) — the entry/mix-in point."
  def intro(track), do: pick(track, "intro", :min)

  @doc "Latest `outro` marker of a track (nil if none) — the exit/mix-out point."
  def outro(track), do: pick(track, "outro", :max)

  @doc "The first authored intro or last authored outro still inside the source file."
  @spec manual(map(), String.t()) :: map() | nil
  def manual(track, type) when type in ["intro", "outro"] do
    markers =
      for %{"type" => ^type, "ms" => ms} = cue <- track.cue_points || [],
          is_integer(ms) and ms >= 0,
          not is_integer(track.duration_ms) or ms < track.duration_ms,
          not auto?(cue),
          do: cue

    case type do
      "intro" -> Enum.min_by(markers, & &1["ms"], fn -> nil end)
      "outro" -> Enum.max_by(markers, & &1["ms"], fn -> nil end)
    end
  end

  defp pick(track, t, dir) do
    case Enum.filter(
           track.cue_points || [],
           &(type(&1) == t and is_integer(&1["ms"]) and &1["ms"] >= 0)
         ) do
      [] -> nil
      cues when dir == :min -> Enum.min_by(cues, & &1["ms"])
      cues -> Enum.max_by(cues, & &1["ms"])
    end
  end
end
