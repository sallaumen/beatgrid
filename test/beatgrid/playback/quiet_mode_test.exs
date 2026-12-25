defmodule Beatgrid.Playback.QuietModeTest do
  use ExUnit.Case, async: false

  alias Beatgrid.Playback.QuietMode

  defmodule Controller do
    def pause(scope) do
      send(test_pid(), {:pause, scope})
      :ok
    end

    def resume(scope) do
      send(test_pid(), {:resume, scope})
      :ok
    end

    defp test_pid do
      Application.fetch_env!(:beatgrid, :quiet_mode_test_pid)
    end
  end

  setup do
    Application.put_env(:beatgrid, :quiet_mode_test_pid, self())
    start_supervised!({QuietMode, name: __MODULE__.Server, controller: Controller, scope: :all})
    :ok
  end

  test "playback controls use process groups in the app and an isolated notifier in tests" do
    for env <- [:dev, :prod] do
      config = Config.Reader.read!("config/config.exs", env: env, target: :host)
      assert {Oban.Notifiers.PG, _} = Oban.Config.new(config[:beatgrid][Oban]).notifier
    end

    assert {Oban.Notifiers.Isolated, _} = Oban.config().notifier
  end

  test "a live set pauses and releases the maintenance queues individually" do
    queues = ~w(default scan soundcharts ai mixes)
    :ok = Oban.Notifier.listen(:signal)

    for {action, control} <- [
          {"pause", &QuietMode.activate/0},
          {"resume", &QuietMode.deactivate/0}
        ] do
      assert :ok = control.()

      for queue <- queues do
        assert_receive {:notification, :signal, %{"action" => ^action, "queue" => ^queue}}
      end

      refute_received {:notification, :signal, %{"action" => ^action}}
    end
  end

  test "activate pauses background work once" do
    assert :ok = QuietMode.activate(__MODULE__.Server)
    assert :ok = QuietMode.activate(__MODULE__.Server)

    assert_receive {:pause, :all}
    refute_receive {:pause, :all}, 50
    assert QuietMode.active?(__MODULE__.Server)
  end

  test "deactivate resumes background work once" do
    assert :ok = QuietMode.activate(__MODULE__.Server)
    assert_receive {:pause, :all}

    assert :ok = QuietMode.deactivate(__MODULE__.Server)
    assert :ok = QuietMode.deactivate(__MODULE__.Server)

    assert_receive {:resume, :all}
    refute_receive {:resume, :all}, 50
    refute QuietMode.active?(__MODULE__.Server)
  end

  test "the activator dying without deactivating resumes background work" do
    owner =
      spawn(fn ->
        QuietMode.activate(__MODULE__.Server)

        receive do
          :die -> :ok
        end
      end)

    assert_receive {:pause, :all}
    assert QuietMode.active?(__MODULE__.Server)

    send(owner, :die)

    assert_receive {:resume, :all}
    refute QuietMode.active?(__MODULE__.Server)
  end

  describe "a silence that may not be the end of the music" do
    setup do
      server = __MODULE__.Graceful

      start_supervised!(
        {QuietMode, name: server, controller: Controller, scope: :all, grace_ms: 150},
        id: :graceful
      )

      %{server: server}
    end

    defp lost_player(server) do
      player = Task.async(fn -> QuietMode.activate(server) end)
      assert Task.await(player) == :ok
      assert_receive {:pause, :all}
    end

    test "keeps maintenance paused until the booth is back", %{server: server} do
      lost_player(server)
      refute_receive {:resume, :all}, 50
      assert QuietMode.active?(server)
      assert QuietMode.sounding?(server), "the record may go on in the browser"

      assert :ok = QuietMode.activate(server)
      refute_receive {:resume, :all}, 250
      assert QuietMode.active?(server)

      assert :ok = QuietMode.deactivate(server)
      assert_receive {:resume, :all}, 1_000
      refute QuietMode.active?(server)
    end

    test "stopping a second player cannot clear a recent disconnect", %{server: server} do
      :ok = QuietMode.activate(server)
      assert_receive {:pause, :all}
      lost = Task.async(fn -> QuietMode.activate(server) end)
      assert Task.await(lost) == :ok

      # Wait for the server to observe the exit before stopping the surviving player.
      assert Enum.any?(1..50, fn _ ->
               Process.sleep(2)
               map_size(:sys.get_state(server).owners) == 1
             end)

      :ok = QuietMode.deactivate(server)
      assert QuietMode.sounding?(server)
      assert_receive {:resume, :all}, 1_000
      refute QuietMode.sounding?(server)
    end

    test "a long-running second player does not extend an earlier disconnect", %{server: server} do
      lost_player(server)
      :ok = QuietMode.activate(server)
      refute_receive {:resume, :all}, 250
      :ok = QuietMode.deactivate(server)
      assert QuietMode.active?(server)
      refute QuietMode.sounding?(server)
    end

    test "a pause between two records lets no maintenance out", %{server: server} do
      assert :ok = QuietMode.activate(server)
      assert_receive {:pause, :all}
      assert QuietMode.sounding?(server)
      assert :ok = QuietMode.deactivate(server)
      assert QuietMode.active?(server)
      refute QuietMode.sounding?(server), "the DJ paused: a preview may play"
      assert :ok = QuietMode.activate(server)
      refute_receive {:resume, :all}, 250
      assert QuietMode.active?(server)
    end

    test "a page the DJ left is silent at once", %{server: server} do
      {_page, ref} =
        spawn_monitor(fn ->
          QuietMode.activate(server)
          exit({:shutdown, :left})
        end)

      assert_receive {:DOWN, ^ref, :process, _, _}
      # The server gets its own notice of the same exit.
      assert Enum.any?(1..30, fn _ -> not QuietMode.sounding?(server) end)
      assert QuietMode.active?(server)
    end

    test "resumes maintenance when nobody comes back", %{server: server} do
      lost_player(server)
      assert_receive {:resume, :all}, 1_000
      refute QuietMode.active?(server)
    end

    test "an app that just started waits for the booth too", %{server: server} do
      assert :ok = QuietMode.hold(server)
      assert_receive {:pause, :all}
      refute QuietMode.sounding?(server)
      assert :ok = QuietMode.activate(server)
      refute_receive {:resume, :all}, 250
    end
  end

  test "a re-activation follows the newest activator" do
    first = spawn(fn -> forever(fn -> QuietMode.activate(__MODULE__.Server) end) end)
    assert_receive {:pause, :all}

    assert :ok = QuietMode.activate(__MODULE__.Server)
    Process.exit(first, :kill)

    refute_receive {:resume, :all}, 50
    assert QuietMode.active?(__MODULE__.Server)
  end

  test "closing another player only releases its own claim on background work" do
    server = __MODULE__.Server
    assert :ok = QuietMode.activate(server)
    assert_receive {:pause, :all}
    assert :ok = Task.async(fn -> QuietMode.deactivate(server) end) |> Task.await()
    assert QuietMode.active?(server)

    second = Task.async(fn -> QuietMode.activate(server) end)
    assert Task.await(second) == :ok
    refute_receive {:resume, :all}, 50
    assert QuietMode.active?(server)

    assert :ok = QuietMode.deactivate(server)
    assert_receive {:resume, :all}
    refute QuietMode.active?(server)
  end

  test "the Oban controller pauses and resumes after a player exits without a sandbox owner" do
    server = __MODULE__.RealControllerServer

    start_supervised!(
      Supervisor.child_spec(
        {QuietMode, name: server, controller: QuietMode.ObanController, scope: :all},
        id: server
      )
    )

    :ok = Oban.Notifier.listen(:signal)
    caller = self()

    {owner, ref} =
      spawn_monitor(fn ->
        send(caller, {:activated, QuietMode.activate(server)})

        receive do
          :close -> :ok
        end
      end)

    on_exit(fn -> send(owner, :close) end)

    assert_receive {:activated, :ok}, 2_000
    assert_receive {:notification, :signal, %{"action" => "pause", "queue" => "*"}}, 2_000
    assert QuietMode.active?(server)

    send(owner, :close)

    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 2_000
    assert_receive {:notification, :signal, %{"action" => "resume", "queue" => "*"}}, 2_000
    refute QuietMode.active?(server)
  end

  defp forever(fun) do
    fun.()
    Process.sleep(:infinity)
  end
end
