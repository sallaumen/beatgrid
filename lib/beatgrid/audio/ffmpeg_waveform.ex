defmodule Beatgrid.Audio.FfmpegWaveform do
  @moduledoc """
  Decodes a recording to mono 8 kHz with `ffmpeg` and keeps the RMS of each slice.
  A four-minute record takes about a fifth of a second on one core.
  """
  @behaviour Beatgrid.Audio.Waveform

  alias Beatgrid.Cli

  @timeout_ms 30_000
  # A sine at full scale has an RMS of 0.707; mastered music stays well under half.
  @full_rms 32_768 / 2

  @impl true
  def read(path, points) do
    args =
      ~w(-hide_banner -nostdin -loglevel error -threads 1 -i) ++
        [path] ++ ~w(-ac 1 -ar 8000 -f s16le -)

    case Cli.command("ffmpeg", args, @timeout_ms) do
      {:ok, {pcm, 0}} -> levels(pcm, points)
      {:ok, {_output, code}} -> {:error, {:ffmpeg_exit, code}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The RMS of each of `points` equal slices of 16-bit mono samples, one byte each. Pure."
  @spec levels(binary(), pos_integer()) :: {:ok, binary()} | {:error, :too_short}
  def levels(pcm, points) do
    case pcm |> byte_size() |> div(2) |> div(points) do
      0 ->
        {:error, :too_short}

      samples ->
        size = samples * 2

        {:ok,
         for(
           n <- 0..(points - 1),
           into: <<>>,
           do: <<level(binary_part(pcm, n * size, size), samples)>>
         )}
    end
  end

  defp level(slice, samples) do
    power = for <<s::little-signed-16 <- slice>>, reduce: 0, do: (sum -> sum + s * s)
    min(255, round(255 * :math.sqrt(power / samples) / @full_rms))
  end
end
