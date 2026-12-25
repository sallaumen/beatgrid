defmodule Beatgrid.Audio.WhisperCliTest do
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.{LyricTranscriber, LyricTranscriberMock, WhisperCli}
  alias Beatgrid.Error

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    original = Application.get_env(:beatgrid, WhisperCli)

    on_exit(fn ->
      if original,
        do: Application.put_env(:beatgrid, WhisperCli, original),
        else: Application.delete_env(:beatgrid, WhisperCli)
    end)

    audio = Path.join(dir, "Sanfona e voz; take 1.mp3")
    model = Path.join(dir, "Portuguese model.bin")
    File.write!(audio, "original recording")
    File.write!(model, "fixture model")
    {:ok, dir: dir, audio: audio, model: model}
  end

  test "decodes locally and turns Portuguese JSON offsets into editable lines", ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=4 2>/dev/null
      """)

    infer =
      executable(ctx.dir, "whisper", ~S"""
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -of) prefix="$2"; shift ;;
          -f) [ -s "$2" ] || exit 20; shift ;;
          -m) [ -f "$2" ] || exit 21; shift ;;
          -l) [ "$2" = pt ] || exit 22; shift ;;
        esac
        shift
      done
      printf '%s' '{"transcription":[{"offsets":{"from":0,"to":29980},"text":"Intro"},{"offsets":{"from":810,"to":2380},"text":"  Vem dançar!  "}]}' > "$prefix.json"
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: infer,
      ffmpeg: decode,
      tmp_root: ctx.dir,
      python: "beatgrid-test-without-python"
    )

    assert {:ok, [%{"ms" => 810, "end_ms" => 2380, "label" => "Vem dançar!"}]} =
             WhisperCli.transcribe(ctx.audio)

    assert File.read!(ctx.audio) == "original recording"
    assert Path.wildcard(Path.join(ctx.dir, "beatgrid-lyrics-*")) == []
  end

  describe "locating the voice" do
    setup ctx do
      decode =
        executable(ctx.dir, "ffmpeg", ~S"""
        for last do :; done
        dd if=/dev/zero of="$last" bs=32000 count=4 2>/dev/null
        """)

      infer =
        executable(ctx.dir, "whisper", ~S"""
        while [ "$#" -gt 0 ]; do
          case "$1" in -of) prefix="$2"; shift ;; esac
          shift
        done
        printf '%s' '{"transcription":[{"offsets":{"from":810,"to":2380},"text":"Vem dançar"},{"offsets":{"from":2380,"to":3900},"text":"comigo"}]}' > "$prefix.json"
        """)

      put = fn python ->
        Application.put_env(:beatgrid, WhisperCli,
          model: ctx.model,
          executable: infer,
          ffmpeg: decode,
          python: python,
          tmp_root: ctx.dir
        )
      end

      {:ok, put: put}
    end

    test "each line learns where the voice stops and how long it stays silent", ctx do
      ctx.put.(
        executable(ctx.dir, "python", ~S"""
        case "$1" in */voice_gaps.py) ;; *) exit 30 ;; esac
        [ "$OMP_NUM_THREADS" = 1 ] && [ "$NUMBA_NUM_THREADS" = 1 ] || exit 33
        [ -s "$2" ] || exit 31
        grep -q '"end_ms":3900' "$3" || exit 32
        echo "librosa warning on stderr" >&2
        printf '%s\n' '{"lines":[{"ms":810,"end_ms":2380,"label":"Vem dançar","voice_end_ms":2290,"gap_ms":0},{"ms":2380,"end_ms":3900,"label":"comigo","voice_end_ms":3640,"gap_ms":1450}]}'
        """)
      )

      assert {:ok,
              [
                %{"ms" => 810, "end_ms" => 2380, "voice_end_ms" => 2290, "gap_ms" => 0},
                %{"ms" => 2380, "end_ms" => 3900, "voice_end_ms" => 3640, "gap_ms" => 1450}
              ]} = WhisperCli.transcribe(ctx.audio)
    end

    test "Whisper's lines stand when the voice cannot be separated", ctx do
      ctx.put.(executable(ctx.dir, "python", "echo 'No module named librosa' >&2; exit 1\n"))

      assert {:ok, [%{"end_ms" => 2380} = first, %{"end_ms" => 3900} = second]} =
               WhisperCli.transcribe(ctx.audio)

      refute Map.has_key?(first, "voice_end_ms")
      refute Map.has_key?(second, "gap_ms")
    end

    test "a voice end far from its line, a negative gap or a reshaped list is not trusted", ctx do
      ctx.put.(
        executable(ctx.dir, "python", ~S"""
        printf '%s\n' '{"lines":[{"voice_end_ms":9000,"gap_ms":200},{"voice_end_ms":3700,"gap_ms":-5}]}'
        """)
      )

      assert {:ok, [first, second]} = WhisperCli.transcribe(ctx.audio)
      # The rest is measured from the voice end: without that end it means nothing.
      assert first == %{"ms" => 810, "end_ms" => 2380, "label" => "Vem dançar"}

      assert second == %{
               "ms" => 2380,
               "end_ms" => 3900,
               "label" => "comigo",
               "voice_end_ms" => 3700
             }

      ctx.put.(
        executable(ctx.dir, "python", ~S"""
        printf '%s\n' '{"lines":[{"voice_end_ms":2300}]}'
        """)
      )

      assert {:ok, [%{"end_ms" => 2380} = only, _]} = WhisperCli.transcribe(ctx.audio)
      refute Map.has_key?(only, "voice_end_ms")
    end
  end

  test "a line starts on its first aligned word and its last word guides the voice step", ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=40 2>/dev/null
      """)

    # The segment opens on Whisper's 30 s window (0 ms); DTW anchors "Te" in the intro
    # (13.4 s) but its own second half "u" at 21.3 s, where the singer enters;
    # flash attention must be off for DTW, and its heads named.
    infer =
      executable(ctx.dir, "whisper", ~S"""
      case " $* " in *" -nfa -dtw large.v3.turbo "*) ;; *) exit 40 ;; esac
      case " $* " in *" -ojf "*) ;; *) exit 41 ;; esac
      case " $* " in *" -mc 0 "*) ;; *) exit 43 ;; esac
      while [ "$#" -gt 0 ]; do
        case "$1" in -of) prefix="$2"; shift ;; esac
        shift
      done
      printf '%s' '{"transcription":[{"offsets":{"from":0,"to":30000},"text":" Teu amor foi uma chama","tokens":[{"text":"[_BEG_]","t_dtw":-1},{"text":" Te","t_dtw":1342},{"text":"u","t_dtw":2130},{"text":" amor","t_dtw":2160},{"text":" foi","t_dtw":2186},{"text":" uma","t_dtw":2218},{"text":" chama","t_dtw":2326},{"text":"[_TT_1164]","t_dtw":-1}]},{"offsets":{"from":30000,"to":36000},"text":" Sem DTW","tokens":[{"text":" Sem","t_dtw":-1}]}]}' > "$prefix.json"
      """)

    python =
      executable(ctx.dir, "python", ~S"""
      grep -q '"last_word_ms":23260' "$3" || exit 42
      printf '%s
      ' '{"lines":[{"voice_end_ms":24100,"gap_ms":5000},{"voice_end_ms":30100}]}'
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: infer,
      ffmpeg: decode,
      python: python,
      tmp_root: ctx.dir
    )

    assert {:ok, [first, second]} = WhisperCli.transcribe(ctx.audio)

    # Whisper ran the line to the next window; the voice stops 0.8 s after the last word's
    # onset, 5.9 s before that end: trusted only because the word is aligned. A line
    # without one keeps the ±600 ms rule. The private onset never reaches the stored line.
    assert first == %{
             "ms" => 21_300,
             "end_ms" => 30_000,
             "label" => "Teu amor foi uma chama",
             "voice_end_ms" => 24_100,
             "gap_ms" => 5_000
           }

    assert second == %{"ms" => 30_000, "end_ms" => 36_000, "label" => "Sem DTW"}
  end

  test "words far apart become two lines, and a repetition pointing back at earlier audio keeps its own start",
       ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=40 2>/dev/null
      """)

    # "Ai, ai" then twelve seconds of sanfona then "Lá vem": one segment, two lines.
    infer =
      executable(ctx.dir, "whisper", ~S"""
      while [ "$#" -gt 0 ]; do
        case "$1" in -of) prefix="$2"; shift ;; esac
        shift
      done
      printf '%s' '{"transcription":[{"offsets":{"from":1000,"to":20000},"text":" Ai, ai Lá vem","tokens":[{"text":" Ai","t_dtw":150},{"text":",","t_dtw":160},{"text":" ai","t_dtw":210},{"text":" Lá","t_dtw":1450},{"text":" vem","t_dtw":1480}]},{"offsets":{"from":20000,"to":22000},"text":" Lá vem","tokens":[{"text":" Lá","t_dtw":1450},{"text":" vem","t_dtw":1480}]}]}' > "$prefix.json"
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: infer,
      ffmpeg: decode,
      python: "beatgrid-test-without-python",
      tmp_root: ctx.dir
    )

    assert {:ok, lines} = WhisperCli.transcribe(ctx.audio)

    assert lines == [
             %{"ms" => 1_500, "end_ms" => 14_500, "label" => "Ai, ai"},
             %{"ms" => 14_500, "end_ms" => 20_000, "label" => "Lá vem"},
             %{"ms" => 20_000, "end_ms" => 22_000, "label" => "Lá vem"}
           ]
  end

  test "a verse written as one segment becomes one line per sung phrase", ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=60 2>/dev/null
      """)

    # Three phrases of ~3 s, one comma too early to cut ("bem," after 1 s).
    infer =
      executable(ctx.dir, "whisper", ~S"""
      while [ "$#" -gt 0 ]; do
        case "$1" in -of) prefix="$2"; shift ;; esac
        shift
      done
      printf '%s' '{"transcription":[{"offsets":{"from":30000,"to":49000},"text":" Meu bem, por você muito sofri, por você muito chorei, amar foi minha ruína.","tokens":[{"text":" Meu","t_dtw":3010},{"text":" bem","t_dtw":3060},{"text":",","t_dtw":3080},{"text":" por","t_dtw":3110},{"text":" você","t_dtw":3150},{"text":" muito","t_dtw":3200},{"text":" sofri","t_dtw":3250},{"text":",","t_dtw":3290},{"text":" por","t_dtw":3340},{"text":" você","t_dtw":3380},{"text":" muito","t_dtw":3430},{"text":" chorei","t_dtw":3480},{"text":",","t_dtw":3530},{"text":" amar","t_dtw":3640},{"text":" foi","t_dtw":3690},{"text":" minha","t_dtw":3730},{"text":" ruína","t_dtw":3780},{"text":".","t_dtw":3840}]}]}' > "$prefix.json"
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: infer,
      ffmpeg: decode,
      python: "beatgrid-test-without-python",
      tmp_root: ctx.dir
    )

    assert {:ok, lines} = WhisperCli.transcribe(ctx.audio)

    assert Enum.map(lines, &{&1["ms"], &1["end_ms"], &1["label"]}) == [
             {30_100, 33_400, "Meu bem, por você muito sofri"},
             {33_400, 36_400, "Por você muito chorei"},
             {36_400, 49_000, "Amar foi minha ruína."}
           ]
  end

  test "subtitle credits and stock phrases Whisper writes over an instrumental are not lyrics",
       ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=40 2>/dev/null
      """)

    infer =
      executable(ctx.dir, "whisper", ~S"""
      while [ "$#" -gt 0 ]; do
        case "$1" in -of) prefix="$2"; shift ;; esac
        shift
      done
      printf '%s' '{"transcription":[{"offsets":{"from":0,"to":2000},"text":" A CIDADE NO BRASIL"},{"offsets":{"from":2000,"to":4000},"text":" Legenda por Sônia Ruberti"},{"offsets":{"from":4000,"to":6000},"text":" Transcrição e Legendas Pedro Negri"},{"offsets":{"from":6000,"to":7000},"text":" Música"},{"offsets":{"from":8000,"to":10000},"text":" Música boa no salão"},{"offsets":{"from":10000,"to":12000},"text":" Vem pra cidade, morena"},{"offsets":{"from":14000,"to":16000},"text":" Se inscreva no canal e ative o sininho."},{"offsets":{"from":18000,"to":20000},"text":" Acesse o nosso site www.mesmerism.info"},{"offsets":{"from":22000,"to":23000},"text":" Inscreva no canal"}]}' > "$prefix.json"
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: infer,
      ffmpeg: decode,
      python: "beatgrid-test-without-python",
      tmp_root: ctx.dir
    )

    assert {:ok, lines} = WhisperCli.transcribe(ctx.audio)
    assert Enum.map(lines, & &1["label"]) == ["Música boa no salão", "Vem pra cidade, morena"]
  end

  test "a capital Whisper wrote without punctuation starts a new phrase, a name does not",
       ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=60 2>/dev/null
      """)

    # Measured on a -3 dB copy: the commas of the first take were gone, the capitals stayed.
    infer =
      executable(ctx.dir, "whisper", ~S"""
      while [ "$#" -gt 0 ]; do
        case "$1" in -of) prefix="$2"; shift ;; esac
        shift
      done
      printf '%s' '{"transcription":[{"offsets":{"from":30000,"to":39000},"text":" Vê o horizonte deitar no chão Pra acalmar o coração no Piauí Maria canta Lá o mundo","tokens":[{"text":" Vê","t_dtw":3000},{"text":" o","t_dtw":3040},{"text":" horizonte","t_dtw":3080},{"text":" deitar","t_dtw":3200},{"text":" no","t_dtw":3260},{"text":" chão","t_dtw":3290},{"text":" Pra","t_dtw":3300},{"text":" acalmar","t_dtw":3340},{"text":" o","t_dtw":3400},{"text":" coração","t_dtw":3430},{"text":" no","t_dtw":3520},{"text":" Piauí","t_dtw":3560},{"text":" Maria","t_dtw":3620},{"text":" canta","t_dtw":3660},{"text":" Lá","t_dtw":3700},{"text":" o","t_dtw":3740},{"text":" mundo","t_dtw":3780}]}]}' > "$prefix.json"
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: infer,
      ffmpeg: decode,
      python: "beatgrid-test-without-python",
      tmp_root: ctx.dir
    )

    assert {:ok, lines} = WhisperCli.transcribe(ctx.audio)

    assert Enum.map(lines, &{&1["ms"], &1["end_ms"], &1["label"]}) == [
             {30_000, 33_000, "Vê o horizonte deitar no chão"},
             {33_000, 37_000, "Pra acalmar o coração no Piauí Maria canta"},
             {37_000, 39_000, "Lá o mundo"}
           ]
  end

  test "a malformed row is skipped without discarding the rest of the transcript", ctx do
    decode =
      executable(ctx.dir, "ffmpeg", ~S"""
      for last do :; done
      dd if=/dev/zero of="$last" bs=32000 count=4 2>/dev/null
      """)

    rows =
      ~s({"offsets":{"from":900000000,"to":900000100},"text":"Fora"},) <>
        ~s({"offsets":{"from":500,"to":100},"text":"Invertido"},) <>
        ~s({"offsets":{"from":600,"to":700}},"solto",) <>
        ~s({"offsets":{"from":810,"to":2380},"text":"Vem"})

    for {json, expected} <- [
          {~s({"transcription":[#{rows}]}),
           {:ok, [%{"ms" => 810, "end_ms" => 2380, "label" => "Vem"}]}},
          {~s({"transcription":[]}), {:ok, []}},
          {~s({"transcription":[{"offsets":{"from":0,"to":10},"text":"[Intro]"}]}), {:ok, []}},
          {~s({"transcription":[{"text":"incomplete"}]}), :invalid_transcript},
          {~s({"transcription":[{"offsets":{"from":500,"to":100},"text":"Invertido"}]}),
           :invalid_transcript},
          {~s({"transcription":[{"text":"partial"), :transcription_failed},
          {~s({"transcription":{}}), :invalid_transcript}
        ] do
      File.write!(Path.join(ctx.dir, "result.json"), json)

      infer =
        executable(ctx.dir, "whisper", ~s"""
        while [ "$#" -gt 0 ]; do
          case "$1" in -of) prefix="$2"; shift ;; esac
          shift
        done
        cp "#{Path.join(ctx.dir, "result.json")}" "$prefix.json"
        """)

      Application.put_env(:beatgrid, WhisperCli,
        model: ctx.model,
        executable: infer,
        ffmpeg: decode,
        python: executable(ctx.dir, "python", "exit 1\n"),
        tmp_root: ctx.dir
      )

      case expected do
        {:ok, lines} -> assert {:ok, ^lines} = WhisperCli.transcribe(ctx.audio)
        code -> assert {:error, %Error{code: ^code}} = WhisperCli.transcribe(ctx.audio)
      end
    end
  end

  test "the application port dispatches to its configured adapter", %{audio: audio} do
    Mox.expect(LyricTranscriberMock, :transcribe, fn ^audio -> {:ok, []} end)
    assert {:ok, []} = LyricTranscriber.transcribe(audio)
    Mox.verify!()
  end

  test "missing audio, model and executable have distinct setup errors", ctx do
    absent = Path.join(ctx.dir, "missing")
    Application.put_env(:beatgrid, WhisperCli, model: absent)
    assert {:error, %Error{code: :missing_audio}} = WhisperCli.transcribe(absent)
    assert {:error, %Error{code: :missing_model}} = WhisperCli.transcribe(ctx.audio)
    Application.put_env(:beatgrid, WhisperCli, model: ctx.model, ffmpeg: absent)
    assert {:error, %Error{code: :missing_executable}} = WhisperCli.transcribe(ctx.audio)
  end

  test "a full workspace is retryable without exposing decoder diagnostics", ctx do
    for {message, code} <- [
          {"Error writing trailer: No space left on device", :workspace_error},
          {"Error closing file: Disk quota exceeded", :workspace_error},
          {"No space left on device.mp3: Invalid data found when processing input",
           :decode_failed}
        ] do
      decoder =
        executable(ctx.dir, "ffmpeg", """
        echo "private source: #{message}" >&2
        exit 1
        """)

      Application.put_env(:beatgrid, WhisperCli,
        model: ctx.model,
        executable: decoder,
        ffmpeg: decoder,
        tmp_root: ctx.dir
      )

      assert {:error, %Error{code: ^code} = error} = WhisperCli.transcribe(ctx.audio)
      refute inspect(error) =~ "private source"
      assert Path.wildcard(Path.join(ctx.dir, "beatgrid-lyrics-*")) == []
    end
  end

  test "a partial decode, malformed result or exceeded deadline leaves no working files", ctx do
    broken = executable(ctx.dir, "broken", "exit 3")

    good =
      executable(ctx.dir, "decode", ~S"""
      for target do :; done
      dd if=/dev/zero of="$target" bs=1024 count=1 2>/dev/null
      """)

    no_json = executable(ctx.dir, "whisper", "exit 0")

    for {decoder, engine, timeout, code} <- [
          {broken, no_json, 3_000, :decode_failed},
          {good, broken, 3_000, :transcription_failed},
          {good, no_json, 3_000, :invalid_transcript},
          {good, no_json, 0, :timeout}
        ] do
      Application.put_env(:beatgrid, WhisperCli,
        model: ctx.model,
        executable: engine,
        ffmpeg: decoder,
        timeout_ms: timeout,
        tmp_root: ctx.dir,
        python: "beatgrid-test-without-python"
      )

      assert {:error, %Error{code: ^code}} = WhisperCli.transcribe(ctx.audio)
      assert Path.wildcard(Path.join(ctx.dir, "beatgrid-lyrics-*")) == []
    end
  end

  test "a recording exceeding the decode limit is declined before inference", ctx do
    oversized =
      executable(ctx.dir, "long", ~S"""
      for target do :; done
      dd if=/dev/zero of="$target" bs=32000 count=1 seek=1800 2>/dev/null
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: oversized,
      ffmpeg: oversized,
      tmp_root: ctx.dir,
      python: "beatgrid-test-without-python"
    )

    assert {:error, %Error{code: :track_too_long}} = WhisperCli.transcribe(ctx.audio)
    assert Path.wildcard(Path.join(ctx.dir, "beatgrid-lyrics-*")) == []
  end

  test "killing the caller during decode removes its partial recording", ctx do
    waiting =
      executable(ctx.dir, "ffmpeg", ~S"""
      for target do :; done
      printf 'partial audio' > "$target"
      exec sleep 20
      """)

    Application.put_env(:beatgrid, WhisperCli,
      model: ctx.model,
      executable: waiting,
      ffmpeg: waiting,
      tmp_root: ctx.dir,
      python: "beatgrid-test-without-python"
    )

    {pid, ref} = spawn_monitor(fn -> WhisperCli.transcribe(ctx.audio) end)
    on_exit(fn -> Process.exit(pid, :kill) end)

    workspaces = Path.join(ctx.dir, "beatgrid-lyrics-*")
    wait_until(fn -> Path.wildcard(Path.join(workspaces, "audio.wav")) != [] end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    wait_until(fn -> Path.wildcard(workspaces) == [] end)
  end

  defp wait_until(check, tries \\ 200)
  defp wait_until(check, 0), do: assert(check.())

  defp wait_until(check, tries) do
    unless check.() do
      Process.sleep(10)
      wait_until(check, tries - 1)
    end
  end

  defp executable(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nset -eu\n" <> body)
    File.chmod!(path, 0o700)
    path
  end
end
