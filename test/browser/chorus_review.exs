# MIX_ENV=test BEATGRID_FORRO_RECORDING=/path/to/local.mp3 BEATGRID_OLD_CUE_MS=... BEATGRID_HEARD_MS=... mix run --no-start test/browser/chorus_review.exs
alias Beatgrid.{BrowserFixture, Factory, Library}
alias Beatgrid.Library.Tracks

source = "BEATGRID_FORRO_RECORDING" |> System.fetch_env!() |> Path.expand()
old = "BEATGRID_OLD_CUE_MS" |> System.fetch_env!() |> String.to_integer()
heard = "BEATGRID_HEARD_MS" |> System.fetch_env!() |> String.to_integer()

BrowserFixture.run(fn url ->
  {:ok, tags} = Beatgrid.Audio.Ffprobe.read_metadata(source)
  filename = Path.basename(source)
  File.ln_s!(source, Path.join(Library.library_root(), filename))
  true = old >= 0 and heard >= 0 and max(old, heard) < tags.duration_ms
  original = %{"ms" => old, "source" => "auto", "type" => "cue"}

  intro = %{
    "ms" => heard,
    "source" => "manual",
    "type" => "intro",
    "label" => "Entrada da sanfona"
  }

  track =
    Factory.insert(:track,
      duration_ms: tags.duration_ms,
      rel_path: filename,
      filename: filename,
      tag_title: tags.title || filename,
      cue_points: [original, intro],
      analyzed_at: DateTime.utc_now(:second)
    )

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "chorus_review.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"QA_URL", "#{url}/track/#{track.id}"}]
    )

  if status != 0, do: raise("Chorus review failed")
  points = Tracks.get(track.id).cue_points
  true = intro in points

  [%{"ms" => ^heard, "role" => "chorus", "source" => "manual", "label" => "Volta do refrão"}] =
    Enum.reject(points, &(&1 == intro))
end)
