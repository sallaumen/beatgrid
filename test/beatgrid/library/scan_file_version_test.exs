defmodule Beatgrid.Library.ScanFileVersionTest do
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library
  alias Beatgrid.Library.{FileInfo, Scanner, Tracks}

  @moduletag :tmp_dir

  setup :isolate_library_root

  test "moving the file being probed does not recreate its former catalogue entry", %{
    tmp_dir: root
  } do
    path = Path.join(root, "original.mp3")
    File.write!(path, "fixture")
    track = insert(:track, rel_path: "original.mp3", filename: "original.mp3")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn ^path ->
      refute Repo.in_transaction?()
      assert {:ok, _} = Library.rename(track, "renamed.mp3")
      {:error, :not_audio}
    end)

    assert {:ok, %{scanned: 0, failed: []}} = Scanner.scan(root, mark_missing: true)
    assert Tracks.get_by_path("original.mp3") == nil
    assert Tracks.library_ids() == [track.id]
    assert Tracks.get(track.id).rel_path == "renamed.mp3"
    assert File.read!(Path.join(root, "renamed.mp3")) == "fixture"
  end

  test "a deletion during metadata reading reaches missing reconciliation", %{tmp_dir: root} do
    path = Path.join(root, "removed.mp3")
    File.write!(path, "fixture")

    track =
      insert(:track, rel_path: "removed.mp3", filename: "removed.mp3", tag_title: "Reviewed")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn ^path ->
      File.rm!(path)
      {:error, :not_audio}
    end)

    assert {:ok, %{scanned: 0, failed: []}} = Scanner.scan(root, mark_missing: true)
    assert %{status: :missing, tag_title: "Reviewed"} = Tracks.get(track.id)
  end

  test "replacing a path with the same size and mtime retries the new recording", %{tmp_dir: root} do
    rel = "same.mp3"
    path = Path.join(root, rel)
    stage = Path.join(root, "replacement.part")
    File.write!(path, "AAAA")
    File.write!(stage, "BBBB")
    stamp = 1_700_000_000
    File.touch!(path, stamp)
    File.touch!(stage, stamp)
    original_inode = File.stat!(path).inode

    expect(Beatgrid.Audio.Mock, :read_metadata, fn ^path ->
      File.rename!(stage, path)
      assert File.stat!(path, time: :posix).mtime == stamp
      refute File.stat!(path).inode == original_inode
      {:ok, %Metadata{title: "First recording"}}
    end)

    expect(Beatgrid.Audio.Mock, :read_metadata, fn ^path ->
      assert Tracks.get_by_path(rel) == nil
      {:ok, %Metadata{title: "Second recording"}}
    end)

    assert {:ok, %{scanned: 1, failed: []}} = Scanner.scan(root, mark_missing: true)
    assert %{tag_title: "Second recording", content_sha256: digest} = Tracks.get_by_path(rel)
    assert digest == FileInfo.sha256(path)
  end

  test "a storage error at publication keeps the recorded data and requests a retry", %{
    tmp_dir: root
  } do
    path = Path.join(root, "unknown.mp3")
    File.write!(path, "fixture")
    track = insert(:track, rel_path: "unknown.mp3", filename: "unknown.mp3", tag_title: "Saved")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn ^path ->
      File.rename!(path, path <> ".part")
      File.ln_s!("unknown.mp3", path)
      {:ok, %Metadata{title: "Incomplete"}}
    end)

    assert {:error, %Beatgrid.Error{code: :scan_unavailable, details: %{reason: :eloop}}} =
             Scanner.scan(root, mark_missing: true)

    assert %{status: :present, tag_title: "Saved"} = Tracks.get(track.id)
  end

  test "continually replacing a file leaves its catalogue data for the next scan", %{
    tmp_dir: root
  } do
    path = Path.join(root, "changing.mp3")
    File.write!(path, "fixture")
    track = insert(:track, rel_path: "changing.mp3", filename: "changing.mp3", tag_title: "Saved")

    expect(Beatgrid.Audio.Mock, :read_metadata, 2, fn ^path ->
      tmp = Path.join(root, "new.part")
      File.write!(tmp, "replacement")
      File.rename!(tmp, path)
      {:ok, %Metadata{title: "Obsolete"}}
    end)

    assert {:error, %Beatgrid.Error{code: :scan_unavailable, details: %{path: ^path}}} =
             Scanner.scan(root, mark_missing: true)

    assert %{status: :present, tag_title: "Saved"} = Tracks.get(track.id)
  end
end
