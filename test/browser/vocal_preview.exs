# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/vocal_preview.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

Application.ensure_all_started(:mox)
Mox.set_mox_global()
Mox.stub_with(Beatgrid.Audio.MixCutterMock, Beatgrid.Audio.MixCutterCli)

BrowserFixture.run(fn url ->
  tracks =
    for {name, seed, cue} <- [{"Primeira", 13, 9250}, {"Resposta", 79, 1125}] do
      file = "#{seed}.mp3"
      path = Path.join(Library.library_root(), file)

      {_, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-nostdin -v error -f lavfi -i) ++
            ["anoisesrc=color=pink:amplitude=0.6:sample_rate=44100:duration=12:seed=#{seed}"] ++
            ~w(-c:a libmp3lame -q:a 4) ++ [path]
        )

      marker = %{"ms" => cue, "type" => "vocal", "source" => "manual", "label" => "Resposta"}

      track =
        Factory.insert(:track,
          rel_path: file,
          filename: file,
          tag_title: name,
          duration_ms: 12_000,
          cue_points: [marker]
        )

      {track, %{path: path, cue: cue}}
    end

  {:ok, set} = Sets.create_filled("Ensaio do corte", Enum.map(tracks, &elem(&1, 0)))
  fixture = %{url: "#{url}/set/#{set.id}", sides: Enum.map(tracks, &elem(&1, 1))}

  {_, code} =
    System.cmd("node", [Path.join(__DIR__, "vocal_preview.mjs"), Jason.encode!(fixture)],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if code != 0, do: raise("Vocal preview journey failed: #{code}")
end)
