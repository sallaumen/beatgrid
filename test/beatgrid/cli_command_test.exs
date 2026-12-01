defmodule Beatgrid.CliCommandTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Cli

  @moduletag :tmp_dir

  test "preserves argv, environment, output, status and closed stdin" do
    args = [
      "-c",
      ~s|if read -r _; then exit 1; fi; printf '%s:%s' "$1" "$BEATGRID_COMMAND_FIXTURE"; printf err >&2; exit 7|,
      "sh",
      "path with spaces"
    ]

    assert {:ok, {"path with spaces:valueerr", 7}} =
             Cli.command("/bin/sh", args, 2_000,
               env: [{"BEATGRID_COMMAND_FIXTURE", "value"}],
               stderr_to_stdout: true
             )

    assert {:error, {:exit, :enoent}} =
             Cli.command("beatgrid-nonexistent-command-fixture", [], 2_000)
  end

  test "timeout stops the owned foreground command and its child", %{tmp_dir: dir} do
    ready = Path.join(dir, "ready")
    late = Path.join(dir, "late")

    assert {:error, :timeout} = Cli.command("/bin/sh", delayed_child(ready, late), 500)
    assert File.exists?(ready)
    Process.sleep(1_100)
    refute File.exists?(late)
  end

  test "caller disappearance stops the owned command and its child", %{tmp_dir: dir} do
    ready = Path.join(dir, "ready")
    late = Path.join(dir, "late")

    {owner, monitor} =
      spawn_monitor(fn -> Cli.command("/bin/sh", delayed_child(ready, late), 5_000) end)

    await_file(ready, 200)
    Process.exit(owner, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :shutdown}, 1_000
    Process.sleep(1_100)
    refute File.exists?(late)
  end

  test "timeout stops a child that outlives the exited command", %{tmp_dir: dir} do
    ready = Path.join(dir, "ready")
    late = Path.join(dir, "late")

    assert {:error, :timeout} = Cli.command("/bin/sh", orphaned_child(ready, late), 500)
    assert File.exists?(ready)
    Process.sleep(1_100)
    refute File.exists?(late)
  end

  test "caller disappearance stops a child that outlives the exited command", %{tmp_dir: dir} do
    ready = Path.join(dir, "ready")
    late = Path.join(dir, "late")

    {owner, monitor} =
      spawn_monitor(fn -> Cli.command("/bin/sh", orphaned_child(ready, late), 5_000) end)

    await_file(ready, 200)
    Process.exit(owner, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :shutdown}, 1_000
    Process.sleep(1_100)
    refute File.exists?(late)
  end

  test "reducer runs in the caller and collects all bytes even at immediate exit" do
    caller = self()

    assert {:ok, {chunks, 0}} =
             Cli.reduce_command(
               "/bin/sh",
               ["-c", "printf first; /bin/sleep 0.05; printf last"],
               2_000,
               [],
               fn chunk, acc ->
                 assert self() == caller
                 [chunk | acc]
               end
             )

    assert IO.iodata_to_binary(Enum.reverse(chunks)) == "firstlast"
  end

  test "continuously arriving output cannot extend the absolute deadline" do
    args = ["-c", "i=0; while [ $i -lt 100 ]; do printf x; /bin/sleep 0.04; i=$((i+1)); done"]
    started = System.monotonic_time(:millisecond)
    assert {:error, :timeout} = Cli.command("/bin/sh", args, 300)
    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  test "a failing reducer stops its command before returning the exception", %{tmp_dir: dir} do
    late = Path.join(dir, "late-reducer")
    args = ["-c", ~s|(/bin/sleep 1; printf late > "$1") & printf ready; wait|, "sh", late]

    assert {:error, {:exit, {%RuntimeError{message: "progress failed"}, _stack}}} =
             Cli.reduce_command("/bin/sh", args, 5_000, nil, fn _chunk, _acc ->
               raise "progress failed"
             end)

    Process.sleep(1_100)
    refute File.exists?(late)
  end

  defp delayed_child(ready, late) do
    ["-c", ~s|(/bin/sleep 1; printf late > "$2") & printf ready > "$1"; wait|, "sh", ready, late]
  end

  # The command exits at once; its child keeps the output pipe open.
  defp orphaned_child(ready, late) do
    [
      "-c",
      ~s|(/bin/sleep 1; printf late > "$2") & printf ready > "$1"; exit 0|,
      "sh",
      ready,
      late
    ]
  end

  defp await_file(path, attempts) when attempts > 0 do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(10)
      await_file(path, attempts - 1)
    end
  end

  defp await_file(path, 0), do: flunk("command did not create ready fixture: #{path}")
end
