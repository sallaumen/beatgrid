defmodule Beatgrid.LoudnessTest do
  use Beatgrid.DataCase, async: false, oban: true

  import Mox
  import Beatgrid.Factory

  alias Beatgrid.Audio.{FfmpegLoudness, GainApplierMock, LoudnessMock}
  alias Beatgrid.Library.{Track, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Operations
  alias Beatgrid.Workers.{GainApplyWorker, LoudnessWorker, UndoBatchWorker}

  setup :verify_on_exit!
  setup :isolate_library_root

  describe "gain_db/2 (target -14 LUFS, ceiling -1 dBTP)" do
    test "nil loudness → nil", do: assert(Loudness.gain_db(nil, -1.0) == nil)

    test "boosts a quiet track toward the target",
      do: assert(Loudness.gain_db(-20.0, -8.0) == 6.0)

    test "cuts a loud track", do: assert(Loudness.gain_db(-8.0, -0.5) == -6.0)

    test "caps the boost at the true-peak ceiling",
      do: assert(Loudness.gain_db(-20.0, -2.0) == 1.0)

    test "uncapped boost when true peak is unknown",
      do: assert(Loudness.gain_db(-20.0, nil) == 6.0)
  end

  describe "gain eligibility" do
    test "uses the configured tolerance to decide whether a track needs gain" do
      assert Loudness.gain_tolerance_db() == 1.0

      refute Loudness.needs_gain?(%Track{loudness_lufs: -14.5, true_peak_dbtp: -6.0})
      assert Loudness.needs_gain?(%Track{loudness_lufs: -15.2, true_peak_dbtp: -6.0})
      assert Loudness.needs_gain?(%Track{loudness_lufs: -11.0, true_peak_dbtp: -0.2})
      refute Loudness.needs_gain?(%Track{loudness_lufs: nil, true_peak_dbtp: nil})
    end

    test "lists only measured present tracks that still need gain applied" do
      _within_tolerance =
        insert(:track,
          status: :present,
          loudness_lufs: -14.5,
          true_peak_dbtp: -6.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      boost =
        insert(:track,
          status: :present,
          loudness_lufs: -15.2,
          true_peak_dbtp: -6.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      cut =
        insert(:track,
          status: :present,
          loudness_lufs: -11.0,
          true_peak_dbtp: -0.2,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      _already_applied =
        insert(:track,
          status: :present,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z],
          gain_applied_at: ~U[2026-01-01 00:00:01Z],
          gain_applied_db: 6.0
        )

      _unmeasured = insert(:track, status: :present, loudness_lufs: nil)
      _missing = insert(:track, status: :missing, loudness_lufs: -20.0, true_peak_dbtp: -8.0)

      assert Enum.map(Loudness.gain_pending(), & &1.id) == [boost.id, cut.id]
      assert Loudness.gain_pending_count() == 2
    end

    test "the progress count and apply list agree at the rounding and peak limits" do
      eligible = insert(:track, status: :present, loudness_lufs: -14.96, true_peak_dbtp: nil)
      insert(:track, status: :present, loudness_lufs: -14.94, true_peak_dbtp: nil)
      insert(:track, status: :present, loudness_lufs: -20.0, true_peak_dbtp: -1.5)

      assert Loudness.gain_pending_count() == 1
      assert [track] = Loudness.gain_pending()
      assert track.id == eligible.id
    end
  end

  describe "target_reach/2" do
    test "sorts every measured present track into one band and never changes eligibility" do
      applied = [gain_applied_at: ~U[2026-01-01 00:00:01Z], gain_applied_db: 1.0]
      # Target -10, tolerance 0.7.
      insert(:track, [loudness_lufs: -10.4, true_peak_dbtp: -1.0] ++ applied)
      insert(:track, loudness_lufs: -7.0, true_peak_dbtp: -0.5)
      # 3.7 dB under the ceiling: reachable, and already gained once.
      insert(:track, [loudness_lufs: -14.0, true_peak_dbtp: -4.7] ++ applied)
      insert(:track, loudness_lufs: -14.0, true_peak_dbtp: nil)
      # Only 0.5 dB of headroom: stuck below.
      insert(:track, [loudness_lufs: -14.0, true_peak_dbtp: -1.5] ++ applied)
      insert(:track, loudness_lufs: nil)
      insert(:track, status: :missing, loudness_lufs: -20.0)

      before = Loudness.gain_pending_count()

      assert Loudness.target_reach(-10.0, 0.7) == %{
               on_target: 1,
               above: 1,
               below_with_headroom: 2,
               below_unapplied: 1,
               at_ceiling: 1,
               queued: 2
             }

      assert Loudness.gain_pending_count() == before
    end

    test "counts the same measured library as the Manutenção overview" do
      insert(:track, loudness_lufs: -14.2, true_peak_dbtp: -6.0)
      insert(:track, loudness_lufs: -18.0, true_peak_dbtp: -6.0)
      insert(:track, loudness_lufs: -18.0, true_peak_dbtp: -1.2)
      insert(:track, loudness_lufs: -9.0, true_peak_dbtp: -1.0)
      # Measured before the file went bad: neither screen counts them.
      insert(:track, loudness_lufs: -14.1, true_peak_dbtp: -6.0, integrity_status: :corrupt)
      insert(:track, loudness_lufs: -19.0, true_peak_dbtp: -6.0, integrity_status: :missing_file)

      reach = Loudness.target_reach()
      overview = Loudness.overview()

      assert reach.on_target == 1
      assert overview.measured == 4
      assert overview.on_target == reach.on_target
      assert overview.above == reach.above
      assert overview.below == reach.below_with_headroom + reach.at_ceiling
      assert reach.queued == Loudness.gain_pending_count()
    end

    test "queued equals the gain queue at the values in effect" do
      insert(:track, loudness_lufs: -15.2, true_peak_dbtp: -6.0)
      insert(:track, loudness_lufs: -14.5, true_peak_dbtp: -6.0)
      insert(:track, loudness_lufs: -14.96, true_peak_dbtp: nil)

      assert Loudness.target_reach().queued == Loudness.gain_pending_count()
    end
  end

  describe "FfmpegLoudness.parse/1" do
    test "reads input_i / input_tp / input_lra" do
      out = """
      [Parsed_loudnorm_0 @ 0x0]
      {
        "input_i" : "-14.50",
        "input_tp" : "-1.20",
        "input_lra" : "7.30",
        "input_thresh" : "-24.70",
        "output_i" : "-14.00"
      }
      """

      assert {:ok, %{lufs: -14.5, true_peak: -1.2, lra: 7.3}} = FfmpegLoudness.parse(out)
    end

    test "never reads measurements from a tag when the loudnorm report is incomplete" do
      metadata = ~s|comment: {"input_i":"-40","input_tp":"-30","input_lra":"2"}|
      header = "[Parsed_loudnorm_0 @ 0x0]\n"
      truncated = ~s|{"input_i":"-15"|

      assert {:error, :no_loudness_data} =
               FfmpegLoudness.parse(metadata <> "\n" <> header <> truncated)

      assert {:error, :no_loudness_data} = FfmpegLoudness.parse(metadata)
    end

    test "requires a complete numeric loudness and true peak" do
      for json <- [
            ~s|{"input_i":"-40"}|,
            ~s|{"input_i":"-40dB","input_tp":"-12"}|,
            ~s|{"input_i":"-40","input_tp":"-2e"}|,
            ~s|{"input_i":true,"input_tp":"-12"}|,
            ~s|{"input_i":"-40","input_tp":{}}|
          ] do
        assert {:error, :no_loudness_data} =
                 FfmpegLoudness.parse("[Parsed_loudnorm_0 @ 0x0]\n" <> json)
      end
    end

    test "silence (-inf integrated) → error",
      do:
        assert(
          {:error, _} = FfmpegLoudness.parse(~s|{ "input_i" : "-inf", "input_tp" : "-120.0" }|)
        )

    test "no JSON block → error", do: assert({:error, _} = FfmpegLoudness.parse("no data here"))
  end

  describe "measure_track/1" do
    test "stores LUFS + true peak (and stamps attempted) from the adapter" do
      track = insert(:track, status: :present)

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -16.2, true_peak: -2.0, lra: 5.0}}
      end)

      assert {:ok, t} = Loudness.measure_track(track)
      assert t.loudness_lufs == -16.2
      assert t.true_peak_dbtp == -2.0
      assert t.loudness_attempted_at != nil
      assert t.loudness_measurement_origin == :library_file
    end

    test "marks attempted (no value) for a deterministically unmeasurable file" do
      track = insert(:track, status: :present)
      expect(LoudnessMock, :measure, fn _path -> {:error, :no_loudness_data} end)

      assert {:ok, t} = Loudness.measure_track(track)
      assert t.loudness_lufs == nil
      assert t.loudness_attempted_at != nil
    end

    test "a completed silent measurement replaces a previous reading and keeps the original snapshot" do
      track =
        insert(:track,
          status: :present,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          original_loudness_lufs: -19.0,
          original_true_peak_dbtp: -9.0
        )

      assert [pending] = Loudness.gain_pending()
      assert pending.id == track.id

      expect(LoudnessMock, :measure, fn _path -> {:error, :no_loudness_data} end)
      assert :ok = LoudnessWorker.perform(%Oban.Job{args: %{"track_id" => track.id}})

      saved = Beatgrid.Repo.get!(Track, track.id)
      assert is_nil(saved.loudness_lufs)
      assert is_nil(saved.true_peak_dbtp)
      assert saved.loudness_attempted_at
      assert saved.original_loudness_lufs == -19.0
      assert saved.original_true_peak_dbtp == -9.0
      assert Loudness.gain_pending() == []
    end

    test "returns the error (no stamp) on a transient failure, so the worker retries" do
      track = insert(:track, status: :present, loudness_lufs: -18.0, true_peak_dbtp: -7.0)
      expect(LoudnessMock, :measure, fn _path -> {:error, :enoent} end)

      assert {:error, :enoent} = Loudness.measure_track(track)
      saved = Beatgrid.Repo.get!(Track, track.id)
      assert saved.loudness_attempted_at == nil
      assert saved.loudness_lufs == -18.0
      assert saved.true_peak_dbtp == -7.0
    end
  end

  describe "apply_gain/1" do
    @tag :tmp_dir
    test "backs up the original before applying gain and records the backup path", %{
      tmp_dir: root
    } do
      rel_path = "_Inbox/loud.mp3"
      write_library_file(root, rel_path, "original-audio")

      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          loudness_lufs: -11.0,
          true_peak_dbtp: -0.2,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      expect(LoudnessMock, :measure, fn path ->
        assert File.read!(path) == "original-audio"
        {:ok, %{lufs: -11.0, true_peak: -0.2, lra: 5.0}}
      end)

      expect(GainApplierMock, :apply, fn path, gain ->
        assert Path.basename(path) == "loud.mp3"
        assert gain == -3.0
        File.write!(path, "gain-applied-audio")
        :ok
      end)

      expect(LoudnessMock, :measure, fn path ->
        assert Path.basename(path) == "loud.mp3"
        {:ok, %{lufs: -14.0, true_peak: -3.2, lra: 5.0}}
      end)

      assert {:ok, updated} = Loudness.apply_gain(track)
      assert updated.loudness_lufs == -14.0
      assert updated.true_peak_dbtp == -3.2
      assert updated.original_loudness_lufs == -11.0
      assert updated.original_true_peak_dbtp == -0.2
      assert updated.original_loudness_measured_at != nil
      assert updated.loudness_measurement_origin == :post_gain
      assert updated.gain_applied_db == -3.0
      assert updated.gain_applied_at != nil
      assert File.read!(Path.join(root, rel_path)) == "gain-applied-audio"

      assert [op] = Operations.list_by(track_id: track.id, kind: :gain)
      assert op.from == "-3.0"
      assert op.to =~ "_Backups/Gain/#{track.id}/"
      assert op.to =~ "/_Inbox/loud.mp3"
      assert File.read!(Path.join(root, op.to)) == "original-audio"
      assert op.status == :applied
    end

    @tag :tmp_dir
    test "a legacy zero tolerance skips audio already at the target", %{tmp_dir: root} do
      on_exit(fn -> Beatgrid.Settings.invalidate() end)
      assert {:ok, _} = Beatgrid.Settings.put(:gain_tolerance_db, 0.0)
      track = insert(:track, status: :present, loudness_lufs: -14.0, true_peak_dbtp: -6.0)

      write_library_file(root, track.rel_path, "audio at target")

      refute Loudness.needs_gain?(track)
      assert Loudness.needs_gain?(%{track | loudness_lufs: -14.1})

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -14.0, true_peak: -6.0, lra: 5.0}}
      end)

      assert {:ok, updated} = Loudness.apply_gain(track)
      assert updated.gain_applied_db == 0.0
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "marks tracks inside tolerance without touching the file", %{tmp_dir: root} do
      track =
        insert(:track,
          status: :present,
          loudness_lufs: -14.5,
          true_peak_dbtp: -6.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      write_library_file(root, track.rel_path, "audio inside tolerance")

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -14.5, true_peak: -6.0, lra: 5.0}}
      end)

      expect(GainApplierMock, :apply, 0, fn _path, _gain -> :ok end)

      assert {:ok, updated} = Loudness.apply_gain(track)
      assert updated.gain_applied_db == 0.0
      assert updated.gain_applied_at != nil
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "a retry after a crash between apply and update never gains twice", %{tmp_dir: root} do
      rel_path = "_Inbox/half-applied.mp3"
      write_library_file(root, rel_path, "gained-by-attempt-1")

      # Attempt 1 mutated the FILE but died before any row update: the row still
      # carries the stale pre-gain numbers Oban's retry would have trusted.
      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -14.0, true_peak: -2.0, lra: 4.0}}
      end)

      expect(GainApplierMock, :apply, 0, fn _path, _gain -> :ok end)

      assert {:ok, updated} = Loudness.apply_gain(track)
      assert updated.gain_applied_db == 0.0
      assert updated.loudness_lufs == -14.0
      assert updated.true_peak_dbtp == -2.0
      assert File.read!(Path.join(root, rel_path)) == "gained-by-attempt-1"
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "a measured boost may consume the encoder margin up to digital full scale", %{
      tmp_dir: root
    } do
      for peak <- [-1.0, -0.98, -0.97, -0.5, -0.24, 0.0] do
        track = insert(:track, loudness_lufs: -20.0, true_peak_dbtp: -2.0)
        write_library_file(root, track.rel_path, "original")

        expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -2.0}} end)
        expect(GainApplierMock, :apply, fn path, 1.0 -> File.write(path, "rounded") end)
        expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -18.5, true_peak: peak}} end)

        assert {:ok, result} = Loudness.apply_gain(track)
        assert result.true_peak_dbtp == peak
        assert File.read!(Path.join(root, track.rel_path)) == "rounded"
        assert [_] = Operations.list_by(track_id: track.id, kind: :gain)
      end
    end

    @tag :tmp_dir
    test "a boost with an unmeasured or overshooting peak must not be published", %{
      tmp_dir: root
    } do
      for {peak, reason} <- [{0.01, :peak_above_ceiling}, {nil, :loudness_not_measured}] do
        track = insert(:track, loudness_lufs: -20.0, true_peak_dbtp: -2.0)
        write_library_file(root, track.rel_path, "original")

        expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -2.0}} end)
        expect(GainApplierMock, :apply, fn path, 1.0 -> File.write(path, "rounded") end)
        expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -18.5, true_peak: peak}} end)

        job = %Oban.Job{args: %{"track_id" => track.id, "batch_id" => Uniq.UUID.uuid7()}}
        assert {:cancel, ^reason} = GainApplyWorker.perform(job)
        assert File.read!(Path.join(root, track.rel_path)) == "original"
        assert Repo.get!(Track, track.id).gain_applied_at == nil
        assert Operations.list_by(track_id: track.id, kind: :gain) == []
      end
    end

    @tag :tmp_dir
    test "asking again for a levelled track keeps the gain it received", %{tmp_dir: root} do
      track = insert(:track, loudness_lufs: -20.0, true_peak_dbtp: -8.0)
      write_library_file(root, track.rel_path, "original")

      stub(LoudnessMock, :measure, fn path ->
        case File.read!(path) do
          "original" -> {:ok, %{lufs: -20.0, true_peak: -8.0}}
          "gained" -> {:ok, %{lufs: -14.0, true_peak: -2.0}}
        end
      end)

      expect(GainApplierMock, :apply, fn path, 6.0 -> File.write(path, "gained") end)
      assert {:ok, levelled} = Loudness.apply_gain(track)

      job = %Oban.Job{args: %{"track_id" => track.id, "batch_id" => Uniq.UUID.uuid7()}}
      assert :ok = GainApplyWorker.perform(job)

      repeated = Repo.get!(Track, track.id)
      assert repeated.gain_applied_db == 6.0
      assert repeated.gain_applied_at == levelled.gain_applied_at
      assert repeated.loudness_lufs == -14.0
      assert [_one] = Operations.list_by(track_id: track.id, kind: :gain)
    end

    @tag :tmp_dir
    test "a retry after a failed post-gain measurement keeps the original undoable", %{
      tmp_dir: root
    } do
      rel_path = "_Inbox/retry.mp3"
      write_library_file(root, rel_path, "original")
      track = insert(:track, rel_path: rel_path, loudness_lufs: -20.0, true_peak_dbtp: -8.0)
      batch_id = Uniq.UUID.uuid7()
      job = %Oban.Job{args: %{"track_id" => track.id, "batch_id" => batch_id}}

      stub(GainApplierMock, :apply, fn path, 6.0 -> File.write(path, "gained") end)

      measure = fn path ->
        case File.read!(path) do
          "original" -> {:ok, %{lufs: -20.0, true_peak: -8.0}}
          "gained" -> {:ok, %{lufs: -14.0, true_peak: -2.0}}
        end
      end

      expect(LoudnessMock, :measure, measure)
      expect(LoudnessMock, :measure, fn _path -> {:error, :timeout} end)
      assert {:error, :timeout} = GainApplyWorker.perform(job)
      assert File.read!(Path.join(root, rel_path)) == "original"
      assert Repo.get!(Track, track.id).gain_applied_at == nil
      assert Operations.list_by(batch_id: batch_id, kind: :gain) == []

      stub(LoudnessMock, :measure, measure)
      assert :ok = GainApplyWorker.perform(job)
      assert File.read!(Path.join(root, rel_path)) == "gained"
      assert [op] = Operations.list_by(batch_id: batch_id, kind: :gain)
      assert File.read!(Path.join(root, op.to)) == "original"
      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(batch_id)
      assert File.read!(Path.join(root, rel_path)) == "original"
    end

    @tag :tmp_dir
    test "a rejected undo record leaves both the audio and the measurements unchanged", %{
      tmp_dir: root
    } do
      track = insert(:track, loudness_lufs: -20.0, true_peak_dbtp: -8.0)
      write_library_file(root, track.rel_path, "original")

      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
      expect(GainApplierMock, :apply, fn path, 6.0 -> File.write(path, "gained") end)
      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -14.0, true_peak: -2.0}} end)

      assert {:error, %Ecto.Changeset{}} = Loudness.apply_gain(track, batch_id: "invalid-uuid")
      assert File.read!(Path.join(root, track.rel_path)) == "original"
      reloaded = Repo.get!(Track, track.id)
      assert reloaded.gain_applied_at == nil
      assert reloaded.loudness_lufs == -20.0
      assert reloaded.original_loudness_lufs == nil
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
      assert File.ls!(Path.join(root, "_Backups")) == []
    end

    @tag :tmp_dir
    test "a gain batch leaves a track quarantined after enqueue untouched", %{tmp_dir: root} do
      track =
        insert(:track,
          rel_path: "_Inbox/quiet.mp3",
          filename: "quiet.mp3",
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0
        )

      write_library_file(root, track.rel_path, "original")
      assert {:ok, 1, batch_id} = Loudness.enqueue_apply_pending()
      assert [job] = all_enqueued(worker: GainApplyWorker)
      assert {:ok, quarantined} = Beatgrid.Library.quarantine(track)

      result = GainApplyWorker.perform(job)
      assert File.read!(Path.join(root, quarantined.rel_path)) == "original"
      assert {:cancel, :track_unavailable} = result
      assert Operations.list_by(batch_id: batch_id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "the final locked check respects a new missing status at the same path", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/offline.mp3")
      write_library_file(root, track.rel_path, "original")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      expect(GainApplierMock, :apply, fn work_path, _gain ->
        {:ok, _track} = Tracks.update(track, %{status: :missing})
        File.write(work_path, "changed")
      end)

      result = Loudness.apply_gain(track)
      assert File.read!(Path.join(root, track.rel_path)) == "original"
      assert {:error, :track_unavailable} = result
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "an edit to the source during gain keeps the DJ's bytes", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/edited.mp3")
      write_library_file(root, track.rel_path, "original")
      source = Path.join(root, track.rel_path)

      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      expect(GainApplierMock, :apply, fn path, 6.0 ->
        File.write!(source, "new tags")
        File.write(path, "gained")
      end)

      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -14.0, true_peak: -2.0}} end)

      assert {:error, :source_changed} = Loudness.apply_gain(track)
      assert File.read!(source) == "new tags"
      assert File.ls!(Path.dirname(source)) == ["edited.mp3"]
      assert File.ls!(Path.join(root, "_Backups")) == []
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "moving the track while gain runs leaves the replacement at its old path alone", %{
      tmp_dir: root
    } do
      track = insert(:track, rel_path: "_Inbox/moved.mp3")
      write_library_file(root, track.rel_path, "original")

      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      expect(GainApplierMock, :apply, fn path, 6.0 ->
        assert {:ok, _moved} = Beatgrid.Library.rename(track, "renamed.mp3")
        write_library_file(root, track.rel_path, "original")
        File.write(path, "gained")
      end)

      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -14.0, true_peak: -2.0}} end)

      assert {:error, :source_changed} = Loudness.apply_gain(track)
      assert File.read!(Path.join(root, track.rel_path)) == "original"
      assert File.read!(Path.join(root, "_Inbox/renamed.mp3")) == "original"
      assert Operations.list_by(track_id: track.id, kind: :gain) == []
    end

    @tag :tmp_dir
    test "does not mark the track when the adapter fails", %{tmp_dir: root} do
      rel_path = "_Inbox/failing.mp3"
      write_library_file(root, rel_path, "original-audio")

      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
      end)

      expect(GainApplierMock, :apply, fn _path, 6.0 -> {:error, :failed} end)

      assert {:error, :failed} = Loudness.apply_gain(track)
      reloaded = Beatgrid.Repo.get!(Track, track.id)
      assert reloaded.gain_applied_db == nil
      assert reloaded.gain_applied_at == nil
    end

    @tag :tmp_dir
    test "recorded gain operations restore the original backup through undo_batch/1", %{
      tmp_dir: root
    } do
      rel_path = "_Inbox/quiet.mp3"
      write_library_file(root, rel_path, "original-audio")

      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
      end)

      expect(GainApplierMock, :apply, fn path, 6.0 ->
        File.write!(path, "gain-applied-audio")
        :ok
      end)

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -14.0, true_peak: -2.0, lra: 4.0}}
      end)

      assert {:ok, applied} = Loudness.apply_gain(track)
      assert applied.gain_applied_at != nil
      assert [op] = Operations.list_by(track_id: track.id, kind: :gain)
      assert File.read!(Path.join(root, rel_path)) == "gain-applied-audio"

      expect(LoudnessMock, :measure, fn path ->
        assert File.read!(path) == "original-audio"
        {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
      end)

      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(op.batch_id)
      undone = Beatgrid.Repo.get!(Track, track.id)
      assert undone.gain_applied_db == nil
      assert undone.gain_applied_at == nil
      assert undone.loudness_measurement_origin == :restore_backup
      assert undone.original_loudness_lufs == -20.0
      assert undone.original_true_peak_dbtp == -8.0
      assert File.read!(Path.join(root, rel_path)) == "original-audio"
      # the levelled copy can be made again, so an undo does not fill the quarantine
      refute File.exists?(Path.join(root, "_Quarantine"))
      assert Operations.count(batch_id: op.batch_id, status: :undone) == 1
    end
  end

  describe "progress + enqueue_pending (by attempted, so unmeasurable files don't stall it)" do
    test "counts attempted vs total and enqueues only not-yet-attempted present tracks" do
      _attempted =
        insert(:track,
          status: :present,
          loudness_lufs: -14.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      pending = insert(:track, status: :present, loudness_attempted_at: nil)
      _missing = insert(:track, status: :missing, loudness_attempted_at: nil)

      assert Loudness.progress() == %{measured: 1, total: 2}

      assert {:ok, 1} = Loudness.enqueue_pending()
      assert_enqueued(worker: LoudnessWorker, args: %{track_id: pending.id})
      assert {:ok, 0} = Loudness.enqueue_pending()
    end
  end

  describe "enqueue_apply_pending/0" do
    test "enqueues a gain-apply worker for each eligible track" do
      eligible =
        insert(:track,
          status: :present,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      _inside_tolerance =
        insert(:track,
          status: :present,
          loudness_lufs: -14.5,
          true_peak_dbtp: -6.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      assert {:ok, 1, batch_id} = Loudness.enqueue_apply_pending()
      assert_enqueued(worker: GainApplyWorker, args: %{track_id: eligible.id, batch_id: batch_id})
      assert {:ok, 0, _other_batch} = Loudness.enqueue_apply_pending()
    end
  end

  describe "LoudnessWorker.perform/1" do
    test "measures + stores; cancels for a missing track id" do
      track = insert(:track, status: :present)
      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -10.0, true_peak: -1.0, lra: 4.0}} end)

      assert :ok = LoudnessWorker.perform(%Oban.Job{args: %{"track_id" => track.id}})
      assert Beatgrid.Repo.get(Track, track.id).loudness_lufs == -10.0

      assert {:cancel, :track_not_found} =
               LoudnessWorker.perform(%Oban.Job{args: %{"track_id" => Ecto.UUID.generate()}})
    end
  end

  describe "permanent failures cancel instead of retrying" do
    test "LoudnessWorker: missing file, missing ffmpeg; anything else retries" do
      track = insert(:track, status: :present)
      job = %Oban.Job{args: %{"track_id" => track.id}}

      for {reason, expected} <- [
            {:enoent, {:cancel, :file_missing}},
            {:ffmpeg_not_found, {:cancel, :ffmpeg_not_found}},
            {:timeout, {:error, :timeout}}
          ] do
        expect(LoudnessMock, :measure, fn _path -> {:error, reason} end)
        assert LoudnessWorker.perform(job) == expected
      end
    end

    @tag :tmp_dir
    test "GainApplyWorker: missing file, missing ffmpeg, unmeasurable; anything else retries", %{
      tmp_dir: root
    } do
      track = insert(:track, status: :present)
      write_library_file(root, track.rel_path, "audio")
      job = %Oban.Job{args: %{"track_id" => track.id}}

      for {reason, expected} <- [
            {:enoent, {:cancel, :file_missing}},
            {:ffmpeg_not_found, {:cancel, :ffmpeg_not_found}},
            {:no_loudness_data, {:cancel, :loudness_not_measured}},
            {:timeout, {:error, :timeout}}
          ] do
        expect(LoudnessMock, :measure, fn _path -> {:error, reason} end)
        assert GainApplyWorker.perform(job) == expected
      end
    end

    @tag :tmp_dir
    test "GainApplyWorker cancels a format the applier cannot write", %{tmp_dir: root} do
      rel_path = "_Inbox/odd.xyz"
      write_library_file(root, rel_path, "original-audio")
      track = insert(:track, status: :present, rel_path: rel_path)

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
      end)

      expect(GainApplierMock, :apply, fn _path, _gain -> {:error, :unsupported_format} end)

      assert {:cancel, :unsupported_format} =
               GainApplyWorker.perform(%Oban.Job{args: %{"track_id" => track.id}})
    end
  end

  describe "GainApplyWorker.perform/1" do
    @tag :tmp_dir
    test "applies gain and cancels for a missing track id", %{tmp_dir: root} do
      rel_path = "_Inbox/worker.mp3"
      write_library_file(root, rel_path, "original-audio")

      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
      end)

      expect(GainApplierMock, :apply, fn _path, 6.0 -> :ok end)

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -14.0, true_peak: -2.0, lra: 4.0}}
      end)

      assert :ok = GainApplyWorker.perform(%Oban.Job{args: %{"track_id" => track.id}})
      assert Beatgrid.Repo.get!(Track, track.id).gain_applied_db == 6.0

      assert {:cancel, :track_not_found} =
               GainApplyWorker.perform(%Oban.Job{args: %{"track_id" => Ecto.UUID.generate()}})
    end
  end

  describe "backup retention" do
    @tag :tmp_dir
    test "an unavailable current gain never exposes an older backup for the same track", %{
      tmp_dir: root
    } do
      track = insert(:track, integrity_status: :corrupt)
      independent = insert(:track)
      other = gain_version!(independent, root, "independent", ~U[2020-01-01 00:00:00Z])
      _old = gain_version!(track, root, "original", ~U[2020-01-02 00:00:00Z])
      current = gain_version!(track, root, "gain A", ~U[2020-01-03 00:00:00Z])

      File.rm!(Path.join(root, current.to))
      assert Loudness.latest_gain_batch() == other.batch_id
      assert Operations.latest_gain_backup(track.id) == nil
      assert [%{backup_rel: nil}] = Beatgrid.Rescue.damaged()

      # Older versions recorded a failed undo as terminal, even when the gain
      # was still on disk. That history must also block the preceding backup.
      current |> Ecto.Changeset.change(status: :failed) |> Repo.update!()
      assert Loudness.latest_gain_batch() == other.batch_id
      assert Operations.latest_gain_backup(track.id) == nil
    end

    @tag :tmp_dir
    test "an undo queued before the next gain keeps the newer audio and both undo steps", %{
      tmp_dir: root
    } do
      track = insert(:track)
      source = Path.join(root, track.rel_path)
      write_library_file(root, track.rel_path, "gain A")
      old = gain_version!(track, root, "original", ~U[2020-01-01 00:00:00Z])
      assert {:ok, job} = UndoBatchWorker.enqueue(old.batch_id)

      current = gain_version!(track, root, "gain A", ~U[2020-01-02 00:00:00Z])
      File.write!(source, "gain B")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
      Operations.subscribe()
      assert :ok = perform_job(UndoBatchWorker, job.args)
      assert_receive {:batch_undone, %{undone: 0, failed: 1}}
      assert File.read!(source) == "gain B"
      assert [_, _] = Operations.list_by(track_id: track.id, status: :applied, kind: :gain)

      assert {:ok, %{undone: 1}} = Operations.undo_batch(current.batch_id)
      assert File.read!(source) == "gain A"
      assert {:ok, %{undone: 1}} = Operations.undo_batch(old.batch_id)
      assert File.read!(source) == "original"
    end

    @tag :tmp_dir
    test "a gain published during undo measurement wins before the file swap", %{tmp_dir: root} do
      track = insert(:track)
      source = Path.join(root, track.rel_path)
      old = gain_version!(track, root, "original", ~U[2020-01-01 00:00:00Z])
      write_library_file(root, track.rel_path, "gain A")

      expect(LoudnessMock, :measure, fn candidate ->
        assert File.read!(candidate) == "original"
        assert File.read!(source) == "gain A"
        gain_version!(track, root, "gain A", ~U[2020-01-02 00:00:00Z])
        File.write!(source, "gain B")
        {:ok, %{lufs: -20.0, true_peak: -8.0}}
      end)

      assert {:ok, %{undone: 0, failed: 1}} = Operations.undo_batch(old.batch_id)
      assert File.read!(source) == "gain B"
      assert [_, _] = Operations.list_by(track_id: track.id, status: :applied, kind: :gain)
    end

    @tag :tmp_dir
    test "a queued undo leaves a subsequently quarantined track untouched", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/held.mp3", filename: "held.mp3")
      write_library_file(root, track.rel_path, "quarantined audio")
      gain = gain_version!(track, root, "old audio", ~U[2020-01-01 00:00:00Z])
      assert {:ok, job} = UndoBatchWorker.enqueue(gain.batch_id)
      assert {:ok, held} = Beatgrid.Library.quarantine(track)
      Operations.subscribe()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      assert :ok = perform_job(UndoBatchWorker, job.args)
      assert_receive {:batch_undone, %{undone: 0, failed: 1}}
      assert File.read!(Path.join(root, held.rel_path)) == "quarantined audio"
      refute File.exists?(Path.join(root, track.rel_path))
      assert [_applied] = Operations.list_by(batch_id: gain.batch_id, status: :applied)
      assert Loudness.latest_gain_batch() == nil
    end

    @tag :tmp_dir
    test "restoration rechecks the track's status when it still occupies the same path", %{
      tmp_dir: root
    } do
      track = insert(:track, rel_path: "_Inbox/same.mp3")
      write_library_file(root, track.rel_path, "current audio")
      gain = gain_version!(track, root, "old audio", ~U[2020-01-01 00:00:00Z])

      expect(LoudnessMock, :measure, fn _ ->
        assert {:ok, _} = Tracks.update(track, %{status: :quarantined})
        {:ok, %{lufs: -20.0, true_peak: -8.0}}
      end)

      assert {:ok, %{undone: 0, failed: 1}} = Operations.undo_batch(gain.batch_id)
      assert File.read!(Path.join(root, track.rel_path)) == "current audio"
      assert [_applied] = Operations.list_by(batch_id: gain.batch_id, status: :applied)
    end

    @tag :tmp_dir
    test "undo stops at the oldest backup left on disk", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/repeated.mp3", integrity_status: :corrupt)
      write_library_file(root, track.rel_path, "original")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      [original, expired, middle, newest] =
        for version <- ["gain A", "first gain", "second gain", "third gain"] do
          batch_id = Uniq.UUID.uuid7()
          expect(GainApplierMock, :apply, fn path, 6.0 -> File.write(path, version) end)
          assert {:ok, _} = Loudness.apply_gain(track, batch_id: batch_id)
          batch_id
        end

      [anchor] = Operations.list_by(batch_id: original, kind: :gain)
      assert File.read!(Path.join(root, anchor.to)) == "original"
      [pruned] = Operations.list_by(batch_id: expired, kind: :gain)
      refute File.exists?(Path.join(root, pruned.to))
      assert {:ok, %{undone: 1}} = Operations.undo_batch(newest)
      assert File.read!(Path.join(root, track.rel_path)) == "second gain"
      assert Loudness.latest_gain_batch() == middle
      assert {:ok, %{undone: 1}} = Operations.undo_batch(middle)
      assert File.read!(Path.join(root, track.rel_path)) == "first gain"

      {:ok, _} = track.id |> Tracks.get() |> Tracks.update(%{integrity_status: :corrupt})
      assert [%{backup_rel: nil}] = Beatgrid.Rescue.damaged()
      assert Loudness.latest_gain_batch() == nil
      assert Operations.latest_gain_backup(track.id) == nil
    end

    @tag :tmp_dir
    test "a substituted backup cannot overwrite the current recording", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/backup.mp3")
      write_library_file(root, track.rel_path, "original")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
      expect(GainApplierMock, :apply, fn path, _ -> File.write(path, "gain") end)
      assert {:ok, _} = Loudness.apply_gain(track)
      gain = Operations.latest_gain_operation(track.id)
      write_library_file(root, gain.to, "replacement")
      assert :failed = Operations.undo_operation(gain)
      assert File.read!(Path.join(root, track.rel_path)) == "gain"
      assert File.read!(Path.join(root, gain.to)) == "replacement"
    end

    @tag :tmp_dir
    test "a lower random suffix does not prune the newest backup", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/repeated.mp3")
      write_library_file(root, track.rel_path, "original")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      for suffix <- [3, 2, 1] do
        batch = "019b76da-a800-7000-8000-00000000000#{suffix}"
        expect(GainApplierMock, :apply, fn path, _ -> File.write(path, "gain #{suffix}") end)
        assert {:ok, _} = Loudness.apply_gain(track, batch_id: batch)
      end

      [newest] = Operations.list_by(batch_id: "019b76da-a800-7000-8000-000000000001")
      assert File.read(Path.join(root, newest.to)) == {:ok, "gain 2"}
      assert :undone = Operations.undo_operation(newest)
      assert File.read!(Path.join(root, track.rel_path)) == "gain 2"
    end

    @tag :tmp_dir
    test "a new recording at the same path starts its own retention chain", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/replaced.mp3")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      for source <- ["one", "two", "three"] do
        write_library_file(root, track.rel_path, source)
        expect(GainApplierMock, :apply, fn path, _ -> File.write(path, "gain " <> source) end)
        assert {:ok, _} = Loudness.apply_gain(track)
      end

      backups = Operations.list_by(track_id: track.id, kind: :gain)
      payloads = Enum.map(backups, &File.read(Path.join(root, &1.to)))
      assert Enum.sort(payloads) == [ok: "one", ok: "three", ok: "two"]
    end

    @tag :tmp_dir
    test "retention leaves a substituted intermediate and its neighbours intact", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/replaced.mp3")
      write_library_file(root, track.rel_path, "original")
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
      stub(GainApplierMock, :apply, fn path, _ -> File.write(path, File.read!(path) <> "+") end)

      for _ <- 1..2, do: assert({:ok, _} = Loudness.apply_gain(track))
      saved = Operations.latest_gain_backup(track.id)
      sibling = Path.join(Path.dirname(saved), "another.mp3")
      write_library_file(root, saved, "replacement")
      write_library_file(root, sibling, "unrelated")

      for _ <- 1..2, do: assert({:ok, _} = Loudness.apply_gain(track))
      assert File.read!(Path.join(root, saved)) == "replacement"
      assert File.read!(Path.join(root, sibling)) == "unrelated"
    end

    @tag :tmp_dir
    test "prunes only a derived backup beyond the retention cap", %{tmp_dir: root} do
      prev = Application.get_env(:beatgrid, Beatgrid.Loudness)

      Application.put_env(
        :beatgrid,
        Beatgrid.Loudness,
        Keyword.put(prev || [], :backup_keep_batches, 1)
      )

      on_exit(fn -> Application.put_env(:beatgrid, Beatgrid.Loudness, prev) end)

      rel_path = "_Inbox/retained.mp3"
      write_library_file(root, rel_path, "original-audio")

      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          loudness_lufs: -20.0,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        )

      for version <- ["one", "two", "three"] do
        expect(GainApplierMock, :apply, fn path, _gain -> File.write(path, version) end)
      end

      expect(LoudnessMock, :measure, 6, fn _path ->
        {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
      end)

      assert {:ok, updated} = Loudness.apply_gain(track)
      assert {:ok, second} = Loudness.apply_gain(updated)
      assert {:ok, _} = Loudness.apply_gain(second)

      [newest, expired, original] = Operations.list_by(track_id: track.id, kind: :gain)
      assert File.read!(Path.join(root, newest.to)) == "two"
      refute File.exists?(Path.join(root, expired.to))
      assert File.read!(Path.join(root, original.to)) == "original-audio"
    end
  end

  defp gain_version!(track, root, bytes, at) do
    batch = Uniq.UUID.uuid7()
    rel = Path.join(["_Backups", "Gain", track.id, batch, track.rel_path])
    write_library_file(root, rel, bytes)

    {:ok, operation} =
      Operations.record(%{track_id: track.id, batch_id: batch, kind: :gain, from: "1.0", to: rel})

    operation |> Ecto.Changeset.change(inserted_at: at) |> Repo.update!()
  end

  defp write_library_file(root, rel_path, contents) do
    path = Path.join(root, rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  describe "unplayable files and the distance to the target" do
    defp measured(lufs, attrs \\ []) do
      insert(
        :track,
        [
          status: :present,
          loudness_lufs: lufs,
          true_peak_dbtp: -8.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
        ] ++ attrs
      )
    end

    test "a present track without a usable file leaves loudness and gain counts" do
      measured(-20.0)
      measured(-20.0, integrity_status: :missing_file)
      insert(:track, status: :present, integrity_status: :corrupt)

      assert Loudness.progress() == %{measured: 1, total: 1}
      assert Loudness.gain_pending_count() == 1
      assert Loudness.pending() == []
      assert {:ok, 1, _batch} = Loudness.enqueue_apply_pending()
    end

    test "overview counts each track against the target of -14 LUFS, within 1 dB" do
      applied = [gain_applied_at: ~U[2026-01-01 00:00:00Z], gain_applied_db: 2.0]
      measured(-14.4, applied)
      # levelled for an older target: one would rise, one would fall
      measured(-18.0, applied)
      measured(-9.0, applied)
      # the boost stops at the peak ceiling, under the tolerance
      measured(-20.0, true_peak_dbtp: -1.5)
      measured(-30.0)
      measured(-20.0, integrity_status: :missing_file)

      overview = Loudness.overview()

      assert %{measured: 5, on_target: 1, below: 3, above: 1, lowest: -30.0, highest: -9.0} =
               overview

      assert %{at_limit: 1, stale: 2, stale_up: 1, no_useful_gain: 1} = overview

      # twelve 1 dB bars ending above the tolerance band; the quietest track lands in the first...
      assert length(overview.bars) == 12
      assert {-25, 1} = hd(overview.bars)
      # ...and the loudest one in the last
      assert {-14, 1} = List.last(overview.bars)
      assert {-15, 1} in overview.bars

      assert [%{loudness_lufs: -20.0}] = Loudness.tracks_in_situation(:no_useful_gain)
      assert [%{loudness_lufs: -30.0}] = Loudness.tracks_in_situation(:eligible)
    end
  end
end
