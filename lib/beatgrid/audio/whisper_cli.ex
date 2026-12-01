defmodule Beatgrid.Audio.WhisperCli do
  @moduledoc """
  Offline Portuguese lyric transcription using ffmpeg and whisper.cpp. A private
  temporary directory holds one mono 16 kHz PCM file and the recognizer's JSON.
  A track longer than 30 minutes is rejected before inference.

  Whisper's lines touch each other, so their ends cannot say where the singer
  stops. After inference `priv/scripts/voice_gaps.py` separates the voice from the
  repeating accompaniment (librosa REPET-SIM) on the same PCM and adds to each line
  `"voice_end_ms"` (within 600 ms of Whisper's end) and `"gap_ms"` (how long the
  voice stays silent after it). That step is best effort: when Python, librosa or
  the script fails, Whisper's lines are returned as they are.
  """
  @behaviour Beatgrid.Audio.LyricTranscriber

  alias Beatgrid.Audio.PythonEnv
  alias Beatgrid.{Cli, Error}

  require Logger

  @default_model "~/.cache/beatgrid/whisper/ggml-large-v3-turbo-q5_0.bin"
  @max_seconds 30 * 60
  @pcm_bytes_per_second 16_000 * 2
  @timeout_ms :timer.minutes(15)
  @max_json_bytes 4 * 1024 * 1024
  # A segment spanning most of a 30 s decoding window is an instrumental stretch
  # whose start Whisper cannot place; its text belongs to the window's last seconds.
  @max_line_ms 20_000
  # The script searches this far around Whisper's end; anything farther is not its answer.
  @voice_search_ms 600
  @voice_timeout_ms :timer.minutes(3)

  @impl true
  def transcribe(path) do
    opts = Application.get_env(:beatgrid, __MODULE__, [])
    model = Path.expand(opts[:model] || @default_model)
    deadline = System.monotonic_time(:millisecond) + (opts[:timeout_ms] || @timeout_ms)

    with :ok <- regular(path, :missing_audio, "Arquivo de áudio indisponível."),
         :ok <- regular(model, :missing_model, "Modelo local do Whisper indisponível."),
         {:ok, ffmpeg} <- executable(opts[:ffmpeg] || "ffmpeg"),
         {:ok, whisper} <- executable(opts[:executable] || "whisper-cli") do
      in_workspace(opts[:tmp_root] || System.tmp_dir(), fn dir ->
        transcribe_in(dir, Path.expand(path), ffmpeg, whisper, model, deadline)
      end)
    end
  end

  defp transcribe_in(dir, path, ffmpeg, whisper, model, deadline) do
    wav = Path.join(dir, "audio.wav")
    prefix = Path.join(dir, "transcript")

    with :ok <- decode(ffmpeg, path, wav, deadline),
         {:ok, duration_limit} <- decoded_duration_limit(wav),
         :ok <- infer(whisper, model, wav, prefix, deadline),
         {:ok, lines} <- read_lines(prefix <> ".json", duration_limit) do
      {:ok, locate_voice(lines, dir, wav, deadline)}
    end
  end

  defp decode(ffmpeg, source, wav, deadline) do
    # Decode one extra second so an oversized recording cannot silently become
    # a successful, truncated transcript.
    args =
      ~w(-nostdin -hide_banner -loglevel error -threads 1 -protocol_whitelist file -i) ++
        [source] ++
        ~w(-map 0:a:0 -map_metadata -1 -vn -ac 1 -ar 16000 -c:a pcm_s16le -t) ++
        [Integer.to_string(@max_seconds + 1), "-f", "wav", wav]

    run(
      ffmpeg,
      args,
      min(deadline, System.monotonic_time(:millisecond) + :timer.minutes(2)),
      :decode_failed
    )
  end

  defp decoded_duration_limit(wav) do
    case File.stat(wav) do
      {:ok, %{size: size}} when size > @max_seconds * @pcm_bytes_per_second + 4096 ->
        error(:track_too_long, "A faixa ultrapassa o limite de 30 minutos.")

      {:ok, %{size: size}} when size > 44 ->
        {:ok, div(size * 1000, @pcm_bytes_per_second)}

      _missing_or_empty ->
        error(:decode_failed, "O arquivo não contém áudio decodificável.")
    end
  end

  defp infer(whisper, model, wav, prefix, deadline) do
    args = [
      "-np",
      "-sns",
      "-m",
      model,
      "-l",
      "pt",
      "-ml",
      "80",
      "-sow",
      "-oj",
      "-of",
      prefix,
      "-f",
      wav
    ]

    run(whisper, args, deadline, :transcription_failed)
  end

  defp run(command, args, deadline, failure) do
    remaining = deadline - System.monotonic_time(:millisecond)

    result =
      if remaining > 0,
        do: Cli.command(command, args, remaining, stderr_to_stdout: true),
        else: {:error, :timeout}

    case result do
      {:ok, {_output, 0}} ->
        :ok

      {:error, :timeout} ->
        error(:timeout, "O processamento local excedeu o tempo disponível.")

      {:ok, {_output, status}} ->
        error(failure, "Falha no processamento local.", %{status: status})

      {:error, _reason} ->
        error(failure, "O processo local não foi concluído.")
    end
  end

  defp read_lines(path, duration_limit) do
    with {:ok, %{size: size}} when size <= @max_json_bytes <- File.stat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, %{"transcription" => rows}} when is_list(rows) <- Jason.decode(bytes) do
      collect_lines(rows, duration_limit, [])
    else
      _ -> invalid_output()
    end
  end

  defp collect_lines([], _duration_limit, lines), do: {:ok, Enum.reverse(lines)}

  defp collect_lines(
         [%{"offsets" => %{"from" => ms, "to" => stop}, "text" => text} | rest],
         limit,
         lines
       )
       when is_integer(ms) and ms >= 0 and ms < limit and is_integer(stop) and stop >= ms and
              is_binary(text) do
    label = String.trim(text)

    if stop - ms <= @max_line_ms and Regex.match?(~r/\p{L}/u, label) and
         not Regex.match?(~r/^\[.*\]$/u, label) do
      collect_lines(rest, limit, [%{"ms" => ms, "end_ms" => stop, "label" => label} | lines])
    else
      collect_lines(rest, limit, lines)
    end
  end

  defp collect_lines([_malformed | rest], limit, lines), do: collect_lines(rest, limit, lines)

  defp invalid_output,
    do: error(:invalid_transcript, "O Whisper não retornou trechos com horários válidos.")

  defp locate_voice([], _dir, _wav, _deadline), do: []

  defp locate_voice(lines, dir, wav, deadline) do
    json = Path.join(dir, "lines.json")
    opts = Application.get_env(:beatgrid, __MODULE__, [])
    remaining = min(deadline - System.monotonic_time(:millisecond), @voice_timeout_ms)
    script = Application.app_dir(:beatgrid, "priv/scripts/voice_gaps.py")

    with true <- remaining > 0,
         {:ok, python} <- executable(opts[:python] || "python3"),
         :ok <- File.write(json, Jason.encode!(lines)),
         {:ok, {output, 0}} <-
           Cli.command(python, [script, wav, json], remaining, env: PythonEnv.single_thread()),
         {:ok, located} when length(located) == length(lines) <- located_lines(output) do
      Enum.zip_with(lines, located, &trusted_voice/2)
    else
      failure ->
        Logger.warning("lyric voice ends unavailable: #{inspect(failure, limit: 5)}")
        lines
    end
  end

  defp located_lines(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(:no_result, fn row ->
      case Jason.decode(row) do
        {:ok, %{"lines" => located}} when is_list(located) -> {:ok, located}
        _other -> nil
      end
    end)
  end

  defp trusted_voice(%{"end_ms" => stop} = line, located) when is_map(located) do
    case keep(
           line,
           located,
           "voice_end_ms",
           &(&1 >= line["ms"] and abs(&1 - stop) <= @voice_search_ms)
         ) do
      # The rest is measured from the voice end: no trusted end, no rest.
      %{"voice_end_ms" => _} = voiced -> keep(voiced, located, "gap_ms", &(&1 >= 0))
      unvoiced -> unvoiced
    end
  end

  defp trusted_voice(line, _located), do: line

  defp keep(line, located, key, valid?) do
    case located[key] do
      value when is_integer(value) -> if valid?.(value), do: Map.put(line, key, value), else: line
      _missing -> line
    end
  end

  defp executable(name) do
    case System.find_executable(name) do
      nil ->
        error(:missing_executable, "Ferramenta local indisponível.", %{
          executable: Path.basename(name)
        })

      path ->
        {:ok, path}
    end
  end

  defp regular(path, code, message) do
    if File.regular?(path), do: :ok, else: error(code, message)
  end

  defp in_workspace(nil, _fun), do: workspace_error()

  defp in_workspace(root, fun) do
    dir =
      Path.join(
        root,
        "beatgrid-lyrics-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      )

    case File.mkdir(dir) do
      :ok ->
        # A worker killed during inference cannot run its own after clause.
        caller = self()
        cleaner = spawn(fn -> cleanup_on_exit(caller, dir) end)

        try do
          case File.chmod(dir, 0o700) do
            :ok -> fun.(dir)
            {:error, _} -> workspace_error()
          end
        after
          File.rm_rf(dir)
          send(cleaner, :closed)
        end

      {:error, _} ->
        workspace_error()
    end
  end

  defp cleanup_on_exit(caller, dir) do
    ref = Process.monitor(caller)

    receive do
      {:DOWN, ^ref, :process, ^caller, _} -> File.rm_rf(dir)
      :closed -> :ok
    end
  end

  defp workspace_error,
    do: error(:workspace_error, "Não foi possível preparar os arquivos temporários.")

  defp error(code, message, details \\ %{}), do: {:error, Error.new(code, message, details)}
end
