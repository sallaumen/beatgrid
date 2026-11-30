defmodule BeatgridWeb.MixPresentation do
  @moduledoc "Shared display contract for the recording index and detail."

  alias Beatgrid.Mixes.Segment

  @doc "Recording status copy used by both screens."
  @spec status_label(:downloading | :analyzing | :ready | :failed) :: String.t()
  def status_label(:downloading), do: "Baixando…"
  def status_label(:analyzing), do: "Analisando…"
  def status_label(:ready), do: "Pronto"
  def status_label(:failed), do: "Falhou"

  @doc "Semantic tone for the recording's status badge."
  @spec status_tone(term()) :: String.t()
  def status_tone(:ready), do: "bg-green/10 text-green"
  def status_tone(:failed), do: "bg-coral/10 text-coral"
  def status_tone(_), do: "bg-primary/10 text-primary"

  @doc "Link label for the original recording's source."
  @spec source_link_label(String.t() | nil) :: String.t()
  def source_link_label("youtube"), do: "Abrir no YouTube"
  def source_link_label("soundcloud"), do: "Abrir no SoundCloud"
  def source_link_label(_), do: "Abrir gravação original"

  @doc "Recording time in MM:SS or H:MM:SS; unlike cue times, hours are preserved."
  @spec format_clock(integer() | nil) :: String.t()
  def format_clock(nil), do: "—"

  def format_clock(ms) do
    total = div(ms, 1000)
    h = div(total, 3600)
    m = total |> div(60) |> rem(60)
    s = rem(total, 60)
    if h > 0, do: "#{h}:#{pad(m)}:#{pad(s)}", else: "#{pad(m)}:#{pad(s)}"
  end

  @doc "Whether the DJ still needs to give this segment a title."
  @spec untitled?(Segment.t()) :: boolean()
  def untitled?(%Segment{title: title}), do: is_nil(title) or String.trim(title) == ""

  @doc "Rounded percentage of matched segments, or nil when the recording has no segments."
  @spec coverage_percent([Segment.t()]) :: 0..100 | nil
  def coverage_percent([]), do: nil

  def coverage_percent(segments),
    do: round(Enum.count(segments, & &1.matched_track_id) / length(segments) * 100)

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
