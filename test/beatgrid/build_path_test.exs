defmodule Beatgrid.BuildPathTest do
  use ExUnit.Case, async: true

  test "the default build root identifies the Elixir and OTP runtimes that own its BEAM files" do
    build_root = Keyword.get(Mix.Project.config(), :build_path, "_build")

    assert Path.basename(build_root) == "elixir-#{System.version()}-otp-#{System.otp_release()}"
  end
end
