defmodule Beatgrid.Markers.ChorusReview do
  @moduledoc "Records a DJ-reviewed chorus down to the source millisecond."
  alias Beatgrid.{Error, Playback, Repo}
  alias Beatgrid.Library.{Marker, Track, Tracks}

  @spec confirm(Track.t(), map() | nil, non_neg_integer(), keyword()) ::
          {:ok, Track.t()} | {:error, Error.t()}
  def confirm(%Track{} = track, expected, ms, origin: :user) do
    with {:ok, updated} <- Repo.transact(fn -> save(track, expected, ms) end) do
      Playback.broadcast_markers_changed(updated.id)
      {:ok, updated}
    end
  end

  defp save(track, expected, ms) do
    with %Track{status: :present} = fresh <- Tracks.lock_at_path(track.id, track.rel_path),
         true <-
           is_integer(ms) and ms >= 0 and (is_nil(fresh.duration_ms) or ms < fresh.duration_ms),
         {:ok, cues} <- replace(fresh.cue_points || [], expected, ms) do
      case fresh |> Track.changeset(%{cue_points: cues}) |> Repo.update() do
        {:ok, updated} -> {:ok, updated}
        {:error, _} -> {:error, Error.new(:review_failed, "Falha ao guardar o refrão.")}
      end
    else
      false -> {:error, Error.new(:invalid_position, "Use uma posição dentro da faixa.")}
      {:error, _} = error -> error
      _ -> changed()
    end
  end

  defp replace(cues, expected, ms) do
    if is_nil(expected) or (expected in cues and Marker.type(expected) == "cue") do
      others = List.delete(cues, expected)
      {at_target, rest} = Enum.split_with(others, &(&1["ms"] == ms))

      case at_target do
        [] -> {:ok, merge(rest, expected, ms, nil)}
        [%{"type" => "vocal"} = point] -> {:ok, merge(rest, expected, ms, point)}
        _ -> {:error, Error.new(:marker_conflict, "Já existe outro marcador nessa posição.")}
      end
    else
      changed()
    end
  end

  defp merge(rest, expected, ms, at_target) do
    original = expected || %{}
    chorus = reviewed_point(original, ms)
    old_phrase = Marker.vocal_label(original)
    target_phrase = if original["ms"] == ms, do: old_phrase, else: Marker.vocal_label(at_target)
    chorus = if target_phrase, do: Marker.with_vocal(chorus, target_phrase), else: chorus

    points =
      if old_phrase && original["ms"] != ms,
        do: [Marker.vocal(original["ms"], old_phrase) | rest],
        else: rest

    Enum.sort_by([chorus | points], & &1["ms"])
  end

  defp reviewed_point(original, ms) do
    label = if Marker.auto?(original), do: nil, else: original["label"]

    chorus = %{
      "type" => "cue",
      "role" => "chorus",
      "source" => "manual",
      "ms" => ms,
      "label" => label || "Início do refrão"
    }

    detected = if Marker.auto?(original), do: original["ms"], else: original["detected_ms"]
    if is_integer(detected), do: Map.put(chorus, "detected_ms", detected), else: chorus
  end

  defp changed,
    do: {:error, Error.new(:preview_changed, "O marcador mudou. Escolha o ponto novamente.")}
end
