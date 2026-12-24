defmodule BeatgridWeb.MixAnalysisScopeTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Beatgrid.Audio.SetSegmenterMock
  alias Beatgrid.Mixes
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Repo
  alias Beatgrid.Workers.MixAnalyzeWorker

  setup :set_mox_global
  setup :verify_on_exit!

  defp recording do
    insert(:mix,
      status: :ready,
      duration_ms: 120_000,
      audio_path: "/tmp/set.mp3",
      description: "",
      chapters: []
    )
  end

  defp click(view, action), do: view |> element("button[phx-click=#{action}]") |> render_click()

  defp segments, do: {:ok, [%{start_ms: 0, end_ms: 120_000, bpm: 120.0, key: 7, mode: 1}]}

  test "a queued reanalysis gains DJ division once, even after an hour in quiet mode", %{
    conn: conn
  } do
    mix = recording()
    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    :ok = QuietMode.activate()

    try do
      click(view, "reanalyze")
      [basic] = all_enqueued(worker: MixAnalyzeWorker)

      basic
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -3700))
      |> Repo.update!()

      assert click(view, "analyze_all") =~ "Analisando tudo"
      click(view, "analyze_all")
      click(view, "reanalyze")
      assert [job] = all_enqueued(worker: MixAnalyzeWorker)
      assert job.id == basic.id
      assert job.args["free_djs"] == true
    after
      QuietMode.deactivate()
    end

    expect(SetSegmenterMock, :analyze, fn _, [], _ -> segments() end)
    expect(SetSegmenterMock, :dj_candidates, fn _ -> {:ok, [%{start_ms: 0, strength: 1.0}]} end)
    assert %{success: 2, failure: 0} = Oban.drain_queue(queue: :mixes, with_recursion: true)
    assert %{status: :ready, dj_parts: [%{source: :audio}]} = Mixes.get_with_dj_parts(mix.id)
  end

  test "during a basic run the DJ can request division again after it finishes", %{conn: conn} do
    mix = recording()
    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    click(view, "reanalyze")
    caller = self()

    expect(SetSegmenterMock, :analyze, fn _, [], _ ->
      send(caller, {:analyzing, self()})

      receive do
        :finish_analysis -> segments()
      end
    end)

    task = Task.async(fn -> Oban.drain_queue(queue: :mixes) end)
    assert_receive {:analyzing, runner}, 5_000

    html = click(view, "analyze_all")
    assert html =~ "A divisão por DJ ainda não foi solicitada"
    assert html =~ "Quando terminar, clique em Reanalisar faixas e DJs"
    refute html =~ "Analisando tudo"
    send(runner, :finish_analysis)
    assert %{success: 1} = Task.await(task)
    assert %{status: :ready, dj_parts: []} = Mixes.get_with_dj_parts(mix.id)

    assert click(view, "analyze_all") =~ "Analisando tudo"
    assert_enqueued(worker: MixAnalyzeWorker, args: %{mix_id: mix.id, free_djs: true})
  end

  test "reusing a run that already covers the request leaves its ready status intact", %{
    conn: conn
  } do
    for scope <- [:full, :chapters, :manual] do
      mix = recording()

      if scope == :chapters,
        do: Mixes.update_mix(mix, %{chapters: [%{"start_ms" => 0, "title" => "Entrada"}]})

      if scope == :manual, do: insert(:dj_part, mix: mix, source: :manual)
      {:ok, job} = MixAnalyzeWorker.enqueue(mix, free_djs: scope == :full)
      job |> Ecto.Changeset.change(state: "executing") |> Repo.update!()

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
      assert click(view, "analyze_all") =~ "Analisando tudo"
      click(view, "reanalyze")
      assert Mixes.get_mix(mix.id).status == :ready
      assert Repo.get!(Oban.Job, job.id).args["free_djs"] == if(scope == :full, do: true)
    end
  end
end
