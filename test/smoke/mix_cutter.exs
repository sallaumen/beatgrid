# MIX_ENV=dev mix run --no-start test/smoke/mix_cutter.exs
# Use the booth's adapter configuration without starting the endpoint, database or workers.
alias Beatgrid.Audio.MixCutter

sample = Path.expand("../support/fixtures/sample.mp3", __DIR__)
{:ok, pcm} = MixCutter.preview_pcm(sample, 250, 100)
expected_bytes = 4_800 * 2 * 2
^expected_bytes = byte_size(pcm)
