defmodule Beatgrid.CliTest do
  use ExUnit.Case, async: true

  # Anything that starts an OS process outside the managed port can outlive its
  # job and stutter a live set (AGENTS.md, CLI hardening law).
  @unmanaged ~r/System\.cmd|System\.shell|Port\.open|:os\.cmd/

  test "only Beatgrid.Cli starts external programs" do
    offenders =
      for path <- Path.wildcard("lib/**/*.ex"),
          not String.starts_with?(path, "lib/beatgrid/cli/"),
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(@unmanaged, line),
          do: "#{path}:#{number}"

    assert offenders == []
  end
end
