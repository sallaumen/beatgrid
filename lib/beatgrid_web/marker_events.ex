defmodule BeatgridWeb.MarkerEvents do
  @moduledoc "Translates marker editor events shared by the track page and the global player."
  alias Beatgrid.Library.{Marker, Tracks}

  defguard is_edit(event)
           when event in ~w(rename_marker remove_marker set_marker_type rename_vocal_marker remove_vocal_marker)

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

  defp dispatch(track, "rename_vocal_marker", target, %{"track_id" => _, "label" => label})
       when is_binary(label), do: Tracks.rename_vocal_marker(track, target, label)

  defp dispatch(track, "remove_vocal_marker", target, %{"track_id" => _}),
    do: Tracks.remove_vocal_marker(track, target)

  defp dispatch(_, _, _, _), do: :ignore
end
