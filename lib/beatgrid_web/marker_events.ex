defmodule BeatgridWeb.MarkerEvents do
  @moduledoc "Translates marker editor events shared by the track page and the global player."
  alias Beatgrid.Error
  alias Beatgrid.Library.{Marker, Tracks}
  alias BeatgridWeb.UI.Format

  defguard is_edit(event)
           when event in ~w(rename_marker remove_marker set_marker_type rename_vocal_marker remove_vocal_marker move_marker nudge_marker confirm_marker)

  def apply_edit(%{id: id}, _event, %{"track_id" => target}) when target != id, do: :ignore

  def apply_edit(track, event, params) do
    with {:ok, ms} <- Marker.parse_position(params["ms"]) do
      target = if Map.has_key?(params, "marker_key"), do: {ms, params["marker_key"]}, else: ms
      dispatch(track, event, target, params)
    end
  end

  defp dispatch(track, "rename_marker", target, %{"label" => label}) when is_binary(label),
    do: Tracks.rename_marker(track, target, label)

  defp dispatch(track, "set_marker_type", target, %{"type" => type}) when is_binary(type),
    do: Tracks.set_marker_type(track, target, type)

  defp dispatch(track, "remove_marker", target, _params), do: Tracks.remove_marker(track, target)

  defp dispatch(track, "confirm_marker", target, _params),
    do: Tracks.confirm_marker(track, target)

  defp dispatch(track, "move_marker", target, %{"position" => text}) do
    case Format.parse_timecode(text) do
      nil -> {:error, Error.new(:invalid_position, "Use minutos e segundos, como 0:37,250.")}
      ms -> Tracks.move_marker(track, target, ms)
    end
  end

  defp dispatch(track, "nudge_marker", target, params) do
    case nudged(track, target, params) do
      nil -> {:error, Error.new(:invalid_position, "Esta faixa não tem batidas analisadas.")}
      ms -> Tracks.move_marker(track, target, max(ms, 0))
    end
  end

  defp dispatch(track, "rename_vocal_marker", target, %{"track_id" => _, "label" => label})
       when is_binary(label), do: Tracks.rename_vocal_marker(track, target, label)

  defp dispatch(track, "remove_vocal_marker", target, %{"track_id" => _}),
    do: Tracks.remove_vocal_marker(track, target)

  defp dispatch(_, _, _, _), do: :ignore

  @doc "Where a nudge lands: a fixed step in ms, or the neighbouring analysed beat."
  @spec nudged(map(), Marker.target(), map()) :: integer() | nil
  def nudged(track, target, params) do
    ms = if is_tuple(target), do: elem(target, 0), else: target
    beats = track.beat_times_ms || []

    case params do
      %{"beats" => "1"} -> Enum.find(beats, &(&1 > ms))
      %{"beats" => "-1"} -> beats |> Enum.filter(&(&1 < ms)) |> List.last()
      %{"delta_ms" => delta} -> with {step, ""} <- Integer.parse(delta), do: ms + step
      _ -> nil
    end
    |> case do
      ms when is_integer(ms) -> ms
      _ -> nil
    end
  end
end
