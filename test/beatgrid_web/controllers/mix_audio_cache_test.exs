defmodule BeatgridWeb.MixAudioCacheTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Mixes
  alias Beatgrid.Mixes.Source.YtDlp
  alias Beatgrid.Workers.MixDownloadWorker

  @moduletag :tmp_dir
  setup :isolate_library_root

  test "initial imports of two URL forms have independent caches and retry destinations", %{
    conn: conn
  } do
    id = "aBcD12eF34g"
    short = "https://youtu.be/" <> id
    long = "https://www.youtube.com/watch?v=" <> id
    urls = [short, long]

    Mox.stub(Beatgrid.Mixes.SourceMock, :fetch, fn url, dir ->
      assert url in urls
      File.mkdir_p!(dir)
      line = Enum.join([id, "Mesmo Set", "DJ", "1200", ~s(""), "[]"], "\t")
      {:ok, audio} = YtDlp.parse_meta(line, dir)
      File.write!(audio.audio_path, "provider audio")
      {:ok, audio}
    end)

    assert {:ok, first} = Mixes.import_url(short)
    assert {:ok, second} = Mixes.import_url(long)
    assert [job, another_job] = all_enqueued(worker: MixDownloadWorker)

    assert :ok = MixDownloadWorker.perform(job)
    first_path = Mixes.get_mix(job.args["mix_id"]).audio_path
    assert :ok = MixDownloadWorker.perform(job)
    assert Mixes.get_mix(job.args["mix_id"]).audio_path == first_path
    assert :ok = MixDownloadWorker.perform(another_job)

    first = Mixes.get_mix(first.id)
    second = Mixes.get_mix(second.id)
    refute first.audio_path == second.audio_path
    assert response(get(conn, ~p"/sets-online/#{first.id}/audio"), 200) == "provider audio"
    assert response(get(conn, ~p"/sets-online/#{second.id}/audio"), 200) == "provider audio"
    # The first analysis still waits for the file, and a file somebody needs is not deleted.
    Oban.cancel_all_jobs(Oban.Job)
    assert {:ok, _} = Mixes.purge_audio(first)
    refute File.exists?(first.audio_path)
    assert response(get(conn, ~p"/sets-online/#{second.id}/audio"), 200) == "provider audio"
  end

  test "the last legacy reference to a file outside the current cache stays intact", %{
    tmp_dir: root
  } do
    path = Path.join([root, "Previous library", "_Mixes", "same.mp3"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "old audio")
    first = insert(:mix, status: :ready, audio_path: path)
    second = insert(:mix, status: :ready, audio_path: path)

    assert {:ok, _} = Mixes.purge_audio(first)
    assert {:error, %Beatgrid.Error{code: :mix_audio_not_removed}} = Mixes.purge_audio(second)
    assert Mixes.get_mix(second.id).audio_path == path
    assert File.read!(path) == "old audio"
  end

  test "only the last legacy set releases the shared file", %{conn: conn, tmp_dir: root} do
    path = Path.join([root, "_Mixes", "same.mp3"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "shared audio")
    first = insert(:mix, status: :ready, audio_path: path)
    second = insert(:mix, status: :ready, audio_path: path)
    {:ok, view, _} = live(conn, ~p"/sets-online/#{first.id}")
    assert view |> element("button[phx-click=delete_audio]") |> render_click() =~ "outro set"

    assert response(get(conn, ~p"/sets-online/#{first.id}/audio"), 404)
    assert response(get(conn, ~p"/sets-online/#{second.id}/audio"), 200) == "shared audio"
    assert {:ok, _} = Mixes.purge_audio(second)
    refute File.exists?(path)
    assert response(get(conn, ~p"/sets-online/#{second.id}/audio"), 404)
  end
end
