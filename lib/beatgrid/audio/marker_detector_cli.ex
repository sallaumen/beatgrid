defmodule Beatgrid.Audio.MarkerDetectorCli do
  @moduledoc """
  Marker-detection adapter backed by `priv/scripts/marker_analyze.py` (librosa).
  Runs via `Beatgrid.Cli.command/4` and parses the final `{"markers": {...}}` JSON line
  (progress lines are ignored). Requires `librosa` for the `python3` on `PATH`
  (overridable via `:python`). Thread-pinned like the analyzer (see comment below).
  """
  @behaviour Beatgrid.Audio.MarkerDetector

  alias Beatgrid.Audio.{AnalysisOutput, PythonEnv}
  alias Beatgrid.Cli

  # Librosa loads + analyzes the whole file; a few minutes covers even long tracks.
  @default_timeout_ms 300_000

  @impl Beatgrid.Audio.MarkerDetector
  def detect(path) do
    if File.regular?(path) do
      run_script(path)
    else
      # A ghost (file deleted outside the app) is not an analysis failure —
      # answer cleanly so the worker can cancel instead of retrying a traceback.
      {:error, :enoent}
    end
  end

  defp run_script(path) do
    case Cli.command(python(), [script(), path], timeout(),
           stderr_to_stdout: false,
           env: PythonEnv.single_thread()
         ) do
      {:ok, {output, 0}} -> parse(output)
      {:ok, {output, code}} -> {:error, {:marker_detect_exit, code, String.slice(output, 0, 500)}}
      {:error, :timeout} -> {:error, :timeout}
      {:error, {:exit, reason}} -> {:error, {:marker_detect_exception, inspect(reason)}}
    end
  rescue
    error -> {:error, {:marker_detect_exception, Exception.message(error)}}
  end

  @doc "Only the final nonempty line may supply the markers that replace existing cues."
  @spec parse(String.t()) :: {:ok, Beatgrid.Audio.MarkerDetector.detection()} | {:error, term()}
  def parse(output) do
    line = output |> String.split("\n", trim: true) |> List.last("")

    with {:ok, %{"markers" => %{"sections" => sections} = m}} <- Jason.decode(line),
         true <- AnalysisOutput.positions?(sections),
         true <- valid_times?(m),
         true <- valid_evidence?(m) do
      {:ok, to_detection(m)}
    else
      _ -> {:error, {:no_markers, String.slice(output, 0, 200)}}
    end
  end

  defp valid_times?(m) do
    positions = [m["intro_ms"], m["outro_ms"], m["beat_ms"]]

    Enum.all?(positions, &(is_nil(&1) or AnalysisOutput.position?(&1))) and
      m["beat_ms"] != 0 and AnalysisOutput.tempo?(m["bpm"])
  end

  defp valid_evidence?(m) do
    (is_nil(m["outro_drop_db"]) or is_number(m["outro_drop_db"])) and
      valid_opening?(m["opening"]) and valid_repeats?(m)
  end

  defp valid_opening?(nil), do: true

  defp valid_opening?(%{"ms" => ms, "reason" => reason} = point) do
    reason in ~w(original change silence video) and AnalysisOutput.position?(ms) and
      Enum.all?(
        [point["beat_ms"], point["silence_ms"]],
        &(is_nil(&1) or AnalysisOutput.position?(&1))
      )
  end

  defp valid_opening?(_other), do: false

  defp valid_repeats?(%{"repeats" => repeats, "sections" => sections}) do
    is_list(repeats) and Enum.all?(repeats, &valid_repeat?/1) and
      Enum.map(repeats, & &1["ms"]) == sections
  end

  defp valid_repeats?(_legacy), do: true

  defp valid_repeat?(%{"ms" => ms, "repeat_ms" => later}),
    do: AnalysisOutput.positions?([ms, later])

  defp valid_repeat?(_other), do: false

  defp to_detection(m) do
    detection = %{
      intro_ms: m["intro_ms"],
      outro_ms: m["outro_ms"],
      beat_ms: m["beat_ms"],
      bpm: m["bpm"],
      sections: m["sections"] || []
    }

    detection =
      if is_number(m["outro_drop_db"]),
        do: Map.put(detection, :outro_drop_db, m["outro_drop_db"]),
        else: detection

    detection =
      if is_map(m["opening"]), do: Map.put(detection, :opening, m["opening"]), else: detection

    case m do
      %{"repeats" => matches} when is_list(matches) -> Map.put(detection, :repeats, matches)
      _ -> detection
    end
  end

  defp python, do: config()[:python] || "python3"
  defp timeout, do: config()[:timeout_ms] || @default_timeout_ms
  defp config, do: Application.get_env(:beatgrid, __MODULE__, [])
  defp script, do: Application.app_dir(:beatgrid, "priv/scripts/marker_analyze.py")
end
