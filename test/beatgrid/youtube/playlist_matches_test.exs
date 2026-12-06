defmodule Beatgrid.YouTube.PlaylistMatchesTest do
  use Beatgrid.DataCase, async: false, oban: true
  import Beatgrid.Factory
  alias Beatgrid.Workers.DownloadWorker
  alias Beatgrid.YouTube.Preview

  setup :isolate_library_root

  @tag :tmp_dir
  test "confirming all playlist entries only queues missing recordings", %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "_Inbox"))
    tagged = insert(:track, norm_artist: "trio", norm_title: "baile")
    File.write!(Path.join(root, tagged.rel_path), "audio")

    saved =
      insert(:track,
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => "https://youtu.be/bbbbbbbbbbb"}
      )

    File.write!(Path.join(root, saved.rel_path), "audio")

    insert(:track,
      source_playlist: "youtube",
      raw_tags: %{"youtube_url" => "https://youtu.be/ccccccccccc"}
    )

    rows =
      for {id, title} <- [
            {"aaaaaaaaaaa", "Trio - Baile"},
            {"bbbbbbbbbbb", "Arquivo renomeado"},
            {"ccccccccccc", "Trio - Baile (ao vivo)"}
          ] do
        %{
          id: id,
          title: title,
          url: "https://www.youtube.com/watch?v=" <> id,
          playlist_url: "https://www.youtube.com/playlist?list=PL1",
          playlist_index: 1,
          playlist_title: "Festa"
        }
      end

    assert {:ok, _} = Preview.confirm(rows, Enum.map(rows, & &1.id), nil)
    assert [%{args: %{"video_id" => "ccccccccccc"}}] = all_enqueued(worker: DownloadWorker)
  end
end
