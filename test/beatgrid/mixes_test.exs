defmodule Beatgrid.MixesTest do
  use Beatgrid.DataCase, async: true, oban: true

  import Beatgrid.Factory

  alias Beatgrid.{Error, Jobs}
  alias Beatgrid.Library.Normalize
  alias Beatgrid.Mixes
  alias Beatgrid.Workers.{MixAnalyzeWorker, MixDownloadWorker}

  test "create_mix/1 requires source_url" do
    assert {:error, cs} = Mixes.create_mix(%{source: "soundcloud"})
    assert %{source_url: ["can't be blank"]} = errors_on(cs)
  end

  test "get_with_segments/1 preloads segments ordered by position" do
    mix = insert(:mix)
    insert(:mix_segment, mix: mix, position: 1, start_ms: 60_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

    loaded = Mixes.get_with_segments(mix.id)
    assert Enum.map(loaded.segments, & &1.position) == [0, 1]
  end

  test "invalid replacement segments return their changeset and leave the previous analysis intact" do
    mix = insert(:mix)
    original = insert(:mix_segment, mix: mix, position: 0, start_ms: 5_000)

    assert {:error, changeset} =
             Mixes.replace_segments(mix, [%{position: 0, start_ms: 0}, %{position: 1}])

    assert %{start_ms: ["can't be blank"]} = errors_on(changeset)
    assert [retained] = Mixes.get_with_segments(mix.id).segments
    assert retained.id == original.id
    assert retained.start_ms == 5_000
  end

  describe "replace_segments/2 keeps what AudD was already paid for" do
    setup do
      track =
        insert(:track,
          status: :present,
          tag_artist: "Falamansa",
          tag_title: "Xote",
          norm_artist: Normalize.normalize("Falamansa"),
          norm_title: Normalize.normalize("Xote")
        )

      mix = insert(:mix)
      stamp = ~U[2026-06-30 00:00:00Z]

      # 0: AudD no-match · 1: AudD match · 2: hand-typed over an AudD attempt · 3: never tried
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        audd_attempted_at: stamp
      )

      insert(:mix_segment,
        mix: mix,
        position: 1,
        start_ms: 10_000,
        end_ms: 20_000,
        artist: "Falamansa",
        title: "Xote",
        name_source: :fingerprint,
        audd_attempted_at: stamp
      )

      insert(:mix_segment,
        mix: mix,
        position: 2,
        start_ms: 20_000,
        end_ms: 30_000,
        artist: "Mão",
        title: "Digitada",
        name_source: :manual,
        audd_attempted_at: stamp
      )

      insert(:mix_segment, mix: mix, position: 3, start_ms: 30_000, end_ms: 40_000)
      %{mix: mix, stamp: stamp, track: track}
    end

    defp reanalyzed(mix, ranges) do
      attrs =
        for {{start_ms, end_ms}, i} <- Enum.with_index(ranges),
            do: %{position: i, start_ms: start_ms, end_ms: end_ms, name_source: :audio}

      assert {:ok, _} = Mixes.replace_segments(mix, attrs)
      Mixes.get_with_segments(mix.id).segments
    end

    test "an unchanged range keeps its stamp and its fingerprint name", ctx do
      ranges = [{0, 10_000}, {10_000, 20_000}, {20_000, 30_000}, {30_000, 40_000}]
      assert [no_match, matched, typed, untried] = reanalyzed(ctx.mix, ranges)

      assert no_match.audd_attempted_at == ctx.stamp and no_match.title == nil

      assert %{artist: "Falamansa", title: "Xote", name_source: :fingerprint} = matched
      assert matched.audd_attempted_at == ctx.stamp
      assert matched.matched_track_id == ctx.track.id

      # A hand-typed name is lost by design; the paid attempt is still remembered.
      assert %{artist: nil, title: nil, name_source: :audio} = typed
      assert typed.audd_attempted_at == ctx.stamp

      assert untried.audd_attempted_at == nil
    end

    test "a range that moved starts clean", ctx do
      assert [first, second] = reanalyzed(ctx.mix, [{0, 9_000}, {9_000, 20_000}])
      assert first.audd_attempted_at == nil and second.audd_attempted_at == nil
      assert second.title == nil
    end

    test "a name from the tracklist wins over the fingerprint, and the stamp stays", ctx do
      attrs = [
        %{
          position: 0,
          start_ms: 10_000,
          end_ms: 20_000,
          artist: "Da",
          title: "Descrição",
          name_source: :description
        }
      ]

      assert {:ok, 1} = Mixes.replace_segments(ctx.mix, attrs)
      assert [seg] = Mixes.get_with_segments(ctx.mix.id).segments
      assert %{artist: "Da", title: "Descrição", name_source: :description} = seg
      assert seg.audd_attempted_at == ctx.stamp
    end
  end

  test "list_mixes/0 returns mixes newest first" do
    old = insert(:mix, inserted_at: ~U[2026-01-01 00:00:00Z])
    new = insert(:mix, inserted_at: ~U[2026-02-01 00:00:00Z])
    assert Enum.map(Mixes.list_mixes(), & &1.id) == [new.id, old.id]
  end

  test "update_segment/2 edits the name" do
    mix = insert(:mix)
    seg = insert(:mix_segment, mix: mix, artist: nil, title: nil)

    assert {:ok, seg} =
             Mixes.update_segment(seg, %{artist: "Djavan", title: "Sina", name_source: :manual})

    assert seg.artist == "Djavan" and seg.name_source == :manual
  end

  describe "detect_source/1" do
    test "youtube hosts" do
      for u <- [
            "https://www.youtube.com/watch?v=a93fldI5DSU",
            "https://youtu.be/a93fldI5DSU",
            "https://m.youtube.com/watch?v=x"
          ] do
        assert Mixes.detect_source(u) == {:ok, "youtube"}
      end
    end

    test "soundcloud hosts" do
      assert Mixes.detect_source("https://soundcloud.com/dj/set") == {:ok, "soundcloud"}
      assert Mixes.detect_source("https://on.soundcloud.com/abc") == {:ok, "soundcloud"}
    end

    test "unsupported host" do
      assert Mixes.detect_source("https://vimeo.com/123") == {:error, :unsupported_source}
      assert Mixes.detect_source("not a url") == {:error, :unsupported_source}
    end
  end

  describe "import_url/1" do
    test "creates a downloading mix and enqueues a MixDownloadWorker" do
      assert {:ok, mix} = Beatgrid.Mixes.import_url("https://soundcloud.com/dj/set")
      assert mix.status == :downloading
      assert mix.source == "soundcloud"
      assert_enqueued(worker: Beatgrid.Workers.MixDownloadWorker, args: %{mix_id: mix.id})
    end

    test "import_url/1 sets source youtube for a youtube url" do
      assert {:ok, mix} = Mixes.import_url("https://youtu.be/a93fldI5DSU")
      assert mix.source == "youtube"
      assert mix.status == :downloading
      assert_enqueued(worker: Beatgrid.Workers.MixDownloadWorker, args: %{mix_id: mix.id})
    end

    test "import_url/1 rejects unsupported source" do
      assert Mixes.import_url("https://vimeo.com/123") == {:error, :unsupported_source}
    end
  end

  describe "match_track/2" do
    test "matches a present track by normalized artist + title (high)" do
      track =
        insert(:track,
          status: :present,
          tag_artist: "Djavan",
          tag_title: "Sina",
          norm_artist: Normalize.normalize("Djavan"),
          norm_title: Normalize.normalize("Sina")
        )

      assert %{track_id: id, confidence: :high} = Mixes.match_track("Djavan", "Sina")
      assert id == track.id
    end

    test "returns nil when nothing matches or the name is blank" do
      assert Mixes.match_track("Ninguém", "Nada") == nil
      assert Mixes.match_track(nil, "Sina") == nil
      assert Mixes.match_track("Djavan", "") == nil
    end
  end

  test "changeset casts chapters and chapters_role" do
    attrs = %{
      source: "youtube",
      source_url: "https://youtu.be/cap",
      chapters: [%{"start_ms" => 0, "title" => "Intro"}],
      chapters_role: :djs
    }

    assert {:ok, mix} = Mixes.create_mix(attrs)
    assert mix.chapters == [%{"start_ms" => 0, "title" => "Intro"}]
    assert mix.chapters_role == :djs
  end

  describe "analyze_all/1" do
    test "analyze_all enqueues MixAnalyzeWorker with free_djs" do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
      assert {:ok, _} = Mixes.analyze_all(mix)

      assert_enqueued(
        worker: MixAnalyzeWorker,
        args: %{mix_id: mix.id, free_djs: true}
      )
    end

    test "an old queue with overlapping jobs reuses work that can fulfill the full request" do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/set.mp3")
      {:ok, running} = MixAnalyzeWorker.enqueue(mix)
      running |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
      {:ok, queued} = %{mix_id: mix.id} |> MixAnalyzeWorker.new(unique: false) |> Oban.insert()

      assert {:ok, %{id: promoted_id}} = Mixes.analyze_all(mix)
      assert promoted_id == queued.id
      assert Repo.get!(Oban.Job, queued.id).args["free_djs"]
      refute Repo.get!(Oban.Job, running.id).args["free_djs"]

      queued |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
      {:ok, basic} = %{mix_id: mix.id} |> MixAnalyzeWorker.new(unique: false) |> Oban.insert()
      assert {:ok, %{id: ^promoted_id}} = Mixes.analyze_all(mix)
      refute Repo.get!(Oban.Job, basic.id).args["free_djs"]
    end

    test "a rejected mix status rolls back both new and promoted work" do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/set.mp3")
      mix |> Ecto.Changeset.change(source: "") |> Repo.update!()

      assert {:error, %Ecto.Changeset{}} = Mixes.analyze_all(mix)
      refute_enqueued(worker: MixAnalyzeWorker)

      {:ok, basic} = MixAnalyzeWorker.enqueue(mix)
      assert {:error, %Ecto.Changeset{}} = Mixes.analyze_all(mix)
      refute Repo.get!(Oban.Job, basic.id).args["free_djs"]
      assert Mixes.get_mix(mix.id).status == :ready
    end

    test "analyze_all without audio -> :no_audio" do
      mix =
        insert(:mix, status: :ready, audio_path: nil, audio_deleted_at: ~U[2026-06-29 00:00:00Z])

      assert Mixes.analyze_all(mix) == {:error, :no_audio}
    end
  end

  describe "recognize_unnamed/2" do
    # AudD is configured by default in tests (config/test.exs); don't mutate that global
    # here — this module is async and would race the gate tests in other modules.
    test "default enqueues a batch recognize (skips already-tried)" do
      mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")
      assert {:ok, _} = Mixes.recognize_unnamed(mix)
      assert_enqueued(worker: Beatgrid.Workers.MixRecognizeWorker, args: %{mix_id: mix.id})

      refute_enqueued(
        worker: Beatgrid.Workers.MixRecognizeWorker,
        args: %{mix_id: mix.id, retry_all: true}
      )
    end

    test "retry_all enqueues with the retry_all flag" do
      mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")
      assert {:ok, _} = Mixes.recognize_unnamed(mix, true)

      assert_enqueued(
        worker: Beatgrid.Workers.MixRecognizeWorker,
        args: %{mix_id: mix.id, retry_all: true}
      )
    end
  end

  describe "redownload_audio/1" do
    test "marks the mix downloading and enqueues a restore-only download" do
      mix =
        insert(:mix,
          status: :ready,
          audio_path: nil,
          audio_deleted_at: ~U[2026-06-30 00:00:00Z]
        )

      assert {:ok, updated} = Mixes.redownload_audio(mix)
      assert updated.status == :downloading

      assert_enqueued(
        worker: Beatgrid.Workers.MixDownloadWorker,
        args: %{mix_id: mix.id, restore_only: true}
      )
    end

    test "a set whose first download never finished gets the whole import" do
      mix = insert(:mix, status: :failed, audio_path: nil, audio_deleted_at: nil)

      assert {:ok, %{status: :downloading}} = Mixes.redownload_audio(mix)
      assert [job] = all_enqueued(worker: MixDownloadWorker)
      assert job.args == %{"mix_id" => mix.id}
    end
  end

  describe "analyze_download/2" do
    test "an old download retried later brings the audio and keeps the segments" do
      mix = insert(:mix, status: :ready, audio_deleted_at: ~U[2026-06-30 00:00:00Z])
      segment = insert(:mix_segment, mix: mix, title: "Lamento Sertanejo", name_source: :manual)

      assert {:ok, saved} = Mixes.analyze_download(mix, %{audio_path: "/tmp/_Mixes/again.mp3"})
      assert %{status: :ready, audio_path: "/tmp/_Mixes/again.mp3", audio_deleted_at: nil} = saved
      refute_enqueued(worker: MixAnalyzeWorker)
      assert [%{id: id}] = Mixes.get_with_segments(mix.id).segments
      assert id == segment.id
    end
  end

  describe "a status that describes work" do
    test "is shown only while a job is doing that work" do
      states = [
        {:downloading, &MixDownloadWorker.enqueue/1, [], :failed},
        {:downloading, &MixDownloadWorker.enqueue/1, ["Xote"], :ready},
        {:analyzing, &MixAnalyzeWorker.enqueue/1, [], :failed},
        {:analyzing, &MixAnalyzeWorker.enqueue/1, ["Xote"], :ready}
      ]

      for {status, enqueue, titles, idle} <- states do
        mix = insert(:mix, status: status)
        for title <- titles, do: insert(:mix_segment, mix: mix, title: title)
        {:ok, job} = enqueue.(mix)
        assert shown_status(mix) == [status, status]

        :ok = Jobs.cancel(job.id)
        assert shown_status(mix) == [idle, idle]
      end
    end

    defp shown_status(%{id: id}) do
      [Mixes.get_with_dj_parts(id), Enum.find(Mixes.list_mixes(), &(&1.id == id))]
      |> Enum.map(& &1.status)
    end
  end

  describe "rename_dj_part/2 and delete_dj_part/1" do
    test "rename_dj_part updates the name" do
      mix = insert(:mix)
      part = insert(:dj_part, mix: mix, dj_name: "DJ VHSFNTG", source: :image)
      assert {:ok, p} = Mixes.rename_dj_part(part.id, "DJ VHANNY")
      assert p.dj_name == "DJ VHANNY"
    end

    test "rename_dj_part blank -> nil (Sem DJ)" do
      mix = insert(:mix)
      part = insert(:dj_part, mix: mix, dj_name: "X", source: :image)
      assert {:ok, p} = Mixes.rename_dj_part(part.id, "   ")
      assert p.dj_name == nil
    end

    test "renaming rejects oversized names and stale or invalid ids are safe" do
      mix = insert(:mix)
      part = insert(:dj_part, mix: mix, source: :image, dj_name: "Keep")

      assert {:error, cs} = Mixes.rename_dj_part(part, String.duplicate("á", 256))
      assert %{dj_name: ["should be at most 255 character(s)"]} = errors_on(cs)
      assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert retained.id == part.id and retained.dj_name == "Keep"

      assert {:ok, _} = Mixes.delete_dj_part(part)
      assert {:error, :not_found} = Mixes.rename_dj_part(part, "Stale")
      assert {:error, :not_found} = Mixes.delete_dj_part(part)
      assert {:error, :not_found} = Mixes.rename_dj_part("invalid", "Other")
      assert {:error, :not_found} = Mixes.delete_dj_part("invalid")
    end

    test "delete_dj_part removes it" do
      mix = insert(:mix)
      part = insert(:dj_part, mix: mix, source: :image)
      assert {:ok, _} = Mixes.delete_dj_part(part.id)
      assert Mixes.get_with_dj_parts(mix.id).dj_parts == []
    end
  end

  describe "dj parts" do
    test "set_dj_parts_manual builds contiguous parts snapped to segment starts" do
      mix = insert(:mix, duration_ms: 600_000)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      insert(:mix_segment, mix: mix, position: 1, start_ms: 305_000)

      assert {:ok, 2} = Mixes.set_dj_parts_manual(mix, "0:00 A\n5:00 B")
      parts = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert Enum.map(parts, & &1.dj_name) == ["A", "B"]
      # 5:00 = 300_000 snaps to the nearest segment start (305_000)
      assert Enum.map(parts, & &1.start_ms) == [0, 305_000]
      assert Enum.map(parts, & &1.end_ms) == [305_000, 600_000]
      assert Enum.all?(parts, &(&1.source == :manual))
    end

    test "manual replacement rolls back all writes when a later name exceeds the persisted width" do
      mix = insert(:mix, duration_ms: 600_000)
      previous = insert(:dj_part, mix: mix, source: :image, dj_name: "Keep")
      name = String.duplicate("á", 256)

      assert {:error, changeset} = Mixes.set_dj_parts_manual(mix, "0:00 A\n5:00 #{name}")
      assert %{dj_name: ["should be at most 255 character(s)"]} = errors_on(changeset)
      assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert retained.id == previous.id and retained.dj_name == "Keep"
    end

    test "manual text without timestamps keeps the prior division" do
      mix = insert(:mix, duration_ms: 600_000)
      previous = insert(:dj_part, mix: mix, source: :image, dj_name: "Keep")

      assert {:error, %Beatgrid.Error{code: :invalid_dj_parts}} =
               Mixes.set_dj_parts_manual(mix, "texto sem horário")

      assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert retained.id == previous.id and retained.dj_name == "Keep"
    end

    test "invalid automatic boundaries fail before snapping and retain prior parts" do
      mix = insert(:mix, duration_ms: 600_000)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      previous = insert(:dj_part, mix: mix, source: :image)

      for start_ms <- [nil, "seconds", -1, 2_147_483_648] do
        assert {:error, %Error{code: :invalid_dj_parts}} =
                 Mixes.replace_dj_parts(mix, :audio, [%{start_ms: start_ms, dj_name: nil}])
      end

      assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert retained.id == previous.id
    end

    test "automatic image replacement rolls back a valid earlier part on a later invalid row" do
      mix = insert(:mix, duration_ms: 600_000)
      previous = insert(:dj_part, mix: mix, source: :audio, dj_name: "Keep")
      parts = [%{start_ms: 0, dj_name: "A"}, %{start_ms: 300_000, dj_name: %{}}]

      assert {:error, changeset} = Mixes.replace_dj_parts(mix, :image, parts)
      assert %{dj_name: ["is invalid"]} = errors_on(changeset)
      assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert retained.id == previous.id
    end

    test "invalid chapter names retain the division and chapter role without enqueuing analysis" do
      mix =
        insert(:mix,
          duration_ms: 600_000,
          chapters_role: :tracks,
          chapters: [
            %{"start_ms" => 0, "title" => "A"},
            %{"start_ms" => 300_000, "title" => String.duplicate("B", 256)}
          ]
        )

      previous = insert(:dj_part, mix: mix, source: :image)

      assert {:error, changeset} = Mixes.set_dj_parts_from_chapters(mix)
      assert %{dj_name: ["should be at most 255 character(s)"]} = errors_on(changeset)
      reloaded = Mixes.get_with_dj_parts(mix.id)
      assert reloaded.chapters_role == :tracks
      assert [retained] = reloaded.dj_parts
      assert retained.id == previous.id
      refute_enqueued(worker: MixAnalyzeWorker, args: %{mix_id: mix.id})
    end

    test "all automatic sources respect manual parts and do not change the chapter role" do
      mix =
        insert(:mix,
          duration_ms: 600_000,
          chapters_role: :tracks,
          chapters: [%{"start_ms" => 0, "title" => "B"}]
        )

      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      {:ok, _} = Mixes.set_dj_parts_manual(mix, "0:00 A")
      [previous] = Mixes.get_with_dj_parts(mix.id).dj_parts

      for source <- [:audio, :image] do
        assert Mixes.replace_dj_parts(mix, source, [%{start_ms: 0, dj_name: nil}]) ==
                 {:error, :manual_present}
      end

      assert Mixes.set_dj_parts_from_chapters(mix) == {:error, :manual_present}
      reloaded = Mixes.get_with_dj_parts(mix.id)
      assert [retained] = reloaded.dj_parts
      assert retained.id == previous.id and retained.source == :manual
      assert reloaded.chapters_role == :tracks
      refute_enqueued(worker: MixAnalyzeWorker, args: %{mix_id: mix.id})
    end

    test "automatic replacement holds the parent lock before checking manual parts and writing" do
      mix = insert(:mix, duration_ms: 600_000)
      insert(:dj_part, mix: mix, source: :image)
      test_pid = self()
      handler_id = {__MODULE__, test_pid}

      :ok =
        :telemetry.attach(
          handler_id,
          [:beatgrid, :repo, :query],
          fn _event, _measurements, meta, pid ->
            if self() == pid, do: send(pid, {:dj_query, meta.query})
          end,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:ok, 1} = Mixes.replace_dj_parts(mix, :audio, [%{start_ms: 0, dj_name: nil}])
      queries = drain_dj_queries([])

      lock = Enum.find_index(queries, &(&1 =~ ~s(FROM "mixes") and &1 =~ "FOR UPDATE"))
      guard = Enum.find_index(queries, &(&1 =~ "SELECT" and &1 =~ ~s("mix_dj_parts")))
      deletion = Enum.find_index(queries, &(&1 =~ ~s(DELETE FROM "mix_dj_parts")))
      insertion = Enum.find_index(queries, &(&1 =~ ~s(INSERT INTO "mix_dj_parts")))

      assert Enum.all?([lock, guard, deletion, insertion], &is_integer/1)
      assert lock < guard and guard < deletion and deletion < insertion
    end

    test "group_by_dj groups segments by containment, leftovers under nil" do
      mix = insert(:mix, duration_ms: 600_000)
      s_0 = insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      s_1 = insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)
      part = insert(:dj_part, mix: mix, start_ms: 0, end_ms: 250_000, dj_name: "A")

      assert [{p, [g_0]}, {nil, [g_1]}] = Mixes.group_by_dj([s_0, s_1], [part])
      assert p.dj_name == "A" and g_0.id == s_0.id and g_1.id == s_1.id
    end

    test "clear_dj_parts removes them" do
      mix = insert(:mix)
      insert(:dj_part, mix: mix)
      assert {1, nil} = Mixes.clear_dj_parts(mix)
      assert Mixes.get_with_dj_parts(mix.id).dj_parts == []
    end

    test "set_dj_parts_from_chapters creates :chapter parts, flips role to :djs, re-analyzes" do
      mix =
        insert(:mix,
          audio_path: "/tmp/_Mixes/chapters.mp3",
          duration_ms: 600_000,
          chapters: [
            %{"start_ms" => 0, "title" => "DJ A"},
            %{"start_ms" => 300_000, "title" => "DJ B"}
          ],
          chapters_role: :tracks
        )

      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)

      assert {:ok, 2} = Mixes.set_dj_parts_from_chapters(mix)
      reloaded = Mixes.get_with_dj_parts(mix.id)
      assert Enum.map(reloaded.dj_parts, & &1.dj_name) == ["DJ A", "DJ B"]
      assert Enum.all?(reloaded.dj_parts, &(&1.source == :chapter))
      assert reloaded.chapters_role == :djs
      assert_enqueued(worker: MixAnalyzeWorker, args: %{mix_id: mix.id})
    end

    test "chapters divide a set whose audio was deleted without asking for an analysis" do
      mix =
        insert(:mix,
          status: :ready,
          audio_deleted_at: ~U[2026-06-30 00:00:00Z],
          chapters: [%{"start_ms" => 0, "title" => "DJ A"}]
        )

      assert {:ok, 1} = Mixes.set_dj_parts_from_chapters(mix)
      refute_enqueued(worker: MixAnalyzeWorker)
      assert %{status: :ready, chapters_role: :djs} = Mixes.get_mix(mix.id)
    end

    test "set_dj_parts_from_chapters with no chapters -> error" do
      mix = insert(:mix, chapters: [])
      assert Mixes.set_dj_parts_from_chapters(mix) == {:error, :no_chapters}
    end

    test "snap-collision: a nil-name part and a named part at the same boundary keep the named one" do
      # The :audio/:image source can pass dj_name: nil for boundary markers. If another
      # part snaps to the same start_ms, Enum.dedup_by (pre-fix) keeps the first-sorted
      # entry — which may be the nil one. The fix uses group_by + Enum.find to keep the
      # named entry when available.
      mix = insert(:mix, duration_ms: 600_000)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)

      # Call replace_dj_parts directly with a nil-named part at 0 and a named part also
      # at 0 — simulating the :audio source producing a collision at the same segment.
      # After fix: the named entry "DJ A" must survive.
      parts = [%{start_ms: 0, dj_name: nil}, %{start_ms: 0, dj_name: "DJ A"}]
      assert {:ok, _} = Mixes.replace_dj_parts(mix, :audio, parts)
      persisted = Mixes.get_with_dj_parts(mix.id).dj_parts
      part_at_zero = Enum.find(persisted, &(&1.start_ms == 0))
      assert part_at_zero != nil
      assert part_at_zero.dj_name == "DJ A"
    end

    test "replace_dj_parts with coverage_until_ms emits a nil tail instead of stretching the last DJ" do
      mix = insert(:mix, duration_ms: 600_000)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)

      {:ok, _} =
        Mixes.replace_dj_parts(mix, :image, [%{start_ms: 0, dj_name: "DJ A"}],
          coverage_until_ms: 300_000
        )

      parts = Mixes.get_with_dj_parts(mix.id).dj_parts |> Enum.sort_by(& &1.start_ms)
      named = Enum.filter(parts, & &1.dj_name)
      assert List.last(named).dj_name == "DJ A"
      assert List.last(named).end_ms == 300_000

      assert Enum.any?(
               parts,
               &(&1.dj_name == nil and &1.start_ms == 300_000 and &1.end_ms == 600_000)
             )
    end

    test "replace_dj_parts without coverage stretches the last DJ to full duration (unchanged)" do
      mix = insert(:mix, duration_ms: 600_000)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

      {:ok, _} = Mixes.replace_dj_parts(mix, :image, [%{start_ms: 0, dj_name: "DJ A"}])
      [part] = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert part.dj_name == "DJ A" and part.end_ms == 600_000
    end

    test "coverage tail survives even when no segment exists after the last DJ" do
      mix = insert(:mix, duration_ms: 600_000)
      # only ONE segment, at 0 — the coverage boundary would snap BACKWARD onto DJ A's
      # start under naive nearest-snap and be dropped by the dedup; it must not be.
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

      {:ok, _} =
        Mixes.replace_dj_parts(mix, :image, [%{start_ms: 0, dj_name: "DJ A"}],
          coverage_until_ms: 120_000
        )

      parts = Mixes.get_with_dj_parts(mix.id).dj_parts |> Enum.sort_by(& &1.start_ms)
      named = Enum.filter(parts, & &1.dj_name)
      assert List.last(named).end_ms == 120_000

      assert Enum.any?(
               parts,
               &(&1.dj_name == nil and &1.start_ms == 120_000 and &1.end_ms == 600_000)
             )
    end

    test "overlapping parts that snap to the same segment collapse to distinct boundaries" do
      mix = insert(:mix, duration_ms: 600_000)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)

      # Both parts snap to the nearest segment start (0) and collapse into one;
      # the named entry survives. (The collapse is also logged at :info in dev/prod.)
      parts = [%{start_ms: 0, dj_name: "DJ A"}, %{start_ms: 1_000, dj_name: "DJ B"}]
      assert {:ok, 1} = Mixes.replace_dj_parts(mix, :image, parts)

      persisted = Mixes.get_with_dj_parts(mix.id).dj_parts
      assert Enum.map(persisted, & &1.start_ms) == [0]
      assert Enum.map(persisted, & &1.dj_name) == ["DJ A"]
    end
  end

  defp drain_dj_queries(acc) do
    receive do
      {:dj_query, query} -> drain_dj_queries([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
