defmodule Beatgrid.Audio.LibrosaCli do
  @moduledoc """
  Audio-analysis adapter backed by a small `librosa` Python script
  (`priv/scripts/analyze.py`). Runs it through `Beatgrid.Cli` and parses the JSON
  `{bpm, key, mode, beats}` it prints. Requires `librosa` installed for the `python3` on
  `PATH` (configurable via `:python`).
  """
  @behaviour Beatgrid.Audio.Analyzer

  alias Beatgrid.Audio.PythonEnv
  alias Beatgrid.Cli

  # Librosa loads + analyzes the whole file; a few minutes covers even long tracks.
  @default_timeout_ms 300_000

  @impl Beatgrid.Audio.Analyzer
  def analyze(path) do
    # A file deleted outside the app is not an analysis failure: answer cleanly
    # so the worker cancels instead of retrying a traceback.
    if File.regular?(path), do: run_script(path), else: {:error, :enoent}
  end

  defp run_script(path) do
    case Cli.command(python(), [script(), path], timeout(),
           stderr_to_stdout: false,
           env: PythonEnv.single_thread()
         ) do
      {:ok, {output, 0}} -> parse(output)
      {:ok, {output, code}} -> {:error, {:analyze_exit, code, String.slice(output, 0, 500)}}
      {:error, :timeout} -> {:error, :timeout}
      {:error, {:exit, reason}} -> {:error, {:analyze_exception, inspect(reason)}}
    end
  rescue
    error -> {:error, {:analyze_exception, Exception.message(error)}}
  end

  # Unknown is null: no pulse was found, or nothing sounds.
  defguardp tempo?(bpm) when is_number(bpm) or is_nil(bpm)

  defguardp key?(key, mode)
            when (is_integer(key) and is_integer(mode)) or (is_nil(key) and is_nil(mode))

  @doc "Parses the analyzer script's JSON line into the typed result."
  @spec parse(String.t()) :: {:ok, Beatgrid.Audio.Analyzer.result()} | {:error, term()}
  def parse(output) do
    case Jason.decode(output) do
      {:ok, %{"bpm" => bpm, "key" => key, "mode" => mode} = result}
      when tempo?(bpm) and key?(key, mode) ->
        # A line from a script older than the beats has none.
        beats = Map.get(result, "beats", [])

        if is_list(beats) and Enum.all?(beats, &(is_number(&1) and &1 >= 0)),
          do:
            {:ok, %{bpm: bpm && bpm / 1, key: key, mode: mode, beats: Enum.map(beats, &round/1)}},
          else: {:error, {:unexpected_output, result}}

      {:ok, other} ->
        {:error, {:unexpected_output, other}}

      {:error, _} ->
        {:error, {:invalid_json, String.slice(output, 0, 200)}}
    end
  end

  defp python, do: config()[:python] || "python3"
  defp timeout, do: config()[:timeout_ms] || @default_timeout_ms
  defp config, do: Application.get_env(:beatgrid, __MODULE__, [])
  defp script, do: Application.app_dir(:beatgrid, "priv/scripts/analyze.py")
end
