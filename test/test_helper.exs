# `:ffprobe`/`:ffmpeg`/`:mp3gain`/`:librosa`-tagged tests shell out to real binaries;
# excluded by default (run e.g. with `mix test --include ffprobe --include ffmpeg`).
# Lets a test make one batch enqueue fail; Oban only refuses an invalid job.
Mimic.copy(Beatgrid.Workers.VocalReviewWorker)

# No test may reach the DJ's real library (config.exs defaults to ~/Music/DJ): a test
# that forgets `isolate_library_root` writes into this throwaway folder instead.
test_library =
  Path.join(
    System.tmp_dir!(),
    "beatgrid-test-library#{System.get_env("MIX_TEST_PARTITION")}"
  )

File.rm_rf!(test_library)
File.mkdir_p!(test_library)
Application.put_env(:beatgrid, :library_root, test_library)

# `:whole_booth` needs Node and jsdom: .github/workflows/nights.yml plays it.
ExUnit.start(exclude: [:ffprobe, :ffmpeg, :mp3gain, :librosa, :whole_booth])
Ecto.Adapters.SQL.Sandbox.mode(Beatgrid.Repo, :manual)
