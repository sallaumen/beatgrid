defmodule Beatgrid.BackupTest do
  # async: false — dumps write into an isolated :library_root on disk.
  use Beatgrid.DataCase, async: false, oban: true

  import Mox

  alias Beatgrid.Backup
  alias Beatgrid.Workers.DbBackupWorker

  @moduletag :tmp_dir

  setup :verify_on_exit!
  setup :set_mox_global
  setup :isolate_library_root

  test "dump writes a timestamped file via tmp+rename and broadcasts" do
    Backup.subscribe()

    expect(Beatgrid.Backup.DumperMock, :dump, fn cfg, tmp ->
      assert cfg[:database] == "beatgrid_test#{System.get_env("MIX_TEST_PARTITION")}"
      assert String.ends_with?(tmp, ".dumping")
      File.write!(tmp, "dump-bytes")
      :ok
    end)

    assert {:ok, path} = Backup.dump()
    assert File.read!(path) == "dump-bytes"
    assert String.ends_with?(path, ".dump")
    assert [%{size: 10}] = Backup.list()
    assert_receive {:backup_tick}
  end

  describe "catch_up/0 (the boot backup for a machine that naps)" do
    test "no dump yet → enqueues one" do
      assert :ok = Backup.catch_up()
      assert_enqueued(worker: DbBackupWorker)
    end

    test "an overdue dump still queues a backup beside a fresh empty file or directory" do
      dir = Path.join(Beatgrid.Library.library_root(), "_Backups/DB")
      File.mkdir_p!(dir)
      old = Path.join(dir, "beatgrid-old.dump")
      File.write!(old, "x")
      File.touch!(old, System.os_time(:second) - 26 * 3600)
      File.write!(Path.join(dir, "beatgrid-empty.dump"), "")
      File.mkdir!(Path.join(dir, "beatgrid-directory.dump"))

      assert :ok = Backup.catch_up()
      assert_enqueued(worker: DbBackupWorker)
    end

    test "a fresh dump → nothing to do" do
      dir = Path.join(Beatgrid.Library.library_root(), "_Backups/DB")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "beatgrid-fresh.dump"), "x")

      assert :ok = Backup.catch_up()
      refute_enqueued(worker: DbBackupWorker)
    end
  end

  test "the inventory recovers when the backup directory becomes available", %{tmp_dir: root} do
    parent = Path.join(root, "_Backups")
    dir = Path.join(parent, "DB")
    File.mkdir_p!(parent)
    File.write!(dir, "unavailable")
    assert [] == Backup.list()

    File.rm!(dir)
    File.mkdir!(dir)
    saved = Path.join(dir, "beatgrid-recovered.dump")
    File.write!(saved, "saved")

    assert %{path: ^saved} = Backup.latest()
  end

  test "a failed dump leaves no file behind" do
    expect(Beatgrid.Backup.DumperMock, :dump, fn _cfg, tmp ->
      File.write!(tmp, "partial")
      {:error, {:pg_dump_exit, 1, "boom"}}
    end)

    assert {:error, {:pg_dump_exit, 1, _}} = Backup.dump()
    assert Backup.list() == []
  end

  test "retention stays inside a library whose name contains glob characters", %{tmp_dir: root} do
    library = Path.join(root, "Forró [2]")
    Application.put_env(:beatgrid, :library_root, library)
    sibling = Path.join(root, "Forró 2/_Backups/DB")
    File.mkdir_p!(sibling)

    for n <- 1..16, do: File.write!(Path.join(sibling, "beatgrid-#{n}.dump"), "other")

    expect(Beatgrid.Backup.DumperMock, :dump, fn _cfg, tmp -> File.write(tmp, "ours") end)
    assert {:ok, path} = Backup.dump()
    assert length(File.ls!(sibling)) == 16
    assert [%{path: ^path}] = Backup.list()
  end

  test "a successful exit without a nonempty dump cannot evict an older backup", %{tmp_dir: root} do
    dir = Path.join(root, "_Backups/DB")
    File.mkdir_p!(dir)
    previous = Path.join(dir, "beatgrid-previous.dump")
    File.write!(previous, "safe")
    Backup.subscribe()

    expect(Beatgrid.Backup.DumperMock, :dump, fn _cfg, tmp -> File.write(tmp, "") end)
    assert {:error, :empty_dump} = Backup.dump()
    assert File.ls!(dir) == ["beatgrid-previous.dump"]
    assert %{path: ^previous} = Backup.latest()
    refute_received {:backup_tick}
  end

  test "a blocked destination returns a file error without running the dumper", %{tmp_dir: root} do
    File.write!(Path.join(root, "_Backups"), "blocked")
    assert {:error, reason} = Backup.dump()
    assert reason in [:enotdir, :eexist]
  end

  test "a failed publication cleans up its own temporary file" do
    expect(Beatgrid.Backup.DumperMock, :dump, fn _cfg, tmp ->
      File.write!(tmp, "complete")
      File.mkdir!(String.replace_suffix(tmp, ".dumping", ""))
      :ok
    end)

    assert {:error, reason} = Backup.dump()
    assert reason in [:eisdir, :enotdir, :eexist]
    dir = Path.join(Beatgrid.Library.library_root(), "_Backups/DB")
    refute Enum.any?(File.ls!(dir), &String.ends_with?(&1, ".dumping"))
  end

  test "prune keeps only the newest 14 dumps" do
    dir = Path.join([Beatgrid.Library.library_root(), "_Backups", "DB"])
    File.mkdir_p!(dir)

    for i <- 1..16 do
      path = Path.join(dir, "beatgrid-2026-07-#{String.pad_leading("#{i}", 2, "0")}-000000.dump")
      File.write!(path, "old")
      File.touch!(path, {{2026, 7, i}, {0, 0, 0}})
    end

    File.write!(Path.join(dir, "beatgrid-empty.dump"), "")

    expect(Beatgrid.Backup.DumperMock, :dump, fn _cfg, tmp ->
      File.write!(tmp, "new")
      :ok
    end)

    assert {:ok, _path} = Backup.dump()
    assert length(Backup.list()) == 14
    assert File.exists?(Path.join(dir, "beatgrid-2026-07-04-000000.dump"))
    # the oldest fell off; the fresh one is first
    assert %{size: 3} = Backup.latest()
  end

  test "backup and recovery target the connection URL used by the desktop release" do
    original = Application.fetch_env!(:beatgrid, Repo)
    on_exit(fn -> Application.put_env(:beatgrid, Repo, original) end)
    url = "ecto://fixture:s%40fe@127.0.0.1:55437/collection"
    Application.put_env(:beatgrid, Repo, Keyword.put(original, :url, url))

    expect(Beatgrid.Backup.DumperMock, :dump, fn cfg, tmp ->
      assert cfg[:hostname] == "127.0.0.1"
      assert cfg[:port] == 55_437
      assert cfg[:username] == "fixture"
      assert cfg[:database] == "collection"
      assert cfg[:password] == "s@fe"
      File.write(tmp, "complete")
    end)

    assert {:ok, path} = Backup.dump()
    command = Backup.restore_command(%{path: path})
    assert command =~ "-h '127.0.0.1' -p '55437' -U 'fixture' -d 'collection'"
    assert command =~ "--single-transaction"
    refute command =~ "s@fe"
    refute command =~ "s%40fe"
  end

  test "restore_command quotes the dump path and prompts for the database password" do
    config = Application.fetch_env!(:beatgrid, Beatgrid.Repo)
    password = "restore-password-fixture"
    Application.put_env(:beatgrid, Beatgrid.Repo, Keyword.put(config, :password, password))
    on_exit(fn -> Application.put_env(:beatgrid, Beatgrid.Repo, config) end)

    cmd = Backup.restore_command(%{path: "/My DJ's backups/beatgrid-1.dump"})
    assert cmd =~ "pg_restore -W"
    assert cmd =~ "beatgrid_test"
    assert cmd =~ "--clean --if-exists"
    assert cmd =~ "'/My DJ'\\''s backups/beatgrid-1.dump'"
    refute cmd =~ "PGPASSWORD="
    refute cmd =~ password
  end

  test "the worker runs the dump" do
    expect(Beatgrid.Backup.DumperMock, :dump, fn _cfg, tmp ->
      File.write!(tmp, "ok")
      :ok
    end)

    assert :ok = perform_job(DbBackupWorker, %{})
    assert length(Backup.list()) == 1
  end
end
