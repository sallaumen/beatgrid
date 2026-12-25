defmodule Beatgrid.Audio.WhisperCli do
  @moduledoc """
  Offline Portuguese lyric transcription using ffmpeg and whisper.cpp. A private
  temporary directory holds one mono 16 kHz PCM file and the recognizer's JSON.
  A track longer than 30 minutes is rejected before inference.

  Whisper's segments start on its 30 s decoding windows and touch each other, so
  neither edge says where the singer is. Inference therefore runs with DTW token
  alignment (`-dtw`, which needs flash attention off) and without text carried
  between windows (`-mc 0`; with it a long outro repeats the last line). From the
  aligned words each segment becomes lines: split where the words are more than
  4 s apart (an instrumental), cut at punctuation or before a capital starting a
  line once 2.5 s of a verse has been sung, each starting on its first word.

  After inference `priv/scripts/voice_gaps.py` separates the voice from the
  repeating accompaniment (librosa REPET-SIM) on the same PCM and adds to each line
  `"voice_end_ms"` (the first stop after its last word's onset, or within 600 ms
  of Whisper's end without one) and `"gap_ms"` (how long the voice stays silent
  after it). That step is best effort: when Python, librosa or the script fails,
  the lines are returned without them.
  """
  @behaviour Beatgrid.Audio.LyricTranscriber

  alias Beatgrid.Audio.PythonEnv
  alias Beatgrid.{Cli, Error, Workspace}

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
  # The DTW heads of the default model; another model needs its own preset (`:dtw`).
  @dtw_preset "large.v3.turbo"
  # Words this far apart are two lines with an instrumental between them, not one.
  @split_gap_ms 4_000
  # Without context Whisper writes a whole verse as one segment; it is cut at its
  # punctuation once a phrase this long has been sung.
  @min_phrase_ms 2_500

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
      # The last word's onset only guides the voice step; it is not part of a stored line.
      {:ok,
       lines |> locate_voice(dir, wav, deadline) |> Enum.map(&Map.delete(&1, "last_word_ms"))}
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
    dtw = Application.get_env(:beatgrid, __MODULE__, [])[:dtw] || @dtw_preset

    args = [
      "-np",
      "-sns",
      "-nfa",
      "-dtw",
      dtw,
      # No text carried between 30 s windows: over a long outro Whisper otherwise
      # repeats the last line (measured: one line stored 17 times).
      "-mc",
      "0",
      "-m",
      model,
      "-l",
      "pt",
      "-ojf",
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

      {:ok, {output, status}} ->
        # A failed write is retryable. Do not log local paths or tool output.
        if Regex.match?(
             ~r/(?:^|: )(?:No space left on device|Disk quota exceeded|Read-only file system)\r?$/m,
             output
           ) do
          workspace_error()
        else
          error(failure, "Falha no processamento local.", %{status: status})
        end

      {:error, _reason} ->
        workspace_error()
    end
  end

  defp read_lines(path, duration_limit) do
    with {:ok, %{size: size}} when size <= @max_json_bytes <- File.stat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, %{"transcription" => rows}} when is_list(rows) <- Jason.decode(bytes) do
      collect_lines(rows, duration_limit, [], rows == [])
    else
      {:error, %Jason.DecodeError{}} ->
        error(:transcription_failed, "O Whisper não concluiu o arquivo da transcrição.")

      {:error, :enoent} ->
        invalid_output()

      {:error, _} ->
        workspace_error()

      _ ->
        invalid_output()
    end
  end

  # A nonempty result made solely of malformed rows must not erase existing lines.
  defp collect_lines([], _duration_limit, _lines, false), do: invalid_output()
  defp collect_lines([], _duration_limit, lines, true), do: {:ok, Enum.reverse(lines)}

  defp collect_lines(
         [%{"offsets" => %{"from" => from, "to" => stop}, "text" => text} = row | rest],
         limit,
         lines,
         _valid?
       )
       when is_integer(from) and from >= 0 and from < limit and is_integer(stop) and
              stop >= from and is_binary(text) do
    pieces =
      row["tokens"]
      |> words(from, stop)
      |> split_at_gaps()
      |> Enum.flat_map(&split_at_phrases/1)
      |> to_lines(from, stop, text)
      |> Enum.filter(&lyric_line?/1)

    collect_lines(rest, limit, Enum.reverse(pieces, lines), true)
  end

  defp collect_lines([_malformed | rest], limit, lines, valid?),
    do: collect_lines(rest, limit, lines, valid?)

  # DTW places each token on the audio in 10 ms steps; a token with a leading
  # space starts a word, the rest of a word's tokens follow it. An onset outside
  # the segment is not trusted (a repetition points back at earlier audio).
  defp words(tokens, from, stop) when is_list(tokens) do
    tokens
    |> Enum.reduce([], fn
      %{"text" => "[" <> _}, acc ->
        acc

      %{"text" => " " <> _ = piece} = token, acc ->
        [{onset(token, from, stop), piece} | acc]

      %{"text" => piece} = token, [{at, word} | acc] when is_binary(piece) ->
        [{later_part(at, onset(token, from, stop)), word <> piece} | acc]

      %{"text" => piece} = token, [] when is_binary(piece) ->
        [{onset(token, from, stop), piece}]

      _malformed, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp words(_tokens, _from, _stop), do: []

  defp onset(%{"t_dtw" => t}, from, stop)
       when is_integer(t) and t * 10 >= from and t * 10 <= stop,
       do: t * 10

  defp onset(_token, _from, _stop), do: nil

  # One word is not sung over a second apart: a first token anchored that early sat
  # in the instrumental before the voice (measured "Te|u" 13.4 s / 21.3 s).
  defp later_part(at, next) when is_integer(at) and is_integer(next) and next - at > 1_000,
    do: next

  defp later_part(nil, next), do: next
  defp later_part(at, _next), do: at

  defp split_at_gaps(words) do
    words
    |> Enum.chunk_while(
      {[], nil},
      fn {at, _} = word, {piece, last} ->
        # `last` is set only once the piece holds an aligned word.
        if at && last && at - last > @split_gap_ms,
          do: {:cont, Enum.reverse(piece), {[word], at}},
          else: {:cont, {[word | piece], at || last}}
      end,
      fn
        {[], _} -> {:cont, {[], nil}}
        {piece, _} -> {:cont, Enum.reverse(piece), {[], nil}}
      end
    )
  end

  # A phrase ends on a word with punctuation, or before a capital Whisper wrote to start
  # a line without one (its punctuation varies between takes of the same audio, the
  # capitals hold); the time it took is measured to the next word's onset, so a held
  # last note counts.
  defp split_at_phrases(piece) do
    {phrases, current, _start} =
      piece
      |> Enum.zip(Enum.drop(piece, 1) ++ [nil])
      |> Enum.reduce({[], [], nil}, fn {{at, text} = word, next}, {done, current, start} ->
        start = start || at
        current = [word | current]
        {next_at, next_text} = next || {nil, nil}

        if is_integer(next_at) and is_integer(start) and next_at - start >= @min_phrase_ms and
             phrase_end?(text, next_text),
           do: {[Enum.reverse(current) | done], [], nil},
           else: {done, current, start}
      end)

    Enum.reverse(if current == [], do: phrases, else: [Enum.reverse(current) | phrases])
  end

  # A capital after these, or after another capital, is a name ("do Piauí", "meu Deus",
  # "a Rainha Elizabeth"), not a new line.
  @before_names ~w(a à o as os ao de da do das dos em na no nas nos pra pro para por pela pelo
                   com um uma e meu minha teu tua seu sua nosso nossa)

  defp phrase_end?(text, next_text) do
    word = String.trim(text)

    Regex.match?(~r/[,.;!?]$/u, word) or
      (capitalized?(next_text) and not capitalized?(word) and
         String.downcase(word) not in @before_names)
  end

  defp capitalized?(text) do
    case String.next_grapheme(String.trim_leading(text)) do
      {first, _rest} -> first != String.downcase(first)
      nil -> false
    end
  end

  defp to_lines(pieces, from, stop, text) do
    if Enum.any?(pieces, fn piece -> Enum.any?(piece, &elem(&1, 0)) end),
      do: aligned_lines(pieces, from, stop),
      # Without aligned words a segment is one line, as Whisper wrote it.
      else: [%{"ms" => from, "end_ms" => stop, "label" => String.trim(text)}]
  end

  defp aligned_lines(pieces, from, stop) do
    starts = Enum.map(pieces, &Enum.find_value(&1, fn {at, _} -> at end))
    ends = Enum.drop(starts, 1) ++ [stop]

    [pieces, starts, ends]
    |> Enum.zip()
    |> Enum.map(fn {piece, start, finish} ->
      # Only the first piece can lack an aligned word: a split always starts on one.
      ms = start || from
      last = piece |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1) |> List.last()
      label = piece |> Enum.map_join(&elem(&1, 1)) |> String.trim() |> phrase_label()
      line = %{"ms" => ms, "end_ms" => finish || stop, "label" => label}
      if last, do: Map.put(line, "last_word_ms", last), else: line
    end)
  end

  # A phrase cut from a verse drops the comma it was cut at and starts like a line.
  defp phrase_label(label) do
    label = String.trim_trailing(label, ",") |> String.trim_trailing(";")

    case String.next_grapheme(label) do
      {first, rest} -> String.upcase(first) <> rest
      nil -> label
    end
  end

  defp lyric_line?(%{"ms" => ms, "end_ms" => stop, "label" => label}) do
    stop >= ms and stop - ms <= @max_line_ms and Regex.match?(~r/\p{L}/u, label) and
      not Regex.match?(~r/^\[.*\]$/u, label) and not hallucination?(label)
  end

  # What Whisper writes over an instrumental, learned from subtitled video: credit
  # lines and a few stock phrases (measured: 80 of 2406 stored lines, 54 of them
  # "A CIDADE NO BRASIL"), plus the channel plugs measured on 2026-12-07 in about 70
  # of 876 recordings ("Se inscreva no canal", "Acesse o nosso site www…"). Nobody
  # sings these in a forró.
  @hallucinations ~r/\b(legenda(s|do|da)?|transcri[cç][aã]o|amara\.org|inscreva(-se)?|ative o sininho|acesse o nosso site|obrigad[oa] por assistir)\b|www\.|^(a )?cidade no brasil\.?$|^m[uú]sica\.?$/iu

  defp hallucination?(label), do: Regex.match?(@hallucinations, label)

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
    case keep(line, located, "voice_end_ms", &voice_end?(line, stop, &1)) do
      # The rest is measured from the voice end: no trusted end, no rest.
      %{"voice_end_ms" => _} = voiced -> keep(voiced, located, "gap_ms", &(&1 >= 0))
      unvoiced -> unvoiced
    end
  end

  defp trusted_voice(line, _located), do: line

  # Near Whisper's end, or (with the last word aligned) after that word's onset and
  # not past the end's search range.
  defp voice_end?(%{"last_word_ms" => last} = line, stop, value),
    do: value >= max(line["ms"], last) and value <= stop + @voice_search_ms

  defp voice_end?(line, stop, value),
    do: value >= line["ms"] and abs(value - stop) <= @voice_search_ms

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
    name = "beatgrid-lyrics-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    result =
      Workspace.within(Path.join(root, name), fn dir ->
        with :ok <- File.chmod(dir, 0o700), do: fun.(dir)
      end)

    case result do
      {:error, reason} when is_atom(reason) -> workspace_error()
      result -> result
    end
  end

  defp workspace_error,
    do: error(:workspace_error, "Não foi possível preparar os arquivos temporários.")

  defp error(code, message, details \\ %{}), do: {:error, Error.new(code, message, details)}
end
