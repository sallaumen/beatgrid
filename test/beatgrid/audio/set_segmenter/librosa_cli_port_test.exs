defmodule Beatgrid.Audio.SetSegmenter.LibrosaCliPortTest do
  # Exercises the real command streaming path, which the mocked
  # SetSegmenter and the python smoke test never cover. This is the path where the
  # binary-vs-charlist :env bug lived. Uses a fake `sh` "script" emitting the line
  # protocol, so it's hermetic (no python/librosa/ffmpeg, no network).
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.SetSegmenter.LibrosaCli

  @key Beatgrid.Audio.SetSegmenter.LibrosaCli
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    fake = Path.join(dir, "segmenter.sh")

    File.write!(fake, """
    #!/bin/sh
    [ "$OMP_NUM_THREADS" = "1" ] || exit 16
    [ "$OPENBLAS_NUM_THREADS" = "1" ] || exit 17
    if [ "$1" = "--mode" ]; then
      echo '{"candidates": [{"start_ms": 300000, "strength": 0.9}]}'
    else
      echo '{"progress": {"stage": "segments", "done": 1, "total": 1}}'
      echo '{"segments": [{"start_ms": 0, "end_ms": 1000, "bpm": 120.0, "key": 7, "mode": 1}]}'
    fi
    """)

    prev = Application.get_env(:beatgrid, @key)
    Application.put_env(:beatgrid, @key, python: "/bin/sh", script: fake)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:beatgrid, @key, prev),
        else: Application.delete_env(:beatgrid, @key)
    end)

    %{script: fake}
  end

  test "analyze/3 runs the script via a Port, parses segments, and dispatches progress live" do
    parent = self()
    on_progress = fn p -> send(parent, {:tick, self(), p}) end

    assert {:ok, [seg]} = LibrosaCli.analyze("x.mp3", [], on_progress: on_progress)
    assert seg.start_ms == 0 and seg.end_ms == 1000 and seg.bpm == 120.0 and seg.key == 7
    assert_received {:tick, ^parent, %{stage: "segments", done: 1, total: 1}}
  end

  test "dj_candidates/1 runs the script via a Port and parses candidates" do
    assert {:ok, [%{start_ms: 300_000, strength: 0.9}]} = LibrosaCli.dj_candidates("x.mp3")
  end

  test "progress is delivered before the command completes, even across fragmented lines", %{
    script: script,
    tmp_dir: dir
  } do
    release = Path.join(dir, "continue")

    File.write!(script, """
    printf '{"progress":{"sta'
    /bin/sleep 0.05
    printf 'ge":"segments","done":1,"total":2}}\\n{"progress":{"stage":"segments","done":2,"total":2}}\\n'
    # Wait for the test to observe the progress records, with a finite upper bound.
    n=0
    while [ ! -f "$1" ] && [ "$n" -lt 100 ]; do
      /bin/sleep 0.05
      n=$((n + 1))
    done
    printf '{"segments":[{"start_ms":0,"end_ms":1000,"bpm":120.0,"key":7,"mode":1}]}\\n'
    """)

    parent = self()

    {caller, monitor} =
      spawn_monitor(fn ->
        result = LibrosaCli.analyze(release, [], on_progress: &send(parent, {:tick, self(), &1}))
        send(parent, {:result, result})
      end)

    assert_receive {:tick, ^caller, %{stage: "segments", done: 1, total: 2}}, 2_000
    assert_receive {:tick, ^caller, %{stage: "segments", done: 2, total: 2}}, 2_000
    refute_received {:result, _}
    File.write!(release, "")
    assert_receive {:result, {:ok, [%{start_ms: 0, end_ms: 1000, bpm: 120.0}]}}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 2_000
  end

  test "an incomplete final protocol record is not accepted", %{script: script} do
    File.write!(script, ~s(printf '{"segments":[]}'))
    assert {:error, :no_final_line} = LibrosaCli.analyze("x.mp3", [])
  end

  test "a complete record followed by a partial replacement is not final", %{script: script} do
    File.write!(script, """
    echo '{"segments":[{"start_ms":0,"end_ms":1000,"bpm":null,"key":null,"mode":null}]}'
    printf '{"segments":'
    """)

    assert {:error, :no_final_line} = LibrosaCli.analyze("Ação [2].mp3", [])
  end

  test "a nonzero exit is reported even after a complete result", %{script: script} do
    File.write!(script, """
    printf '{"segments":[]}\\n'
    exit 7
    """)

    assert {:error, {:segment_exit, 7}} = LibrosaCli.analyze("x.mp3", [])
  end

  test "continuous progress does not prolong the command deadline", %{
    script: script,
    tmp_dir: dir
  } do
    marker = Path.join(dir, "late-output")

    File.write!(script, """
    /bin/sh -c '/bin/sleep 0.9; : > "$1"' fixture "$1" &
    child=$!
    for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      printf '{"progress":{"stage":"segments","done":1,"total":2}}\\n'
      /bin/sleep 0.05
    done
    wait "$child"
    printf '{"segments":[]}\\n'
    """)

    config = Application.get_env(:beatgrid, @key)
    Application.put_env(:beatgrid, @key, Keyword.put(config, :run_timeout_ms, 400))
    parent = self()

    assert {:error, :segment_timeout} =
             LibrosaCli.analyze(marker, [], on_progress: &send(parent, {:tick, &1}))

    assert_received {:tick, %{stage: "segments", done: 1, total: 2}}
    Process.sleep(1_100)
    refute File.exists?(marker)
  end

  test "an abandoned analysis prevents a late write by its child command", %{
    script: script,
    tmp_dir: dir
  } do
    marker = Path.join(dir, "late-output")

    File.write!(script, """
    /bin/sh -c '/bin/sleep 0.7; : > "$1"' fixture "$1" &
    child=$!
    printf '{"progress":{"stage":"segments","done":1,"total":2}}\\n'
    wait "$child"
    printf '{"segments":[]}\\n'
    """)

    parent = self()

    {caller, monitor} =
      spawn_monitor(fn ->
        LibrosaCli.analyze(marker, [], on_progress: &send(parent, {:tick, &1}))
      end)

    assert_receive {:tick, %{stage: "segments", done: 1, total: 2}}, 2_000
    Process.exit(caller, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :shutdown}, 2_000
    Process.sleep(900)
    refute File.exists?(marker)
  end

  test "a failing progress callback cancels the child and keeps the adapter error shape", %{
    script: script,
    tmp_dir: dir
  } do
    marker = Path.join(dir, "late-output")

    File.write!(script, """
    /bin/sh -c '/bin/sleep 0.7; : > "$1"' fixture "$1" &
    child=$!
    printf '{"progress":{"stage":"segments","done":1,"total":2}}\\n'
    wait "$child"
    printf '{"segments":[]}\\n'
    """)

    assert {:error, {:segment_exception, "progress callback failed"}} =
             LibrosaCli.analyze(marker, [],
               on_progress: fn _ -> raise "progress callback failed" end
             )

    Process.sleep(900)
    refute File.exists?(marker)
  end
end
