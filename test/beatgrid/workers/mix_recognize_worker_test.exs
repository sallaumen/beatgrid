defmodule Beatgrid.Workers.MixRecognizeWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true
  import Beatgrid.Factory
  import Mox
  setup :verify_on_exit!
  setup :set_mox_global
  alias Beatgrid.Library.Normalize
  alias Beatgrid.Workers.MixRecognizeWorker

  setup do
    # Restore the PRIOR value (the test default is a configured token), not nil — leaving
    # nil here poisons Integrations.configured?(:audd) for every later async test.
    prev = Application.get_env(:beatgrid, Beatgrid.Recognition.Audd)
    Application.put_env(:beatgrid, Beatgrid.Recognition.Audd, api_token: "tok")
    on_exit(fn -> Application.put_env(:beatgrid, Beatgrid.Recognition.Audd, prev) end)
    :ok
  end

  test "fills unnamed segments (:fingerprint) + re-matches; skips named" do
    track =
      insert(:track,
        status: :present,
        tag_artist: "Falamansa",
        tag_title: "Xote",
        norm_artist: Normalize.normalize("Falamansa"),
        norm_title: Normalize.normalize("Xote")
      )

    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 10_000,
      artist: "Já",
      title: "Tem"
    )

    unnamed =
      insert(:mix_segment,
        mix: mix,
        position: 1,
        start_ms: 10_000,
        end_ms: 20_000,
        artist: nil,
        title: nil
      )

    expect(Beatgrid.Recognition.Mock, :identify, fn "/tmp/_Mixes/x.mp3", 10_000, 20_000 ->
      {:ok, %{artist: "Falamansa", title: "Xote"}}
    end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id})
    seg = Beatgrid.Repo.get(Beatgrid.Mixes.Segment, unnamed.id)
    assert seg.artist == "Falamansa" and seg.name_source == :fingerprint
    assert seg.matched_track_id == track.id
  end

  test "no token -> cancels without calling the recognizer" do
    Application.put_env(:beatgrid, Beatgrid.Recognition.Audd, api_token: nil)
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 10_000,
      artist: nil,
      title: nil
    )

    assert {:cancel, :no_credentials} = perform_job(MixRecognizeWorker, %{mix_id: mix.id})
  end

  test "segment_id job on an already-named segment is a no-op (never overwrites)" do
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    named =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        artist: "Keep",
        title: "Me"
      )

    # No Mock expectation: verify_on_exit! fails if identify/3 is called.
    assert :ok = perform_job(MixRecognizeWorker, %{segment_id: named.id})
    seg = Beatgrid.Repo.get(Beatgrid.Mixes.Segment, named.id)
    assert seg.artist == "Keep" and seg.title == "Me"
  end

  defp seg(id), do: Beatgrid.Repo.get(Beatgrid.Mixes.Segment, id)

  test "a no-match stamps audd_attempted_at and leaves the segment unnamed" do
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    s =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        artist: nil,
        title: nil
      )

    expect(Beatgrid.Recognition.Mock, :identify, fn _p, _s, _e -> {:ok, :no_match} end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id})
    reloaded = seg(s.id)
    # AudD didn't name it (no fingerprint), but we record that we tried
    assert reloaded.artist == nil and reloaded.name_source != :fingerprint
    assert reloaded.audd_attempted_at != nil
  end

  test "the batch skips segments AudD already tried (no-match) — no wasted API call" do
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    fresh =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        artist: nil,
        title: nil
      )

    insert(:mix_segment,
      mix: mix,
      position: 1,
      start_ms: 10_000,
      end_ms: 20_000,
      artist: nil,
      title: nil,
      audd_attempted_at: ~U[2026-06-30 00:00:00Z]
    )

    # exactly ONE identify call (for the fresh segment); the already-tried one is skipped
    expect(Beatgrid.Recognition.Mock, :identify, fn _p, 0, 10_000 -> {:ok, :no_match} end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id})
    assert seg(fresh.id).audd_attempted_at != nil
  end

  test "retry_all re-attempts segments already tried" do
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    tried =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        artist: nil,
        title: nil,
        audd_attempted_at: ~U[2026-06-30 00:00:00Z]
      )

    expect(Beatgrid.Recognition.Mock, :identify, fn _p, _s, _e ->
      {:ok, %{artist: "Found", title: "Now"}}
    end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id, retry_all: true})
    assert seg(tried.id).artist == "Found" and seg(tried.id).name_source == :fingerprint
  end

  test "a transient error (HTTP 429) is retried, then succeeds" do
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    s =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        artist: nil,
        title: nil
      )

    Beatgrid.Recognition.Mock
    |> expect(:identify, fn _p, _s, _e ->
      {:error, Beatgrid.Error.new(:audd_http, "AudD returned HTTP 429", %{status: 429})}
    end)
    |> expect(:identify, fn _p, _s, _e -> {:ok, %{artist: "A", title: "B"}} end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id})
    assert seg(s.id).artist == "A"
  end

  test "a permanent error is not retried, not stamped (so it can be tried later)" do
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    s =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 10_000,
        artist: nil,
        title: nil
      )

    # exactly ONE call — a non-transient error must not retry
    expect(Beatgrid.Recognition.Mock, :identify, fn _p, _s, _e ->
      {:error, Beatgrid.Error.new(:ffmpeg_exit, "ffmpeg failed cutting the snippet", %{exit: 1})}
    end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id})
    reloaded = seg(s.id)
    assert reloaded.artist == nil
    assert reloaded.audd_attempted_at == nil
  end

  describe "paying twice for one segment" do
    setup do
      mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")
      attrs = [mix: mix, artist: nil, title: nil]
      first = insert(:mix_segment, attrs ++ [position: 0, start_ms: 0, end_ms: 10_000])
      second = insert(:mix_segment, attrs ++ [position: 1, start_ms: 10_000, end_ms: 20_000])
      %{mix: mix, first: first, second: second}
    end

    test "the batch skips a segment another job stamped after it started", ctx do
      # While the batch pays for the first segment, a single-segment job settles the second.
      expect(Beatgrid.Recognition.Mock, :identify, fn _p, 0, 10_000 ->
        {:ok, _} =
          Beatgrid.Mixes.update_segment(ctx.second, %{audd_attempted_at: ~U[2026-06-30 00:00:00Z]})

        {:ok, :no_match}
      end)

      assert :ok = perform_job(MixRecognizeWorker, %{mix_id: ctx.mix.id})
      assert seg(ctx.second.id).audd_attempted_at == ~U[2026-06-30 00:00:00Z]
    end

    test "retry_all also skips a segment attempted after it started", ctx do
      expect(Beatgrid.Recognition.Mock, :identify, fn _p, 0, 10_000 ->
        {:ok, _} =
          Beatgrid.Mixes.update_segment(ctx.second, %{audd_attempted_at: ~U[2026-06-30 00:00:00Z]})

        {:ok, :no_match}
      end)

      assert :ok = perform_job(MixRecognizeWorker, %{mix_id: ctx.mix.id, retry_all: true})
    end

    test "the batch skips a segment a reanalysis deleted after it started", ctx do
      expect(Beatgrid.Recognition.Mock, :identify, fn _p, 0, 10_000 ->
        Beatgrid.Repo.delete!(ctx.second)
        {:ok, :no_match}
      end)

      assert :ok = perform_job(MixRecognizeWorker, %{mix_id: ctx.mix.id})
    end

    for first <- [:batch, :single] do
      @first first
      test "overlapping #{first}-first jobs pay once for a window and still process the rest",
           ctx do
        assert {:ok, single} = MixRecognizeWorker.enqueue(ctx.first)
        assert {:ok, batch} = MixRecognizeWorker.enqueue(ctx.mix)
        {first, second} = if @first == :batch, do: {batch, single}, else: {single, batch}
        owner = self()

        expect(Beatgrid.Recognition.Mock, :identify, 2, fn _, start_ms, _ ->
          send(owner, {:calling_audd, start_ms, self()})

          if start_ms == 0 do
            receive do
              :complete_attempt -> :ok
            after
              5_000 -> flunk("recognition never resumed")
            end
          end

          {:ok, :no_match}
        end)

        running =
          Task.async(fn -> perform_job(MixRecognizeWorker, first.args, meta: first.meta) end)

        assert_receive {:calling_audd, 0, recognizer}, 2_000

        overlapping =
          Task.async(fn ->
            send(owner, :starting_second_job)
            perform_job(MixRecognizeWorker, second.args, meta: second.meta)
          end)

        assert_receive :starting_second_job

        try do
          refute_receive {:calling_audd, _, _}, 150
        after
          send(recognizer, :complete_attempt)
        end

        assert :ok = Task.await(running)
        assert :ok = Task.await(overlapping)
        assert_received {:calling_audd, 10_000, _}
        assert seg(ctx.first.id).audd_attempted_at
        assert seg(ctx.second.id).audd_attempted_at
      end

      test "queued #{first}-first requests keep all requested work and share an attempt", ctx do
        {first, second} =
          if @first == :batch, do: {ctx.mix, ctx.first}, else: {ctx.first, ctx.mix}

        assert {:ok, %{conflict?: false} = first_job} = MixRecognizeWorker.enqueue(first)
        assert {:ok, %{conflict?: false} = second_job} = MixRecognizeWorker.enqueue(second)

        expect(Beatgrid.Recognition.Mock, :identify, 2, fn _, _, _ -> {:ok, :no_match} end)
        assert :ok = perform_job(MixRecognizeWorker, first_job.args, meta: first_job.meta)
        assert :ok = perform_job(MixRecognizeWorker, second_job.args, meta: second_job.meta)
        assert seg(ctx.first.id).audd_attempted_at
        assert seg(ctx.second.id).audd_attempted_at
      end
    end

    test "a new single retry advances the attempt even when the last no-match just finished",
         ctx do
      previous = DateTime.utc_now(:second)
      {:ok, seg} = Beatgrid.Mixes.update_segment(ctx.first, %{audd_attempted_at: previous})
      assert {:ok, job} = MixRecognizeWorker.enqueue(seg)
      expect(Beatgrid.Recognition.Mock, :identify, fn _, 0, 10_000 -> {:ok, :no_match} end)
      assert :ok = perform_job(MixRecognizeWorker, job.args, meta: job.meta)
      assert DateTime.after?(seg(seg.id).audd_attempted_at, previous)
    end

    for failure <- [:raise, :kill] do
      @failure failure
      @tag :capture_log
      test "a worker that exits by #{failure} releases the provider for a new explicit request",
           ctx do
        owner = self()

        expect(Beatgrid.Recognition.Mock, :identify, fn _, _, _ ->
          refute Beatgrid.Repo.checked_out?()
          send(owner, {:at_provider, self()})

          receive do
            :fail -> raise "mock provider exception"
          end
        end)

        {pid, monitor} =
          spawn_monitor(fn ->
            MixRecognizeWorker.perform(%Oban.Job{
              args: %{"segment_id" => ctx.first.id},
              meta: %{}
            })
          end)

        assert_receive {:at_provider, ^pid}, 2_000
        if @failure == :kill, do: Process.exit(pid, :kill), else: send(pid, :fail)
        assert_receive {:DOWN, ^monitor, :process, ^pid, reason}, 2_000
        refute reason == :normal

        assert {:ok, retry} = MixRecognizeWorker.enqueue(ctx.first)

        expect(Beatgrid.Recognition.Mock, :identify, fn _, _, _ ->
          refute Beatgrid.Repo.checked_out?()
          {:ok, :no_match}
        end)

        assert :ok = perform_job(MixRecognizeWorker, retry.args, meta: retry.meta)
        assert seg(ctx.first.id).audd_attempted_at
      end
    end

    test "duplicate requests for the same segment or batch coalesce at enqueue", ctx do
      for target <- [ctx.first, ctx.mix] do
        assert {:ok, %{conflict?: false}} = MixRecognizeWorker.enqueue(target)
        assert {:ok, %{conflict?: true}} = MixRecognizeWorker.enqueue(target)
      end
    end

    test "an explicit retry includes earlier no-matches but skips work settled since the click",
         ctx do
      {:ok, _} =
        Beatgrid.Mixes.update_segment(ctx.second, %{audd_attempted_at: ~U[2026-01-01 00:00:00Z]})

      assert {:ok, retry} = MixRecognizeWorker.enqueue(ctx.mix, retry_all: true)
      assert {:ok, single} = MixRecognizeWorker.enqueue(ctx.first)
      expect(Beatgrid.Recognition.Mock, :identify, fn _, 0, 10_000 -> {:ok, :no_match} end)
      expect(Beatgrid.Recognition.Mock, :identify, fn _, 10_000, 20_000 -> {:ok, :no_match} end)
      assert :ok = perform_job(MixRecognizeWorker, single.args, meta: single.meta)
      assert :ok = perform_job(MixRecognizeWorker, retry.args, meta: retry.meta)
      assert seg(ctx.second.id).audd_attempted_at != ~U[2026-01-01 00:00:00Z]
    end
  end

  describe "a response arriving after reanalysis or editing" do
    setup do
      mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

      segment =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 0,
          end_ms: 10_000,
          artist: nil,
          title: nil
        )

      %{mix: mix, segment: segment}
    end

    test "stores a paid fingerprint on the same window after segment IDs are replaced", ctx do
      expect(Beatgrid.Recognition.Mock, :identify, fn _, 0, 10_000 ->
        assert {:ok, 1} =
                 Beatgrid.Mixes.replace_segments(ctx.mix, [
                   %{position: 0, start_ms: 0, end_ms: 10_000}
                 ])

        {:ok, %{artist: "Marinês", title: "Xote"}}
      end)

      assert :ok = perform_job(MixRecognizeWorker, %{mix_id: ctx.mix.id})
      [saved] = Beatgrid.Mixes.get_with_segments(ctx.mix.id).segments
      refute saved.id == ctx.segment.id

      assert %{
               artist: "Marinês",
               title: "Xote",
               name_source: :fingerprint,
               audd_attempted_at: %DateTime{}
             } = saved
    end

    test "leaves a moved boundary unattempted when the old window disappears", ctx do
      expect(Beatgrid.Recognition.Mock, :identify, fn _, 0, 10_000 ->
        assert {:ok, 1} =
                 Beatgrid.Mixes.replace_segments(ctx.mix, [
                   %{position: 0, start_ms: 1, end_ms: 10_000}
                 ])

        {:ok, :no_match}
      end)

      assert :ok = perform_job(MixRecognizeWorker, %{segment_id: ctx.segment.id})
      [saved] = Beatgrid.Mixes.get_with_segments(ctx.mix.id).segments
      assert saved.audd_attempted_at == nil
      assert saved.name_source != :fingerprint
    end

    test "keeps the DJ's name saved while AudD was responding", ctx do
      expect(Beatgrid.Recognition.Mock, :identify, fn _, 0, 10_000 ->
        assert {:ok, _} =
                 Beatgrid.Mixes.identify_segment_manually(
                   ctx.segment,
                   "Outro artista",
                   "Gravação ao vivo"
                 )

        {:ok, %{artist: "Marinês", title: "Xote"}}
      end)

      assert :ok = perform_job(MixRecognizeWorker, %{segment_id: ctx.segment.id})

      assert %{
               artist: "Outro artista",
               title: "Gravação ao vivo",
               name_source: :manual,
               audd_attempted_at: %DateTime{}
             } = seg(ctx.segment.id)
    end
  end

  test "broadcasts a final summary tally" do
    Beatgrid.Mixes.subscribe()
    mix = insert(:mix, audio_path: "/tmp/_Mixes/x.mp3")

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 10_000,
      artist: nil,
      title: nil
    )

    insert(:mix_segment,
      mix: mix,
      position: 1,
      start_ms: 10_000,
      end_ms: 20_000,
      artist: nil,
      title: nil
    )

    Beatgrid.Recognition.Mock
    |> expect(:identify, fn _p, 0, 10_000 -> {:ok, %{artist: "A", title: "B"}} end)
    |> expect(:identify, fn _p, 10_000, 20_000 -> {:ok, :no_match} end)

    assert :ok = perform_job(MixRecognizeWorker, %{mix_id: mix.id})

    assert_receive {:mix_progress,
                    %{stage: "recognize_done", matched: 1, no_match: 1, error: 0, total: 2}}
  end
end
