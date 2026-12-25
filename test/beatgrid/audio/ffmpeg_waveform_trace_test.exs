defmodule Beatgrid.Audio.FfmpegWaveformTraceTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Audio.FfmpegWaveform

  defp samples(value, count), do: :binary.copy(<<value::little-signed-16>>, count)

  test "ten seconds keep the middle four silent, even across odd byte boundaries" do
    pcm = samples(8_192, 24_000) <> samples(0, 32_000) <> samples(-16_384, 24_000)
    expected = :binary.copy(<<128>>, 12) <> :binary.copy(<<0>>, 16) <> :binary.copy(<<255>>, 12)

    assert {:ok, ^expected} = FfmpegWaveform.trace_chunks([pcm], 250)

    chunks = for <<part::binary-size(125) <- pcm>>, do: part
    assert {:ok, ^expected} = FfmpegWaveform.trace_chunks(chunks, 250)
  end

  test "the last partial step uses the samples actually decoded" do
    pcm = samples(0, 800) <> samples(-4_096, 9)
    assert {:ok, <<0, 64>>} = FfmpegWaveform.trace_chunks([pcm], 100)
  end

  test "a sample can straddle chunks and contributes to the RMS of its own step" do
    pcm = samples(0, 1_000) <> samples(16_384, 1_000)
    chunks = for <<byte <- pcm>>, do: <<byte>>
    assert {:ok, <<180>>} = FfmpegWaveform.trace_chunks(chunks, 250)
  end

  test "an empty decode never becomes a stored wave" do
    assert {:error, :too_short} = FfmpegWaveform.trace_chunks([], 250)
  end
end
