defmodule Beatgrid.Audio.FfmpegWaveform do
  @moduledoc """
  Decodes a recording to mono 8 kHz with `ffmpeg` and keeps the RMS of each slice.
  A four-minute record takes about a fifth of a second on one core.
  """
  @behaviour Beatgrid.Audio.Waveform

  alias Beatgrid.Cli

  @timeout_ms 30_000
  @trace_timeout_ms 10 * 60_000
  @bytes_per_ms 8 * 2
  # A sine at full scale has an RMS of 0.707; mastered music stays well under half.
  @full_rms 32_768 / 2

  defp args(path) do
    ~w(-hide_banner -nostdin -loglevel error -threads 1 -i) ++
      [path] ++ ~w(-ac 1 -ar 8000 -f s16le -)
  end

  @impl true
  def read(path, points) do
    case Cli.command("ffmpeg", args(path), @timeout_ms) do
      {:ok, {pcm, 0}} -> levels(pcm, points)
      {:ok, {_output, code}} -> {:error, {:ffmpeg_exit, code}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def trace(path, step_ms) do
    case Cli.reduce_command(
           "ffmpeg",
           args(path),
           @trace_timeout_ms,
           {<<>>, []},
           reducer(step_ms)
         ) do
      {:ok, {acc, 0}} -> finish(acc)
      {:ok, {_acc, code}} -> {:error, {:ffmpeg_exit, code}}
      {:error, _} = error -> error
    end
  end

  @doc "Reduces arbitrary chunks of mono 8 kHz signed 16-bit PCM at a fixed time scale."
  @spec trace_chunks(Enumerable.t(), pos_integer()) :: {:ok, binary()} | {:error, :too_short}
  def trace_chunks(chunks, step_ms) do
    chunks |> Enum.reduce({<<>>, []}, reducer(step_ms)) |> finish()
  end

  defp reducer(step_ms) when is_integer(step_ms) and step_ms > 0 do
    size = step_ms * @bytes_per_ms
    fn chunk, {rest, levels} -> consume(rest <> chunk, size, levels) end
  end

  # A chunk can end even between the two bytes of a sample. Retain at most one
  # unfinished step, without holding a reference to the rest of the chunk.
  defp consume(pcm, size, levels) when byte_size(pcm) < size,
    do: {:binary.copy(pcm), levels}

  defp consume(pcm, size, levels) do
    <<part::binary-size(size), rest::binary>> = pcm
    consume(rest, size, [level(part, div(size, 2)) | levels])
  end

  defp finish({rest, []}) when byte_size(rest) < 2, do: {:error, :too_short}

  defp finish({rest, levels}) do
    samples = div(byte_size(rest), 2)
    levels = if samples > 0, do: [level(rest, samples) | levels], else: levels
    {:ok, levels |> Enum.reverse() |> :binary.list_to_bin()}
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
