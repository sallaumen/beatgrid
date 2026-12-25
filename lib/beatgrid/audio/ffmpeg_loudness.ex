defmodule Beatgrid.Audio.FfmpegLoudness do
  @moduledoc """
  Measures integrated loudness (LUFS) + true peak (dBTP) by shelling out to
  `ffmpeg`'s `loudnorm` filter in measure-only mode (`print_format=json`). One pass,
  offline, quota-free. The JSON block it prints to stderr is parsed by `parse/1`.
  """
  @behaviour Beatgrid.Audio.Loudness

  alias Beatgrid.Cli

  # One single-threaded decode pass over a track; two minutes is generous headroom.
  @default_timeout_ms 120_000

  # `-threads 1` pins each ffmpeg to one core, so several loudness jobs run as clean
  # parallel single-core processes (via the Oban queue) instead of each grabbing all
  # cores and thrashing.
  @args ["-hide_banner", "-nostats", "-threads", "1", "-i"]
  @tail ["-map", "0:a:0", "-af", "loudnorm=print_format=json", "-f", "null", "-"]

  @impl true
  def measure(path) do
    cond do
      System.find_executable("ffmpeg") == nil ->
        {:error, :ffmpeg_not_found}

      not File.exists?(path) ->
        {:error, :enoent}

      true ->
        run_measure(path)
    end
  end

  defp run_measure(path) do
    case Cli.command("ffmpeg", @args ++ [path | @tail], timeout(), stderr_to_stdout: true) do
      {:ok, {output, 0}} -> parse(output)
      {:ok, {output, code}} -> {:error, {:ffmpeg_exit, code, String.slice(output, -300..-1//1)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Extracts the loudnorm JSON object from ffmpeg's (combined) output and reads the
  integrated loudness + true peak + LRA. The values print as strings; silence yields
  `-inf` for `input_i`, which fails to parse → `{:error, :no_loudness_data}`. Pure.
  """
  @spec parse(String.t()) ::
          {:ok, %{lufs: float(), true_peak: float() | nil, lra: float() | nil}}
          | {:error, :no_loudness_data}
  def parse(output) do
    # Earlier metadata can contain arbitrary JSON. Only the final filter
    # report can authorize gain, and it must contain a measured peak.
    with [_, _ | _] = sections <- Regex.split(~r/^\[Parsed_loudnorm_\d+ @ [^\]\r\n]+\]/m, output),
         [json] <- Regex.run(~r/\A\s*\{[^{}]*\}/, List.last(sections)),
         {:ok, map} <- Jason.decode(json),
         {lufs, ""} <- to_float(map["input_i"]),
         {peak, ""} <- to_float(map["input_tp"]) do
      {:ok, %{lufs: lufs, true_peak: peak, lra: optional_float(map["input_lra"])}}
    else
      _ -> {:error, :no_loudness_data}
    end
  end

  defp timeout do
    Application.get_env(:beatgrid, __MODULE__, [])[:timeout_ms] || @default_timeout_ms
  end

  defp to_float(s) when is_binary(s), do: Float.parse(s)
  defp to_float(_), do: :error

  defp optional_float(s) do
    case to_float(s) do
      {f, ""} -> f
      _ -> nil
    end
  end
end
