defmodule Beatgrid.Library.FileCopyTest do
  # async: false because the trace is on the VM's only file server.
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.{GainApplierMock, LoudnessMock, Metadata}
  alias Beatgrid.{Library, Loudness, Operations}
  alias Beatgrid.Library.FileCopy

  @moduletag :tmp_dir

  setup :isolate_library_root

  setup %{tmp_dir: dir} do
    source = Path.join(dir, "source.mp3")
    # More than one 64 KiB block, and not a multiple of it.
    bytes = :crypto.strong_rand_bytes(200_001)
    File.write!(source, bytes)
    %{source: source, bytes: bytes, dest: Path.join(dir, "copy.part")}
  end

  # The file server answers one request at a time, and the booth asks it for the size of
  # every record it loads.
  defp refute_server_copy(fun) do
    server = Process.whereis(:file_server_2)
    :erlang.trace(server, true, [:receive])
    result = fun.()
    :erlang.trace(server, false, [:receive])

    refute_received {:trace, _, :receive, {:"$gen_call", _, {:copy, _, _, _, _, _}}}

    result
  end

  test "importing a song leaves the file server free for the booth", ctx do
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{title: "T"}} end)

    assert %{imported: 1} =
             refute_server_copy(fn ->
               Library.import_files([%{"source_path" => ctx.source}], "b")
             end)

    assert File.read!(Path.join(ctx.tmp_dir, "_Inbox/source.mp3")) == ctx.bytes
  end

  test "so do a gain and its undo", ctx do
    track = insert(:track, rel_path: "source.mp3", filename: "source.mp3")
    stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)
    stub(GainApplierMock, :apply, fn path, _gain -> File.write(path, "levelled") end)

    {:ok, _} = refute_server_copy(fn -> Loudness.apply_gain(track) end)
    assert File.read!(ctx.source) == "levelled"

    gain = Operations.latest_gain_operation(track.id)
    assert :undone = refute_server_copy(fn -> Operations.undo_operation(gain) end)
    assert File.read!(ctx.source) == ctx.bytes
  end

  test "copies every byte", ctx do
    assert :ok = FileCopy.copy(ctx.source, ctx.dest)
    assert File.read!(ctx.dest) == ctx.bytes
  end

  test "keeps the source's permissions", ctx do
    File.chmod!(ctx.source, 0o664)
    assert :ok = FileCopy.copy(ctx.source, ctx.dest)
    assert Bitwise.band(File.stat!(ctx.dest).mode, 0o777) == 0o664
  end

  test "never writes over a file that is already there", ctx do
    File.write!(ctx.dest, "someone else's")
    assert {:error, :eexist} = FileCopy.copy(ctx.source, ctx.dest)
    assert File.read!(ctx.dest) == "someone else's"
  end

  test "a source it cannot read leaves nothing behind", ctx do
    assert {:error, :enoent} = FileCopy.copy(ctx.source <> ".gone", ctx.dest)
    assert {:error, :eisdir} = FileCopy.copy(ctx.tmp_dir, ctx.dest)
    refute File.exists?(ctx.dest)
  end
end
