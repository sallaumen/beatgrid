# MIX_ENV=test mix run --no-start test/browser/set_timeline.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Baile do terreiro")
  {:ok, empty} = Sets.create("Baile a preparar")
  {:ok, single} = Sets.create("Ensaio de abertura")

  audio = "abertura.mp3"

  {_, 0} =
    System.cmd(
      "ffmpeg",
      ~w(-loglevel error -f lavfi -i sine=frequency=240:duration=45 -q:a 8) ++
        [Path.join(Library.library_root(), audio)]
    )

  artists = ["Marinês", "Trio Nordestino", "Sivuca", "Dominguinhos", "Luiz Gonzaga"]

  tracks =
    for position <- 1..61 do
      title =
        case position do
          1 -> "Na chegada do sanfoneiro"
          31 -> "Quando a sanfona encontra a rabeca no terreiro de São João"
          61 -> "O último xote antes do dia clarear"
          n -> "Baião do terreiro · tomada #{n}"
        end

      track =
        Factory.insert(:track,
          rel_path: if(position == 1, do: audio, else: "baiao-#{position}.mp3"),
          tag_title: title,
          tag_artist: Enum.at(artists, rem(position - 1, length(artists))),
          duration_ms:
            cond do
              position == 1 -> 45_000
              position == 32 -> nil
              true -> 120_000
            end,
          bpm_manual: 82.0 + rem(position * 3, 24)
        )

      transition =
        if position != 1 and rem(position, 2) == 1,
          do: %{"enabled" => true, "type" => "echo", "breather" => position == 31}

      {:ok, _} = Sets.append_quiet(set, track, nil, transition)
      track
    end

  {:ok, _} = Sets.append_quiet(single, hd(tracks))
  spare = Factory.insert(:track, tag_title: "Baião para o bis", tag_artist: "Trio da Serra")

  # Every browser/viewport exercises a persisted edit and an append on its own copy.
  copies =
    for engine <- ~w(chromium webkit), width <- [1280, 1919, 2560, 3440, 5120], into: %{} do
      {:ok, copy} = Sets.duplicate(set)
      {"#{engine}-#{width}", copy.id}
    end

  fixture = %{
    url: url,
    copies: copies,
    empty: empty.id,
    single: single.id,
    tracks: Enum.map(tracks, & &1.id),
    spare: spare.id,
    search: spare.tag_title
  }

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "set_timeline.mjs"), Jason.encode!(fixture)],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Set timeline journey failed with status #{status}")
end)
