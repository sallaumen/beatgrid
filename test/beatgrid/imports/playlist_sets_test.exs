defmodule Beatgrid.Imports.PlaylistSetsTest do
  use Beatgrid.DataCase, async: false, oban: true
  import Beatgrid.Factory
  alias Beatgrid.{Audio, Dedup, Operations, Sets, YouTube}
  alias Beatgrid.Imports.{PlaylistMatches, PlaylistSets}
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.DownloadWorker

  setup :isolate_library_root
  setup :verify_on_exit!

  @source "https://www.youtube.com/playlist?list=PLtest"

  @tag :tmp_dir
  test "reuses files, fills shared downloads in playlist order, and deleting a set keeps the audio",
       %{tmp_dir: root} do
    saved = insert(:track, rel_path: "saved.mp3", norm_artist: "trio", norm_title: "local")
    File.write!(Path.join(root, saved.rel_path), "audio")
    first = video("aaaaaaaaaaa", "Trio - Nova")
    local = video("bbbbbbbbbbb", "Trio - Local")
    last = video("ccccccccccc", "Trio - Ultima")
    rows = [first, local, last, first]

    assert {:ok, set} = PlaylistSets.import(@source, "Festa", rows)
    assert {:ok, same} = PlaylistSets.import(@source, "Festa", rows)
    assert same.id == set.id
    assert Enum.map(Sets.entries(set), & &1.track.id) == [saved.id]

    other = "https://www.youtube.com/playlist?list=PLother"
    assert {:ok, shared} = PlaylistSets.import(other, "Festa", [first])
    assert [_, _] = jobs = all_enqueued(worker: DownloadWorker)

    stub(Audio.Mock, :read_metadata, fn _ -> {:ok, %Audio.Metadata{duration_ms: 1000}} end)

    expect(YouTube.DownloaderMock, :download, 2, fn url, dir ->
      id = URI.decode_query(URI.parse(url).query)["v"]
      File.mkdir_p!(dir)
      path = Path.join(dir, id <> ".mp3")
      File.cp!(Path.join(__DIR__, "../../support/fixtures/sample.mp3"), path)
      {:ok, [%{path: path, title: "Faixa " <> id, url: url}]}
    end)

    for row <- [last, first] do
      job = Enum.find(jobs, &(&1.args["video_id"] == row.id))
      assert :ok = DownloadWorker.perform(job)
    end

    assert [a, b, c] = Enum.map(Sets.entries(set), & &1.track)
    assert b.id == saved.id
    assert [a.raw_tags["youtube_url"], c.raw_tags["youtube_url"]] == [first.url, last.url]
    assert [%{track: %{id: id}}] = Sets.entries(shared)
    assert id == a.id

    assert {:ok, _} = Sets.delete(set)
    refute PlaylistSets.for_source(@source)
    assert Enum.all?([a, b, c], &File.regular?(Path.join(root, &1.rel_path)))
    assert {:ok, again} = PlaylistSets.import(@source, "Festa", rows)
    refute again.id == set.id
    assert Enum.map(Sets.entries(again), & &1.track.id) == [a.id, b.id, c.id]
    assert length(all_enqueued(worker: DownloadWorker)) == 2
  end

  @tag :tmp_dir
  test "a download completing after deletion only updates surviving sets" do
    row = video("aaaaaaaaaaa", "Trio - Nova")
    {:ok, removed} = PlaylistSets.import(@source, "Removido", [row])

    {:ok, kept} =
      PlaylistSets.import("https://www.youtube.com/playlist?list=PLkept", "Mantido", [row])

    assert {:ok, _} = Sets.delete(removed)

    track = insert(:track)
    assert :ok = PlaylistSets.complete(row.url, track)
    assert :ok = PlaylistSets.complete(row.url, track)
    refute Sets.get(removed.id)
    refute PlaylistSets.for_source(@source)
    assert Enum.map(Sets.entries(kept), & &1.track.id) == [track.id]
  end

  @tag :tmp_dir
  test "a local file that disappears during Spotify review leaves no partial set or downloads" do
    removed = insert(:track)
    rows = [%{library_id: removed.id}, video("aaaaaaaaaaa", "Nova")]

    assert {:error, %Beatgrid.Error{code: :missing_audio}} =
             PlaylistSets.import(@source, "Festa", rows)

    assert [] = Sets.list()
    refute_enqueued(worker: DownloadWorker)
  end

  @tag :tmp_dir
  test "a reviewed YouTube replacement survives a new playlist and undo restores the original lookup",
       %{tmp_dir: root} do
    row = video("aaaaaaaaaaa", "Luar Novo - Ana Vale, @trio e Banda do Sul (Disco)")

    keep =
      insert(:track,
        content_sha256: "local-hash",
        tag_artist: "Ana Vale/Trio",
        tag_title: "Luar Novo",
        bitrate_kbps: 320,
        duration_ms: 180_000
      )

    copy =
      insert(:track,
        content_sha256: "video-hash",
        source_playlist: "youtube",
        tag_artist: "Canal",
        tag_title: row.title,
        raw_tags: %{"youtube_url" => row.url},
        duration_ms: 180_400
      )

    for t <- [keep, copy] do
      path = Path.join(root, t.rel_path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, t.content_sha256)
    end

    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    assert PlaylistMatches.by_video([row.id]) == %{row.id => copy.id}
    assert {:ok, %{quarantined: 1, batch_id: batch}} = Dedup.resolve_group(group.id, keep.id)
    {:ok, _} = Dedup.detect()
    assert {:ok, set} = PlaylistSets.import(@source, "Festa", [row])
    refute_enqueued(worker: DownloadWorker)
    assert Enum.map(Sets.entries(set), & &1.track.id) == [keep.id]
    assert Tracks.present_youtube_track_ids([row.id]) == %{row.id => [keep.id]}
    assert PlaylistMatches.by_video([row.id]) == %{row.id => keep.id}
    assert Tracks.get(keep.id).raw_tags == keep.raw_tags
    File.rename!(Path.join(root, keep.rel_path), Path.join(root, "away.mp3"))
    assert PlaylistMatches.by_video([row.id]) == %{}
    File.rename!(Path.join(root, "away.mp3"), Path.join(root, keep.rel_path))

    {:ok, _} = Tracks.update(keep, %{content_sha256: "changed"})
    assert PlaylistMatches.by_video([row.id]) == %{}
    assert {:ok, %{undone: 1}} = Operations.undo_batch(batch)
    assert Tracks.get(copy.id).raw_tags == copy.raw_tags
    assert PlaylistMatches.by_video([row.id]) == %{row.id => copy.id}
  end

  defp video(id, title),
    do: %{id: id, title: title, url: "https://www.youtube.com/watch?v=" <> id}

  @tag :tmp_dir
  test "a Spotify video choice cannot be replaced by a studio file after the video title is cleaned",
       %{tmp_dir: root} do
    saved = insert(:track, rel_path: "studio.mp3", norm_artist: "trio", norm_title: "local")
    File.write!(Path.join(root, saved.rel_path), "audio")
    row = video("aaaaaaaaaaa", "Trio - Local (Remastered)")

    assert {:ok, set} =
             PlaylistSets.import(
               "https://open.spotify.com/playlist/2qq0JHZ3xzT6YNlVAWIr73",
               "Festa",
               [row]
             )

    assert [] = Sets.entries(set)
    assert [%{args: %{"video_id" => "aaaaaaaaaaa"}}] = all_enqueued(worker: DownloadWorker)
  end

  @tag :tmp_dir
  test "a selected video may reveal a local match missing from the Spotify metadata", %{
    tmp_dir: root
  } do
    saved = insert(:track, rel_path: "local.mp3", norm_artist: "trio", norm_title: "local")
    File.write!(Path.join(root, saved.rel_path), "audio")
    row = video("aaaaaaaaaaa", "Trio - Local (Official Video)")

    assert {:ok, set} =
             PlaylistSets.import(
               "https://open.spotify.com/playlist/2qq0JHZ3xzT6YNlVAWIr73",
               "Festa",
               [row]
             )

    assert Enum.map(Sets.entries(set), & &1.track.id) == [saved.id]
    refute_enqueued(worker: DownloadWorker)
  end
end
