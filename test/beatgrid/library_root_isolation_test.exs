defmodule Beatgrid.LibraryRootIsolationTest do
  use ExUnit.Case, async: true

  test "the test run never points at the DJ's real library" do
    root = Path.expand(Beatgrid.Library.library_root())
    refute root == Path.expand("~/Music/DJ")
    assert String.starts_with?(root, Path.expand(System.tmp_dir!()))
  end
end
