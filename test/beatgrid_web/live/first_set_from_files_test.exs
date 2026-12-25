defmodule BeatgridWeb.FirstSetFromFilesTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Mox
  import Phoenix.LiveViewTest

  alias Beatgrid.{Audio, Cli, Library, Sets}
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.{EnrichWorker, ImportWorker}

  setup :set_mox_global

  @tag :tmp_dir
  test "from an empty library to a named set using two offline copies", %{
    conn: conn,
    tmp_dir: root
  } do
    library = Path.join(root, "Música [2]")
    source = Path.join(root, "Ação d'água")
    Beatgrid.DataCase.isolate_library_root(%{tmp_dir: library})
    stub_with(Audio.Mock, Audio.Ffprobe)
    assert {:ok, _} = Library.init_library()
    assert File.dir?(Path.join(library, "_Inbox"))
    assert Tracks.list_by(status: :present) == []

    File.mkdir_p!(source)
    files = [silent_mp3(source, "Primeira", 3), silent_mp3(source, "Segunda", 4)]
    originals = Map.new(files, &{Path.basename(&1), File.read!(&1)})
    import_files(conn, source)
    tracks = Tracks.list_by(status: :present)
    assert length(tracks) == 2

    for track <- tracks do
      assert track.format == :mp3
      assert track.duration_ms in 3000..4200
      original = Map.fetch!(originals, track.filename)
      assert File.read!(Path.join(source, track.filename)) == original
      assert File.read!(Path.join(library, track.rel_path)) == original
    end

    {id, order} = build_set(conn)
    assert Enum.sort(order) == Enum.sort(Enum.map(tracks, & &1.id))
    assert Enum.map(Sets.tracks(Sets.get(id)), & &1.id) == order
    assert Sets.get(id).name == "Primeira noite"
    {:ok, view, _html} = live(conn, ~p"/set/#{id}")
    assert has_element?(view, "#set-title-input[value='Primeira noite']")

    assert has_element?(
             view,
             "#set-open-booth[href='/discotecagem?set=#{id}']",
             "Abrir na cabine"
           )

    assert has_element?(view, "button", "Ouvir faixas inteiras")
  end

  defp import_files(conn, source) do
    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")
    view |> form("#import-source", %{source: source}) |> render_submit()
    render_async(view, 10_000)
    assert has_element?(view, "#import-run")
    refute_enqueued(worker: ImportWorker)
    view |> form("#import-run") |> render_submit()
    assert [job] = all_enqueued(worker: ImportWorker)
    assert job.args["resolve_soundcharts"] == false
    assert {:ok, %{imported: 2, skipped: 0, failed: 0}} = perform_job(ImportWorker, job.args)
    refute_enqueued(worker: EnrichWorker)
  end

  defp build_set(conn) do
    {:ok, view, html} = live(conn, ~p"/")
    selector = "button[phx-click='toggle_select']"

    order =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("phx-value-id")

    assert length(order) == 2

    for id <- Enum.reverse(order) do
      view |> element("#{selector}[phx-value-id='#{id}']") |> render_click()
    end

    view |> form("#batch-set", %{set: "new"}) |> render_submit()
    {"/set/" <> id, _} = assert_redirect(view)
    {:ok, set, _} = live(conn, ~p"/set/#{id}")
    set |> form("#set-name", %{name: "Primeira noite"}) |> render_submit()
    {id, order}
  end

  defp silent_mp3(source, title, seconds) do
    file = Path.join(source, "Ensaio - #{title}.mp3")

    args =
      ~w(-nostdin -v error -f lavfi -i anullsrc=r=44100:cl=mono -t) ++
        [to_string(seconds), "-metadata", "artist=Ensaio", "-metadata", "title=#{title}", file]

    assert {:ok, {_, 0}} = Cli.command("ffmpeg", args, 15_000)
    file
  end
end
