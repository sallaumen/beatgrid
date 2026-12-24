defmodule Beatgrid.SpotifyPlaylistTest do
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Spotify.{Embed, Playlist}

  test "recognizes shared and localized public playlist URLs" do
    id = "2qq0JHZ3xzT6YNlVAWIr73"
    assert {:ok, ^id} = Playlist.id("https://open.spotify.com/playlist/#{id}?si=123")
    assert {:ok, ^id} = Playlist.id("https://open.spotify.com/intl-pt/playlist/#{id}")
    assert :invalid = Playlist.id("https://example.com/playlist/#{id}")
  end

  test "recognizes single public tracks without confusing albums or playlists" do
    id = "4uLU6hMCjMI75M1A2tKUQC"
    assert {:track, ^id} = Playlist.source("https://open.spotify.com/intl-pt/track/#{id}?si=abc")
    assert {:track, ^id} = Playlist.source("spotify:track:#{id}")
    assert {:playlist, ^id} = Playlist.source("https://open.spotify.com/playlist/#{id}")
    assert :invalid = Playlist.source("https://open.spotify.com/album/#{id}")
    assert :invalid = Playlist.source("https://example.com/track/#{id}")
    assert :invalid = Playlist.source("https://open.spotify.com/track/short")
  end

  test "reads all credited artists of a single public track and rejects an unavailable track" do
    id = "4uLU6hMCjMI75M1A2tKUQC"
    entity = %{type: "track", title: "Vem morena", artists: [%{name: "Trio"}, %{name: "Lia"}]}
    opts = [plug: {Req.Test, Embed}]

    Req.Test.stub(Embed, fn conn ->
      assert conn.request_path == "/embed/track/#{id}"
      json = Jason.encode!(%{props: %{pageProps: %{state: %{data: %{entity: entity}}}}})
      Req.Test.html(conn, ~s(<script id="__NEXT_DATA__">#{json}</script>))
    end)

    assert {:ok, %{tracks: [%{artist: "Trio, Lia", title: "Vem morena"}]}} =
             Embed.fetch({:track, id}, opts)

    Req.Test.stub(Embed, &Plug.Conn.send_resp(&1, 404, ""))

    assert {:error, %Beatgrid.Error{code: :spotify_unavailable, message: message}} =
             Embed.fetch({:track, id}, opts)

    assert message =~ "faixa"
  end

  @tag :tmp_dir
  test "matches a Spotify title to the playable library copy", %{tmp_dir: root} do
    previous = Application.fetch_env!(:beatgrid, :library_root)
    Application.put_env(:beatgrid, :library_root, root)
    on_exit(fn -> Application.put_env(:beatgrid, :library_root, previous) end)
    File.write!(Path.join(root, "local.mp3"), "music")

    track =
      insert(:track, rel_path: "local.mp3", norm_artist: "ze lima", norm_title: "toque tocador")

    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok, %{title: "balanço", tracks: [%{artist: "Zé Lima", title: "Toque Tocador"}]}}
    end)

    assert {:ok, %{tracks: [row]}} =
             Playlist.preview("2qq0JHZ3xzT6YNlVAWIr73")

    assert row.library_id == track.id
  end

  test "reads titles and artists in public preview order, without treating Spotify as audio" do
    data = %{
      "title" => "balanço venenoso",
      "trackList" => [
        %{"title" => "Queijinho do Amor", "subtitle" => "Joaozinho Do Exu"},
        %{"title" => "Toque Tocador", "subtitle" => "Zé Lima"}
      ]
    }

    json = Jason.encode!(%{props: %{pageProps: %{state: %{data: %{entity: data}}}}})

    Req.Test.stub(Embed, fn conn ->
      assert conn.request_path == "/embed/playlist/2qq0JHZ3xzT6YNlVAWIr73"
      Req.Test.html(conn, ~s(<script id="__NEXT_DATA__" type="application/json">#{json}</script>))
    end)

    assert {:ok, %{title: "balanço venenoso", tracks: [first, second]}} =
             Embed.fetch("2qq0JHZ3xzT6YNlVAWIr73", plug: {Req.Test, Embed})

    assert first == %{artist: "Joaozinho Do Exu", title: "Queijinho do Amor"}
    assert second.title == "Toque Tocador"
  end

  test "says when the preview stops at its ceiling and when an entry carries no title" do
    full = for n <- 1..100, do: %{title: "Faixa #{n}", subtitle: "Trio"}
    assert {:ok, %{tracks: tracks, partial?: true, unread: 0}} = fetch_entries(full)
    assert length(tracks) == 100

    entries = [
      %{title: "Vem morena", subtitle: "Trio"},
      %{title: "Gravação do baile", subtitle: nil},
      %{title: "", subtitle: ""},
      %{uri: "spotify:track:4uLU6hMCjMI75M1A2tKUQC"}
    ]

    assert {:ok, %{tracks: tracks, partial?: false, unread: 2}} = fetch_entries(entries)

    assert tracks == [
             %{artist: "Trio", title: "Vem morena"},
             %{artist: "", title: "Gravação do baile"}
           ]
  end

  test "a preview whose entries changed shape is an error, never an empty playlist" do
    assert {:error, %Beatgrid.Error{code: :spotify_unavailable}} =
             fetch_entries([%{name: "Vem morena", artists: ["Trio"]}])

    assert {:ok, %{tracks: []}} = fetch_entries([])
  end

  defp fetch_entries(entries) do
    entity = %{title: "Baile", trackList: entries}
    json = Jason.encode!(%{props: %{pageProps: %{state: %{data: %{entity: entity}}}}})

    Req.Test.stub(
      Embed,
      &Req.Test.html(&1, ~s(<script id="__NEXT_DATA__">#{json}</script>))
    )

    Embed.fetch("2qq0JHZ3xzT6YNlVAWIr73", plug: {Req.Test, Embed})
  end
end
