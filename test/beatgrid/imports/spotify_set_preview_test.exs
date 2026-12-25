defmodule Beatgrid.Imports.SpotifySetPreviewTest do
  use Beatgrid.DataCase, async: false
  import Beatgrid.Factory
  alias Beatgrid.Imports.{SpotifyMatches, SpotifySetPreview}
  alias Beatgrid.Library.Normalize
  alias Beatgrid.YouTube.DownloaderMock
  setup :isolate_library_root
  setup :set_mox_global
  setup :verify_on_exit!

  @tag :tmp_dir
  test "reviews versions only for distinct missing songs and preserves playlist order", %{
    tmp_dir: root
  } do
    track = insert(:track, rel_path: "known.mp3", norm_artist: "trio", norm_title: "local")
    File.write!(Path.join(root, "known.mp3"), "audio")

    expect(DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
      {:ok,
       [
         %{id: "aaaaaaaaaaa", title: "Trio - Nova"},
         %{id: "bbbbbbbbbbb", title: "Trio - Nova (ao vivo)"}
       ]}
    end)

    rows = [
      %{artist: "Trio", title: "Nova"},
      %{artist: "Trio", title: "Local"},
      %{artist: "Trio", title: "Nova"}
    ]

    assert [missing, saved] = SpotifySetPreview.prepare(rows)
    assert Enum.map(missing.versions, & &1.id) == ["aaaaaaaaaaa", "bbbbbbbbbbb"]
    assert saved.library_id == track.id
    assert saved.versions == []
  end

  @tag :tmp_dir
  test "the DJ can pick between two local recordings without searching YouTube", %{tmp_dir: root} do
    [_, live] =
      for name <- ["studio.mp3", "live.mp3"] do
        File.write!(Path.join(root, name), "audio")
        insert(:track, rel_path: name, norm_artist: "trio", norm_title: "baile")
      end

    assert [row] = SpotifySetPreview.prepare([%{artist: "Trio", title: "Baile"}])
    assert Enum.map(row.local_options, & &1.rel_path) == ["live.mp3", "studio.mp3"]
    assert {:ok, [%{library_id: id}]} = SpotifySetPreview.select([row], %{"0" => live.id})
    assert id == live.id
    assert {:error, _} = SpotifySetPreview.select([row], %{"0" => Ecto.UUID.generate()})
  end

  test "confirmation is tied to the reviewed alternatives, with an explicit link for a missing result" do
    known = %{title: "Local", artist: "Trio", versions: [], library_id: Ecto.UUID.generate()}

    a = %{
      id: "aaaaaaaaaaa",
      url: "https://www.youtube.com/watch?v=aaaaaaaaaaa",
      title: "Primeira"
    }

    b = %{
      id: "bbbbbbbbbbb",
      url: "https://www.youtube.com/watch?v=bbbbbbbbbbb",
      title: "Alternativa"
    }

    missing = %{known | title: "Nova", library_id: nil, versions: [a, b]}
    absent = %{missing | title: "Rara", versions: []}

    assert {:ok, [%{id: "bbbbbbbbbbb"}, ^known, %{id: "ccccccccccc"}]} =
             SpotifySetPreview.select([missing, known, absent], %{
               "0" => b.id,
               "2" => "https://youtu.be/ccccccccccc"
             })

    assert {:error, _} = SpotifySetPreview.select([missing], %{"0" => "ccccccccccc"})
    assert {:error, _} = SpotifySetPreview.select([absent], %{})
  end

  @tag :tmp_dir
  test "a local suggestion that has disappeared no longer offers a second link field" do
    expect(DownloaderMock, :list_entries, fn "ytsearch3:Trio Feira" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Feira"}]}
    end)

    song = %{artist: "Trio", title: "Feira", library_review: true, library_id: nil}
    assert [row] = SpotifySetPreview.prepare([song])
    refute row[:library_review]
    assert [%{id: "aaaaaaaaaaa"}] = row.versions
  end

  @tag :tmp_dir
  test "a pasted video survives a new local credit match, with or without search results",
       %{tmp_dir: root} do
    row = %{artist: "Trio", title: "Nova", library_id: nil, versions: []}
    suggested = %{row | versions: [%{id: "bbbbbbbbbbb", title: "Nova"}]}
    url = "https://youtu.be/aaaaaaaaaaa"
    File.write!(Path.join(root, "studio.mp3"), "local")

    insert(:track,
      rel_path: "studio.mp3",
      tag_artist: "Trio",
      norm_artist: "trio",
      tag_title: "Nova",
      norm_title: "nova"
    )

    assert {:ok, [%{id: "aaaaaaaaaaa", explicit_link?: true}]} =
             SpotifySetPreview.select([row], %{"0" => url})

    assert {:ok, [%{id: "aaaaaaaaaaa", explicit_link?: true}]} =
             SpotifySetPreview.select([suggested], %{"0" => "link"}, %{"0" => url})

    for {choice, link} <- [{"link", ""}, {"link", "invalid"}, {"bbbbbbbbbbb", url}] do
      assert {:error, _} = SpotifySetPreview.select([suggested], %{"0" => choice}, %{"0" => link})
    end
  end

  @tag :tmp_dir
  test "only the exact video can replace an explicit link when a title looks like credits",
       %{tmp_dir: root} do
    video = %{id: "aaaaaaaaaaa", title: "Trio - Nova"}
    explicit = Map.put(video, :explicit_link?, true)
    File.write!(Path.join(root, "studio.mp3"), "local")

    studio =
      insert(:track,
        rel_path: "studio.mp3",
        tag_artist: "Trio",
        norm_artist: "trio",
        tag_title: "Nova",
        norm_title: "nova"
      )

    assert SpotifyMatches.videos([video]) == %{video.id => studio.id}
    assert SpotifyMatches.videos([video, explicit]) == %{}

    File.write!(Path.join(root, "live.mp3"), "live")

    same =
      insert(:track,
        rel_path: "live.mp3",
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => "https://youtu.be/aaaaaaaaaaa"}
      )

    assert SpotifyMatches.videos([explicit]) == %{video.id => same.id}
  end

  @tag :tmp_dir
  test "partial artist credits are a review choice, never a silent substitution", %{tmp_dir: root} do
    for {path, artist, title} <- [
          {"duet.mp3", "Clara Luz / Trio Norte", "Luar"},
          {"live.mp3", "Clara Luz", "Luar (Ao Vivo)"},
          {"cover.mp3", "Outro Grupo", "Luar"},
          {"missing.mp3", "Clara Luz", "Luar"}
        ] do
      unless path == "missing.mp3", do: File.write!(Path.join(root, path), "sound")

      insert(:track,
        rel_path: path,
        tag_artist: artist,
        tag_title: title,
        norm_artist: Normalize.normalize(artist),
        norm_title: Normalize.normalize(title)
      )
    end

    assert [row] = SpotifySetPreview.prepare([%{artist: "Clara Luz", title: "Luar"}])
    assert [%{rel_path: "duet.mp3", id: id}] = row.local_options
    assert {:error, _} = SpotifySetPreview.select([row], %{})
    link = %{"0" => "https://youtu.be/bbbbbbbbbbb"}
    assert {:ok, [%{id: "bbbbbbbbbbb"}]} = SpotifySetPreview.select([row], %{"0" => ""}, link)
    assert {:error, _} = SpotifySetPreview.select([row], %{"0" => id}, link)
    assert {:error, _} = SpotifySetPreview.select([row], %{}, %{"0" => "invalid"})
    assert {:ok, [%{library_id: ^id}]} = SpotifySetPreview.select([row], %{"0" => id})
  end

  @tag :tmp_dir
  test "different versions, titles and unrelated artist credits do not block a missing song", %{
    tmp_dir: root
  } do
    for {file, title} <- [
          {"live.mp3", "Luar Novo - Clara Luz (Ao Vivo)"},
          {"remix.mp3", "Luar Novo (Remix)"},
          {"fragment.mp3", "Luar Novo de Abril"},
          {"other.mp3", "Luar Novo - Outra Cantora"},
          {"medley.mp3", "Luar Novo / Sol"}
        ] do
      File.write!(Path.join(root, file), "sound")

      insert(:track,
        rel_path: file,
        tag_artist: "Clara Luz",
        tag_title: title,
        norm_artist: "clara luz",
        norm_title: Normalize.normalize(title),
        source_playlist: "youtube"
      )
    end

    expect(DownloaderMock, :list_entries, fn "ytsearch3:Clara Luz Luar Novo" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Luar Novo"}]}
    end)

    assert [%{library_id: nil, versions: [%{id: "aaaaaaaaaaa"}]}] =
             SpotifySetPreview.prepare([%{artist: "Clara Luz", title: "Luar Novo"}])
  end

  @tag :tmp_dir
  test "when local audio arrives during review the original Spotify credits prevent a second download",
       %{tmp_dir: root} do
    row = %{
      artist: "Clara Luz, Banda Sul",
      title: "Sertão Azul",
      library_id: nil,
      versions: [
        %{
          id: "aaaaaaaaaaa",
          title: "Canal - Vídeo 01",
          url: "https://www.youtube.com/watch?v=aaaaaaaaaaa"
        }
      ]
    }

    local =
      insert(:track,
        rel_path: "local.mp3",
        tag_artist: "Banda Sul / Clara Luz",
        tag_title: "Sertão Azul",
        norm_title: "sertao azul",
        norm_artist: "banda sul clara luz"
      )

    File.write!(Path.join(root, local.rel_path), "audio")
    assert {:ok, [selected]} = SpotifySetPreview.select([row], %{"0" => "aaaaaaaaaaa"})
    assert selected.library_id == local.id
    refute Map.has_key?(selected, :id)
  end

  @tag :tmp_dir
  test "artist order, featured credits and video decorations share one search per distinct version",
       %{tmp_dir: root} do
    File.write!(Path.join(root, "local.mp3"), "audio")

    local =
      insert(:track,
        rel_path: "local.mp3",
        norm_artist: "banda sul",
        tag_artist: "Banda Sul",
        tag_title: "Caminho (feat. Clara Luz) [Áudio Oficial]",
        norm_title: "caminho feat clara luz audio oficial"
      )

    expect(DownloaderMock, :list_entries, fn _ ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Outra"}]}
    end)

    assert [known, missing] =
             SpotifySetPreview.prepare([
               %{artist: "Clara Luz, Banda Sul", title: "Caminho"},
               %{artist: "Clara Luz, Banda Sul", title: "Outra"},
               %{artist: "Banda Sul, Clara Luz", title: "Outra"}
             ])

    assert known.library_id == local.id
    assert missing.title == "Outra"
  end

  @tag :tmp_dir
  test "a video decoration in parentheses does not hide the file already in the library", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "local.mp3"), "audio")

    local =
      insert(:track,
        rel_path: "local.mp3",
        tag_artist: "Banda Sul",
        norm_artist: "banda sul",
        tag_title: "Caminho (Clipe Oficial)",
        norm_title: "caminho clipe oficial"
      )

    stub(DownloaderMock, :list_entries, fn _ -> {:ok, []} end)

    assert [%{library_id: id}] =
             SpotifySetPreview.prepare([%{artist: "Banda Sul", title: "Caminho"}])

    assert id == local.id
  end

  @tag :tmp_dir
  test "version markers survive cleaned YouTube tags and multi-part titles", %{tmp_dir: root} do
    for {path, title, raw} <- [
          {"remaster.mp3", "Luar", "Clara Luz - Luar (Remastered 2024)"},
          {"cover.mp3", "Luar", "Clara Luz - Luar | Cover"},
          {"mix.mp3", "Sol - Luar - Clara Luz", nil}
        ] do
      File.write!(Path.join(root, path), "audio")

      insert(:track,
        rel_path: path,
        tag_artist: "Clara Luz",
        norm_artist: "clara luz",
        tag_title: title,
        norm_title: Normalize.normalize(title),
        raw_tags: %{"youtube_title" => raw},
        source_playlist: "youtube"
      )
    end

    expect(DownloaderMock, :list_entries, fn _ -> {:ok, [%{id: "aaaaaaaaaaa", title: "Luar"}]} end)

    assert [%{library_id: nil}] =
             SpotifySetPreview.prepare([%{artist: "Clara Luz", title: "Luar"}])
  end
end
