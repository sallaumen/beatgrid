defmodule Beatgrid.Workers.ImportWorkerTest do
  # async: false — overrides the global :library_root app env.
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.{DedupWorker, EnrichWorker, ImportWorker}

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    :ok
  end

  defp stub_healthy do
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "T", artist: "A", bitrate_kbps: 320, duration_ms: 200_000}}
    end)
  end

  @tag :tmp_dir
  test "a source removed after review is reported and the remaining tracks complete", %{
    tmp_dir: root
  } do
    stub_healthy()
    file = Path.join(root, "available.mp3")
    File.write!(file, "music")
    Library.subscribe_import()
    items = Enum.map([Path.join(root, "missing.mp3"), file], &%{"source_path" => &1})
    assert {:error, _} = perform_job(ImportWorker, %{items: items, batch_id: "partial"})
    assert_receive {:import_progress, %{status: :done, imported: 1, failed: 1, done: 2}}
    assert File.read!(Path.join(root, "_Inbox/available.mp3")) == "music"
  end

  @tag :tmp_dir
  test "imports the items with overrides and broadcasts progress", %{tmp_dir: root} do
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    file = Path.join(src, "song.mp3")
    File.write!(file, "bytes")
    stub_healthy()

    Library.subscribe_import()

    items = [%{"source_path" => file, "artist" => "Djavan", "title" => "Sina"}]

    assert {:ok, %{imported: 1, skipped: 0}} =
             perform_job(ImportWorker, %{"items" => items, "batch_id" => "b1"})

    created = Tracks.get_by_path("_Inbox/song.mp3")
    assert created.tag_artist == "Djavan"
    assert created.tag_title == "Sina"

    assert_receive {:import_progress, %{batch_id: "b1", status: :done, imported: 1}}

    # No Soundcharts chain when the opt-in is absent.
    refute_enqueued(worker: EnrichWorker)
    # The new files are compared against the library once the import ends.
    assert_enqueued(worker: DedupWorker, queue: :default)
  end

  @tag :tmp_dir
  test "chains EnrichWorker (scope pending) when resolve_soundcharts is set", %{tmp_dir: root} do
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    file = Path.join(src, "song.mp3")
    File.write!(file, "bytes")
    stub_healthy()

    items = [%{"source_path" => file, "artist" => "", "title" => ""}]

    assert {:ok, %{imported: 1}} =
             perform_job(ImportWorker, %{
               "items" => items,
               "batch_id" => "b2",
               "resolve_soundcharts" => true
             })

    assert_enqueued(worker: EnrichWorker, args: %{"scope" => "pending"})
  end

  @tag :tmp_dir
  test "an import that ends while another enrichment runs still gets its own", %{tmp_dir: root} do
    file = Path.join(root, "song.mp3")
    File.write!(file, "bytes")
    stub_healthy()

    {:ok, running} = EnrichWorker.enqueue("pending")
    running |> Ecto.Changeset.change(state: "executing") |> Repo.update!()

    assert {:ok, %{imported: 1}} =
             perform_job(ImportWorker, %{
               "items" => [%{"source_path" => file}],
               "batch_id" => "b3",
               "resolve_soundcharts" => true
             })

    # Only waiting jobs are listed, so the running one does not count.
    assert [%{args: %{"scope" => "pending"}}] = all_enqueued(worker: EnrichWorker)
  end
end
