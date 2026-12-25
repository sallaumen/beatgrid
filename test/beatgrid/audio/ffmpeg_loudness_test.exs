defmodule Beatgrid.Audio.FfmpegLoudnessTest do
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.FfmpegLoudness
  alias Beatgrid.Cli

  @tag :tmp_dir
  test "measures the filter report from a real decoder despite a JSON tag", %{tmp_dir: root} do
    path = Path.join(root, "Ação [1].wav")

    args =
      ~w(-nostdin -v error -f lavfi -i anoisesrc=color=white:d=5:amplitude=0.2:seed=77) ++
        ["-metadata", ~s|comment={"input_i":"-70","input_tp":"-66"}|, path]

    assert {:ok, {_, 0}} = Cli.command("ffmpeg", args, 15_000, stderr_to_stdout: true)
    assert {:ok, %{lufs: lufs, true_peak: peak}} = FfmpegLoudness.measure(path)
    assert is_float(lufs) and lufs > -35 and lufs < -5
    assert is_float(peak) and peak > -20 and peak < 0
  end
end
