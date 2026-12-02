defmodule Beatgrid.Workers.ScanReconciliationTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.ScanWorker

  @moduletag :tmp_dir

  setup :set_mox_global

  test "finishing a scan keeps tracks imported and moved after enumeration playable", %{
    tmp_dir: tmp
  } do
    root = Path.join(tmp, "library")
    File.mkdir_p!(root)
    isolate_library_root(%{tmp_dir: root})

    for filename <- ["first.mp3", "second.mp3"] do
      File.write!(Path.join(root, filename), filename)
      insert(:track, filename: filename, rel_path: filename, status: :present)
    end

    source = Path.join(tmp, "imported.mp3")
    File.write!(source, "import fixture")
    insert(:genre_folder, key: "mpb", dir_name: "MPB")
    parent = self()

    stub(Beatgrid.Audio.Mock, :read_metadata, fn path ->
      if Path.dirname(path) == root do
        send(parent, {:probe, self(), Path.basename(path)})

        receive do
          :resume -> :ok
        after
          3000 -> raise "scan was not resumed"
        end
      end

      {:ok, %Beatgrid.Audio.Metadata{title: "scan fixture", duration_ms: 200_000}}
    end)

    stub(Beatgrid.Tagging.Mock, :write_genre, fn _, _ -> :ok end)
    task = Task.async(fn -> perform_job(ScanWorker, %{"root" => root}) end)
    assert_receive {:probe, scanner, first}, 2000
    send(scanner, :resume)
    assert_receive {:probe, ^scanner, _second}, 2000
    assert {:ok, moved, _batch} = Library.move_to_folder(Tracks.get_by_path(first), "mpb")

    assert %{imported: 1, failed: 0} =
             Library.import_files([%{"source_path" => source}], Uniq.UUID.uuid7())

    imported = Tracks.get_by_path("_Inbox/imported.mp3")
    assert Enum.map([moved, imported], & &1.status) == [:present, :present]
    send(scanner, :resume)
    assert Task.await(task) == :ok
    assert File.read!(Path.join(root, moved.rel_path)) == first
    assert File.read!(Path.join(root, imported.rel_path)) == "import fixture"
    assert Enum.map([moved, imported], &Tracks.get(&1.id).status) == [:present, :present]

    assert Enum.sort(Tracks.library_ids(%{ids: [moved.id, imported.id]})) ==
             Enum.sort([moved.id, imported.id])
  end

  test "losing the root during a probe leaves absent candidates untouched for retry", %{
    tmp_dir: tmp
  } do
    root = Path.join(tmp, "mounted")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "probe.mp3"), "probe")
    missing = insert(:track, status: :present, rel_path: "absent.mp3")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ ->
      File.rename!(root, Path.join(tmp, "detached"))
      {:ok, %Beatgrid.Audio.Metadata{}}
    end)

    assert {:error, %Beatgrid.Error{code: :scan_unavailable, details: %{path: ^root}}} =
             perform_job(ScanWorker, %{"root" => root})

    assert Tracks.get(missing.id).status == :present
  end

  test "an unreadable candidate prevents marking any of the other candidates", %{tmp_dir: root} do
    File.write!(Path.join(root, "probe.mp3"), "probe")
    unreadable = Path.join(root, "loop.mp3")
    absent = insert(:track, status: :present, rel_path: "absent.mp3")
    loop = insert(:track, status: :present, rel_path: "loop.mp3")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ ->
      File.ln_s!("loop.mp3", unreadable)
      {:ok, %Beatgrid.Audio.Metadata{}}
    end)

    args = %{"root" => root}

    assert {:error, %Beatgrid.Error{code: :scan_unavailable, details: %{reason: :eloop}}} =
             perform_job(ScanWorker, args)

    assert Enum.map([absent, loop], &Tracks.get(&1.id).status) == [:present, :present]

    File.rm!(unreadable)
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Beatgrid.Audio.Metadata{}} end)
    assert :ok = perform_job(ScanWorker, args)
    assert Enum.map([absent, loop], &Tracks.get(&1.id).status) == [:missing, :missing]
  end
end
