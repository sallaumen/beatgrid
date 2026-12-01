# `:ffprobe`/`:ffmpeg`/`:mp3gain`/`:librosa`-tagged tests shell out to real binaries;
# excluded by default (run e.g. with `mix test --include ffprobe --include ffmpeg`).
# Lets a test make one batch enqueue fail; Oban only refuses an invalid job.
Mimic.copy(Beatgrid.Workers.VocalReviewWorker)

ExUnit.start(exclude: [:ffprobe, :ffmpeg, :mp3gain, :librosa])
Ecto.Adapters.SQL.Sandbox.mode(Beatgrid.Repo, :manual)
