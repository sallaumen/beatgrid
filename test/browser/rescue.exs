# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/rescue.exs
alias Beatgrid.Audio.IntegrityCheckerMock
alias Beatgrid.{BrowserFixture, Factory, Library, Operations}

Application.ensure_all_started(:mox)
Mox.set_mox_global()
Mox.stub(IntegrityCheckerMock, :check, fn _path -> :ok end)

Mox.stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
  {:ok, %Beatgrid.Audio.Metadata{duration_ms: 200_000}}
end)

BrowserFixture.run(fn url ->
  write = fn rel ->
    path = Path.join(Library.library_root(), rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "audio")
  end

  quarantine = fn attrs, origin ->
    track = Factory.insert(:track, Keyword.merge([status: :quarantined], attrs))
    write.(track.rel_path)

    if origin do
      {:ok, _} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          from: origin,
          to: track.rel_path,
          batch_id: Uniq.UUID.uuid7()
        })
    end

    track
  end

  Factory.insert(:genre_folder,
    key: "forro_roots",
    display_name: "Forró Roots",
    dir_name: "Forró Roots"
  )

  song = [tag_artist: "Edmilson Sanfoneiro", tag_title: "Agora Vou Dançar"]
  norm = [norm_artist: "edmilson sanfoneiro", norm_title: "agora vou dancar"]
  ghost_rel = "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar.mp3"

  ghost =
    Factory.insert(
      :track,
      song ++
        norm ++
        [
          rel_path: ghost_rel,
          integrity_status: :missing_file,
          integrity_checked_at: ~U[2026-12-06 19:12:00Z],
          duration_ms: 154_000,
          bitrate_kbps: 325,
          file_size_bytes: 5
        ]
    )

  twin =
    quarantine.(
      song ++
        norm ++
        [
          rel_path: "_Quarantine/Edmilson Sanfoneiro - Agora Vou Dançar.mp3",
          duration_ms: 154_000,
          bitrate_kbps: 325
        ],
      ghost_rel
    )

  write.(
    "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar.sync-conflict-20260702-073009-OVVAN4O.mp3"
  )

  playing =
    Factory.insert(:track,
      tag_artist: "Ana Frango Elétrico",
      tag_title: "Insista Em Mim",
      norm_artist: "ana frango eletrico",
      norm_title: "insista em mim",
      rel_path: "Forró MPB/Ana Frango Elétrico - Insista Em Mim.mp3",
      integrity_status: :ok,
      duration_ms: 213_000,
      bitrate_kbps: 330
    )

  write.(playing.rel_path)

  quarantine.(
    [
      tag_artist: "Ana Frango Elétrico",
      tag_title: "Insista Em Mim",
      norm_artist: "ana frango eletrico",
      norm_title: "insista em mim",
      rel_path: "_Quarantine/Ana Frango Elétrico - Insista Em Mim.mp3",
      duration_ms: 175_000,
      bitrate_kbps: 140
    ],
    "Forró MPB/Ana Frango Elétrico - Insista Em Mim (2).mp3"
  )

  quarantine.(
    [
      tag_artist: "Ton Oliveira",
      tag_title: "Ponteio de Viola",
      rel_path: "_Quarantine/Ton Oliveira - Ponteio de Viola.mp3",
      duration_ms: 203_000,
      bitrate_kbps: 131
    ],
    "Forró Roots/Ton Oliveira - Ponteio de Viola.mp3"
  )

  orphan =
    quarantine.([rel_path: "_Quarantine/FESTA DE ADEUS.mp3", filename: "FESTA DE ADEUS.mp3"], nil)

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "rescue.mjs"), url, ghost.id, twin.id, orphan.id],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Rescue checks failed with status #{status}")
end)
