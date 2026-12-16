alias Beatgrid.{BrowserFixture, Factory, Library, Markers, Sets}
alias Beatgrid.Library.Tracks

BrowserFixture.run(fn url ->
  rate = 16_000
  seconds = 24

  [first, last] =
    for {name, offset, reason} <- [
          {"No terreiro", 3600, "silence"},
          {"Luz da feira", 6200, "change"}
        ] do
      pcm =
        for n <- 0..(rate * seconds - 1), into: <<>> do
          frequency = if n < div(offset * rate, 1000), do: 220, else: 880
          <<round(5000 * :math.sin(2 * :math.pi() * frequency * n / rate))::signed-little-16>>
        end

      wav =
        <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
          1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
          byte_size(pcm)::little-32, pcm::binary>>

      filename = name <> ".wav"
      File.write!(Path.join(Library.library_root(), filename), wav)

      track =
        Factory.insert(:track,
          rel_path: filename,
          filename: filename,
          format: :wav,
          source_playlist: "youtube",
          content_sha256: name,
          tag_title: name,
          tag_artist: "Trio do ensaio",
          bpm_manual: 120.0,
          duration_ms: seconds * 1000
        )

      # Distinct tones on either side of a seeded cue reveal a wrong start at the output.
      evidence =
        if reason == "silence" do
          %{"ms" => 8400, "silence_ms" => offset, "beat_ms" => 8700, "reason" => "change"}
        else
          %{"ms" => offset, "beat_ms" => offset + 300, "reason" => reason}
        end

      cues = Markers.auto_markers(%{opening: evidence}, track)
      {:ok, stored} = Tracks.replace_auto_markers(track, cues)
      stored
    end

  {:ok, set} = Sets.create_filled("Entradas de teste", [first, last])

  {_, 0} =
    System.cmd("node", [Path.join(__DIR__, "musical_entry.mjs"), url, set.id, first.id, last.id],
      into: IO.stream(),
      stderr_to_stdout: true
    )
end)
