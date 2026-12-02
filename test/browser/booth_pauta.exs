# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_pauta.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo}
alias Beatgrid.Library.TrackLyrics

BrowserFixture.run(fn url ->
  rate = 8_000
  seconds = 132

  # One second holds exactly 110 cycles, so the copies join without a click.
  second =
    for n <- 0..(rate - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  pcm = :binary.copy(second, seconds)

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  File.write!(Path.join(Library.library_root(), "xote.wav"), wav)

  # A xote at 100 BPM (a beat is 600 ms): two verses, a refrão sung three times, a sanfona
  # solo. The rests are the library's: most under a beat, some of two or three.
  verse_1 = [
    {12_000, 3_000, 600, "Acendi o candeeiro na varanda"},
    {15_600, 3_000, 1_800, "Sanfona chamou, eu fui"},
    {20_400, 3_200, 400, "No terreiro a poeira subia"},
    {24_000, 3_000, 1_800, "E a noite inteira era nossa"}
  ]

  verse_2 = [
    {52_800, 3_000, 1_200, "Teu vestido rodava na sala"},
    {57_000, 3_000, 600, "Zabumba marcando o passo"},
    {60_600, 3_000, 1_800, "Eu contei as estrelas do teto"},
    {65_400, 3_000, 600, "E perdi a conta no teu abraço"}
  ]

  chorus = fn at, last_gap ->
    [
      {at, 3_000, 600, "Vem dançar comigo, meu bem"},
      {at + 3_600, 3_000, 1_200, "Que o forró não tem hora pra acabar"},
      {at + 7_800, 3_000, 600, "Vem dançar comigo, meu bem"},
      {at + 11_400, 3_000, last_gap, "Até o sol raiar"}
    ]
  end

  lines =
    for {ms, sung, gap, label} <-
          verse_1 ++
            chorus.(28_800, 9_600) ++
            verse_2 ++ chorus.(69_000, 14_400) ++ chorus.(97_800, 19_800) do
      # Refined like the server does: where the voice stops and how long it rests.
      %{
        "ms" => ms,
        "end_ms" => ms + sung,
        "voice_end_ms" => ms + sung,
        "gap_ms" => gap,
        "label" => label
      }
    end

  section = fn ms, repeat_ms ->
    %{
      "ms" => ms,
      "type" => "cue",
      "source" => "auto",
      "role" => "repeated_vocal",
      "repeat_ms" => repeat_ms,
      "label" => "Entrada de frase repetida"
    }
  end

  track =
    Factory.insert(:track,
      rel_path: "xote.wav",
      filename: "xote.wav",
      format: :wav,
      tag_title: "Xote do candeeiro",
      tag_artist: "Trio do ensaio",
      bpm_manual: 100.0,
      duration_ms: seconds * 1_000,
      cue_points: [section.(28_800, 69_000), section.(69_000, 97_800)]
    )

  Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "fixture", file: %{}, lines: lines})

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_pauta.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_TRACK", track.id}]
    )

  if status != 0, do: raise("booth pauta browser check failed")
end)
