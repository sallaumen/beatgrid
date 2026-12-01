defmodule Beatgrid.Cli.Command do
  @moduledoc false

  # Keep the port's process-group leader alive while the foreground command runs.
  # The command starts only after we have verified the group belongs to this port.
  @launcher ~S(IFS= read -r start || exit 125; "$@" < /dev/null; status=$?; exit "$status")

  def reduce(executable, args, timeout_ms, acc, reducer, opts) do
    caller = self()
    ref = make_ref()
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    {owner, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        caller_monitor = Process.monitor(caller)
        result = open_and_collect(executable, args, opts, caller, caller_monitor, ref, deadline)
        send(caller, {ref, :result, result})
      end)

    consume(owner, monitor, ref, acc, reducer)
  end

  defp consume(owner, monitor, ref, acc, reducer) do
    receive do
      {^ref, :data, chunk} ->
        case reduce_chunk(reducer, chunk, acc) do
          {:ok, next} -> consume(owner, monitor, ref, next, reducer)
          {:error, reason} -> cancel_reduce(owner, monitor, ref, reason)
        end

      {^ref, :result, {:ok, status}} ->
        Process.demonitor(monitor, [:flush])
        {:ok, {acc, status}}

      {^ref, :result, {:error, _reason} = error} ->
        Process.demonitor(monitor, [:flush])
        error

      {:DOWN, ^monitor, :process, ^owner, reason} ->
        {:error, {:exit, reason}}
    end
  end

  defp reduce_chunk(reducer, chunk, acc) do
    {:ok, reducer.(chunk, acc)}
  rescue
    error -> {:error, {error, __STACKTRACE__}}
  catch
    :exit, reason -> {:error, reason}
    :throw, reason -> {:error, {{:nocatch, reason}, __STACKTRACE__}}
  end

  defp cancel_reduce(owner, monitor, ref, reason) do
    send(owner, {ref, :cancel})

    case await_cancel(monitor, ref) do
      {:error, {:exit, cleanup_reason}} ->
        {:error, {:exit, {:command_cleanup_failed, cleanup_reason, reason}}}

      _ ->
        {:error, {:exit, reason}}
    end
  end

  defp await_cancel(monitor, ref) do
    receive do
      {^ref, :data, _chunk} ->
        await_cancel(monitor, ref)

      {^ref, :result, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _owner, reason} ->
        {:error, {:exit, reason}}
    end
  end

  defp open_and_collect(executable, args, opts, caller, caller_monitor, ref, deadline) do
    case System.find_executable(executable) do
      nil -> {:error, {:exit, :enoent}}
      path -> open_port(path, args, opts, caller, caller_monitor, ref, deadline)
    end
  rescue
    error -> {:error, {:exit, {error, __STACKTRACE__}}}
  end

  defp open_port(path, args, opts, caller, caller_monitor, ref, deadline) do
    port = Port.open({:spawn_executable, "/bin/sh"}, port_options(path, args, opts))

    try do
      with {:ok, pid} <- owned_group(port),
           :ok <- start_command(port, caller_monitor, deadline) do
        collect(port, pid, caller, caller_monitor, ref, deadline, {nil, false})
      end
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp port_options(path, args, opts) do
    options = [
      :binary,
      :exit_status,
      :eof,
      :use_stdio,
      args: ["-c", @launcher, "sh", path | args],
      env: Enum.map(Keyword.get(opts, :env, []), &port_env/1)
    ]

    if Keyword.get(opts, :stderr_to_stdout, false),
      do: [:stderr_to_stdout | options],
      else: options
  end

  defp port_env({key, nil}), do: {String.to_charlist(key), false}
  defp port_env({key, value}), do: {String.to_charlist(key), String.to_charlist(value)}

  defp owned_group(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         true <- group_leader?(pid) do
      {:ok, pid}
    else
      _ -> {:error, {:exit, :unverified_process_group}}
    end
  end

  defp group_leader?(pid) when is_integer(pid) and pid > 1 do
    id = Integer.to_string(pid)

    case System.cmd("/bin/ps", ["-o", "pgid=", "-p", id], stderr_to_stdout: true) do
      {group, 0} -> String.trim(group) == id
      _ -> false
    end
  end

  defp start_command(port, caller_monitor, deadline) do
    receive do
      {:DOWN, ^caller_monitor, :process, _caller, _reason} -> {:error, :cancelled}
    after
      0 ->
        if remaining(deadline) > 0 do
          true = Port.command(port, "start\n")
          :ok
        else
          {:error, :timeout}
        end
    end
  end

  defp collect(_port, _pid, _caller, _monitor, _ref, _deadline, {status, true})
       when is_integer(status),
       do: {:ok, status}

  defp collect(port, pid, caller, monitor, ref, deadline, {status, eof?}) do
    wait = remaining(deadline)

    if wait <= 0 do
      stop_group(port, pid, :timeout)
    else
      receive do
        {^port, {:data, chunk}} ->
          send(caller, {ref, :data, chunk})
          collect(port, pid, caller, monitor, ref, deadline, {status, eof?})

        {^port, :eof} ->
          collect(port, pid, caller, monitor, ref, deadline, {status, true})

        {^port, {:exit_status, code}} ->
          collect(port, pid, caller, monitor, ref, deadline, {code, eof?})

        {:DOWN, ^monitor, :process, ^caller, _reason} ->
          stop_group(port, pid, :cancelled)

        {^ref, :cancel} ->
          stop_group(port, pid, :cancelled)

        {:EXIT, ^port, reason} ->
          stop_group(port, pid, {:exit, reason})
      after
        wait -> stop_group(port, pid, :timeout)
      end
    end
  end

  # Verify again before signaling; never target the BEAM's or an unrelated
  # process group. The group id stays reserved while any member lives, so a
  # descendant that outlived the exited leader is still ours to stop.
  defp stop_group(port, pid, reason) do
    cond do
      Port.info(port, :os_pid) not in [{:os_pid, pid}, nil] ->
        {:error, {:exit, :command_group_unavailable}}

      group_leader?(pid) or group_members?(pid) ->
        case System.cmd("/bin/kill", ["-s", "KILL", "--", "-#{pid}"], stderr_to_stdout: true) do
          {_output, 0} -> {:error, reason}
          {output, code} -> {:error, {:exit, {:command_cleanup_failed, code, output}}}
        end

      true ->
        {:error, reason}
    end
  end

  defp group_members?(pgid) do
    case System.cmd("/bin/ps", ["-A", "-o", "pgid="], stderr_to_stdout: true) do
      {out, 0} -> out |> String.split() |> Enum.member?(Integer.to_string(pgid))
      _ -> false
    end
  end

  defp remaining(deadline), do: deadline - System.monotonic_time(:millisecond)
end
