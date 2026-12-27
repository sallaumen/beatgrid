defmodule Beatgrid.MixesCutTest do
  # async: false — cuts write into an isolated :library_root on disk.
  use Beatgrid.DataCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Mixes
  alias Beatgrid.Repo
  alias Beatgrid.Workers.{IntegrityCheckWorker, MixCutWorker}

  @moduletag :tmp_dir

  setup :verify_on_exit!
  setup :set_mox_global
  setup :isolate_library_root

  setup %{tmp_dir: tmp} do
    audio = Path.join(tmp, "mix-audio.mp3")
    File.write!(audio, "mp3-bytes")
    {:ok, mix: insert(:mix, audio_path: audio)}
  end

  defp cut_attrs(overrides \\ %{}) do
    Map.merge(
      %{start_ms: 43_000, end_ms: 90_000, artist: "Zé", title: "Perdida no Set", folder_key: nil},
      overrides
    )
  end

  describe "request_cut/2 (validation + enqueue)" do
    test "a reserved legacy genre is declined both on request and on execution", %{mix: mix} do
      folder = insert(:genre_folder, dir_name: "Forró")
      cut = cut_attrs(%{folder_key: folder.key})
      assert {:ok, queued} = Mixes.request_cut(mix, cut)
      legacy = folder |> Ecto.Changeset.change(dir_name: "_Antigo") |> Repo.update!()
      assert {:error, :unsafe_folder} = Mixes.request_cut(mix, cut)
      assert {:cancel, :unsafe_folder} = perform_job(MixCutWorker, queued.args)
      refute File.exists?(Path.join(Beatgrid.Library.library_root(), legacy.dir_name))
      assert Tracks.count(status: :present) == 0
    end

    test "queues a MixCutWorker for a valid range", %{mix: mix} do
      assert {:ok, _job} = Mixes.request_cut(mix, cut_attrs())
      assert_enqueued(worker: MixCutWorker, args: %{mix_id: mix.id, start_ms: 43_000})
    end

    test "two cuts with long credits keep their full tags and fit the same genre folder", %{
      mix: mix
    } do
      artist = String.duplicate("Luísa e Zé ", 16) <> "do Acordeão"
      title = String.duplicate("Canção de São João ", 10) <> "ao Vivo"
      folder = insert(:genre_folder, dir_name: "Coletânea " <> String.duplicate("A", 80))
      root = Beatgrid.Library.library_root()
      Mixes.subscribe()

      expect(Beatgrid.Audio.MixCutterMock, :cut, 2, fn _, stage, opts ->
        assert opts[:artist] == artist
        assert opts[:title] == title
        File.write!(stage, "audio from #{opts[:start_ms]}")
      end)

      [first, second] =
        for start <- [10_000, 20_000] do
          cut =
            cut_attrs(%{start_ms: start, artist: artist, title: title, folder_key: folder.key})

          assert {:ok, job} = Mixes.request_cut(mix, cut)
          assert :ok = MixCutWorker.perform(Repo.get!(Oban.Job, job.id))
          assert_receive {:mix_progress, %{stage: "cut_done", track_id: id}}
          track = Tracks.get(id)

          assert track.tag_artist == artist
          assert track.tag_title == title
          assert track.rel_path == Path.join(folder.dir_name, track.filename)
          assert byte_size(track.filename) <= 255
          assert length(String.codepoints(track.rel_path)) <= 255
          assert Path.extname(track.filename) == ".mp3"
          track
        end

      assert String.ends_with?(second.filename, " (2).mp3")
      assert File.read!(Path.join(root, first.rel_path)) == "audio from 10000"
      assert File.read!(Path.join(root, second.rel_path)) == "audio from 20000"
    end

    test "corrected words for a range still waiting replace the ones it would publish", %{
      mix: mix
    } do
      folder = insert(:genre_folder, dir_name: "Forró Pé de Serra")
      segment = insert(:mix_segment, mix: mix, start_ms: 43_000, end_ms: 90_000)
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _, dest, _ -> File.write!(dest, "cut") end)

      {:ok, first} = Mixes.request_cut(mix, cut_attrs(%{title: "Perdda", segment_id: segment.id}))
      {:ok, second} = Mixes.request_cut(mix, cut_attrs(%{folder_key: folder.key}))

      assert second.id == first.id
      assert [job] = all_enqueued(worker: MixCutWorker)
      assert :ok = MixCutWorker.perform(job)
      rel = "Forró Pé de Serra/Zé - Perdida no Set.mp3"
      assert %{tag_title: "Perdida no Set", id: track_id} = Tracks.get_by_path(rel)
      # The segment the first request came from is still the one that gains the match.
      assert Repo.reload!(segment).matched_track_id == track_id
    end

    test "corrected words after the first cut ran are another cut", %{mix: mix} do
      stub(Beatgrid.Audio.MixCutterMock, :cut, fn _, dest, _ -> File.write!(dest, "cut") end)

      for state <- ["executing", "completed"] do
        {:ok, first} = Mixes.request_cut(mix, cut_attrs(%{title: "Perdda #{state}"}))
        Repo.get!(Oban.Job, first.id) |> Ecto.Changeset.change(state: state) |> Repo.update!()

        {:ok, repeated} = Mixes.request_cut(mix, cut_attrs(%{title: "Perdda #{state}"}))
        assert repeated.conflict? and repeated.id == first.id

        {:ok, corrected} = Mixes.request_cut(mix, cut_attrs(%{title: "Perdida #{state}"}))
        refute corrected.conflict? or corrected.id == first.id
        assert :ok = MixCutWorker.perform(Repo.get!(Oban.Job, corrected.id))
        assert Tracks.get_by_path("_Inbox/Zé - Perdida #{state}.mp3")
        Oban.cancel_all_jobs(Oban.Job)
      end
    end

    test "a cut already published ignores corrections, so they become another cut", %{mix: mix} do
      stub(Beatgrid.Audio.MixCutterMock, :cut, fn _, dest, _ -> File.write!(dest, "cut") end)
      {:ok, first} = Mixes.request_cut(mix, cut_attrs(%{title: "Perdda"}))
      # The app closed between the publication and the acknowledgement: the row is still waiting.
      assert :ok = MixCutWorker.perform(Repo.get!(Oban.Job, first.id))

      {:ok, corrected} = Mixes.request_cut(mix, cut_attrs(%{title: "Perdida"}))
      refute corrected.id == first.id
    end

    test "the audio stays while a cut waits for it, and goes once the cut is done", %{
      mix: %{id: id}
    } do
      audio = Path.join([Beatgrid.Library.library_root(), "_Mixes", "set.mp3"])
      File.mkdir_p!(Path.dirname(audio))
      File.write!(audio, "mp3")
      {:ok, mix} = Mixes.update_mix(Mixes.get_mix(id), %{audio_path: audio})
      {:ok, job} = Mixes.request_cut(mix, cut_attrs())

      for state <- ["available", "executing", "retryable"] do
        Repo.get!(Oban.Job, job.id) |> Ecto.Changeset.change(state: state) |> Repo.update!()

        assert {:error, %Beatgrid.Error{code: :mix_audio_in_use}} =
                 Mixes.release_audio(mix, Mixes.audio_cache_id(mix))
      end

      assert File.exists?(audio)
      Repo.get!(Oban.Job, job.id) |> Ecto.Changeset.change(state: "completed") |> Repo.update!()
      assert {:ok, {_mix, :removed}} = Mixes.release_audio(mix, Mixes.audio_cache_id(mix))
    end

    test "a page still showing the deleted audio cannot queue a cut", %{mix: mix} do
      {:ok, _} = Mixes.update_mix(mix, %{audio_path: nil, audio_deleted_at: DateTime.utc_now()})
      assert {:error, :no_audio} = Mixes.request_cut(mix, cut_attrs())
    end

    test "rejects nonsense before anything is queued", %{mix: mix} do
      assert {:error, :title_required} = Mixes.request_cut(mix, cut_attrs(%{title: "  "}))
      assert {:error, :invalid_range} = Mixes.request_cut(mix, cut_attrs(%{start_ms: nil}))
      assert {:error, :invalid_range} = Mixes.request_cut(mix, cut_attrs(%{end_ms: 43_000}))
      assert {:error, :too_short} = Mixes.request_cut(mix, cut_attrs(%{end_ms: 44_000}))

      assert {:error, :too_long} =
               Mixes.request_cut(mix, cut_attrs(%{end_ms: 43_000 + 16 * 60 * 1000}))

      refute_enqueued(worker: MixCutWorker)
    end

    test "a mix with purged audio refuses the cut" do
      mix = insert(:mix, audio_path: nil, audio_deleted_at: DateTime.utc_now())
      assert {:error, :no_audio} = Mixes.request_cut(mix, cut_attrs())
    end
  end

  describe "replaying a published cut job" do
    test "a rescued job keeps the first file and its analysis, while a new job can repeat the cut",
         %{mix: mix} do
      stub(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _opts ->
        File.write!(dest, "cut audio")
      end)

      {:ok, queued} = Mixes.request_cut(mix, cut_attrs())
      job = Repo.get!(Oban.Job, queued.id)
      assert :ok = MixCutWorker.perform(job)
      assert :ok = MixCutWorker.perform(Repo.get!(Oban.Job, job.id))
      root = Path.join(Beatgrid.Library.library_root(), "_Inbox")
      assert File.ls!(root) == ["Zé - Perdida no Set.mp3"]
      assert Tracks.count(status: :present) == 1
      assert [_one] = all_enqueued(worker: IntegrityCheckWorker)

      # A deliberate request after the double-submit window still gets a fresh job.
      job
      |> Ecto.Changeset.change(
        state: "completed",
        inserted_at: DateTime.add(DateTime.utc_now(), -360)
      )
      |> Repo.update!()

      {:ok, fresh_job} = Mixes.request_cut(mix, cut_attrs())
      refute fresh_job.id == job.id
      assert :ok = MixCutWorker.perform(Repo.get!(Oban.Job, fresh_job.id))
      assert Tracks.count(status: :present) == 2
      assert File.read!(Path.join(root, "Zé - Perdida no Set (2).mp3")) == "cut audio"
    end

    test "a failed publication rolls back the marker and the same job can retry", %{mix: mix} do
      {:ok, queued} = Mixes.request_cut(mix, cut_attrs())
      job = Repo.get!(Oban.Job, queued.id)

      # A cutter that loses its staged file makes the final rename fail.
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _, _, _ -> :ok end)
      assert {:error, :enoent} = MixCutWorker.perform(job)
      refute Repo.get!(Oban.Job, job.id).meta["cut_published"]
      assert Tracks.count(status: :present) == 0
      refute_enqueued(worker: IntegrityCheckWorker)

      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _, dest, _ -> File.write!(dest, "retry") end)
      assert :ok = MixCutWorker.perform(job)
      assert Repo.get!(Oban.Job, job.id).meta["cut_published"]
      assert Tracks.count(status: :present) == 1
    end

    test "an inline worker still publishes the cut without a persisted job row", %{mix: mix} do
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _, dest, _ -> File.write!(dest, "inline") end)
      assert :ok = perform_job(MixCutWorker, Map.put(cut_attrs(), :mix_id, mix.id))
      assert Tracks.count(status: :present) == 1
    end

    test "two attempts starting with the original job publish one track", %{mix: mix} do
      parent = self()

      expect(Beatgrid.Audio.MixCutterMock, :cut, 2, fn _, dest, _ ->
        send(parent, {:cutting, self()})
        assert_receive :finish_cut, 5_000
        File.write!(dest, "cut audio")
      end)

      {:ok, queued} = Mixes.request_cut(mix, cut_attrs())
      job = Repo.get!(Oban.Job, queued.id)
      first = Task.async(fn -> MixCutWorker.perform(job) end)
      assert_receive {:cutting, first_attempt}, 5_000
      second = Task.async(fn -> MixCutWorker.perform(job) end)
      assert_receive {:cutting, second_attempt}, 5_000

      send(first_attempt, :finish_cut)
      assert :ok = Task.await(first)
      send(second_attempt, :finish_cut)
      assert :ok = Task.await(second)
      assert Tracks.count(status: :present) == 1
      assert [_one] = all_enqueued(worker: IntegrityCheckWorker)
      assert [_one] = File.ls!(Path.join(Beatgrid.Library.library_root(), "_Inbox"))
    end
  end

  describe "cut_to_track/2 (the worker body)" do
    test "a cut can be deleted for good, one from before digests by its length", %{mix: mix} do
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _ -> File.write(dest, "cut") end)
      assert {:ok, track} = Mixes.cut_to_track(mix, cut_attrs())
      assert {:ok, _} = Beatgrid.Library.hard_delete(Tracks.get(track.id))

      old = insert(:track, rel_path: "old.mp3", source_playlist: "recorte", duration_ms: 47_200)
      path = Path.join(Beatgrid.Library.library_root(), old.rel_path)
      File.write!(path, "old cut")
      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:error, :unreadable} end)
      assert {:error, :different_take} = Beatgrid.Library.hard_delete(old)

      metadata = %Beatgrid.Audio.Metadata{duration_ms: 47_000}
      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, metadata} end)
      version = Beatgrid.Library.deletion_version(old)
      assert {:ok, prompt} = Beatgrid.Library.prepare_deletion(old, version)
      refute prompt.recognized?, "the app never kept what the cut was"
      assert {:ok, _} = Beatgrid.Library.hard_delete(old, prompt)
      refute File.exists?(path)
    end

    test "cuts the range, registers the marked track, and queues its analysis", %{mix: mix} do
      Mixes.subscribe()

      expect(Beatgrid.Audio.MixCutterMock, :cut, fn src, dest, opts ->
        assert src == mix.audio_path
        assert opts[:start_ms] == 43_000
        assert opts[:end_ms] == 90_000
        File.write!(dest, "cut-bytes")
        :ok
      end)

      assert {:ok, track} = Mixes.cut_to_track(mix, cut_attrs())

      assert track.rel_path == "_Inbox/Zé - Perdida no Set.mp3"
      assert track.status == :present
      assert track.source_playlist == "recorte"
      assert track.duration_ms == 47_000
      assert track.tag_artist == "Zé"
      assert track.tag_title == "Perdida no Set"
      assert track.raw_tags["recorte_mix_id"] == mix.id
      assert track.raw_tags["recorte_start_ms"] == 43_000

      assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: track.id, prepare: true})
      assert_receive {:mix_progress, %{stage: "cut_done", track_id: _}}
    end

    @tag :capture_log
    test "a notification outage after publication keeps the completed cut playable", %{mix: mix} do
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _opts ->
        File.write!(dest, "published audio")
      end)

      {:ok, metadata} = Registry.meta(Beatgrid.PubSub, :pubsub)
      Registry.delete_meta(Beatgrid.PubSub, :pubsub)

      try do
        assert {:ok, track} = Mixes.cut_to_track(mix, cut_attrs())
        assert Tracks.get(track.id).rel_path == track.rel_path

        assert File.read!(Path.join(Beatgrid.Library.library_root(), track.rel_path)) ==
                 "published audio"

        assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: track.id})
      after
        Registry.put_meta(Beatgrid.PubSub, :pubsub, metadata)
      end
    end

    test "a cut born from a segment matches and names it", %{mix: mix} do
      seg =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 43_000,
          end_ms: 90_000,
          artist: nil,
          title: nil
        )

      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _opts ->
        File.write!(dest, "cut-bytes")
        :ok
      end)

      assert {:ok, track} = Mixes.cut_to_track(mix, cut_attrs(%{segment_id: seg.id}))

      reloaded = Repo.get!(Beatgrid.Mixes.Segment, seg.id)
      assert reloaded.matched_track_id == track.id
      assert reloaded.match_confidence == :high
      assert reloaded.title == "Perdida no Set"
      assert reloaded.artist == "Zé"
      assert reloaded.name_source == :manual
    end

    test "a segment that already has a name keeps it, gaining only the match", %{mix: mix} do
      seg =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 43_000,
          end_ms: 90_000,
          artist: "Original",
          title: "Nome do Tracklist"
        )

      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _opts ->
        File.write!(dest, "cut-bytes")
        :ok
      end)

      assert {:ok, track} = Mixes.cut_to_track(mix, cut_attrs(%{segment_id: seg.id}))

      reloaded = Repo.get!(Beatgrid.Mixes.Segment, seg.id)
      assert reloaded.matched_track_id == track.id
      assert reloaded.title == "Nome do Tracklist"
    end

    test "overlapping cuts with the same title publish both recordings", %{mix: mix} do
      parent = self()

      expect(Beatgrid.Audio.MixCutterMock, :cut, 2, fn _src, dest, opts ->
        send(parent, {:cutting, self(), opts[:start_ms]})
        assert_receive :finish_cut, 5_000
        File.write!(dest, "audio from #{opts[:start_ms]}")
      end)

      first = Task.async(fn -> Mixes.cut_to_track(mix, cut_attrs(%{start_ms: 10_000})) end)
      assert_receive {:cutting, first_cutter, 10_000}, 5_000
      second = Task.async(fn -> Mixes.cut_to_track(mix, cut_attrs(%{start_ms: 20_000})) end)
      assert_receive {:cutting, second_cutter, 20_000}, 5_000

      send(first_cutter, :finish_cut)
      assert {:ok, first_track} = Task.await(first)
      send(second_cutter, :finish_cut)
      assert {:ok, second_track} = Task.await(second)

      assert first_track.id != second_track.id
      root = Beatgrid.Library.library_root()
      assert File.read!(Path.join(root, first_track.rel_path)) == "audio from 10000"
      assert File.read!(Path.join(root, second_track.rel_path)) == "audio from 20000"
    end

    test "a name collision bumps the filename instead of overwriting", %{mix: mix} do
      root = Beatgrid.Library.library_root()
      File.mkdir_p!(Path.join(root, "_Inbox"))
      File.write!(Path.join(root, "_Inbox/Zé - Perdida no Set.mp3"), "existing")

      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _opts ->
        File.write!(dest, "cut-bytes")
        :ok
      end)

      assert {:ok, track} = Mixes.cut_to_track(mix, cut_attrs())
      assert track.rel_path == "_Inbox/Zé - Perdida no Set (2).mp3"
    end

    test "a failed cut surfaces the reason and registers nothing", %{mix: mix} do
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, _dest, _opts ->
        {:error, {:cut_exit, 1, "boom"}}
      end)

      assert {:error, {:cut_exit, 1, "boom"}} = Mixes.cut_to_track(mix, cut_attrs())
      assert Tracks.count(status: :present) == 0
    end
  end

  describe "a recorte whose registration fails leaves nothing behind" do
    setup do
      expect(Beatgrid.Audio.MixCutterMock, :cut, fn _src, dest, _opts ->
        File.write!(dest, "cut-bytes")
        :ok
      end)

      %{cut_file: Path.join(Beatgrid.Library.library_root(), "_Inbox/Zé - Perdida no Set.mp3")}
    end

    test "a refused track row removes the file just cut", %{mix: mix, cut_file: cut_file} do
      # A folder key the track row cannot store; the file still goes to _Inbox.
      assert {:error, %Ecto.Changeset{}} = Mixes.cut_to_track(mix, cut_attrs(%{folder_key: 123}))

      assert File.ls!(Path.dirname(cut_file)) == []
      assert File.exists?(mix.audio_path)
      assert Tracks.count(status: :present) == 0
    end

    test "a crash after the row is written rolls it back and removes the file",
         %{mix: mix, cut_file: cut_file} do
      Mixes.subscribe()

      assert_raise Ecto.Query.CastError, fn ->
        Mixes.cut_to_track(mix, cut_attrs(%{segment_id: "not-a-uuid"}))
      end

      assert File.ls!(Path.dirname(cut_file)) == []
      assert File.exists?(mix.audio_path)
      assert Tracks.count(status: :present) == 0
      refute_enqueued(worker: IntegrityCheckWorker)
      refute_receive {:mix_progress, %{stage: "cut_done"}}, 20
    end
  end

  test "the worker cancels when the mix audio vanished", %{mix: mix} do
    File.rm!(mix.audio_path)

    assert {:cancel, :no_audio} =
             perform_job(MixCutWorker, %{
               mix_id: mix.id,
               start_ms: 43_000,
               end_ms: 90_000,
               artist: "",
               title: "X",
               folder_key: nil
             })
  end

  test "two previews of the same range never share a temp file", %{mix: mix} do
    test_pid = self()

    expect(Beatgrid.Audio.MixCutterMock, :cut, 2, fn _src, dest, _opts ->
      send(test_pid, {:preview_dest, dest})
      File.write!(dest, "preview-bytes")
    end)

    assert {:ok, "preview-bytes"} = Mixes.preview_cut(mix, 43_000, 90_000)
    assert {:ok, "preview-bytes"} = Mixes.preview_cut(mix, 43_000, 90_000)

    assert_received {:preview_dest, first}
    assert_received {:preview_dest, second}
    assert first != second
    refute File.exists?(first) or File.exists?(second)
  end
end
