defmodule Beatgrid.YouTubeTest do
  # async: false — ingest overrides the global :library_root and writes files.
  use Beatgrid.DataCase, async: false, oban: true

  import Mox

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Jobs
  alias Beatgrid.Library.{NameSync, Tracks}
  alias Beatgrid.Organization
  alias Beatgrid.Repertoire
  alias Beatgrid.Repo
  alias Beatgrid.Soundcharts.{ApiCall, Response}
  alias Beatgrid.Workers.DownloadWorker
  alias Beatgrid.Workers.EnrichWorker
  alias Beatgrid.YouTube

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    :ok
  end

  defp stub_metadata do
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{duration_ms: 1000, bitrate_kbps: 128}}
    end)
  end

  defp expect_download(title) do
    expect(Beatgrid.YouTube.DownloaderMock, :download, fn _url, dest ->
      path = Path.join(dest, "abc.mp3")
      File.write!(path, "audio")
      {:ok, [%{path: path, title: title, url: "https://y/abc"}]}
    end)
  end

  defp expect_download_full(title, views, upload) do
    expect(Beatgrid.YouTube.DownloaderMock, :download, fn _url, dest ->
      path = Path.join(dest, "abc.mp3")
      File.write!(path, "audio")

      {:ok,
       [%{path: path, title: title, url: "https://y/abc", views: views, upload_date: upload}]}
    end)
  end

  @tag :tmp_dir
  test "download_and_ingest creates an _Inbox track with the parsed title" do
    stub_metadata()
    expect_download("Djavan - Sina (Official Video)")

    assert {:ok, 1} = YouTube.download_and_ingest("https://y/abc")

    t = Tracks.get_by_path("_Inbox/abc.mp3")
    assert t.tag_artist == "Djavan"
    assert t.tag_title == "Sina"
    assert t.norm_title == "sina"
    assert t.source_playlist == "youtube"
    assert t.status == :present
    assert t.raw_tags["youtube_url"] == "https://y/abc"

    # a fresh download starts its whole preparation: no manual Manutenção sweep
    assert_enqueued(
      worker: Beatgrid.Workers.IntegrityCheckWorker,
      args: %{track_id: t.id, prepare: true}
    )
  end

  @tag :tmp_dir
  test "a YouTube Music song, titled only by its name, enters with its artist" do
    stub_metadata()

    for {title, artist} <- [{"Rindo à Toa", "Falamansa"}, {"Djavan - Sina", "Djavan"}] do
      expect(Beatgrid.YouTube.DownloaderMock, :download, fn _url, dest ->
        path = Path.join(dest, "#{artist}.mp3")
        File.write!(path, title)
        {:ok, [%{path: path, title: title, url: "https://y/#{artist}", artist: "Falamansa"}]}
      end)

      assert {:ok, track} = YouTube.download_track("https://y/#{artist}", nil)
      assert track.tag_artist == artist
      assert Tracks.library_ids(%{search: artist}) == [track.id]
    end
  end

  describe "a download that was interrupted" do
    # Like yt-dlp: converts onto the final name and accepts a file already there.
    defp expect_attempt(bytes, result \\ :ok) do
      expect(Beatgrid.YouTube.DownloaderMock, :download, fn _url, dest ->
        path = Path.join(dest, "abc.mp3")
        unless File.exists?(path), do: File.write!(path, bytes)

        if result == :ok,
          do: {:ok, [%{path: path, title: "Djavan - Sina", url: "https://y/abc"}]},
          else: result
      end)
    end

    @tag :tmp_dir
    test "is never the audio of the next attempt", %{tmp_dir: root} do
      stub_metadata()
      expect_attempt("half", {:error, :timeout})
      assert {:error, :timeout} = YouTube.download_track("https://y/abc", nil)
      assert File.ls!(Path.join(root, "_Inbox")) == []

      expect_attempt("the whole song")
      assert {:ok, track} = YouTube.download_track("https://y/abc", nil)
      assert File.read!(Path.join(root, track.rel_path)) == "the whole song"
      assert File.ls!(Path.join(root, "_Inbox")) == ["abc.mp3"]
    end

    @tag :tmp_dir
    test "leaves no folder behind when its job is cancelled", %{tmp_dir: root} do
      parent = self()
      set_mox_global()

      expect(Beatgrid.YouTube.DownloaderMock, :download, fn _url, dest ->
        File.write!(Path.join(dest, "abc.mp3"), "half")
        send(parent, :converting)
        Process.sleep(:infinity)
      end)

      pid = spawn(fn -> YouTube.download_track("https://y/abc", nil) end)
      assert_receive :converting, 1_000
      assert [_folder] = File.ls!(Path.join(root, "_Inbox"))

      Process.exit(pid, :kill)
      assert eventually(fn -> File.ls!(Path.join(root, "_Inbox")) == [] end)
    end

    defp eventually(check, tries \\ 100) do
      check.() || (tries > 0 && Process.sleep(10) == :ok && eventually(check, tries - 1))
    end
  end

  @tag :tmp_dir
  test "asking again for a corrupt recording replaces its audio and keeps the bad file aside", %{
    tmp_dir: root
  } do
    stub_metadata()
    File.write!(Path.join(root, "_Inbox/abc.mp3"), "broken")

    track =
      insert(:track,
        rel_path: "_Inbox/abc.mp3",
        filename: "abc.mp3",
        source_playlist: "youtube",
        tag_title: "Sina (ao vivo)",
        raw_tags: %{"youtube_url" => "https://y/abc"},
        integrity_status: :corrupt,
        integrity_error: "invalid data",
        loudness_lufs: -30.0,
        gain_applied_db: 4.0
      )

    expect_download("Djavan - Sina")
    assert {:ok, again} = YouTube.download_track("https://y/abc", nil)

    assert again.id == track.id
    assert again.tag_title == "Sina (ao vivo)"
    assert %{integrity_status: :unchecked, integrity_error: nil} = again
    assert %{loudness_lufs: nil, gain_applied_db: nil} = again
    assert File.read!(Path.join(root, "_Inbox/abc.mp3")) == "audio"
    assert File.read!(Path.join(root, "_Quarantine/abc.mp3")) == "broken"
  end

  @tag :tmp_dir
  test "a playable file already at the path keeps its bytes", %{tmp_dir: root} do
    stub_metadata()
    File.write!(Path.join(root, "_Inbox/abc.mp3"), "levelled audio")
    track = insert(:track, rel_path: "_Inbox/abc.mp3", filename: "abc.mp3", raw_tags: %{})

    expect_download("Djavan - Sina")
    assert {:ok, again} = YouTube.download_track("https://y/abc", nil)

    assert again.id == track.id
    assert again.raw_tags["youtube_url"] == "https://y/abc"
    assert File.read!(Path.join(root, "_Inbox/abc.mp3")) == "levelled audio"
    refute File.exists?(Path.join(root, "_Quarantine"))
  end

  @tag :tmp_dir
  test "DownloadWorker downloads, ingests and reports :ok" do
    stub_metadata()
    expect_download("Luiz Gonzaga - Asa Branca")

    assert :ok = perform_job(DownloadWorker, %{"url" => "https://y/abc"})
    assert Tracks.get_by_path("_Inbox/abc.mp3").tag_artist == "Luiz Gonzaga"
  end

  @tag :tmp_dir
  test "an individual confirmation ticks, queues, finishes and replays the same arrival" do
    stub_metadata()
    expect_download("Trio - Pedido")
    since = DateTime.utc_now()
    :ok = YouTube.subscribe()
    video = "aaaaaaaaaaa"

    row = %{
      id: video,
      title: "Pedido",
      url: "https://www.youtube.com/watch?v=" <> video,
      playlist_url: nil,
      playlist_index: nil,
      playlist_title: nil
    }

    assert {:ok, _batch} = YouTube.Preview.confirm([row], [video], nil)
    assert_receive {:youtube_tick}

    assert [%{id: id, alone?: true, title: "Pedido", started_at: nil}] =
             YouTube.pending_downloads()

    assert %{success: 1} = Oban.drain_queue(queue: :youtube)
    assert_receive {:youtube_tick}
    refute_received {:track_arrived, _}
    assert YouTube.pending_downloads() == []
    track_id = Tracks.get_by_path("_Inbox/abc.mp3").id

    assert [{:track_arrived, %{job_id: ^id, track_id: ^track_id, reused?: false, alone?: true}}] =
             YouTube.recent_arrivals(since)
  end

  @tag :tmp_dir
  test "a running batch song promoted to a single request is reported with its latest priority",
       %{tmp_dir: root} do
    :ok = YouTube.subscribe_arrivals()
    url = "https://www.youtube.com/watch?v=aaaaaaaaaaa"

    track =
      insert(:track,
        source_playlist: "youtube",
        status: :present,
        raw_tags: %{"youtube_url" => url}
      )

    File.write!(Path.join(root, track.rel_path), "synthetic")
    track_id = track.id

    {:ok, pending} = DownloadWorker.enqueue(url, bulk: true)
    id = pending.id
    now = DateTime.utc_now()

    running =
      pending
      |> Ecto.Changeset.change(state: "executing", attempted_at: now)
      |> Repo.update!()
      |> Repo.reload!()

    assert [%{id: ^id, alone?: false, started_at: ^now}] = YouTube.pending_downloads()
    assert {:ok, %{id: ^id}} = DownloadWorker.enqueue(url, bulk: false)
    assert :ok = DownloadWorker.perform(running)

    assert_receive {:track_arrived,
                    %{job_id: ^id, track_id: ^track_id, alone?: true, reused?: true}}

    # A reconnect between publication and Oban's acknowledgement sees exactly one result.
    assert YouTube.pending_downloads() == []

    assert [{:track_arrived, %{job_id: ^id, track_id: ^track_id, alone?: true}}] =
             YouTube.recent_arrivals(now)
  end

  @tag :tmp_dir
  test "outcomes replay in arrival order, including failures" do
    :ok = YouTube.subscribe_arrivals()
    since = DateTime.utc_now()
    stub_metadata()
    expect_download("Trio - Lote")
    {:ok, %{id: id}} = DownloadWorker.enqueue("https://youtu.be/aaaaaaaaaaa", bulk: true)
    assert %{success: 1} = Oban.drain_queue(queue: :youtube)
    assert_receive {:track_arrived, %{job_id: ^id, alone?: false, reused?: false}}

    error = Beatgrid.Error.new(:invalid_link, "Link inválido")
    stub(YouTube.DownloaderMock, :download, fn _, _ -> {:error, error} end)

    for n <- 1..9 do
      {:ok, _} = DownloadWorker.enqueue("https://youtu.be/b#{n}", title: "Pedido #{n}")
      assert %{cancelled: 1} = Oban.drain_queue(queue: :youtube)
    end

    assert Enum.map(YouTube.recent_arrivals(since), fn
             {:download_failed, %{code: :invalid_link, title: title}} -> title
             {:track_arrived, %{job_id: ^id}} -> nil
           end) == [nil | Enum.map(1..9, &"Pedido #{&1}")]

    assert YouTube.recent_arrivals(DateTime.add(DateTime.utc_now(), 1)) == []
  end

  @tag :tmp_dir
  test "one confirmed download completes recommendations that join before and after ingest" do
    stub_metadata()
    original = insert(:recommendation)
    follower = insert(:recommendation)
    late = insert(:recommendation)
    unrelated = insert(:recommendation)
    id = "abcdefghij1"
    url = "https://www.youtube.com/watch?v=#{id}"

    rows = [
      %{
        id: id,
        url: url,
        title: "Sina",
        playlist_url: nil,
        playlist_index: nil,
        playlist_title: nil
      }
    ]

    assert {:ok, first_batch} = YouTube.Preview.confirm(rows, [id], original.id)
    [pending] = Jobs.downloads_in_batch(first_batch)
    running = pending |> Ecto.Changeset.change(state: "executing") |> Repo.update!()

    assert {:ok, second_batch} = YouTube.Preview.confirm(rows, [id], follower.id)
    assert [shared] = Jobs.downloads_in_batch(second_batch)
    assert shared.id == running.id
    expect(Beatgrid.YouTube.DownloaderMock, :download, fn ^url, _dest -> {:error, :timeout} end)
    assert {:error, :timeout} = DownloadWorker.perform(running)
    assert Repertoire.get_recommendation(original.id).status == :new
    assert Repertoire.get_recommendation(follower.id).status == :new

    # A running worker holds the snapshot fetched before the second confirmation.
    expect_download("Djavan - Sina")
    assert :ok = DownloadWorker.perform(running)
    assert Repertoire.get_recommendation(original.id).status == :imported
    assert Repertoire.get_recommendation(follower.id).status == :imported

    # The file is ingested, but Oban hasn't acknowledged the running worker yet.
    assert {:ok, last_batch} = YouTube.Preview.confirm(rows, [id], late.id)
    assert [last] = Jobs.downloads_in_batch(last_batch)
    assert last.id == running.id
    assert Repertoire.get_recommendation(late.id).status == :imported
    assert Repertoire.get_recommendation(unrelated.id).status == :new
  end

  @tag :tmp_dir
  test "a later recommendation waits for its own confirmation of the existing audio" do
    stub_metadata()
    expect_download("Djavan - Sina")
    url = "https://www.youtube.com/watch?v=abcdefghij1"
    assert {:ok, first} = DownloadWorker.enqueue(url)
    assert %{success: 1} = Oban.drain_queue(queue: :youtube)

    recommendation = insert(:recommendation)
    assert {:ok, next} = DownloadWorker.enqueue(url, recommendation_id: recommendation.id)
    assert next.id != first.id
    assert Repertoire.get_recommendation(recommendation.id).status == :new

    expect_download("Djavan - Sina")

    :ok = YouTube.subscribe_arrivals()
    assert %{success: 1} = Oban.drain_queue(queue: :youtube)
    assert_receive {:track_arrived, %{job_id: id, reused?: true}}
    assert id == next.id
    assert Repertoire.get_recommendation(recommendation.id).status == :imported
  end

  test "enqueue schedules one ExpandWorker per non-blank URL line" do
    assert {:ok, 2} = YouTube.enqueue("https://y/1\n\n  https://y/2  \n")

    urls =
      all_enqueued(worker: Beatgrid.Workers.ExpandWorker)
      |> Enum.map(& &1.args["url"])
      |> Enum.sort()

    assert urls == ["https://y/1", "https://y/2"]
  end

  @tag :tmp_dir
  test "download_and_ingest records the playlist provenance (url, index, title) when given one" do
    stub_metadata()
    expect_download("Djavan - Sina (Official Video)")

    playlist = %{url: "https://y/playlist", index: 3, title: "Meu Set"}
    assert {:ok, 1} = YouTube.download_and_ingest("https://y/abc", playlist)

    t = Tracks.get_by_path("_Inbox/abc.mp3")
    assert t.raw_tags["youtube_playlist_url"] == "https://y/playlist"
    assert t.raw_tags["youtube_playlist_index"] == 3
    assert t.raw_tags["youtube_playlist_title"] == "Meu Set"
    assert t.raw_tags["youtube_url"] == "https://y/abc"
  end

  @tag :tmp_dir
  test "a single video (no playlist) carries no playlist provenance" do
    stub_metadata()
    expect_download("Djavan - Sina (Official Video)")

    assert {:ok, 1} = YouTube.download_and_ingest("https://y/abc")

    raw = Tracks.get_by_path("_Inbox/abc.mp3").raw_tags
    refute Map.has_key?(raw, "youtube_playlist_url")
    refute Map.has_key?(raw, "youtube_playlist_index")
    refute Map.has_key?(raw, "youtube_playlist_title")
  end

  @tag :tmp_dir
  test "reconfirming a playlist recording alone preserves reviewed credits and its source" do
    stub_metadata()
    expect_download_full("Djavan - Sina", 420, "20110412")
    playlist = %{url: "https://y/playlist", index: 4, title: "Meu Baile"}
    assert {:ok, 1} = YouTube.download_and_ingest("https://y/abc", playlist)
    track = Tracks.get_by_path("_Inbox/abc.mp3")

    assert {:ok, _} =
             Tracks.update(track, %{
               tag_artist: "Djavan e banda",
               tag_title: "Sina (ao vivo)",
               tag_album: "No palco",
               manual_fields: ["album"]
             })

    expect_download("Djavan - Sina [Vídeo oficial]")
    assert {:ok, 1} = YouTube.download_and_ingest("https://y/abc")
    refreshed = Tracks.get(track.id)

    assert {refreshed.tag_artist, refreshed.tag_title, refreshed.tag_album} ==
             {"Djavan e banda", "Sina (ao vivo)", "No palco"}

    assert refreshed.raw_tags["youtube_playlist_url"] == playlist.url
    assert refreshed.raw_tags["youtube_playlist_title"] == playlist.title
    assert refreshed.raw_tags["youtube_playlist_index"] == 4
    assert refreshed.raw_tags["youtube_title"] == "Djavan - Sina [Vídeo oficial]"
    assert refreshed.youtube_views == 420
    assert refreshed.youtube_published_at == ~D[2011-04-12]
  end

  @tag :tmp_dir
  test "a confirmed new playlist replaces its old position and an unrelated video keeps its own credits" do
    stub_metadata()
    short = "https://youtu.be/abcdefghij1"
    full = "https://www.youtube.com/watch?v=abcdefghij1"
    different = "https://www.youtube.com/watch?v=abcdefghij2"

    stub(Beatgrid.YouTube.DownloaderMock, :download, fn url, dest ->
      path = Path.join(dest, "confirmed.mp3")
      File.write!(path, "fixture from #{url}")
      {:ok, [%{path: path, title: "Banda - Título do vídeo", url: url}]}
    end)

    previous = %{url: "https://y/playlist-1", index: 4, title: "Primeira seleção"}
    next = %{url: "https://y/playlist-2", index: nil, title: nil}
    assert {:ok, 1} = YouTube.download_and_ingest(short, previous)
    track = Tracks.get_by_path("_Inbox/confirmed.mp3")
    assert {:ok, _} = Tracks.update(track, %{tag_title: "Versão do baile"})

    assert {:ok, 1} = YouTube.download_and_ingest(full, next)
    refreshed = Tracks.get(track.id)
    assert refreshed.tag_title == "Versão do baile"
    assert refreshed.raw_tags["youtube_url"] == full
    assert refreshed.raw_tags["youtube_playlist_url"] == next.url
    refute Map.has_key?(refreshed.raw_tags, "youtube_playlist_title")
    refute Map.has_key?(refreshed.raw_tags, "youtube_playlist_index")

    assert {:ok, 1} = YouTube.download_and_ingest(different)
    replaced = Tracks.get(track.id)
    assert replaced.tag_title == "Título do vídeo"
    assert replaced.raw_tags["youtube_url"] == different
    refute Map.has_key?(replaced.raw_tags, "youtube_playlist_url")
  end

  test "expand_and_enqueue fans out one DownloadWorker per video, numbered in playlist order" do
    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn _url ->
      {:ok,
       [
         %{id: "a", title: "One", url: "https://y/a", playlist_title: "Rolê"},
         %{id: "b", title: "Two", url: "https://y/b", playlist_title: "Rolê"}
       ]}
    end)

    assert {:ok, 2} = YouTube.expand_and_enqueue("https://y/playlist")

    jobs =
      all_enqueued(worker: DownloadWorker)
      |> Enum.sort_by(& &1.args["playlist_index"])

    assert Enum.map(jobs, & &1.args["playlist_index"]) == [1, 2]
    assert Enum.all?(jobs, &(&1.priority == 1))
    assert Enum.all?(jobs, &(&1.args["playlist_url"] == "https://y/playlist"))
    assert Enum.all?(jobs, &(&1.args["playlist_title"] == "Rolê"))
  end

  test "expand_and_enqueue of a single video tags no playlist" do
    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn _url ->
      {:ok, [%{id: "a", title: "One", url: "https://y/a", playlist_title: nil}]}
    end)

    assert {:ok, 1} = YouTube.expand_and_enqueue("https://y/a")

    [job] = all_enqueued(worker: DownloadWorker)
    assert job.args["playlist_url"] == nil
    assert job.args["playlist_index"] == nil
    assert job.args["playlist_title"] == nil
  end

  test "a confirmed single selection promotes the same download even after a long playback pause" do
    rows =
      for id <- ~w(abcdefghij1 abcdefghij2 abcdefghij3) do
        %{
          id: id,
          url: "https://www.youtube.com/watch?v=#{id}",
          title: id,
          playlist_url: nil,
          playlist_index: nil,
          playlist_title: nil
        }
      end

    ids = Enum.map(rows, & &1.id)
    assert {:ok, bulk} = YouTube.Preview.confirm(rows, ids, nil)
    [first, selected, last] = Beatgrid.Jobs.downloads_in_batch(bulk)

    selected
    |> Ecto.Changeset.change(inserted_at: DateTime.add(selected.inserted_at, -2, :hour))
    |> Repo.update!()

    assert {:ok, single} = YouTube.Preview.confirm(rows, [selected.args["video_id"]], nil)
    assert {:ok, later_bulk} = YouTube.Preview.confirm(rows, ids, nil)

    assert [requested] = Beatgrid.Jobs.downloads_in_batch(single)
    assert requested.id == selected.id
    assert requested.priority < first.priority
    assert requested.priority < last.priority

    assert Enum.map(Beatgrid.Jobs.downloads_in_batch(later_bulk), & &1.id) ==
             [first.id, selected.id, last.id]

    :ok = Oban.cancel_job(requested.id)
    assert {:ok, fresh} = YouTube.Preview.confirm(rows, [selected.args["video_id"]], nil)
    assert [replacement] = Beatgrid.Jobs.downloads_in_batch(fresh)
    refute replacement.id == requested.id
  end

  test "confirming one song again runs its waiting download now, limited or not" do
    rows =
      for id <- ~w(abcdefghij1 abcdefghij2) do
        %{
          id: id,
          url: "https://www.youtube.com/watch?v=#{id}",
          title: id,
          playlist_url: nil,
          playlist_index: nil,
          playlist_title: nil
        }
      end

    ids = Enum.map(rows, & &1.id)
    assert {:ok, bulk} = YouTube.Preview.confirm(rows, ids, nil)
    due = DateTime.add(DateTime.utc_now(), 9, :minute)

    for {job, error} <-
          Enum.zip(Jobs.downloads_in_batch(bulk), [":timeout", "HTTP Error 429"]) do
      job
      |> Ecto.Changeset.change(
        state: "retryable",
        attempt: 9,
        scheduled_at: due,
        errors: [%{"attempt" => 9, "error" => error}]
      )
      |> Repo.update!()
    end

    # Repeating the whole list is not a request for one song: every delay stands.
    assert {:ok, again} = YouTube.Preview.confirm(rows, ids, nil)
    assert Enum.map(Jobs.downloads_in_batch(again), & &1.scheduled_at) == [due, due]

    for id <- ids do
      assert {:ok, single} = YouTube.Preview.confirm(rows, [id], nil)
      assert [job] = Jobs.downloads_in_batch(single)
      assert %{state: "available", priority: 0, attempt: 9} = job
      assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) <= 0
    end
  end

  test "pending_count counts only downloaded-but-unenriched tracks" do
    insert(:track, status: :present, genre_folder: nil, soundcharts_song_id: nil)

    insert(:track,
      status: :present,
      genre_folder: nil,
      soundcharts_song: build(:soundcharts_song)
    )

    insert(:track, status: :present, genre_folder: "mpb")

    assert YouTube.pending_count() == 1
  end

  @tag :tmp_dir
  test "ingest persiste views/data e marca candidato Ouro quando sem ISRC" do
    stub_metadata()
    expect_download_full("Raridade - Forró de Antigamente", 250, "20120607")

    assert {:ok, 1} = YouTube.download_and_ingest("https://y/abc")

    t = Tracks.get_by_path("_Inbox/abc.mp3")
    assert t.youtube_views == 250
    assert t.youtube_published_at == ~D[2012-06-07]
    assert t.gold_status == :candidate
  end

  defp song_attrs do
    %{
      sc_uuid: "u1",
      name: "Disritmia",
      credit_name: "Casuarina",
      isrc: "BRKMM0900046",
      release_date: ~D[2010-01-05],
      genres: [],
      tempo_bpm: 120.0,
      music_key: 11,
      music_mode: 0,
      energy: 0.6,
      raw: %{}
    }
  end

  test "the pending-scope enrich resolves tracks and creates review suggestions" do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "d")

    track =
      insert(:track,
        status: :present,
        genre_folder: nil,
        soundcharts_song_id: nil,
        tag_artist: "Casuarina",
        tag_title: "Disritmia",
        norm_artist: "casuarina",
        norm_title: "disritmia",
        filename: "abc.mp3",
        rel_path: "_Inbox/abc.mp3"
      )

    expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term ->
      {:ok,
       %Response{
         data: [%{uuid: "u1", name: "Disritmia", credit_name: "Casuarina", release_date: nil}],
         quota_remaining: 999,
         status: 200
       }}
    end)

    expect(Beatgrid.Soundcharts.Mock, :get_song, fn "u1" ->
      {:ok, %Response{data: song_attrs(), quota_remaining: 998, status: 200}}
    end)

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.6, "rationale" => "r"}
         ],
         "resolutions" => [
           %{
             "index" => 1,
             "same_recording" => true,
             "artist" => "Casuarina",
             "title" => "Disritmia",
             "confidence" => 0.9,
             "rationale" => "ok"
           }
         ]
       }}
    end)

    job = %Oban.Job{args: %{"scope" => "pending", "batch_id" => "b"}}
    assert :ok = EnrichWorker.perform(job)

    assert Tracks.get(track.id).soundcharts_song_id
    assert [_rename] = NameSync.list_by(status: :pending)
    assert [move] = Organization.list_by(status: :pending, source: :claude)
    assert move.track_id == track.id
  end

  test "enriching with nothing pending makes no external calls" do
    job = %Oban.Job{args: %{"scope" => "pending", "batch_id" => "b"}}
    assert :ok = EnrichWorker.perform(job)
  end

  test "reparse_polluted_titles strips the channel tail using the stored raw title" do
    polluted =
      insert(:track,
        status: :present,
        tag_artist: "Jota lima",
        tag_title: "Morena linda | Vitrola Forrozeira - Forró pé de serra",
        raw_tags: %{
          "youtube_title" => "Jota lima - Morena linda | Vitrola Forrozeira - Forró pé de serra"
        }
      )

    clean = insert(:track, status: :present, tag_title: "Asa Branca", raw_tags: %{})

    assert {:ok, 1} = YouTube.reparse_polluted_titles()

    reparsed = Tracks.get(polluted.id)
    assert reparsed.tag_artist == "Jota lima"
    assert reparsed.tag_title == "Morena linda"
    assert Tracks.get(clean.id).tag_title == "Asa Branca"

    assert {:ok, 0} = YouTube.reparse_polluted_titles()
  end

  test "expand_and_enqueue lists videos and enqueues one DownloadWorker each (playlist)" do
    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "https://y/playlist" ->
      {:ok,
       [
         %{id: "a", title: "A", url: "https://y/a"},
         %{id: "b", title: "B", url: "https://y/b"}
       ]}
    end)

    assert {:ok, 2} = YouTube.expand_and_enqueue("https://y/playlist")

    jobs = all_enqueued(worker: DownloadWorker)
    assert [_, _] = jobs
    a = Enum.find(jobs, &(&1.args["url"] == "https://y/a"))
    assert a.args["playlist_url"] == "https://y/playlist"
    assert a.args["video_id"] == "a"
  end

  test "expand_and_enqueue sets no playlist_url for a single video" do
    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn _ ->
      {:ok, [%{id: "solo", title: "Solo", url: "https://y/solo"}]}
    end)

    assert {:ok, 1} = YouTube.expand_and_enqueue("https://y/solo")
    [job] = all_enqueued(worker: DownloadWorker)
    assert job.args["playlist_url"] == nil
  end

  test "expand_and_enqueue surfaces an empty expansion as an error" do
    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn _ -> {:ok, []} end)

    assert {:error, :no_entries} = YouTube.expand_and_enqueue("https://y/empty")
    assert all_enqueued(worker: Beatgrid.Workers.DownloadWorker) == []
  end

  test "enrich_track resolves one track on demand and creates review suggestions" do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "d")

    track =
      insert(:track,
        status: :present,
        genre_folder: nil,
        soundcharts_song_id: nil,
        tag_artist: "Casuarina",
        tag_title: "Disritmia",
        norm_artist: "casuarina",
        norm_title: "disritmia",
        filename: "abc.mp3",
        rel_path: "_Inbox/abc.mp3"
      )

    expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term ->
      {:ok,
       %Response{
         data: [%{uuid: "u1", name: "Disritmia", credit_name: "Casuarina", release_date: nil}],
         quota_remaining: 999,
         status: 200
       }}
    end)

    expect(Beatgrid.Soundcharts.Mock, :get_song, fn "u1" ->
      {:ok, %Response{data: song_attrs(), quota_remaining: 998, status: 200}}
    end)

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.6, "rationale" => "r"}
         ],
         "resolutions" => [
           %{
             "index" => 1,
             "same_recording" => true,
             "artist" => "Casuarina",
             "title" => "Disritmia",
             "confidence" => 0.9,
             "rationale" => "ok"
           }
         ]
       }}
    end)

    assert {:ok, %{resolved: true}} = YouTube.enrich_track(track.id)

    assert Tracks.get(track.id).soundcharts_song_id
    assert [_rename] = NameSync.list_by(status: :pending)
    assert [move] = Organization.list_by(status: :pending, source: :claude)
    assert move.track_id == track.id
  end

  test "enrich_track enfileira análise local quando a faixa não tem bpm_detected" do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "d")

    track =
      insert(:track,
        status: :present,
        genre_folder: nil,
        soundcharts_song_id: nil,
        bpm_detected: nil,
        tag_artist: "Raro",
        tag_title: "Inédito",
        norm_artist: "raro",
        norm_title: "inedito",
        filename: "x.mp3",
        rel_path: "_Inbox/x.mp3"
      )

    expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term ->
      {:ok, %Response{data: [], quota_remaining: 999, status: 200}}
    end)

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.3, "rationale" => "r"}
         ],
         "resolutions" => []
       }}
    end)

    assert {:ok, %{resolved: false}} = YouTube.enrich_track(track.id)
    assert_enqueued(worker: Beatgrid.Workers.AnalyzeWorker, args: %{track_id: track.id})
  end

  @tag :tmp_dir
  test "no_match carimba sc_attempted_at" do
    track = insert(:track, tag_artist: "Ninguém", tag_title: "Inédita", norm_artist: "ninguem")

    expect(Beatgrid.Soundcharts.Mock, :search_song, fn _ ->
      {:ok, %Beatgrid.Soundcharts.Response{data: [], quota_remaining: 999, status: 200}}
    end)

    assert :no_match = YouTube.resolve_track_enrich(track)
    assert Tracks.get(track.id).sc_attempted_at
  end

  @tag :tmp_dir
  test "enrich confirma Ouro quando Soundcharts não acha" do
    track = insert(:track, tag_artist: "Ninguém", tag_title: "Inédita", norm_artist: "ninguem")

    expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term ->
      {:ok, %Response{data: [], quota_remaining: 999, status: 200}}
    end)

    assert :no_match = YouTube.resolve_track_enrich(track)
    assert Tracks.get(track.id).gold_status == :confirmed
  end

  @tag :tmp_dir
  test "enrich rebaixa candidato quando Soundcharts acha" do
    track =
      insert(:track,
        gold_status: :candidate,
        tag_artist: "Casuarina",
        tag_title: "Disritmia",
        norm_artist: "casuarina"
      )

    expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term ->
      {:ok,
       %Response{
         data: [%{uuid: "u1", name: "Disritmia", credit_name: "Casuarina", release_date: nil}],
         quota_remaining: 999,
         status: 200
       }}
    end)

    expect(Beatgrid.Soundcharts.Mock, :get_song, fn "u1" ->
      {:ok,
       %Response{
         data: song_attrs(),
         quota_remaining: 998,
         status: 200
       }}
    end)

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "resolutions" => [
           %{
             "index" => 1,
             "same_recording" => true,
             "artist" => "Casuarina",
             "title" => "Disritmia",
             "confidence" => 0.9,
             "rationale" => "ok"
           }
         ]
       }}
    end)

    assert :resolved = YouTube.resolve_track_enrich(track)
    assert is_nil(Tracks.get(track.id).gold_status)
  end

  test "enrich_track returns {:error, :budget_exhausted} and creates no suggestions" do
    # Drive the budget below the floor via the DB header ONLY — NOT a global
    # Application.put_env(:beatgrid, Soundcharts, ...). request_cap/budget_floor are
    # global config; mutating them here leaked into concurrent async tests (their
    # check_budget read the tiny cap), making SoundchartsTest
    # flake intermittently. A recorded quota_remaining of 0 makes check_budget refuse
    # (0 > floor is false for any floor) and is fully isolated to this test's sandbox.
    %ApiCall{}
    |> ApiCall.changeset(%{
      provider: "soundcharts",
      endpoint: "song/get",
      success: true,
      quota_remaining: 0,
      occurred_at: DateTime.truncate(DateTime.utc_now(), :second)
    })
    |> Repo.insert!()

    track =
      insert(:track,
        status: :present,
        genre_folder: nil,
        soundcharts_song_id: nil,
        tag_title: "Anything"
      )

    # No Mox expectations — if the guard let a call through, Mock would raise.
    assert {:error, :budget_exhausted} = YouTube.enrich_track(track.id)

    # No suggestions should have been created.
    assert NameSync.list_by(status: :pending) == []
    assert Organization.list_by(status: :pending, source: :claude) == []
  end

  test "enrich_fallback enfileira análise só pras sem bpm e roda reclassify" do
    sem = insert(:track, status: :present, bpm_detected: nil, tag_artist: "X")
    com = insert(:track, status: :present, bpm_detected: 120.0, tag_artist: "Y")
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "d")

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.3, "rationale" => "r"},
           %{"index" => 2, "folder" => "mpb", "confidence" => 0.3, "rationale" => "r"}
         ]
       }}
    end)

    assert {:ok, %{classified: 2, suggested: 2, auto_filed: 0, errors: 0}} =
             YouTube.enrich_fallback([sem.id, com.id])

    assert_enqueued(worker: Beatgrid.Workers.AnalyzeWorker, args: %{track_id: sem.id})
    refute_enqueued(worker: Beatgrid.Workers.AnalyzeWorker, args: %{track_id: com.id})
  end

  test "baldes: pending = nunca tentadas; rare = tentadas-sem-match não arquivadas" do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    never = insert(:track, status: :present, soundcharts_song_id: nil, genre_folder: nil)

    rare =
      insert(:track,
        status: :present,
        soundcharts_song_id: nil,
        genre_folder: nil,
        sc_attempted_at: now
      )

    assert YouTube.pending_count() == 1
    assert YouTube.pending_ids() == [never.id]
    assert YouTube.rare_unfiled_count() == 1
    assert YouTube.rare_unfiled_ids() == [rare.id]
  end

  test "the AI fills missing credits and never replaces what the DJ typed" do
    typed =
      insert(:track, tag_artist: nil, tag_title: "Versão do baile", manual_fields: ["title"])

    credits = %{artist: "IA", title: "Título da IA"}
    assert {:ok, filled} = Tracks.fill_credits(typed.id, credits)
    assert {filled.tag_artist, filled.tag_title} == {"IA", "Versão do baile"}

    # The DJ filled the artist while the AI was answering.
    named = insert(:track, tag_artist: "Mestre Zinho", tag_title: "Xote")
    assert {:error, :already_credited} = Tracks.fill_credits(named.id, credits)
    assert Tracks.get(named.id).tag_artist == "Mestre Zinho"
  end
end
