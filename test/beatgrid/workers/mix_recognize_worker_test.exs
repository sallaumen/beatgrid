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

    test "the single-segment job carries its mix, so a batch does not start beside it", ctx do
      assert {:ok, %Oban.Job{conflict?: false}} = MixRecognizeWorker.enqueue(ctx.first)

      assert_enqueued(
        worker: MixRecognizeWorker,
        args: %{mix_id: ctx.mix.id, segment_id: ctx.first.id}
      )

      assert {:ok, %Oban.Job{conflict?: true}} = MixRecognizeWorker.enqueue(ctx.mix)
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
