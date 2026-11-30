defmodule Beatgrid.Sets.VocalPreview do
  @moduledoc "Resolves and renders a short, read-only audition of an enabled vocal transition."

  alias Beatgrid.{Library, Playback, Sets}

  @decoder Application.compile_env!(:beatgrid, [Beatgrid.Audio.MixCutter, :adapter])
  @after_ms 4_000

  def render(set, previous, incoming, side, mode) do
    with {:ok, track, start, length} <- resolve(set, previous, incoming, side, mode),
         {:ok, relative} <- safe_path(track.rel_path, Library.library_root()) do
      render_clip(Path.join(Library.library_root(), relative), start, length)
    end
  end

  # A second studio window can request another clip while the first is still decoding.
  defp render_clip(path, start, length) do
    decode = fn ->
      if show_active?(), do: {:error, :show}, else: @decoder.preview_pcm(path, start, length)
    end

    case :global.trans({__MODULE__, self()}, decode, [node()], 0) do
      :aborted -> {:error, :busy}
      result -> result
    end
  end

  def show_active?,
    do: not is_nil(Playback.now_playing().track_id) or Playback.quiet_mode_active?()

  def resolve(set, previous, incoming, side, mode)
      when side in ["out", "in"] and mode in ["context", "cue"] do
    pair =
      set
      |> Sets.entries()
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.find(fn [a, b] -> a.track.id == previous and b.track.id == incoming end)

    with [a, %{transition: %{"enabled" => true}} = b] <- pair,
         %{source: :vocal, from_ms: from, to_ms: to} <- Sets.pair_timing(a.track, b) do
      {track, cue} = if side == "out", do: {a.track, from}, else: {b.track, to}
      window(track, cue, mode)
    else
      _ -> {:error, :unavailable}
    end
  end

  def resolve(_, _, _, _, _), do: {:error, :unavailable}

  defp window(%{duration_ms: duration} = track, cue, mode)
       when is_integer(duration) and is_integer(cue) and cue >= 0 and cue < duration do
    start = if mode == "context", do: max(0, cue - 1_000), else: cue
    {:ok, track, start, min(duration, cue + @after_ms) - start}
  end

  defp window(_, _, _), do: {:error, :unavailable}

  defp safe_path(relative, root) do
    case :filelib.safe_relative_path(relative, root) do
      path when is_binary(path) and path != "" -> {:ok, path}
      _ -> {:error, :unavailable}
    end
  end
end
