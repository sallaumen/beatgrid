defmodule Beatgrid.CliTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Cli

  test "preserves successful and nonzero command results" do
    assert Cli.run(fn -> {"output", 0} end, 1000) == {:ok, {"output", 0}}
    assert Cli.run(fn -> {"failure", 2} end, 1000) == {:ok, {"failure", 2}}
  end

  test "a command exception is returned to its caller rather than taking it down" do
    parent = self()

    {caller, monitor} =
      spawn_monitor(fn ->
        result = Cli.run(fn -> raise "command launch failed" end, 1000)
        send(parent, {:result, result})
      end)

    assert_receive {:result,
                    {:error, {:exit, {%RuntimeError{message: "command launch failed"}, stack}}}},
                   1000

    assert is_list(stack)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 1000
  end

  test "a command exit is returned as data" do
    parent = self()

    {caller, monitor} =
      spawn_monitor(fn ->
        send(parent, {:result, Cli.run(fn -> exit(:command_stopped) end, 1000)})
      end)

    assert_receive {:result, {:error, {:exit, :command_stopped}}}, 1000
    assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 1000
  end

  test "timeout stops the command task" do
    parent = self()

    assert Cli.run(
             fn ->
               send(parent, {:task, self()})

               receive do
                 :finish -> {"done", 0}
               end
             end,
             100
           ) == {:error, :timeout}

    assert_receive {:task, pid}, 1000
    refute Process.alive?(pid)
  end

  test "an abandoned caller does not leave its command task running" do
    parent = self()

    caller =
      spawn(fn ->
        Cli.run(
          fn ->
            send(parent, {:task, self()})

            receive do
              :finish -> {"done", 0}
            end
          end,
          5000
        )
      end)

    assert_receive {:task, pid}, 1000
    monitor = Process.monitor(pid)
    Process.exit(caller, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}, 1000
  end
end
