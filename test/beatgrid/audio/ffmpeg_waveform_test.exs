defmodule Beatgrid.Audio.FfmpegWaveformTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Audio.FfmpegWaveform

  defp samples(value, count), do: :binary.copy(<<value::little-signed-16>>, count)

  test "one level per slice, louder slices higher, whatever the sign" do
    pcm = samples(0, 100) <> samples(4_000, 100) <> samples(-8_000, 100)

    assert {:ok, <<0, quiet, loud>>} = FfmpegWaveform.levels(pcm, 3)
    assert_in_delta loud, quiet * 2, 1
  end

  test "full scale stays inside a byte" do
    assert {:ok, <<255, 255>>} = FfmpegWaveform.levels(samples(-32_768, 20), 2)
  end

  test "samples that do not fill a slice are left out" do
    assert {:ok, levels} = FfmpegWaveform.levels(samples(1_000, 25), 10)
    assert byte_size(levels) == 10
  end

  test "a file with fewer samples than points is refused" do
    assert {:error, :too_short} = FfmpegWaveform.levels(samples(1, 5), 10)
  end
end
