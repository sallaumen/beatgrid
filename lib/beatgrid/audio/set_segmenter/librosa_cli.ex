defmodule Beatgrid.Audio.SetSegmenter.LibrosaCli do
  @moduledoc """
  `SetSegmenter` adapter backed by `priv/scripts/segment_analyze.py` (librosa).
  Streams lines through the managed command runner so progress events are
  dispatched LIVE while the script runs — important for 3h+ mixes. One thread
  per process (same oversubscription guard as `Beatgrid.Audio.LibrosaCli`).
  """
  @behaviour Beatgrid.Audio.SetSegmenter

  alias Beatgrid.Audio.{AnalysisOutput, PythonEnv}
  alias Beatgrid.Cli

  @default_timeout_ms 2_700_000

  @impl Beatgrid.Audio.SetSegmenter
  def analyze(audio_path, boundaries_ms, opts \\ []) do
    on_progress = Keyword.get(opts, :on_progress, fn _ -> :ok end)
    run([script(), audio_path, Jason.encode!(boundaries_ms)], :segments, on_progress)
  end

  @impl Beatgrid.Audio.SetSegmenter
  def dj_candidates(audio_path) do
    run([script(), "--mode", "dj-candidates", audio_path], :candidates, fn _ -> :ok end)
  end

  defp run(args, final_key, on_progress) do
    reducer = fn chunk, acc -> consume(chunk, acc, final_key, on_progress) end

    case Cli.reduce_command(python(), args, timeout_ms(), {"", nil}, reducer,
           env: PythonEnv.single_thread()
         ) do
      {:ok, {{pending, result}, 0}} -> finish(pending, result)
      {:ok, {_acc, code}} -> {:error, {:segment_exit, code}}
      {:error, :timeout} -> {:error, :segment_timeout}
      {:error, {:exit, reason}} -> {:error, {:segment_exception, exit_message(reason)}}
    end
  rescue
    error -> {:error, {:segment_exception, Exception.message(error)}}
  end

  # Port chunks may contain several records or end partway through a record
  # (including in the middle of a UTF-8 character). Decode only complete lines.
  defp consume(chunk, {pending, result}, final_key, on_progress) do
    {lines, [pending]} = Enum.split(:binary.split(pending <> chunk, "\n", [:global]), -1)
    result = Enum.reduce(lines, result, &handle_line(&1, final_key, on_progress, &2))
    {pending, result}
  end

  defp exit_message({exception, _stack}) when is_exception(exception),
    do: Exception.message(exception)

  defp exit_message(reason), do: inspect(reason)

  defp finish("", {:ok, _} = result), do: result
  defp finish("", :invalid), do: {:error, :invalid_result}
  defp finish(_pending, _result), do: {:error, :no_final_line}

  defp handle_line("", _key, _progress, result), do: result
  defp handle_line(_line, _key, _progress, result) when not is_nil(result), do: :invalid

  defp handle_line(line, final_key, on_progress, nil) do
    case classify_line(Jason.decode(line)) do
      {:progress, p} ->
        on_progress.(p)
        nil

      {:segments, list} when final_key == :segments ->
        if valid_segments?(list, 0), do: {:ok, Enum.map(list, &to_seg/1)}, else: :invalid

      {:candidates, list} when final_key == :candidates ->
        if Enum.all?(list, &candidate?/1),
          do: {:ok, Enum.map(list, &to_candidate/1)},
          else: :invalid

      _ ->
        nil
    end
  end

  defp valid_segments?([], next), do: next > 0

  defp valid_segments?(
         [
           %{"start_ms" => start, "end_ms" => stop, "bpm" => bpm, "key" => key, "mode" => mode}
           | rest
         ],
         start
       ) do
    AnalysisOutput.position?(stop) and stop > start and
      AnalysisOutput.measurements?(bpm, key, mode) and valid_segments?(rest, stop)
  end

  defp valid_segments?(_segments, _next), do: false

  defp candidate?(%{"start_ms" => start, "strength" => value}) when is_number(value),
    do: AnalysisOutput.position?(start)

  defp candidate?(_other), do: false

  @doc "Pure: reduce a full captured output string through the same line handler (for tests)."
  @spec parse_lines(String.t(), :segments | :candidates, (map() -> any())) ::
          {:ok, list()} | {:error, term()}
  def parse_lines(output, final_key, on_progress) do
    {pending, result} = consume(output <> "\n", {"", nil}, final_key, on_progress)
    finish(pending, result)
  end

  def classify_line({:ok, %{"progress" => p}}) when is_map(p),
    do: {:progress, %{stage: p["stage"], done: p["done"], total: p["total"]}}

  def classify_line({:ok, %{"segments" => list}}) when is_list(list), do: {:segments, list}
  def classify_line({:ok, %{"candidates" => list}}) when is_list(list), do: {:candidates, list}
  def classify_line(_), do: :ignore

  defp to_seg(%{"start_ms" => s, "end_ms" => e} = m) do
    %{
      start_ms: s,
      end_ms: e,
      bpm: num(m["bpm"]),
      key: m["key"],
      mode: m["mode"]
    }
  end

  defp to_candidate(%{"start_ms" => s} = m),
    do: %{start_ms: s, strength: num(m["strength"]) || 0.0}

  defp num(n) when is_number(n), do: n / 1
  defp num(_), do: nil

  defp python, do: Application.get_env(:beatgrid, __MODULE__, [])[:python] || "python3"

  defp timeout_ms,
    do: Application.get_env(:beatgrid, __MODULE__, [])[:run_timeout_ms] || @default_timeout_ms

  defp script,
    do:
      Application.get_env(:beatgrid, __MODULE__, [])[:script] ||
        Application.app_dir(:beatgrid, "priv/scripts/segment_analyze.py")
end
