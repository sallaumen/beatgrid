defmodule Beatgrid.Library.ImportTest do
  # async: false — overrides the global :library_root app env.
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Sets.RecSetQuery
  alias Beatgrid.Workers.IntegrityCheckWorker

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

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  @tag :tmp_dir
  @tag :ffmpeg
  test "a real audio file survives review, copy, probe and a repeated import", %{tmp_dir: root} do
    file = Path.join(root, "Show.mp3")

    {_, 0} =
      System.cmd("ffmpeg", [
        "-v",
        "error",
        "-f",
        "lavfi",
        "-i",
        "anullsrc",
        "-t",
        "1",
        "-metadata",
        "artist=Teste",
        "-metadata",
        "title=Show",
        file
      ])

    Mox.stub_with(Beatgrid.Audio.Mock, Beatgrid.Audio.Ffprobe)
    assert {:ok, [row]} = Library.preview_import(file, ai: false)
    assert row.artist == "Teste"
    assert row.duration_ms >= 1000
    item = %{"source_path" => file, "sha256" => row.sha256, "title" => "Show revisado"}
    assert %{imported: 1, failed: 0} = Library.import_files([item], "real")
    assert File.read!(file) == File.read!(Path.join(root, "_Inbox/Show.mp3"))
    assert Tracks.get_by_path("_Inbox/Show.mp3").tag_title == "Show revisado"
    assert %{imported: 0, skipped: 1} = Library.import_files([item], "repeat")
  end

  @tag :tmp_dir
  test "an imported track's filename matches its copy when the inbox name is taken", %{
    tmp_dir: root
  } do
    source = Path.join(root, "src")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "song.mp3"), "new")
    File.write!(Path.join(root, "_Inbox/song.mp3"), "existing")
    stub_healthy()

    item = %{"source_path" => Path.join(source, "song.mp3")}
    assert %{imported: 1} = Library.import_files([item], "taken-name")
    imported = Tracks.get_by_path("_Inbox/song (2).mp3")
    assert imported.filename == "song (2).mp3"
    assert File.read!(Path.join(root, imported.rel_path)) == "new"
    assert File.read!(Path.join(root, "_Inbox/song.mp3")) == "existing"
  end

  describe "import_files/3" do
    @tag :tmp_dir
    test "a missing track recovers its identity only when the replacement matches its audio", %{
      tmp_dir: root
    } do
      source = Path.join(root, "show.mp3")
      rel = "_Inbox/show.mp3"
      hash = :crypto.hash(:sha256, "original") |> Base.encode16(case: :lower)

      old =
        insert(:track,
          rel_path: rel,
          filename: "show.mp3",
          status: :missing,
          content_sha256: hash,
          personal_note: "Entrada do set"
        )

      stub_healthy()

      File.write!(source, "other recording")
      assert %{imported: 1} = Library.import_files([%{"source_path" => source}], "different")
      assert Tracks.get(old.id).status == :missing
      other = Tracks.get_by_path("_Inbox/show (2).mp3")
      assert other.id != old.id
      assert is_nil(other.personal_note)

      File.write!(source, "original")
      assert %{imported: 1} = Library.import_files([%{"source_path" => source}], "original")
      assert Tracks.get(old.id).status == :present
      assert Tracks.get(old.id).personal_note == "Entrada do set"
      assert File.read!(Path.join(root, rel)) == "original"
    end

    @tag :tmp_dir
    test "a song whose file is gone or broken takes its original back", %{tmp_dir: root} do
      stub_healthy()
      File.mkdir_p!(Path.join(root, "Forró"))
      marker = %{"ms" => 12_000, "type" => "intro", "source" => "manual"}

      for {status, on_disk} <- [missing_file: nil, corrupt: "damaged"] do
        original = "original of the #{status} song"
        source = Path.join(root, "#{status}.mp3")
        File.write!(source, original)
        rel = "Forró/Trio - #{status}.mp3"
        path = Path.join(root, rel)
        if on_disk, do: File.write!(path, on_disk)

        song =
          insert(:track,
            rel_path: rel,
            filename: Path.basename(rel),
            genre_folder: "forro",
            content_sha256: digest(original),
            integrity_status: status,
            tag_artist: "Trio",
            tag_title: "Nome revisado",
            norm_artist: "a",
            norm_title: "t",
            loudness_lufs: -14.0,
            gain_applied_db: 6.0,
            gain_applied_at: ~U[2026-01-01 00:00:00Z],
            personal_note: "abre o baile",
            cue_points: [marker]
          )

        {:ok, set} = Beatgrid.Sets.create("Baile #{status}")
        {:ok, _} = Beatgrid.Sets.append(set, song)

        assert {:ok, [row]} = Library.preview_import(source, ai: false)
        refute row.duplicate
        refute row.near_dup

        item = %{"source_path" => source, "sha256" => row.sha256, "artist" => row.artist}
        assert %{imported: 1, skipped: 0} = Library.import_files([item], "back")

        assert File.read!(path) == original
        assert [back] = Tracks.list_by(status: :present, genre_folder: "forro", ids: [song.id])
        assert %{rel_path: ^rel, integrity_status: :unchecked, gain_applied_at: nil} = back
        assert %{personal_note: "abre o baile", cue_points: [^marker]} = back
        assert {back.tag_artist, back.tag_title} == {"Trio", "Nome revisado"}
        assert back.file_size_bytes == byte_size(original)
        assert [_seat] = RecSetQuery.rows_for_track(song.id)
        assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: song.id, prepare: true})

        # and now it is in the library
        assert {:ok, [%{duplicate: true}]} = Library.preview_import(source, ai: false)
        assert %{imported: 0, skipped: 1} = Library.import_files([item], "again")
      end

      # The damaged file waits in quarantine; nothing else was added.
      assert File.read!(Path.join(root, "_Quarantine/Trio - corrupt.mp3")) == "damaged"
      assert File.ls!(Path.join(root, "_Inbox")) == []
      assert length(Tracks.list_by([])) == 2
    end

    @tag :tmp_dir
    test "a source as broken as the library's file is still a duplicate", %{tmp_dir: root} do
      stub_healthy()
      source = Path.join(root, "song.mp3")
      File.write!(source, "damaged")
      File.write!(Path.join(root, "_Inbox/song.mp3"), "damaged")

      insert(:track,
        rel_path: "_Inbox/song.mp3",
        content_sha256: digest("damaged"),
        integrity_status: :corrupt
      )

      assert {:ok, [%{duplicate: true}]} = Library.preview_import(source, ai: false)
      assert %{skipped: 1} = Library.import_files([%{"source_path" => source}], "same")
      refute File.exists?(Path.join(root, "_Quarantine"))
    end

    @tag :tmp_dir
    test "copies new files with reviewed overrides, skips dup, broadcasts progress", %{
      tmp_dir: root
    } do
      src = Path.join(root, "src")
      File.mkdir_p!(src)
      new_file = Path.join(src, "novo.mp3")
      dup_file = Path.join(src, "ja_existe.mp3")
      File.write!(new_file, "new-bytes")
      File.write!(dup_file, "dup-bytes")

      stub_healthy()

      # A track whose content hash matches dup_file already exists → it's skipped.
      dup_sha = :sha256 |> :crypto.hash("dup-bytes") |> Base.encode16(case: :lower)

      insert(:track,
        status: :present,
        content_sha256: dup_sha,
        rel_path: "_Inbox/ja_existe.mp3",
        filename: "ja_existe.mp3"
      )

      File.write!(Path.join(root, "_Inbox/ja_existe.mp3"), "dup-bytes")

      Library.subscribe_import()

      items = [
        %{"source_path" => new_file, "artist" => "Djavan", "title" => "Sina"},
        %{"source_path" => dup_file, "artist" => "X", "title" => "Y"}
      ]

      assert %{imported: 1, skipped: 1} = Library.import_files(items, "b1")

      # The new track exists in _Inbox with the OVERRIDE artist/title.
      created = Tracks.get_by_path("_Inbox/novo.mp3")
      assert created
      assert created.tag_artist == "Djavan"
      assert created.tag_title == "Sina"
      assert created.source_playlist == "import"
      assert created.status == :present
      assert File.exists?(Path.join(root, "_Inbox/novo.mp3"))

      # Originals are left untouched.
      assert File.exists?(new_file)
      assert File.exists?(dup_file)

      assert_receive {:import_progress, %{batch_id: "b1", status: :running, total: 2, done: 0}}
      assert_receive {:import_progress, %{batch_id: "b1", status: :done, imported: 1, skipped: 1}}
    end

    @tag :tmp_dir
    test "blank overrides keep the file's own tags", %{tmp_dir: root} do
      src = Path.join(root, "src")
      File.mkdir_p!(src)
      file = Path.join(src, "tagged.mp3")
      File.write!(file, "bytes")
      stub_healthy()

      items = [%{"source_path" => file, "artist" => "", "title" => ""}]
      assert %{imported: 1, skipped: 0} = Library.import_files(items, "b2")

      created = Tracks.get_by_path("_Inbox/tagged.mp3")
      # stub_healthy/0 tags are "A"/"T" — kept since overrides are blank.
      assert created.tag_artist == "A"
      assert created.tag_title == "T"
    end

    @tag :tmp_dir
    test "normalizes a lying extension on copy: .mpeg lands as .mp3, .mp4 as .m4a", %{
      tmp_dir: root
    } do
      src = Path.join(root, "src")
      File.mkdir_p!(src)
      josy = Path.join(src, "Josy - Todo Mundo Bole.mpeg")
      savinho = Path.join(src, "Savinho - Sorrindo e Cantando.mp4")
      File.write!(josy, "mp3-bytes")
      File.write!(savinho, "aac-bytes")

      stub(Beatgrid.Audio.Mock, :read_metadata, fn path ->
        if File.read!(path) == "mp3-bytes",
          do: {:ok, %Metadata{format_name: "mp3", duration_ms: 159_533}},
          else: {:ok, %Metadata{format_name: "mov,mp4,m4a,3gp,3g2,mj2", duration_ms: 177_393}}
      end)

      items = [
        %{"source_path" => josy, "artist" => "Josy", "title" => "Todo Mundo Bole"},
        %{"source_path" => savinho, "artist" => "Savinho", "title" => "Sorrindo e Cantando"}
      ]

      assert %{imported: 2, skipped: 0} = Library.import_files(items, "b3")

      # The copy is byte-identical — only the name stops lying.
      assert File.read!(Path.join(root, "_Inbox/Josy - Todo Mundo Bole.mp3")) == "mp3-bytes"

      assert File.read!(Path.join(root, "_Inbox/Savinho - Sorrindo e Cantando.m4a")) ==
               "aac-bytes"

      assert %{format: :mp3} = Tracks.get_by_path("_Inbox/Josy - Todo Mundo Bole.mp3")
      assert %{format: :m4a} = Tracks.get_by_path("_Inbox/Savinho - Sorrindo e Cantando.m4a")

      # Originals untouched — import copies, never moves.
      assert File.exists?(josy)
      assert File.exists?(savinho)
    end

    @tag :tmp_dir
    test "queues the full analysis suite per imported track — no manual Painel sweep", %{
      tmp_dir: root
    } do
      src = Path.join(root, "src")
      File.mkdir_p!(src)
      file = Path.join(src, "nova.mp3")
      File.write!(file, "nova-bytes")
      dup = Path.join(src, "dup.mp3")
      File.write!(dup, "dup-bytes")
      stub_healthy()

      dup_sha = :sha256 |> :crypto.hash("dup-bytes") |> Base.encode16(case: :lower)

      insert(:track,
        status: :present,
        content_sha256: dup_sha,
        rel_path: "_Inbox/dup.mp3",
        filename: "dup.mp3"
      )

      File.write!(Path.join(root, "_Inbox/dup.mp3"), "dup-bytes")

      items = [
        %{"source_path" => file, "artist" => "", "title" => ""},
        %{"source_path" => dup, "artist" => "", "title" => ""}
      ]

      assert %{imported: 1, skipped: 1} = Library.import_files(items, "b4")

      t = Tracks.get_by_path("_Inbox/nova.mp3")
      # The skipped duplicate starts NO preparation: its library twin is already prepared.
      assert [%{args: %{"track_id" => id, "prepare" => true}}] =
               all_enqueued(worker: IntegrityCheckWorker)

      assert id == t.id
    end
  end
end
