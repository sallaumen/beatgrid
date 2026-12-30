defmodule Beatgrid.SetsConnectionsTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Repo
  alias Beatgrid.Sets
  alias Beatgrid.Sets.RecSetQuery

  defp with_song(track), do: Repo.preload(track, :soundcharts_song)

  describe "suggest_transition/2" do
    # Every suggestion track carries out+intro markers so the choice is driven by
    # BPM/energy/key, not by the missing-marker fallback.
    defp mixable(bpm, attrs \\ []) do
      base = [
        status: :present,
        bpm_detected: bpm,
        duration_ms: 200_000,
        cue_points: [
          %{"ms" => 150_000, "type" => "outro", "source" => "auto"},
          %{"ms" => 4_000, "type" => "intro", "source" => "auto"}
        ]
      ]

      insert(:track, Keyword.merge(base, attrs)) |> with_song()
    end

    test "only an unmarked automatic opening can share the natural rest" do
      a = mixable(120.0)
      b = mixable(121.0, cue_points: [])
      {:ok, set} = Sets.create_filled("Sem corte", [a, b])
      hint = Sets.entry_after(set.id, a.id)
      assert %{"pair_rest" => true, "to_ms" => 0} = hint.transition

      assert hint.transition["blend_tail"]
      vocal = %{a | raw_tags: %{"lyrics" => "[03:16.00]Final inventado"}}
      refute Sets.retime_hint(hint, vocal, b).transition["blend_tail"]
      refute Sets.retime_hint(hint, %{a | sacred_ending: true}, b).transition["blend_tail"]

      for ms <- [0, 750] do
        marked = %{b | cue_points: [%{"type" => "intro", "source" => "manual", "ms" => ms}]}
        updated = Sets.retime_hint(hint, a, marked).transition
        assert updated["to_ms"] == ms
        refute updated["pair_rest"]
        refute updated["blend_tail"]
      end

      refute Sets.retime_hint(hint, %{a | sacred_ending: true}, b).transition["pair_rest"]
    end

    test "an existing automatic suggestion preserves a long outro and explains the earlier mix" do
      a = mixable(120.0)
      b = mixable(121.0)
      {:ok, set} = Sets.create_filled("Final inteiro", [a, b])
      hint = Sets.entry_after(set.id, a.id).transition

      assert %{
               "type" => "cut",
               "finish_at_end" => true,
               "from_ms" => 200_000,
               "ending_gap_ms" => 500,
               "alternative_type" => "crossfade"
             } = hint

      assert hint["timing_reason"] =~ "50 s"
      assert hint["timing_reason"] =~ "fim"
      assert Sets.pair_timing(a, List.last(Sets.entries(set))).source == :record_end

      half = %{a | cue_points: [%{"ms" => 149_500, "type" => "outro", "source" => "auto"}]}
      between = Sets.retime_hint(Sets.entry_after(set.id, a.id), half, b).transition
      assert between["timing_reason"] =~ "a 50,5 s do fim"

      late = %{a | cue_points: [%{"ms" => 194_000, "type" => "outro", "source" => "auto"}]}
      unverified = Sets.retime_hint(Sets.entry_after(set.id, a.id), late, b).transition
      assert unverified["finish_at_end"]
      assert unverified["timing_reason"] =~ "queda de volume"

      late = %{late | cue_points: [Map.put(hd(late.cue_points), "drop_db", 7.1)]}
      vocal = %{late | raw_tags: %{"lyrics" => "[03:15.00]Última frase inventada"}}
      protected = Sets.retime_hint(Sets.entry_after(set.id, a.id), vocal, b).transition
      assert protected["finish_at_end"]
      assert protected["timing_reason"] =~ "frase"

      assert %{"type" => "crossfade", "from_ms" => 194_000} =
               Sets.retime_hint(Sets.entry_after(set.id, a.id), late, b).transition

      {:ok, _} = Sets.connect(set, b, %{"type" => "echo"})
      assert %{"type" => "echo", "from_ms" => 150_000} = Sets.entry_after(set.id, a.id).transition
    end

    test "cut when a marker is missing" do
      a = mixable(128.0)
      c = insert(:track, status: :present, bpm_detected: 130.0, cue_points: []) |> with_song()
      assert Sets.suggest_transition(a, c)["type"] == "cut"
      assert Sets.suggest_transition(a, c)["reason"] =~ "Sem marcadores"
    end

    test "close BPM with unknown keys → crossfade; a suggestion is a decision, not a timing" do
      a = mixable(128.0)
      b = mixable(130.0)
      t = Sets.suggest_transition(a, b)
      assert t["type"] == "crossfade"
      assert t["reason"] =~ "casado"
      refute Map.has_key?(t, "from_ms")
      refute Map.has_key?(t, "to_ms")
    end

    test "a big BPM jump UP → brake (rare, dramatic); a big drop → afunda" do
      slow = mixable(100.0)
      fast = mixable(150.0)
      assert Sets.suggest_transition(slow, fast)["type"] == "brake"
      assert Sets.suggest_transition(fast, slow)["type"] == "lowpass"
    end

    test "a moderate BPM gap → echo (the tail masks the tempo change)" do
      a = mixable(120.0)
      b = mixable(133.0)
      assert Sets.suggest_transition(a, b)["type"] == "echo"
    end

    test "close BPM but an energy jump up → filter; energy drop → fade" do
      hot = insert(:soundcharts_song, energy: 0.85)
      cool = insert(:soundcharts_song, energy: 0.35)
      a = mixable(128.0, soundcharts_song_id: cool.id) |> with_song()
      b = mixable(130.0, soundcharts_song_id: hot.id) |> with_song()
      assert Sets.suggest_transition(a, b)["type"] == "filter"
      assert Sets.suggest_transition(b, a)["type"] == "fade"
    end

    test "close BPM with clashing keys → bass swap (sidesteps the harmonic clash)" do
      clash_a = insert(:soundcharts_song, camelot: "8A", energy: 0.5)
      clash_b = insert(:soundcharts_song, camelot: "3B", energy: 0.5)
      a = mixable(128.0, soundcharts_song_id: clash_a.id) |> with_song()
      b = mixable(130.0, soundcharts_song_id: clash_b.id) |> with_song()
      assert Sets.suggest_transition(a, b)["type"] == "bass_swap"
    end

    test "a third record can ring to its actual end while the two internal links keep flowing" do
      {:ok, set} = Sets.create("Trio")

      late = [
        %{"ms" => 194_000, "type" => "outro", "source" => "auto", "drop_db" => 8.0},
        %{"ms" => 600, "type" => "intro", "source" => "auto"}
      ]

      opening = mixable(120.0, cue_points: late)
      middle = mixable(122.0, cue_points: late)
      closing = mixable(121.0, sacred_ending: true)
      next = mixable(123.0)
      for t <- [opening, middle, closing, next], do: Sets.append(set, t)
      {:ok, 3} = Sets.connect_all(set)

      assert Sets.entry_after(set.id, opening.id).transition["type"] == "crossfade"
      assert Sets.entry_after(set.id, middle.id).transition["type"] == "crossfade"

      {:ok, _} = Sets.set_breather(set, next, false)

      assert %{"type" => "cut", "finish_at_end" => true, "from_ms" => 200_000} =
               Sets.entry_after(set.id, closing.id).transition

      assert Sets.pair_timing(closing, List.last(Sets.entries(set))).source == :record_end

      {:ok, _} = Sets.set_breather(set, next, true)
      hint = Sets.entry_after(set.id, closing.id).transition
      assert hint["breather"] == true
      refute hint["finish_at_end"]
      {:ok, _} = Sets.set_breather(set, next, false)
      {:ok, _} = Sets.learn_fire_point(set.id, next.id, closing.id, 155_000)
      {:ok, _} = Sets.connect_all(set)
      learned = Sets.entry_after(set.id, closing.id).transition
      assert learned["from_ms"] == 155_000
      refute learned["finish_at_end"]
    end

    test "removing a temporary exit restores the natural trio ending on the armed decks" do
      closing = mixable(120.0, tags: ["Encerramento"])
      incoming = mixable(120.0)

      {:ok, set} =
        Sets.create_filled("Encerramento", [mixable(120.0), mixable(120.0), closing, incoming])

      {:ok, _} = Sets.set_breather(set, incoming, false)
      armed = Sets.entry_after(set.id, closing.id)
      assert armed.transition["finish_at_end"]

      {:ok, edited} = Tracks.add_marker(closing, 155_000)
      {:ok, edited} = Tracks.set_marker_type(edited, 155_000, "outro")
      overridden = Sets.retime_hint(armed, edited, incoming)
      assert %{"type" => "crossfade", "from_ms" => 155_000} = overridden.transition

      {:ok, restored} = Tracks.remove_marker(edited, 155_000)
      refreshed = Sets.retime_hint(overridden, restored, incoming)

      assert %{"type" => "cut", "finish_at_end" => true, "from_ms" => 200_000} =
               refreshed.transition

      assert refreshed.transition == Sets.entry_after(set.id, closing.id).transition
    end

    test "a marked chorus can open the next group, and loses that invitation on reorder" do
      {:ok, set} = Sets.create("Virada")
      a = mixable(120.0)
      b = mixable(121.0)

      c =
        mixable(120.0,
          cue_points: [
            %{"ms" => 194_000, "type" => "outro", "source" => "auto", "drop_db" => 8.0},
            %{"ms" => 4_000, "type" => "intro", "source" => "auto"}
          ]
        )

      d =
        mixable(139.0,
          cue_points: [
            %{"type" => "intro", "source" => "auto", "ms" => 600},
            %{"type" => "cue", "role" => "chorus", "source" => "manual", "ms" => 18_000}
          ]
        )

      for t <- [a, b, c, d], do: Sets.append(set, t)
      {:ok, _} = Sets.connect_all(set)
      {:ok, _} = Sets.set_breather(set, d, false)

      assert %{"type" => "cut", "to_ms" => 18_000, "reason" => reason} =
               Sets.entry_after(set.id, c.id).transition

      assert reason =~ "refrão marcado pelo DJ"

      :ok = Sets.remove(set, a)

      lost = Sets.entry_after(set.id, c.id).transition
      assert lost["to_ms"] == 600
      refute lost["reason"] =~ "refrão"

      assert {:error, %{code: :stale_transition}} = Sets.connect_suggested_pair(set, b.id, d.id)

      assert {:error, %{code: :stale_transition}} =
               Sets.play_sequential_pair(set, c.id, "missing")
    end

    test "an unmeasured exit lets the outgoing record finish, then opens the next group on its chorus" do
      {:ok, set} = Sets.create("Virada sem queda")
      [a, b, c] = for bpm <- [120.0, 121.0, 120.0], do: mixable(bpm)

      d =
        mixable(139.0,
          cue_points: [
            %{"type" => "intro", "source" => "auto", "ms" => 600},
            %{"type" => "cue", "role" => "chorus", "source" => "manual", "ms" => 18_000}
          ]
        )

      for t <- [a, b, c, d], do: Sets.append(set, t)
      {:ok, _} = Sets.connect_all(set)
      {:ok, _} = Sets.set_breather(set, d, false)

      assert %{"type" => "cut", "finish_at_end" => true, "from_ms" => 200_000, "to_ms" => 18_000} =
               Sets.entry_after(set.id, c.id).transition
    end

    test "a bulk suggestion keeps hand-picked effects and a DJ's explicit sequential ending" do
      {:ok, set} = Sets.create("Mão do DJ")
      [a, b, c, d] = tracks = for _ <- 1..4, do: mixable(120.0)
      for t <- tracks, do: Sets.append(set, t)
      # Older authored decisions have no "reason" key at all.
      {:ok, row} = RecSetQuery.fetch_row(set.id, b.id)
      row |> change(transition: %{"enabled" => true, "type" => "scratch_cut"}) |> Repo.update!()
      {:ok, _} = Sets.connect(set, d, %{"type" => "cut", "enabled" => false})
      {:ok, _} = Sets.connect_all(set)
      assert Sets.entry_after(set.id, a.id).transition["type"] == "scratch_cut"
      assert is_nil(Sets.entry_after(set.id, c.id).transition)
      assert {:ok, _} = Sets.connect_suggested_pair(set, c.id, d.id)
      assert Sets.entry_after(set.id, c.id).transition["enabled"] == true
    end

    test "the transition vocabulary includes the console classics + scratch drops, in UI order" do
      assert Sets.transition_types() ==
               ~w(cut fade crossfade echo filter bass_swap brake lowpass scratch_cut spinback chirp transform scribble)
    end
  end

  test "connect/disconnect set and clear an entry's transition; entries expose it" do
    {:ok, set} = Sets.create("S")
    a = insert(:track, status: :present)
    b = insert(:track, status: :present)
    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)

    {:ok, _} = Sets.connect(set, b, %{"type" => "fade", "from_ms" => 90_000, "to_ms" => 3_000})
    entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
    assert entry_b.transition["type"] == "fade"
    assert entry_b.transition["enabled"] == true
    # Timing never persists — the console derives it from the CURRENT markers.
    refute Map.has_key?(entry_b.transition, "from_ms")
    refute Map.has_key?(entry_b.transition, "to_ms")

    {:ok, _} = Sets.disconnect(set, b)
    assert Enum.find(Sets.entries(set), &(&1.track.id == b.id)).transition == nil
  end

  test "connect_all connects every consecutive pair (not the first entry)" do
    {:ok, set} = Sets.create("S")
    tracks = for _ <- 1..3, do: insert(:track, status: :present, bpm_detected: 128.0)
    for t <- tracks, do: Sets.append(set, t)

    assert {:ok, 2} = Sets.connect_all(set)

    [first, second, third] = Sets.entries(set)
    assert first.transition == nil
    assert second.transition["enabled"] == true
    assert third.transition["enabled"] == true
  end

  test "an invalid transition type degrades to the safest behavior: cut" do
    {:ok, set} = Sets.create("S")
    a = insert(:track, status: :present)
    b = insert(:track, status: :present)
    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)

    {:ok, _} = Sets.connect(set, b, %{"type" => "bogus"})
    assert Enum.find(Sets.entries(set), &(&1.track.id == b.id)).transition["type"] == "cut"
  end

  describe "entry_after/2 (the console hint)" do
    test "returns the next entry with clamped transition and playback facts" do
      {:ok, set} = Sets.create("S")

      a =
        insert(:track,
          status: :present,
          bpm_detected: 100.0,
          duration_ms: 200_000,
          cue_points: [%{"ms" => 30_000, "type" => "outro", "source" => "auto"}]
        )

      b =
        insert(:track,
          status: :present,
          bpm_detected: 130.0,
          duration_ms: 180_000,
          cue_points: [%{"ms" => 4_000, "type" => "intro", "source" => "auto"}]
        )

      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect_all(set)

      hint = Sets.entry_after(set.id, a.id)

      assert hint.track.id == b.id
      assert hint.position == 2
      assert hint.bpm == 130.0
      assert hint.outgoing_bpm == 100.0
      assert hint.duration_ms == 180_000
      assert [%{"type" => "intro"}] = hint.markers

      # The 30 s marker on a 200 s record cannot support the proposed tempo jump.
      assert %{"type" => "cut", "alternative_type" => "brake", "from_ms" => 200_000} =
               hint.transition
    end

    test "no outro marker on the outgoing track → end window, clear of the tail" do
      {:ok, set} = Sets.create("S")
      a = insert(:track, status: :present, duration_ms: 200_000)
      b = insert(:track, status: :present)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})

      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 192_000
    end

    test "an exit the DJ marked before the last third is where the record leaves" do
      a = record(cue_points: [%{"ms" => 120_000, "type" => "outro", "source" => "manual"}])
      {:ok, set} = Sets.create_filled("Saída marcada", [a, record([])])

      hint = Sets.entry_after(set.id, a.id).transition
      assert %{"type" => "cut", "from_ms" => 120_000} = hint
      assert hint["timing_reason"] =~ "O DJ marcou esta saída"
    end

    test "a mark in the front half cannot chop the ending: the record plays out" do
      a = record(cue_points: [%{"ms" => 60_000, "type" => "outro", "source" => "manual"}])
      {:ok, set} = Sets.create_filled("Marca cedo", [a, record([])])

      assert %{"finish_at_end" => true, "from_ms" => 200_000} =
               Sets.entry_after(set.id, a.id).transition
    end

    defp record(attrs),
      do: insert(:track, [status: :present, duration_ms: 200_000, bpm_detected: 120.0] ++ attrs)

    test "timing is derived from CURRENT markers, never from the persisted row" do
      {:ok, set} = Sets.create("S")

      a =
        insert(:track,
          status: :present,
          duration_ms: 200_000,
          cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
        )

      b =
        insert(:track,
          status: :present,
          cue_points: [%{"ms" => 4_000, "type" => "intro", "source" => "auto"}]
        )

      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})
      legacy_row_with_stale_timing(set, b, 60_000, 52_000)

      hint = Sets.entry_after(set.id, a.id)

      assert hint.transition["from_ms"] == 180_000
      assert hint.transition["to_ms"] == 4_000
    end

    test "saved vocal cuts follow the current opening in both the editor and the booth" do
      phrase = %{"type" => "vocal", "source" => "manual", "label" => "Vem comigo"}
      outro = %{"type" => "outro", "source" => "auto", "ms" => 162_000}
      onset = %{"type" => "intro", "source" => "auto", "ms" => 750}
      manual = %{"type" => "intro", "ms" => 23_200}
      vocal = Map.put(phrase, "ms", 12_000)

      a =
        insert(:track, duration_ms: 180_000, cue_points: [outro, Map.put(phrase, "ms", 168_000)])

      b = insert(:track, duration_ms: 180_000, cue_points: [onset, vocal])
      {:ok, set} = Sets.create_filled("Corte salvo", [a, b])
      legacy_row_with_stale_timing(set, b, 60_000, 52_000)

      for {markers, base_ms, from_ms, to_ms} <- [
            {[onset, vocal], 750, 168_000, 12_000},
            {[onset, vocal, manual], 23_200, 180_000, 23_200},
            {[onset, vocal, %{manual | "ms" => 12_000}], 12_000, 168_000, 12_000},
            {[%{onset | "ms" => 10_000}], 10_000, 180_000, 10_000},
            {[%{onset | "ms" => 10_001}], 0, 180_000, 0},
            {[], 0, 180_000, 0}
          ] do
        Repo.update!(Ecto.Changeset.change(Repo.reload!(b), cue_points: markers))
        [_, entry] = Sets.entries(set)
        hint = Sets.entry_after(set.id, a.id).transition

        assert Sets.derived_timing(a, entry.track) == %{from_ms: 162_000, to_ms: base_ms}
        assert %{from_ms: ^from_ms, to_ms: ^to_ms} = Sets.pair_timing(a, entry)
        assert %{"from_ms" => ^from_ms, "to_ms" => ^to_ms} = hint
        assert hint["vocal_unavailable"] == true == (from_ms == 180_000)
        assert %{"from_ms" => 60_000, "to_ms" => 52_000} = entry.transition
      end
    end

    test "an outro hugging the tail keeps a minimum runway before the end" do
      {:ok, set} = Sets.create("S")

      a =
        insert(:track,
          status: :present,
          duration_ms: 200_000,
          cue_points: [%{"ms" => 199_000, "type" => "outro", "source" => "auto"}]
        )

      b = insert(:track, status: :present)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect(set, b, %{"type" => "cut"})

      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 197_000
    end

    test "a short intro is skipped; a LONG quiet head is real music and plays from the top" do
      {:ok, set} = Sets.create("S")
      a = insert(:track, status: :present, duration_ms: 200_000)

      slow_opening =
        insert(:track,
          status: :present,
          cue_points: [%{"ms" => 52_000, "type" => "intro", "source" => "auto"}]
        )

      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, slow_opening)
      {:ok, _} = Sets.connect(set, slow_opening, %{"type" => "echo"})

      assert Sets.entry_after(set.id, a.id).transition["to_ms"] == 0
    end

    test "a disabled transition hints as plain sequential play" do
      {:ok, set} = Sets.create("S")
      a = insert(:track, status: :present, duration_ms: 200_000)
      b = insert(:track, status: :present)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect(set, b, %{"type" => "fade", "enabled" => false})

      entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
      assert entry_b.transition["enabled"] == false
      assert Sets.entry_after(set.id, a.id).transition == nil
    end

    test "derived_timing exposes the exact points a hint would fire and enter at" do
      outgoing =
        insert(:track,
          status: :present,
          duration_ms: 200_000,
          cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
        )

      incoming =
        insert(:track,
          status: :present,
          cue_points: [%{"ms" => 4_000, "type" => "intro", "source" => "auto"}]
        )

      assert Sets.derived_timing(outgoing, incoming) == %{from_ms: 180_000, to_ms: 4_000}

      bare = insert(:track, status: :present, duration_ms: 200_000)
      assert Sets.derived_timing(bare, incoming) == %{from_ms: 192_000, to_ms: 4_000}
    end

    # Simulates a pre-derivation row: timing frozen into the JSON at plan time.
    defp legacy_row_with_stale_timing(set, track, from_ms, to_ms) do
      row = Repo.get_by!(Beatgrid.Sets.SetTrack, rec_set_id: set.id, track_id: track.id)
      stale = Map.merge(row.transition, %{"from_ms" => from_ms, "to_ms" => to_ms})
      {:ok, _} = row |> Ecto.Changeset.change(transition: stale) |> Repo.update()
    end
  end

  test "nil for the last track, an unknown track, and sequential (no transition) entries" do
    {:ok, set} = Sets.create("S")
    a = insert(:track, status: :present)
    b = insert(:track, status: :present)
    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)

    assert Sets.entry_after(set.id, b.id) == nil
    assert Sets.entry_after(set.id, Ecto.UUID.generate()) == nil
    assert Sets.entry_after(set.id, a.id).transition == nil
  end

  describe "a suggestion follows the pair, not the track" do
    setup do
      marks = [%{"ms" => 500, "type" => "intro"}, %{"ms" => 193_000, "type" => "outro"}]
      marks = Enum.map(marks, &Map.put(&1, "source", "auto"))

      record = fn bpm ->
        insert(:track,
          duration_ms: 200_000,
          bpm_detected: bpm,
          camelot_detected: "8A",
          cue_points: marks
        )
      end

      [a, b, fast] = Enum.map([120.0, 121.0, 165.0], record)
      {:ok, set} = Sets.create_filled("Ordem", [a, b, fast])
      assert types(set) == [nil, "crossfade", "brake"]
      %{set: set, a: a, b: b, fast: fast}
    end

    defp types(set), do: for(e <- Sets.entries(set), do: e.transition && e.transition["type"])

    test "moving a track suggests again every pair the move created", ctx do
      :ok = Sets.move(ctx.set, ctx.b, :bottom)

      assert ["brake", "lowpass"] = ctx.set |> types() |> tl()
      assert List.last(Sets.entries(ctx.set)).transition["reason"] =~ "Queda forte"

      :ok = Sets.move(ctx.set, ctx.b, :up)
      assert ["crossfade", "brake"] = ctx.set |> types() |> tl()
    end

    test "removing or replacing a track suggests its successor's pair again", ctx do
      {:ok, _} =
        Sets.replace(
          ctx.set,
          ctx.a,
          insert(:track, bpm_detected: 90.0, cue_points: ctx.a.cue_points, duration_ms: 200_000)
        )

      assert ["brake", "brake"] = ctx.set |> types() |> tl()

      same =
        insert(:track,
          bpm_detected: 164.0,
          camelot_detected: "8A",
          cue_points: ctx.a.cue_points,
          duration_ms: 200_000
        )

      {:ok, [_]} = Sets.append_many(ctx.set, [same])
      {:ok, _} = Sets.connect_all(ctx.set)
      assert List.last(types(ctx.set)) == "crossfade"
      :ok = Sets.remove(ctx.set, ctx.fast)
      assert List.last(types(ctx.set)) == "brake"
    end

    test "the DJ's own effect, pause and taught exit ride along", ctx do
      {:ok, _} = Sets.connect(ctx.set, ctx.b, %{"type" => "echo"})
      {:ok, _} = Sets.learn_fire_point(ctx.set.id, ctx.fast.id, ctx.b.id, 150_000)
      {:ok, _} = Sets.set_breather(ctx.set, ctx.b, false)
      :ok = Sets.move(ctx.set, ctx.b, :bottom)

      [_a, fast, b] = Sets.entries(ctx.set)
      assert %{"type" => "echo", "reason" => nil, "breather" => false} = b.transition
      assert %{"type" => "brake", "learned_from_ms" => 150_000} = fast.transition
    end
  end

  test "structural mutations broadcast {:set_changed, id} for hint revalidation" do
    {:ok, set} = Sets.create("S")
    Sets.subscribe_set(set.id)

    a = insert(:track, status: :present)
    b = insert(:track, status: :present)

    {:ok, _} = Sets.append(set, a)
    assert_receive {:set_changed, _}

    {:ok, _} = Sets.append(set, b)
    assert_receive {:set_changed, _}

    Sets.move(set, b, :top)
    assert_receive {:set_changed, _}

    {:ok, _} = Sets.connect(set, b, %{"type" => "cut"})
    assert_receive {:set_changed, _}

    {:ok, _} = Sets.disconnect(set, b)
    assert_receive {:set_changed, _}

    :ok = Sets.remove(set, b)
    assert_receive {:set_changed, _}
  end

  describe "respiro (the salão breathes every N songs)" do
    defp eight_track_set do
      {:ok, set} = Sets.create("Baile")

      tracks =
        for i <- 1..8 do
          track =
            insert(:track,
              status: :present,
              bpm_detected: 100.0,
              duration_ms: 200_000,
              cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
            )

          {:ok, _} = Sets.append(set, track)
          {i, track}
        end

      {set, Map.new(tracks)}
    end

    test "the cadence is POSITIONAL: nothing stamped, every 3rd boundary computes as breather" do
      {set, _tracks} = eight_track_set()

      {:ok, 7} = Sets.connect_all(set)

      entries = Sets.entries(set)
      refute Enum.any?(entries, &Map.has_key?(&1.transition || %{}, "breather"))

      breathers = for e <- entries, Sets.breather?(e), do: e.position
      assert breathers == [4, 7]
    end

    test "reordering moves songs, never the pause: the breather stays at position 4" do
      {set, tracks} = eight_track_set()
      {:ok, 7} = Sets.connect_all(set)

      before = Enum.find(Sets.entries(set), &Sets.breather?/1)
      assert before.position == 4

      # the song that HELD the breather goes first; the pause must not follow it
      Sets.move(set, tracks[4], :top)
      {:ok, _} = Sets.connect_all(set)

      after_move = Enum.find(Sets.entries(set), &Sets.breather?/1)
      assert after_move.position == 4
      refute after_move.track.id == before.track.id
    end

    test "a breather hint plays to the REAL end (outro marker ignored) and carries the gap" do
      {set, tracks} = eight_track_set()
      {:ok, 7} = Sets.connect_all(set)

      # boundary 3 = from track 3 into track 4; outro at 180s would normally win
      hint = Sets.entry_after(set.id, tracks[3].id)

      assert hint.transition["breather"] == true
      assert hint.transition["from_ms"] == 196_000
      assert hint.transition["gap_ms"] == 3_000
    end

    test "hand overrides pin a boundary against the cadence, and nil hands it back" do
      {set, tracks} = eight_track_set()
      {:ok, 7} = Sets.connect_all(set)

      # boundary 1 (position 2) is cadence-off — pin it ON
      {:ok, _} = Sets.set_breather(set, tracks[2], true)
      assert Sets.breather?(Enum.at(Sets.entries(set), 1))

      # cadence-on boundary (position 4) pinned OFF
      {:ok, _} = Sets.set_breather(set, tracks[4], false)
      refute Sets.breather?(Enum.at(Sets.entries(set), 3))

      # overrides survive a re-suggest, unlike learned points
      {:ok, 7} = Sets.connect_all(set)
      assert Sets.breather?(Enum.at(Sets.entries(set), 1))
      refute Sets.breather?(Enum.at(Sets.entries(set), 3))

      # nil returns both to the cadence
      {:ok, _} = Sets.set_breather(set, tracks[2], nil)
      {:ok, _} = Sets.set_breather(set, tracks[4], nil)
      refute Sets.breather?(Enum.at(Sets.entries(set), 1))
      assert Sets.breather?(Enum.at(Sets.entries(set), 3))
    end

    test "a pair played sequentially and reconnected keeps the DJ's pause override" do
      {set, tracks} = eight_track_set()
      {:ok, 7} = Sets.connect_all(set)
      {:ok, _} = Sets.set_breather(set, tracks[4], false)

      {:ok, _} = Sets.play_sequential_pair(set, tracks[3].id, tracks[4].id)
      {:ok, _} = Sets.connect_suggested_pair(set, tracks[3].id, tracks[4].id)

      entry = Enum.at(Sets.entries(set), 3)
      assert entry.transition["enabled"]
      refute Sets.breather?(entry)
    end

    test "editing a cue on an armed boundary preserves the DJ's explicit pause override" do
      {set, tracks} = eight_track_set()
      {:ok, _} = Sets.connect_all(set)
      {:ok, _} = Sets.set_breather(set, tracks[4], false)
      armed = Sets.entry_after(set.id, tracks[3].id)
      refute armed.transition["breather"]

      {:ok, incoming} = Tracks.add_marker(tracks[4], 2_500)
      {:ok, incoming} = Tracks.set_marker_type(incoming, 2_500, "intro")
      refreshed = Sets.retime_hint(armed, with_song(tracks[3]), with_song(incoming))

      assert refreshed.transition["to_ms"] == 2_500
      refute refreshed.transition["breather"]
      assert refreshed.transition == Sets.entry_after(set.id, tracks[3].id).transition
    end

    test "a breather boundary never learns a fire point" do
      {set, tracks} = eight_track_set()
      {:ok, 7} = Sets.connect_all(set)

      assert :ignored = Sets.learn_fire_point(set.id, tracks[4].id, tracks[3].id, 120_000)
    end

    test "a sacred ending fires only at the very end, beating markers (human hand still wins)" do
      {:ok, set} = Sets.create("S")

      a =
        insert(:track,
          status: :present,
          sacred_ending: true,
          duration_ms: 200_000,
          cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
        )

      b = insert(:track, status: :present)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect(set, b, %{"type" => "cut"})

      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 198_500

      # a REAL fire the DJ performed still beats the sacred flag
      {:ok, _} = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)
      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 120_000
    end
  end

  describe "adopt_memberships/2 (dedup hands set seats to the keeper)" do
    test "a duplicate's seat moves to the keeper, keeping order and transition" do
      {:ok, set} = Sets.create("S")
      loser = insert(:track, status: :present)
      keeper = insert(:track, status: :present)
      other = insert(:track, status: :present)
      {:ok, _} = Sets.append(set, loser)
      {:ok, _} = Sets.append(set, other)
      {:ok, _} = Sets.connect(set, other, %{"type" => "echo"})
      Sets.subscribe_set(set.id)

      assert {:ok, 1} = Sets.adopt_memberships(loser.id, keeper.id)
      assert_receive {:set_changed, _}

      entries = Sets.entries(set)
      assert Enum.map(entries, & &1.track.id) == [keeper.id, other.id]
      assert Enum.at(entries, 1).transition["type"] == "echo"
    end

    test "keeper already in the set → the duplicate's row is dropped and the order closes" do
      {:ok, set} = Sets.create("S")
      keeper = insert(:track, status: :present)
      loser = insert(:track, status: :present)
      last = insert(:track, status: :present)
      {:ok, _} = Sets.append(set, keeper)
      {:ok, _} = Sets.append(set, loser)
      {:ok, _} = Sets.append(set, last)

      assert {:ok, 1} = Sets.adopt_memberships(loser.id, keeper.id)

      entries = Sets.entries(set)
      assert Enum.map(entries, & &1.track.id) == [keeper.id, last.id]
      assert Enum.map(entries, & &1.position) == [1, 2]
    end

    test "a track in no set is a quiet no-op" do
      loose = insert(:track, status: :present)
      keeper = insert(:track, status: :present)
      assert {:ok, 0} = Sets.adopt_memberships(loose.id, keeper.id)
    end

    test "set_health/0 counts seats pointing at tracks that left the library" do
      {:ok, healthy} = Sets.create("Sã")
      {:ok, sick} = Sets.create("Doente")
      ok_track = insert(:track, status: :present)
      gone = insert(:track, status: :quarantined)
      {:ok, _} = Sets.append(healthy, ok_track)
      {:ok, _} = Sets.append(sick, ok_track)
      {:ok, _} = Sets.append(sick, gone)

      health = Sets.set_health()
      assert health[sick.id] == 1
      refute Map.has_key?(health, healthy.id)
    end
  end

  describe "learn_fire_point/4 (the console learns real fires)" do
    # 200s outgoing with a trusted outro at 180s (90%) → derived from = 180_000.
    defp connected_pair do
      {:ok, set} = Sets.create("S")

      a =
        insert(:track,
          status: :present,
          duration_ms: 200_000,
          cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
        )

      b =
        insert(:track,
          status: :present,
          cue_points: [%{"ms" => 4_000, "type" => "intro", "source" => "auto"}]
        )

      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)
      {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})
      {set, a, b}
    end

    test "a real fire far from the derived point persists, broadcasts, and wins the hint" do
      {set, a, b} = connected_pair()
      Sets.subscribe_set(set.id)

      # 120s is under the 70% trust floor (140s) — a MARKER there would be
      # distrusted, but the human fired there, so the hint honors it.
      assert {:ok, 120_000} = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)
      assert_receive {:set_changed, _}

      entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
      assert entry_b.transition["learned_from_ms"] == 120_000

      hint = Sets.entry_after(set.id, a.id)
      assert hint.transition["from_ms"] == 120_000
      assert hint.transition["to_ms"] == 4_000
    end

    test "a fire within 5s of what the console would already do is noise, not a lesson" do
      {set, a, b} = connected_pair()

      assert :ignored = Sets.learn_fire_point(set.id, b.id, a.id, 182_000)
      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 180_000
    end

    test "a reordered pair never fires at another outgoing track's learned time" do
      {set, a, b} = connected_pair()
      c = insert(:track, duration_ms: 200_000, status: :present)
      {:ok, _} = Sets.append(set, c)
      {:ok, 120_000} = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)

      :ok = Sets.move(set, c, :up)
      entry = List.last(Sets.entries(set))
      assert entry.track.id == b.id
      refute Sets.pair_timing(c, entry).learned?

      assert Sets.entry_after(set.id, c.id).transition["from_ms"] ==
               Sets.derived_timing(c, b).from_ms
    end

    test "an edit preserves a legacy fire point only for the original pair" do
      {set, a, b} = connected_pair()
      {:ok, row} = RecSetQuery.fetch_row(set.id, b.id)

      row
      |> change(transition: Map.put(row.transition, "learned_from_ms", 120_000))
      |> Repo.update!()

      c = insert(:track, duration_ms: 200_000, status: :present)
      {:ok, _} = Sets.append(set, c)

      :ok = Sets.move(set, c, :up)
      refute Sets.pair_timing(c, List.last(Sets.entries(set))).learned?
      :ok = Sets.remove(set, c)
      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 120_000
    end

    test "front-half fires, wrong predecessors, and disabled pairs teach nothing" do
      {set, a, b} = connected_pair()

      # front half = a skip, not a mix-out
      assert :ignored = Sets.learn_fire_point(set.id, b.id, a.id, 80_000)
      # b does not precede a; a stranger in the from slot is stale UI
      assert :ignored = Sets.learn_fire_point(set.id, a.id, b.id, 120_000)
      stranger = insert(:track, status: :present)
      assert :ignored = Sets.learn_fire_point(set.id, b.id, stranger.id, 120_000)

      {:ok, _} = Sets.connect(set, b, %{"enabled" => false, "type" => "cut"})
      assert :ignored = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)
    end

    test "a learned point hugging the end is clamped to keep the minimum tail" do
      {set, a, b} = connected_pair()

      assert {:ok, 199_000} = Sets.learn_fire_point(set.id, b.id, a.id, 199_000)
      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 197_000
    end

    test "re-deciding the pair wipes the learning — a fresh decision restarts from markers" do
      {set, a, b} = connected_pair()
      {:ok, _} = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)

      {:ok, _} = Sets.connect(set, b, %{"type" => "cut"})

      entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
      refute Map.has_key?(entry_b.transition, "learned_from_ms")
      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 180_000
    end

    test "pair_timing exposes the learned point with the learned? badge" do
      {set, a, b} = connected_pair()

      entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))

      assert Sets.pair_timing(a, entry_b) == %{
               from_ms: 180_000,
               to_ms: 4_000,
               learned?: false,
               source: :marker
             }

      {:ok, _} = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)
      entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))

      assert Sets.pair_timing(a, entry_b) == %{
               from_ms: 120_000,
               to_ms: 4_000,
               learned?: true,
               source: :learned
             }
    end
  end

  test "editor and booth resolve sacred endings and breathers at the same time" do
    {:ok, set} = Sets.create("Final")
    a = insert(:track, duration_ms: 200_000, sacred_ending: true)
    b = insert(:track)
    for track <- [a, b], do: Sets.append(set, track)
    {:ok, _} = Sets.connect(set, b, %{"type" => "fade"})
    assert Sets.pair_timing(a, List.last(Sets.entries(set))).from_ms == 198_500
    {:ok, _} = Sets.set_breather(set, b, true)
    assert Sets.pair_timing(a, List.last(Sets.entries(set))).from_ms == 196_000
    assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 196_000
  end
end
