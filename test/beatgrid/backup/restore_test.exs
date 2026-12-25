defmodule Beatgrid.Backup.RestoreTest do
  use ExUnit.Case, async: false

  import Beatgrid.Factory
  import Mox

  alias Beatgrid.{Backup, Cli, Repo, Sets}
  alias Beatgrid.Imports.PlaylistMatches
  alias Beatgrid.Library.Tracks
  alias Ecto.Adapters.SQL.Sandbox

  # pg_dump needs committed fixtures. Only run against the private Actions cluster.
  unless System.get_env("GITHUB_ACTIONS") == "true" do
    @moduletag skip: "requires the disposable PostgreSQL cluster on Actions"
  end

  @tag :tmp_dir
  test "an independent copy restores the library after losing both the database and the music disk",
       %{tmp_dir: tmp} do
    assert System.get_env("RUNNER_ENVIRONMENT") == "github-hosted"
    root = Path.join(tmp, "mounted")
    source = Path.join(tmp, "first disk")
    external = Path.join(tmp, "cópia externa")
    replacement = Path.join(tmp, "new disk")
    File.mkdir!(source)
    File.ln_s!(source, root)
    Beatgrid.DataCase.isolate_library_root(%{tmp_dir: root})
    stub_with(Backup.DumperMock, Backup.DumperCli)
    cfg = Repo.config()
    assert cfg[:hostname] == "localhost" and cfg[:port] == 5434
    assert cfg[:database] == "beatgrid_test"

    Sandbox.unboxed_run(Repo, fn ->
      {:ok, {set, tracks}} = Repo.transact(fn -> build_library(root) end)

      originals = Enum.map(tracks, &Tracks.get(&1.id))
      assert length(originals) == 3

      {archive, entries} =
        try do
          entries = Sets.entries(set)
          assert Enum.map(entries, & &1.track.filename) == ["Zabumba.wav", "Ação.wav"]
          assert {:ok, archive} = Backup.dump()
          File.cp_r!(source, external)
          {Path.join(external, Path.relative_to(archive, root)), entries}
        after
          Sets.delete(set)
          Enum.each(tracks, &Repo.delete!/1)
        end

      assert is_nil(Sets.get(set.id))
      assert Enum.all?(tracks, &is_nil(Tracks.get(&1.id)))

      # Disconnect only our temporary mount. The fixture files stay on the first disk.
      assert {:ok, ^source} = File.read_link(root)
      File.rm!(root)
      refute File.exists?(root)
      Beatgrid.DataCase.isolate_library_root(%{tmp_dir: replacement})
      assert is_nil(Backup.latest())
      assert File.regular?(archive)

      recover_files = fn ->
        for track <- tracks do
          recovered = Tracks.get(track.id)
          assert recovered
          refute PlaylistMatches.audio_present?(recovered)
        end

        File.cp_r!(external, replacement)
        assert %{path: copy} = Backup.latest()
        assert File.read!(copy) == File.read!(archive)
      end

      restore_into_empty_database(cfg, archive, recover_files, fn ->
        assert Sets.get(set.id).name == set.name
        recovered = Sets.entries(set)
        assert recovered == entries

        restored = Enum.map(tracks, &Tracks.get(&1.id))
        assert restored == originals

        for track <- restored do
          assert PlaylistMatches.audio_present?(track)
          bytes = File.read!(Path.join(replacement, track.rel_path))
          assert digest(bytes) == track.content_sha256
        end

        IO.puts(
          "Verified pg_restore, empty replacement disk, three recovered file hashes and ordered set entries"
        )
      end)
    end)
  end

  defp build_library(root) do
    relative = "Forró #{Ecto.UUID.generate()}"
    File.mkdir_p!(Path.join(root, relative))

    tracks =
      for {name, length} <- [{"Zabumba.wav", 8000}, {"Ação.wav", 16_000}, {"Avulsa.wav", 24_000}] do
        path = Path.join(relative, name)
        bytes = silence(length)
        File.write!(Path.join(root, path), bytes)

        insert(:track,
          filename: name,
          rel_path: path,
          format: :wav,
          content_sha256: digest(bytes),
          rating: div(length, 4000),
          tags: ["Fecho"],
          personal_note: "Não cortar",
          cue_points: [%{"ms" => 200, "type" => "intro", "source" => "manual"}]
        )
      end

    {:ok, set} = Sets.create_filled("Volta", Enum.take(tracks, 2))
    {:ok, {set, tracks}}
  end

  defp silence(samples) do
    <<"RIFF", 36 + samples::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
      8000::little-32, 8000::little-32, 1::little-16, 8::little-16, "data", samples::little-32,
      :binary.copy(<<128>>, samples)::binary>>
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp restore_into_empty_database(cfg, archive, recover_files, check) do
    target = "beatgrid_test_restore_#{System.unique_integer([:positive])}"
    Repo.query!("CREATE DATABASE " <> target)

    try do
      assert {:ok, {_, 0}} = restore(cfg, target, archive)

      {:ok, pid} =
        Repo.start_link(
          name: nil,
          database: target,
          pool: DBConnection.ConnectionPool,
          pool_size: 1
        )

      previous = Repo.put_dynamic_repo(pid)

      try do
        assert Repo.query!("SELECT current_database()").rows == [[target]]
        recover_files.()
        check.()

        # Introduce a dependency absent from the archive. The cleanup phase
        # will encounter it after dropping other objects. All must survive.
        Repo.query!("CREATE VIEW restore_guard AS SELECT id FROM tracks")
        schema = objects()
        assert {:ok, {message, code}} = restore(cfg, target, archive)
        assert code != 0
        assert message =~ "restore_guard"
        assert objects() == schema
        check.()
        IO.puts("Verified rollback after pg_restore encountered a dependent view")
      after
        Repo.put_dynamic_repo(previous)
        Supervisor.stop(pid)
      end
    after
      Repo.query!("DROP DATABASE " <> target)
    end
  end

  defp objects do
    Repo.query!("""
    SELECT relkind, relname FROM pg_class
    WHERE relnamespace = 'public'::regnamespace ORDER BY relkind, relname
    """).rows
  end

  defp restore(cfg, target, archive) do
    args = [
      "-w",
      "-h",
      cfg[:hostname],
      "-p",
      to_string(cfg[:port]),
      "-U",
      cfg[:username],
      "-d",
      target,
      "--single-transaction",
      "--clean",
      "--if-exists",
      archive
    ]

    Cli.command("pg_restore", args, 30_000,
      env: [{"PGPASSWORD", cfg[:password]}],
      stderr_to_stdout: true
    )
  end
end
