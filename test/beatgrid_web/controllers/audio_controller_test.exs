defmodule BeatgridWeb.AudioControllerTest do
  # async: false — overrides :library_root and reads files from disk.
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Mixes
  alias Beatgrid.Operations

  setup :isolate_library_root
  setup :verify_on_exit!

  @tag :tmp_dir
  test "serves the track's audio file, full and by range", %{conn: conn, tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "MPB"))
    File.write!(Path.join(root, "MPB/song.mp3"), "0123456789")
    track = insert(:track, rel_path: "MPB/song.mp3", filename: "song.mp3")

    # The first answer names the file, so every later range comes from the same one.
    named = conn |> get(~p"/audio/#{track.id}") |> redirected_to()
    assert named == "/audio/#{track.id}?size=10"

    full = get(conn, named)
    assert full.status == 200
    assert get_resp_header(full, "content-type") == ["audio/mpeg"]
    assert get_resp_header(full, "accept-ranges") == ["bytes"]
    assert full.resp_body == "0123456789"

    ranged = conn |> put_req_header("range", "bytes=2-5") |> get(named)
    assert ranged.status == 206
    assert get_resp_header(ranged, "content-range") == ["bytes 2-5/10"]
    assert ranged.resp_body == "2345"
  end

  @tag :tmp_dir
  test "serves a track's waveform and 404s without a readable file", %{conn: conn, tmp_dir: root} do
    File.write!(Path.join(root, "song.mp3"), "0123456789")
    track = insert(:track, rel_path: "song.mp3", filename: "song.mp3")
    gone = insert(:track, rel_path: "gone.mp3", filename: "gone.mp3")

    expect(Beatgrid.Audio.WaveformMock, :read, fn path, 600 ->
      assert path == Path.join(root, "song.mp3")
      {:ok, <<1, 2, 3>>}
    end)

    wave = get(conn, ~p"/audio/#{track.id}/waveform")
    assert wave.status == 200
    assert wave.resp_body == <<1, 2, 3>>
    assert get_resp_header(wave, "content-type") == ["application/octet-stream"]

    assert get(conn, ~p"/audio/#{gone.id}/waveform").status == 404

    expect(Beatgrid.Audio.WaveformMock, :read, fn _path, _points ->
      {:error, {:ffmpeg_exit, 1}}
    end)

    assert get(conn, ~p"/audio/#{track.id}/waveform").status == 404
  end

  test "serves only saved levels, even when the DJ has released the audio", %{conn: conn} do
    mix = insert(:mix, audio_path: "cache.bin")
    url = ~p"/sets-online/#{mix.id}/waveform"
    assert get(conn, url).status == 404
    assert get(conn, ~p"/sets-online/bad-id/waveform").status == 404

    levels = <<0, 17, 255>>
    assert :ok = Mixes.save_wave(mix.id, mix.audio_path, levels)
    wave = get(conn, url)
    assert response(wave, 200) == levels
    assert get_resp_header(wave, "content-type") == ["application/octet-stream"]
    assert get_resp_header(wave, "cache-control") == ["private, max-age=604800"]

    assert {:ok, _} =
             Mixes.update_mix(mix, %{audio_path: nil, audio_deleted_at: DateTime.utc_now(:second)})

    assert response(get(conn, url), 200) == levels
  end

  @tag :tmp_dir
  test "returns 416 for a range beyond the end of the track file", %{conn: conn, tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "MPB"))
    File.write!(Path.join(root, "MPB/song.mp3"), "0123456789")
    track = insert(:track, rel_path: "MPB/song.mp3", filename: "song.mp3")

    conn = conn |> put_req_header("range", "bytes=10-") |> get(~p"/audio/#{track.id}?size=10")

    assert conn.status == 416
    assert get_resp_header(conn, "content-range") == ["bytes */10"]
    assert conn.resp_body == ""
  end

  @tag :tmp_dir
  test "serves the latest original gain backup, full and by range", %{conn: conn, tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "_Inbox"))
    File.write!(Path.join(root, "_Inbox/song.mp3"), "current-audio")

    backup_rel = "_Backups/Gain/batch/_Inbox/song.mp3"
    File.mkdir_p!(Path.dirname(Path.join(root, backup_rel)))
    File.write!(Path.join(root, backup_rel), "original-audio")

    track =
      insert(:track,
        rel_path: "_Inbox/song.mp3",
        filename: "song.mp3",
        gain_applied_db: -4.0,
        gain_applied_at: ~U[2026-01-01 00:00:00Z]
      )

    {:ok, _operation} =
      Operations.record(%{
        track_id: track.id,
        kind: :gain,
        status: :applied,
        from: "-4.0",
        to: backup_rel,
        batch_id: Ecto.UUID.generate()
      })

    full = get(conn, ~p"/audio/#{track.id}/original")
    assert full.status == 200
    assert get_resp_header(full, "content-type") == ["audio/mpeg"]
    assert get_resp_header(full, "accept-ranges") == ["bytes"]
    assert full.resp_body == "original-audio"

    ranged =
      conn
      |> put_req_header("range", "bytes=0-7")
      |> get(~p"/audio/#{track.id}/original")

    assert ranged.status == 206
    assert get_resp_header(ranged, "content-range") == ["bytes 0-7/14"]
    assert ranged.resp_body == "original"
  end

  @tag :tmp_dir
  test "a deck keeps reading the file it started with after gain replaces it",
       %{conn: conn, tmp_dir: root} do
    backup_rel = "_Backups/Gain/batch/attempt/song.mp3"
    for dir <- ["MPB", Path.dirname(backup_rel)], do: File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join(root, "MPB/song.mp3"), "original-audio")
    track = insert(:track, rel_path: "MPB/song.mp3", filename: "song.mp3")

    tail = fn size ->
      conn
      |> put_req_header("range", "bytes=9-")
      |> get(~p"/audio/#{track.id}?#{%{size: size}}")
      |> Map.fetch!(:resp_body)
    end

    assert tail.(14) == "audio"
    {:ok, booth, _html} = live(conn, ~p"/discotecagem")
    render_click(booth, "load_deck", %{"deck" => "a", "track_id" => track.id})
    src = "/audio/#{track.id}?size=14"
    assert_push_event(booth, "dj_load", %{track: %{src: ^src}})

    File.rename!(Path.join(root, "MPB/song.mp3"), Path.join(root, backup_rel))
    File.write!(Path.join(root, "MPB/song.mp3"), "levelled")

    {:ok, _} =
      Operations.record(%{
        track_id: track.id,
        kind: :gain,
        from: track.rel_path,
        to: backup_rel,
        batch_id: Ecto.UUID.generate()
      })

    assert tail.(14) == "audio"
    assert get(conn, ~p"/audio/#{track.id}?size=8").resp_body == "levelled"
    assert get(conn, ~p"/audio/#{track.id}?size=999").resp_body == "levelled"
    assert conn |> get(~p"/audio/#{track.id}") |> redirected_to() == "/audio/#{track.id}?size=8"
  end

  @tag :tmp_dir
  test "404 when the track has no original gain backup", %{conn: conn, tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "_Inbox"))
    File.write!(Path.join(root, "_Inbox/song.mp3"), "current-audio")
    track = insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3")

    assert get(conn, ~p"/audio/#{track.id}/original").status == 404
  end

  test "404 when the track does not exist", %{conn: conn} do
    assert get(conn, ~p"/audio/#{Ecto.UUID.generate()}").status == 404
  end

  test "404, not a crash, when the id is not a UUID", %{conn: conn} do
    for path <- [
          "/audio/nao-e-uuid",
          "/audio/nao-e-uuid/original",
          "/sets-online/nao-e-uuid/audio",
          "/sets-online/nao-e-uuid/audio?from=0&to=1000"
        ] do
      assert get(conn, path).status == 404, path
    end
  end

  @tag :tmp_dir
  test "404 when the file is missing on disk", %{conn: conn} do
    track = insert(:track, rel_path: "MPB/gone.mp3", filename: "gone.mp3")
    assert get(conn, ~p"/audio/#{track.id}").status == 404
  end

  @tag :tmp_dir
  test "serves the mix audio file, full and by range", %{conn: conn, tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "_Mixes"))
    path = Path.join(root, "_Mixes/abc.mp3")
    File.write!(path, "0123456789")
    mix = insert(:mix, audio_path: path)

    full = get(conn, ~p"/sets-online/#{mix.id}/audio")
    assert full.status == 200
    assert get_resp_header(full, "accept-ranges") == ["bytes"]
    assert full.resp_body == "0123456789"

    ranged = conn |> put_req_header("range", "bytes=2-5") |> get(~p"/sets-online/#{mix.id}/audio")
    assert ranged.status == 206
    assert get_resp_header(ranged, "content-range") == ["bytes 2-5/10"]
    assert ranged.resp_body == "2345"
  end

  test "404 when the mix has no audio", %{conn: conn} do
    mix = insert(:mix, audio_path: nil)
    assert get(conn, ~p"/sets-online/#{mix.id}/audio").status == 404
  end

  test "404 when the mix does not exist", %{conn: conn} do
    assert get(conn, ~p"/sets-online/#{Ecto.UUID.generate()}/audio").status == 404
  end

  describe "recorte preview (?from&to)" do
    setup do
      Mox.set_mox_global()
      :ok
    end

    @tag :tmp_dir
    test "streams exactly the requested range, cut server-side", %{conn: conn, tmp_dir: root} do
      audio = Path.join(root, "set.mp3")
      File.write!(audio, "the-whole-4h-set")
      mix = insert(:mix, audio_path: audio, duration_ms: 15_562_000)

      Mox.expect(Beatgrid.Audio.MixCutterMock, :cut, fn src, dest, opts ->
        assert src == audio
        assert opts[:start_ms] == 14_405_000
        assert opts[:end_ms] == 14_477_000
        File.write!(dest, "exact-72s")
        :ok
      end)

      resp = get(conn, ~p"/sets-online/#{mix.id}/audio?from=14405000&to=14477000")

      assert resp.status == 200
      assert get_resp_header(resp, "content-type") == ["audio/mpeg"]
      assert resp.resp_body == "exact-72s"
      # without accept-ranges the browser marks the media unseekable and the
      # player's progress bar goes dead — the preview must stay scrubbable
      assert get_resp_header(resp, "accept-ranges") == ["bytes"]
    end

    @tag :tmp_dir
    test "answers Range requests so the preview stays seekable", %{conn: conn, tmp_dir: root} do
      audio = Path.join(root, "set.mp3")
      File.write!(audio, "set")
      mix = insert(:mix, audio_path: audio, duration_ms: 600_000)

      Mox.expect(Beatgrid.Audio.MixCutterMock, :cut, 2, fn _src, dest, _opts ->
        File.write!(dest, "0123456789")
        :ok
      end)

      ranged =
        conn
        |> put_req_header("range", "bytes=2-5")
        |> get(~p"/sets-online/#{mix.id}/audio?from=0&to=60000")

      assert ranged.status == 206
      assert get_resp_header(ranged, "content-range") == ["bytes 2-5/10"]
      assert ranged.resp_body == "2345"

      beyond =
        conn
        |> put_req_header("range", "bytes=99-200")
        |> get(~p"/sets-online/#{mix.id}/audio?from=0&to=60000")

      assert beyond.status == 416
    end

    @tag :tmp_dir
    test "a context window past the end of the set is trimmed, not refused", %{
      conn: conn,
      tmp_dir: root
    } do
      audio = Path.join(root, "set.mp3")
      File.write!(audio, "set")
      mix = insert(:mix, audio_path: audio, duration_ms: 600_000)

      Mox.expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, opts ->
        assert opts[:start_ms] == 0
        assert opts[:end_ms] == 600_000
        File.write!(dest, "trimmed")
        :ok
      end)

      resp = get(conn, ~p"/sets-online/#{mix.id}/audio?from=-15000&to=900000")
      assert resp.status == 200
    end

    @tag :tmp_dir
    test "404 for a nonsense range instead of a broken player", %{conn: conn, tmp_dir: root} do
      audio = Path.join(root, "set.mp3")
      File.write!(audio, "set")
      mix = insert(:mix, audio_path: audio, duration_ms: 600_000)

      assert get(conn, ~p"/sets-online/#{mix.id}/audio?from=abc&to=1000").status == 404
      assert get(conn, ~p"/sets-online/#{mix.id}/audio?from=5000&to=5000").status == 404
    end
  end
end
