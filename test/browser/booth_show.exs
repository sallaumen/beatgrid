# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_show.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Ensaio dos gestos")
  rate = 12_000

  # A mono pulse at 120 BPM. The level rises at 18 s and drops at 51 s.
  pcm =
    for {seconds, level} <- [{18, 0.24}, {33, 0.48}, {45, 0.14}], into: <<>> do
      beat =
        for n <- 0..(div(rate, 2) - 1), into: <<>> do
          t = n / rate
          sample = level * (0.35 + 0.65 * :math.exp(-18 * t)) * :math.sin(2 * :math.pi() * 96 * t)
          <<round(sample * 32_767)::signed-little-16>>
        end

      :binary.copy(beat, seconds * 2)
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  section = fn ms ->
    %{
      "ms" => ms,
      "source" => "auto",
      "type" => "cue",
      "role" => "repeated_section",
      "repeat_ms" => ms + 12_000
    }
  end

  legacy = %{"ms" => 14_000, "source" => "auto", "type" => "cue"}
  chorus = %{"ms" => 18_000, "source" => "manual", "type" => "cue", "role" => "chorus"}

  vocal = fn ms ->
    %{"ms" => ms, "source" => "manual", "type" => "vocal", "label" => "Vem dançar"}
  end

  tracks =
    for {name, tags, marks} <- [
          {"Salão", ["Abertura"],
           [legacy, chorus, section.(51_000), section.(81_000), vocal.(92_000)]},
          {"Resposta", [], [vocal.(17_000)]},
          {"Despedida", [], []}
        ] do
      filename = name <> ".wav"
      File.write!(Path.join(Library.library_root(), filename), wav)

      Factory.insert(:track,
        rel_path: filename,
        filename: filename,
        format: :wav,
        tag_title: name,
        tag_artist: "Trio do ensaio",
        bpm_manual: 120.0,
        duration_ms: 96_000,
        tags: tags,
        cue_points: marks
      )
    end

  {:ok, _} = Sets.plan(set, %{"mode" => "tracks", "track_count" => 3})
  expected_ids = Enum.map(tracks, & &1.id)
  ^expected_ids = Enum.map(Sets.entries(set), & &1.track.id)
  [first, _, last] = tracks

  %{"type" => "cut", "from_ms" => 92_000, "to_ms" => 17_000} =
    Sets.entry_after(set.id, first.id).transition

  {:ok, _} = Sets.connect(set, last, %{"type" => "echo", "breather" => false})

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_show.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_SET", set.id}]
    )

  if status != 0, do: raise("Booth FX check failed with status #{status}")
end)
