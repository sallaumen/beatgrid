defmodule Beatgrid.Markers.OpeningReview do
  @moduledoc "A reversible manual intro. Other authored markers belong to their own editor."
  alias Beatgrid.{Error, Playback, Repo}
  alias Beatgrid.Library.{Marker, MusicalOpening, Track, Tracks}

  @spec key(Track.t()) :: String.t()
  def key(track) do
    intros = Enum.filter(track.cue_points || [], &(Marker.type(&1) == "intro"))
    Marker.edit_key(%{id: track.id, sha: track.content_sha256, intros: intros})
  end

  @spec editable?(Track.t()) :: boolean()
  def editable?(track) do
    Enum.all?(track.cue_points || [], fn point ->
      Marker.type(point) != "intro" or Marker.auto?(point) or owned?(point)
    end)
  end

  defp owned?(%{"opening_override" => true, "type" => "intro", "label" => nil} = point),
    do: is_nil(Marker.vocal_label(point))

  defp owned?(_), do: false

  @spec save(Track.t(), String.t(), :reset | :accept | non_neg_integer(), keyword()) ::
          {:ok, Track.t()} | {:error, Error.t()}
  def save(track, expected, action, origin: :user) do
    with {:ok, updated} <- Repo.transact(fn -> write(track, expected, action) end) do
      Playback.broadcast_markers_changed(updated.id)
      {:ok, updated}
    end
  end

  defp write(track, expected, action) do
    with %Track{status: :present} = fresh <- Tracks.lock_at_path(track.id, track.rel_path),
         true <- MusicalOpening.youtube?(fresh),
         true <- key(fresh) == expected,
         true <- editable?(fresh),
         {:ok, points} <- choose(fresh, action) do
      case fresh |> Track.changeset(%{cue_points: points}) |> Repo.update() do
        {:ok, updated} -> {:ok, updated}
        {:error, _} -> {:error, Error.new(:save_failed, "Não foi possível guardar a entrada.")}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, Error.new(:changed, "A entrada mudou. Confira a faixa novamente.")}
    end
  end

  defp choose(track, :accept), do: choose(track, MusicalOpening.info(track).suggested_ms)
  defp choose(track, :reset), do: {:ok, Enum.reject(track.cue_points || [], &owned?/1)}

  defp choose(%{duration_ms: duration} = track, ms)
       when is_integer(ms) and ms >= 0 and is_integer(duration) and ms < duration do
    {:ok, others} = choose(track, :reset)

    point = %{
      "ms" => ms,
      "type" => "intro",
      "source" => "manual",
      "label" => nil,
      "opening_override" => true
    }

    {:ok, Enum.sort_by([point | others], & &1["ms"])}
  end

  defp choose(_, _),
    do: {:error, Error.new(:invalid_position, "Use uma posição dentro da faixa.")}
end
