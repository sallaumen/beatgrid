defmodule Beatgrid.Audio.IntegrityCheckerCli do
  @moduledoc """
  Integrity-checker adapter backed by ffmpeg: decodes the whole file to null
  output and compares what came out with the length the file declares. The exit
  code alone misleads both ways: a copy that stopped half way ends with 0, and
  with `-xerror` a lyrics tag after the last frame fails a song that plays whole.
  A track decodes at many times real time, so even long files answer in a couple
  of seconds.
  """
  @behaviour Beatgrid.Audio.IntegrityChecker

  alias Beatgrid.Cli

  @default_timeout_ms 60_000
  # Under a second missing is a click at worst; more is a hole or a copy cut short.
  @missing_us 1_000_000

  @impl Beatgrid.Audio.IntegrityChecker
  def check(path) do
    if File.regular?(path) do
      decode(path)
    else
      {:error, :enoent}
    end
  end

  defp decode(path) do
    # A broken cover picture is not a broken song. asetpts counts the samples that
    # came out: a container keeps its timestamps over a hole.
    args =
      ~w(-hide_banner -v level+info -nostdin -nostats -progress pipe:1 -i) ++
        [path] ++ ~w(-map 0:a:0 -af asetpts=N/SR/TB -f null -)

    case Cli.command(config()[:ffmpeg] || "ffmpeg", args, timeout(), stderr_to_stdout: true) do
      {:ok, {output, 0}} -> judge(output)
      {:ok, {output, _code}} -> {:error, {:corrupt, String.slice(complaints(output), 0, 200)}}
      # ffmpeg never judged the file: none of these may read as a corrupt verdict.
      {:error, :timeout} -> {:error, {:unchecked, :timeout}}
      {:error, {:exit, :enoent}} -> {:error, {:unchecked, :tool_missing}}
      {:error, {:exit, reason}} -> {:error, {:unchecked, inspect(reason)}}
    end
  end

  defp judge(output) do
    declared = declared_us(output)
    decoded = decoded_us(output)
    errors = errors(output)

    cond do
      declared - decoded > @missing_us and (errors != "" or length_of_the_song?(output)) ->
        heard = "Só #{clock(decoded)} de #{clock(declared)} tocam."
        {:error, {:corrupt, String.slice(String.trim("#{heard}\n#{errors}"), 0, 200)}}

      declared > 0 and decoded - declared > @missing_us and errors == "" and
          String.contains?(output, "progress=end") ->
        {:ok, div(decoded, 1_000)}

      true ->
        :ok
    end
  end

  # Guessed from the bitrate, the length of a VBR file can be off by minutes, and the
  # picture of a clip can outlast its song. Those count only with a decoder error.
  defp length_of_the_song?(output) do
    not String.contains?(output, "Estimating duration") and
      not Regex.match?(~r/Stream #0.*: Video: (?!.*\(attached pic\))/, output)
  end

  # 0 when the container declares nothing, which leaves nothing to compare.
  defp declared_us(output) do
    case Regex.run(~r/^(?:\[info\])?\s*Duration: (\d+):(\d+):(\d+)\.(\d\d)/m, output) do
      [_ | parts] ->
        [h, m, s, cs] = Enum.map(parts, &String.to_integer/1)
        (((h * 60 + m) * 60 + s) * 100 + cs) * 10_000

      nil ->
        0
    end
  end

  defp decoded_us(output) do
    case ~r/^out_time_us=(\d+)/m |> Regex.scan(output) |> List.last() do
      [_, us] -> String.to_integer(us)
      nil -> 0
    end
  end

  defp complaints(output) do
    case errors(output) do
      "" -> output
      errors -> errors
    end
  end

  defp errors(output) do
    output
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ ~r/\[(error|fatal)\]/))
    |> Enum.join("\n")
  end

  defp clock(us) do
    s = div(us, 1_000_000)
    "#{div(s, 60)}:#{s |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end

  defp timeout, do: config()[:timeout_ms] || @default_timeout_ms

  defp config, do: Application.get_env(:beatgrid, __MODULE__, [])
end
