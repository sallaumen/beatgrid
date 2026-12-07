# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/live_song_request.exs
import ExUnit.Assertions

alias Beatgrid.{Audio, BrowserFixture, Error, Factory, Jobs, Library, Playback, Sets, YouTube}
alias Beatgrid.Library.Tracks
alias Beatgrid.Workers.DownloadWorker

Application.ensure_all_started(:mox)
Mox.set_mox_global()

BrowserFixture.run(fn base ->
  root = Library.library_root()
  filename = "opening.wav"
  # One second of tone, repeated so the opening record outlasts the test. Keep the file
  # under 500 kB: Linux WebKit stalled a 90 s (1.4 MB) record's download at canplay in
  # about 1 CI run in 20, and PLAY then reported "playing" with the clock held at 0 s.
  rate = 8_000

  second =
    for n <- 1..rate,
        into: <<>>,
        do: <<round(4_000 * :math.sin(2 * :math.pi() * 110 * n / rate))::signed-little-16>>

  pcm = :binary.copy(second, 30)

  File.write!(
    Path.join(root, filename),
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>
  )

  opening =
    Factory.insert(:track,
      rel_path: filename,
      filename: filename,
      format: :wav,
      tag_title: "Abertura",
      duration_ms: 30_000
    )

  {:ok, set} = Sets.create_filled("Baile", [opening])

  owner = self()
  video = "requested01"
  request_url = YouTube.Link.url({:video, video})
  batch = Ecto.UUID.generate()
  library_file = Path.join([root, "_Inbox", "pedido.mp3"])
  sample = Path.join(__DIR__, "../support/fixtures/sample.mp3")
  Mox.stub(Audio.Mock, :read_metadata, fn _ -> {:ok, %Audio.Metadata{duration_ms: 1000}} end)

  Mox.stub(YouTube.DownloaderMock, :list_entries, fn ^request_url ->
    assert Playback.quiet_mode_active?()
    assert Playback.now_playing() == %{set_id: set.id, track_id: opening.id}
    {:ok, [%{id: video, title: "Trio - Pedido da pista"}]}
  end)

  Mox.stub(YouTube.DownloaderMock, :download, fn
    ^request_url, dest ->
      assert Playback.quiet_mode_active?()
      waiting = Enum.count(Jobs.downloads_in_batch(batch), &(&1.state == "available"))
      send(owner, {:request_started, waiting})
      File.mkdir_p!(dest)
      File.cp!(sample, Path.join(dest, "pedido.mp3"))
      {:ok, [%{path: library_file, title: "Trio - Pedido da pista", url: request_url}]}

    url, _dest ->
      if String.ends_with?(url, ["00000000001", "00000000002"]) do
        send(owner, {:playlist_started, self()})

        receive do
          :release -> :ok
        after
          60_000 -> raise "playlist provider was never released"
        end
      end

      {:error, Error.new(:video_unavailable, "Vídeo indisponível")}
  end)

  requests =
    for n <- 1..50 do
      id = String.pad_leading(to_string(n), 11, "0")
      {YouTube.Link.url({:video, id}), [video_id: id, playlist_url: "playlist", batch_id: batch]}
    end

  limit = Application.fetch_env!(:beatgrid, Oban)[:queues][:youtube]
  :ok = Oban.start_queue(queue: :youtube, limit: limit, local_only: true)

  assert Enum.any?(1..100, fn _ ->
           Process.sleep(10)
           Oban.check_queue(queue: :youtube)
         end)

  {:ok, _} = DownloadWorker.enqueue_many(requests)
  assert_receive {:playlist_started, first}, 5_000
  assert_receive {:playlist_started, second_worker}, 5_000
  :ok = Oban.Notifier.listen(:insert)

  try do
    browser =
      Task.async(fn ->
        System.cmd(
          "node",
          [Path.join(__DIR__, "live_song_request.mjs"), base, set.id, request_url],
          into: IO.stream(),
          stderr_to_stdout: true
        )
      end)

    # Only the confirmation in the browser can insert the next YouTube job.
    assert_receive {:notification, :insert, %{"queue" => "youtube"}}, 30_000
    assert Playback.quiet_mode_active?()
    send(first, :release)

    assert_receive {:request_started, 48},
                   10_000,
                   "A playlist slot freed during playback but Oban never dispatched the request next"

    {_, 0} = Task.await(browser, 45_000)
    assert File.read!(library_file) == File.read!(sample)
    assert [%{raw_tags: %{"youtube_url" => ^request_url}}] = Tracks.youtube_imports()
    IO.puts("Worker started with 48 older tracks waiting; the imported MP3 matches the fixture.")
  after
    # Stop the real producer before BrowserFixture returns its SQL checkout.
    :ok = Oban.stop_queue(queue: :youtube, local_only: true)
    send(first, :release)
    send(second_worker, :release)

    assert Enum.any?(1..500, fn _ ->
             Process.sleep(10)
             is_nil(Oban.check_queue(queue: :youtube))
           end)
  end
end)
