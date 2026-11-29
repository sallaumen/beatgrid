defmodule Beatgrid.Audio.Ffprobe do
  @moduledoc "Reads audio metadata by shelling out to `ffprobe` (from the ffmpeg suite)."
  @behaviour Beatgrid.Audio.Behaviour

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Cli

  @args ~w(-v quiet -print_format json -show_format -show_streams)
  @default_timeout_ms 30_000

  @impl true
  def read_metadata(path) do
    with {:ok, json} <- probe(path) do
      Metadata.from_ffprobe(json)
    end
  end

  defp probe(path) do
    executable = System.find_executable("ffprobe")

    cond do
      is_nil(executable) ->
        {:error, :ffprobe_not_found}

      not File.regular?(path) ->
        {:error, :enoent}

      true ->
        run_probe(executable, path)
    end
  end

  defp run_probe(executable, path) do
    command = fn -> System.cmd(executable, @args ++ [path], stderr_to_stdout: true) end

    case Cli.run(command, timeout()) do
      {:ok, {output, 0}} -> decode(output)
      {:ok, {_output, _nonzero}} -> {:error, :ffprobe_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp timeout,
    do: Application.get_env(:beatgrid, __MODULE__, [])[:timeout_ms] || @default_timeout_ms

  defp decode(output) do
    case Jason.decode(output) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:error, :ffprobe_bad_output}
    end
  end
end
