defmodule Beatgrid.Audio.LibrosaCli do
  @moduledoc """
  Audio-analysis adapter backed by a small `librosa` Python script
  (`priv/scripts/analyze.py`). Runs it through `Beatgrid.Cli` and parses the JSON
  `{bpm, key, mode, beats}` it prints. Requires `librosa` installed for the `python3` on
  `PATH` (configurable via `:python`).
  """
  @behaviour Beatgrid.Audio.Analyzer

  alias Beatgrid.Audio.{AnalysisOutput, PythonEnv}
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

  @doc "Parses the analyzer script's JSON line into the typed result."
  @spec parse(String.t()) :: {:ok, Beatgrid.Audio.Analyzer.result()} | {:error, term()}
  def parse(output) do
    case Jason.decode(output) do
      {:ok, %{"bpm" => bpm, "key" => key, "mode" => mode} = result} ->
        # Older analyzers omit beats. Check ordering after conversion to stored milliseconds.
        beats = Map.get(result, "beats", [])

        with true <- AnalysisOutput.measurements?(bpm, key, mode),
             true <- is_list(beats) and Enum.all?(beats, &(is_number(&1) and &1 >= 0)),
             rounded = Enum.map(beats, &round/1),
             true <- AnalysisOutput.positions?(rounded) do
          {:ok, %{bpm: bpm && bpm / 1, key: key, mode: mode, beats: rounded}}
        else
          false -> {:error, {:unexpected_output, result}}
        end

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
