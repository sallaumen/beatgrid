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
