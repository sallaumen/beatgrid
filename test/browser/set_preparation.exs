# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/set_preparation.exs
alias Beatgrid.{BrowserFixture, Factory, Mixes, Repo, Sets}
alias Ecto.Adapters.SQL.Sandbox

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Ensaio de montagem")
  {:ok, alternate} = Sets.create("Segundo ensaio")

  for genre <- ["Forró do salão", "Forró instrumental"],
      do: Factory.insert(:genre_folder, display_name: genre)

  recording =
    Factory.insert(:mix,
      status: :ready,
      title: "Ensaio da segunda noite · gravação integral do festival de inverno"
    )

  Factory.insert(:mix_segment, mix: recording, position: 0, start_ms: 0, title: "Faixa do ensaio")
  # Untitled: the DJ names it in the row's one-line field.
  Factory.insert(:mix_segment, mix: recording, position: 1, start_ms: 60_000, title: nil)

  tracks =
    for position <- 1..38 do
      track =
        Factory.insert(:track,
          tag_title: "Passagem #{position}",
          tag_artist: "Artista do ensaio",
          bpm_manual: 98.0,
          analyzed_at: DateTime.utc_now(:second)
        )

      {:ok, _} = Sets.append_quiet(set, track)
      track
    end

  {:ok, _} = Sets.append(alternate, Enum.at(tracks, 1))
  {:ok, _} = Sets.append(alternate, Factory.insert(:track, tag_title: "Fecho da segunda noite"))

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "set_preparation.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_SET", set.id},
        {"BEATGRID_FIXTURE_OTHER_SET", alternate.id},
        {"BEATGRID_FIXTURE_TRACK", hd(tracks).id},
        {"BEATGRID_FIXTURE_RECORDING", recording.id}
      ]
    )

  :ok = Sandbox.checkin(Repo)
  :ok = Sandbox.checkout(Repo)
  true = is_nil(Sets.get(set.id)) and is_nil(Sets.get(alternate.id))
  true = is_nil(Mixes.get_mix(recording.id))
  if status != 0, do: raise("Set preparation checks failed with status #{status}")
end)
