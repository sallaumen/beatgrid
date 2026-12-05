defmodule Beatgrid.Imports.SpotifySetPreviewTest do
  use Beatgrid.DataCase, async: false
  import Beatgrid.Factory
  alias Beatgrid.Imports.SpotifySetPreview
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
end
