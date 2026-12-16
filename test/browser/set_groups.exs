# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/set_groups.exs
alias Beatgrid.{BrowserFixture, Factory, Library, SetGroups, Sets}

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Volta ao começo")
  rate = 8_000
  seconds = 12

  # A quiet tone: the decks only need decodable files; the master stays at zero.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  [first, last] =
    for name <- ["Abertura", "Fecho"] do
      filename = name <> ".wav"
      File.write!(Path.join(Library.library_root(), filename), wav)

      Factory.insert(:track,
        rel_path: filename,
        filename: filename,
        format: :wav,
        tag_title: name,
        tag_artist: "Trio do ensaio",
        bpm_manual: 120.0,
        duration_ms: seconds * 1_000
      )
    end

  {:ok, _} = Sets.append(set, first)
  {:ok, _} = Sets.append(set, last)
  {:ok, group} = SetGroups.create("Baile de quinta", :planner)
  {:ok, _} = SetGroups.link(group.id, set.id, 30, :planner)
  {:ok, _} = SetGroups.link(group.id, set.id, 30, :planner)

  {:ok, night} = SetGroups.create("Baile Forrodélico", :planner)

  for {name, style, minutes} <- [
        {"Chegada · MPB", "Nova MPB", 30},
        {"Salão universitário", "Forró Universitário", 60},
        {"Forró roots", "Forró Roots", 120},
        {"Forrodélico", "Forró Psicodélico", 60},
        {"Despedida", "MPB", 30}
      ] do
    tracks =
      for n <- 1..div(minutes, 3) do
        title =
          Enum.at(
            [
              "Linha do horizonte",
              "Vento sul",
              "Amanhã no salão",
              "Varanda aberta",
              "De volta à ilha"
            ],
            rem(n, 5)
          )

        Factory.insert(:track,
          tag_title: title,
          tag_artist: "Trio do ensaio · #{n}",
          duration_ms: 180_000,
          genre_folder: nil,
          tag_genre: if(n > 1, do: style)
        )
      end

    {:ok, source} = Sets.create_filled(name, tracks)
    {:ok, _} = SetGroups.link(night.id, source.id, minutes, :planner)
  end

  for _ <- 1..5 do
    {:ok, _} = Beatgrid.GroupSessions.start(night.id, :planner)
  end

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "set_groups.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_DEMO", night.id},
        {"BEATGRID_GROUP", group.id},
        {"BEATGRID_SOURCE", set.id},
        {"BEATGRID_FIRST_TRACK", first.id}
      ]
    )

  if status != 0, do: raise("Set group browser check failed")
  {first_id, last_id} = {first.id, last.id}
  [^first_id, ^last_id] = Enum.map(Sets.tracks(set), & &1.id)
end)
