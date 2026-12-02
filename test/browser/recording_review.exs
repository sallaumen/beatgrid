# MIX_ENV=test mix run --no-start test/browser/recording_review.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo}
alias Beatgrid.Workers.MixAnalyzeWorker

Application.ensure_all_started(:mox)
Mox.set_mox_global()
Mox.stub_with(Beatgrid.Audio.MixCutterMock, Beatgrid.Audio.MixCutterCli)

BrowserFixture.run(fn url ->
  audio = Path.join(Library.library_root(), "ensaio.mp3")

  {_, 0} =
    System.cmd(
      "ffmpeg",
      ~w(-loglevel error -f lavfi -i sine=frequency=220:duration=120 -q:a 8) ++ [audio]
    )

  mix =
    Factory.insert(:mix,
      status: :ready,
      duration_ms: 120_000,
      title: "Forró na varanda · gravação do segundo baile de inverno",
      dj: "DJ da Varanda",
      audio_path: audio
    )

  # The track worker has saved its results and is still completing its job.
  {:ok, job} = MixAnalyzeWorker.enqueue(mix)
  job |> Ecto.Changeset.change(state: "executing") |> Repo.update!()

  titles = [
    "A volta da asa branca",
    "A dança da menina de vestido amarelo no salão da escola de samba",
    "Feira de Mangaio",
    "Retrato de um forró",
    "A vida do viajante",
    "Eu só quero um xodó"
  ]

  artists = ["Marinês", "Trio Nordestino", "Sivuca", "Dominguinhos", "Luiz Gonzaga"]
  track = Factory.insert(:track, tag_title: hd(titles), tag_artist: "Marinês")

  for position <- 0..23 do
    linked = rem(position, 6) == 0

    Factory.insert(:mix_segment,
      mix: mix,
      position: position,
      start_ms: position * 5_000,
      end_ms: (position + 1) * 5_000,
      title: unless(position in [7, 20], do: Enum.at(titles, rem(position, 6))),
      artist:
        if(linked,
          do: track.tag_artist,
          else: unless(position == 20, do: Enum.at(artists, rem(position, 5)))
        ),
      matched_track_id: if(linked, do: track.id),
      bpm_detected: 91.0 + position,
      camelot_detected: "#{1 + rem(position, 12)}A"
    )
  end

  for {title, dj, titles} <- [
        {"Baile do Estreito", "DJ Morena", [nil, "Forró no escuro"]},
        {"Xote no Mercado das Flores", "DJ Raiz", ["Feira de Mangaio", "Vem Morena"]},
        {"Roda de Domingo", "DJ Cacau", [nil, nil, nil]}
      ] do
    recording = Factory.insert(:mix, title: title, dj: dj, status: :ready, duration_ms: 360_000)

    for {name, position} <- Enum.with_index(titles) do
      Factory.insert(:mix_segment,
        mix: recording,
        position: position,
        start_ms: position * 120_000,
        end_ms: (position + 1) * 120_000,
        title: name
      )
    end
  end

  {_, status} =
    System.cmd(
      "node",
      [Path.join(__DIR__, "recording_review.mjs"), "#{url}/sets-online/#{mix.id}"],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Recording review failed with status #{status}")

  if Repo.exists?(Oban.Job.query(worker: Beatgrid.Workers.MixCutWorker, args: %{mix_id: mix.id})) do
    raise "The previous cut draft queued a job after its replacement opened"
  end
end)
