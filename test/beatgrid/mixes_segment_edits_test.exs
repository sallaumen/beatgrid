defmodule Beatgrid.MixesSegmentEditsTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.Error
  alias Beatgrid.Library.Normalize
  alias Beatgrid.Mixes
  alias Beatgrid.Mixes.Segment

  defp present_track(artist, title) do
    insert(:track,
      status: :present,
      tag_artist: artist,
      tag_title: title,
      norm_artist: Normalize.normalize(artist),
      norm_title: Normalize.normalize(title)
    )
  end

  defp positions(mix),
    do: Enum.map(Mixes.get_with_segments(mix.id).segments, &{&1.position, &1.start_ms, &1.end_ms})

  describe "parse_identification/1" do
    test "splits artist and title on the first spaced dash" do
      assert Mixes.parse_identification(" Trio Nordestino - Forró pesado ") ==
               {"Trio Nordestino", "Forró pesado"}

      assert Mixes.parse_identification("Marinês – Peba na pimenta - ao vivo") ==
               {"Marinês", "Peba na pimenta - ao vivo"}
    end

    test "text without a separator is only the title" do
      assert Mixes.parse_identification("Bate-coração") == {"", "Bate-coração"}
      assert Mixes.parse_identification("   ") == {"", ""}
    end
  end

  describe "library link" do
    test "candidates are present tracks whose title or artist contains the typed title" do
      hit = present_track("Elino Julião", "Mossoró")
      present_track("Trio Nordestino", "Forró pesado")

      insert(:track,
        status: :missing,
        tag_title: "Mossoró perdida",
        norm_title: "mossoro perdida"
      )

      assert [%{id: id}] = Mixes.library_candidates("mosso")
      assert id == hit.id
      assert [%{id: ^id}] = Mixes.library_candidates("Qualquer - mossoro")
      assert Mixes.library_candidates(" ") == []
    end

    test "candidates stop at six" do
      for n <- 1..8, do: present_track("Artista #{n}", "Xote #{n}")
      assert length(Mixes.library_candidates("xote")) == 6
    end

    test "linking writes the library name and the match; unlinking keeps the name" do
      track = present_track("Elino Julião", "Mossoró")

      seg =
        insert(:mix_segment, title: "mossoro ao vivo", artist: "???", name_source: :fingerprint)

      assert {:ok, linked} = Mixes.link_segment_to_track(seg, track.id)
      assert {linked.artist, linked.title} == {"Elino Julião", "Mossoró"}
      assert linked.matched_track_id == track.id
      assert linked.match_confidence == :high
      assert linked.name_source == :manual

      assert {:ok, unlinked} = Mixes.unlink_segment(linked)
      assert is_nil(unlinked.matched_track_id) and is_nil(unlinked.match_confidence)
      assert unlinked.title == "Mossoró"
    end

    test "a track that left the library cannot be linked" do
      gone = insert(:track, status: :missing, tag_title: "Sumida")
      seg = insert(:mix_segment)

      assert {:error, %Error{code: :track_not_found}} =
               Mixes.link_segment_to_track(seg, gone.id)

      assert {:error, %Error{code: :track_not_found}} =
               Mixes.link_segment_to_track(seg, Ecto.UUID.generate())

      assert is_nil(Repo.get!(Segment, seg.id).matched_track_id)
    end

    test "a title that alone matches present tracks is reported, never linked" do
      present_track("Luiz Wanderley", "Forró de Guarabira")
      mix = insert(:mix)
      named = insert(:mix_segment, mix: mix, position: 0, title: "Forró De Guarabira")
      other = insert(:mix_segment, mix: mix, position: 1, title: "Inédita", start_ms: 1)
      insert(:mix_segment, mix: mix, position: 2, title: nil, start_ms: 2)

      candidates = Mixes.title_candidates(Mixes.get_with_segments(mix.id).segments)
      assert candidates == %{named.id => 1}
      refute Map.has_key?(candidates, other.id)
      assert is_nil(Repo.get!(Segment, named.id).matched_track_id)
    end
  end

  describe "reject_recognition/1" do
    test "clears the AudD name and link but keeps the paid attempt" do
      track = present_track("Camerata", "Mystery Sonatas")
      paid = ~U[2026-11-01 10:00:00Z]

      seg =
        insert(:mix_segment,
          artist: "Camerata",
          title: "Mystery Sonatas",
          name_source: :fingerprint,
          matched_track_id: track.id,
          match_confidence: :high,
          audd_attempted_at: paid
        )

      assert {:ok, cleared} = Mixes.reject_recognition(seg)
      assert {cleared.artist, cleared.title, cleared.name_source} == {nil, nil, nil}
      assert is_nil(cleared.matched_track_id) and is_nil(cleared.match_confidence)
      assert cleared.audd_attempted_at == paid
    end

    test "a hand-typed name is not an AudD result" do
      seg = insert(:mix_segment, title: "Digitada", name_source: :manual)
      assert {:error, %Error{code: :not_fingerprint}} = Mixes.reject_recognition(seg)
      assert Repo.get!(Segment, seg.id).title == "Digitada"
    end
  end

  describe "merge_segments/2" do
    setup do
      mix = insert(:mix, duration_ms: 400_000)

      a =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 0,
          end_ms: 100_000,
          title: "Mossoró",
          artist: "Elino Julião",
          name_source: :manual,
          audd_attempted_at: ~U[2026-11-01 10:00:00Z]
        )

      b =
        insert(:mix_segment,
          mix: mix,
          position: 1,
          start_ms: 100_000,
          end_ms: 188_000,
          title: "Mossoró",
          name_source: :fingerprint,
          audd_attempted_at: ~U[2026-11-02 10:00:00Z]
        )

      c = insert(:mix_segment, mix: mix, position: 2, start_ms: 188_000, end_ms: 400_000)
      %{mix: mix, a: a, b: b, c: c}
    end

    test "an edit inside the reviewed pair invalidates its merge even in the same second", ctx do
      version = Mixes.merge_version(ctx.a, ctx.b)
      # Bypass automatic timestamps to force both versions into the same second.
      assert {1, _} =
               Repo.update_all(from(s in Segment, where: s.id == ^ctx.a.id),
                 set: [title: "Revisada"]
               )

      assert {:error, %Error{code: :merge_changed}} =
               Mixes.merge_segments(ctx.mix, ctx.b.id, version)

      assert Repo.get!(Segment, ctx.a.id).title == "Revisada"
      assert Repo.get!(Segment, ctx.b.id).start_ms == 100_000
    end

    test "a split cannot silently substitute another neighbor", ctx do
      version = Mixes.merge_version(ctx.a, ctx.b)
      assert {:ok, _} = Mixes.split_segment(ctx.mix, ctx.a.id, 50_000)

      assert {:error, %Error{code: :merge_changed}} =
               Mixes.merge_segments(ctx.mix, ctx.b.id, version)

      assert length(positions(ctx.mix)) == 4
      assert Repo.get!(Segment, ctx.b.id).start_ms == 100_000
    end

    test "the previous track absorbs the range and later positions close the gap", ctx do
      assert {:ok, %{segment: merged}} = Mixes.merge_segments(ctx.mix, ctx.b.id)

      assert merged.id == ctx.a.id
      assert {merged.start_ms, merged.end_ms} == {0, 188_000}
      assert {merged.artist, merged.title} == {"Elino Julião", "Mossoró"}
      # Paid twice, once per half: the merged track never reads as "never queried".
      assert merged.audd_attempted_at == ~U[2026-11-02 10:00:00Z]
      assert positions(ctx.mix) == [{0, 0, 188_000}, {1, 188_000, 400_000}]
      refute Repo.get(Segment, ctx.b.id)
    end

    test "an untitled previous track inherits this track's name and link", ctx do
      track = present_track("Luiz Wanderley", "Forró de Guarabira")

      {:ok, _} =
        Mixes.update_segment(ctx.c, %{
          title: "Forró de Guarabira",
          artist: "Luiz Wanderley",
          name_source: :manual,
          matched_track_id: track.id,
          match_confidence: :high
        })

      {:ok, _} = Mixes.update_segment(ctx.b, %{title: nil, artist: nil, name_source: nil})

      assert {:ok, %{segment: merged}} = Mixes.merge_segments(ctx.mix, ctx.c.id)
      assert merged.id == ctx.b.id
      assert {merged.artist, merged.title} == {"Luiz Wanderley", "Forró de Guarabira"}
      assert merged.matched_track_id == track.id
      assert merged.end_ms == 400_000
    end

    test "undo preserves a later title even with the exact timestamp of the merge", ctx do
      {:ok, %{undo: undo, segment: merged}} = Mixes.merge_segments(ctx.mix, ctx.b.id)

      assert {1, _} =
               Repo.update_all(from(s in Segment, where: s.id == ^merged.id),
                 set: [title: "Revisada"]
               )

      assert Repo.get!(Segment, merged.id).updated_at == merged.updated_at

      assert {:error, %Error{code: :segment_changed}} = Mixes.undo_segment_edit(ctx.mix, undo)
      assert Repo.get!(Segment, merged.id).title == "Revisada"
      refute Repo.get(Segment, ctx.b.id)
    end

    test "undo restores both tracks exactly", ctx do
      {:ok, %{undo: undo}} = Mixes.merge_segments(ctx.mix, ctx.b.id)
      assert {:ok, _} = Mixes.undo_segment_edit(ctx.mix, undo)

      assert positions(ctx.mix) == [{0, 0, 100_000}, {1, 100_000, 188_000}, {2, 188_000, 400_000}]
      restored = Repo.get!(Segment, ctx.b.id)
      assert restored.name_source == :fingerprint
      assert restored.audd_attempted_at == ~U[2026-11-02 10:00:00Z]
      assert Repo.get!(Segment, ctx.a.id).audd_attempted_at == ~U[2026-11-01 10:00:00Z]
    end

    test "the first track and a track that opens a DJ's part are refused", ctx do
      assert {:error, %Error{code: :first_segment}} = Mixes.merge_segments(ctx.mix, ctx.a.id)

      insert(:dj_part, mix: ctx.mix, position: 0, start_ms: 0, end_ms: 100_000)
      insert(:dj_part, mix: ctx.mix, position: 1, start_ms: 100_000, end_ms: 400_000)

      assert {:error, %Error{code: :dj_boundary}} = Mixes.merge_segments(ctx.mix, ctx.b.id)
      assert length(positions(ctx.mix)) == 3

      assert {:error, %Error{code: :segment_not_found}} =
               Mixes.merge_segments(ctx.mix, Ecto.UUID.generate())
    end
  end

  describe "split_segment/3" do
    setup do
      mix = insert(:mix, duration_ms: 400_000)
      track = present_track("Trio Nordestino", "Forró pesado")

      a =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 0,
          end_ms: 396_000,
          title: "Forró pesado",
          artist: "Trio Nordestino",
          name_source: :manual,
          matched_track_id: track.id,
          match_confidence: :high,
          bpm_detected: 96.0,
          audd_attempted_at: ~U[2026-11-01 10:00:00Z]
        )

      b = insert(:mix_segment, mix: mix, position: 1, start_ms: 396_000, end_ms: nil)
      %{mix: mix, a: a, b: b, track: track}
    end

    test "writes exactly the confirmed millisecond; the second half starts untitled", ctx do
      assert {:ok, %{segments: [first, second]}} =
               Mixes.split_segment(ctx.mix, ctx.a.id, 201_337)

      assert {first.id, first.start_ms, first.end_ms} == {ctx.a.id, 0, 201_337}
      assert {first.title, first.matched_track_id} == {"Forró pesado", ctx.track.id}
      assert {second.start_ms, second.end_ms} == {201_337, 396_000}
      assert {second.artist, second.title, second.matched_track_id} == {nil, nil, nil}
      # A batch click must not spend on audio the DJ already paid AudD to hear.
      assert second.audd_attempted_at == ~U[2026-11-01 10:00:00Z]

      assert positions(ctx.mix) ==
               [{0, 0, 201_337}, {1, 201_337, 396_000}, {2, 396_000, nil}]
    end

    test "a cut within five seconds of either limit is refused", ctx do
      for at <- [-1, 0, 4_999, 391_001, 396_000, 500_000] do
        assert {:error, %Error{code: :split_too_close}} =
                 Mixes.split_segment(ctx.mix, ctx.a.id, at)
      end

      assert {:ok, _} = Mixes.split_segment(ctx.mix, ctx.a.id, 5_000)
      assert length(positions(ctx.mix)) == 3
    end

    test "an open-ended last track is measured against the recording", ctx do
      assert {:error, %Error{code: :split_too_close}} =
               Mixes.split_segment(ctx.mix, ctx.b.id, 399_000)

      {:ok, _} = Mixes.update_mix(ctx.mix, %{duration_ms: 500_000})
      assert {:ok, %{segments: [_, second]}} = Mixes.split_segment(ctx.mix, ctx.b.id, 450_000)
      assert {second.start_ms, second.end_ms} == {450_000, nil}
    end

    test "undo protects a DJ boundary only when it would remove that segment start", ctx do
      {:ok, %{segments: [_, song]}} = Mixes.split_segment(ctx.mix, ctx.a.id, 100_000)
      {:ok, %{undo: undo, segments: [_, second]}} = Mixes.split_segment(ctx.mix, song.id, 200_000)

      {:ok, _} = Mixes.replace_dj_parts(ctx.mix, :manual, [%{start_ms: 200_000, dj_name: "DJ B"}])
      assert {:error, %Error{code: :dj_boundary}} = Mixes.undo_segment_edit(ctx.mix, undo)
      assert Repo.get!(Segment, second.id).start_ms == 200_000
      assert Repo.get!(Segment, song.id).end_ms == 200_000

      {:ok, _} = Mixes.replace_dj_parts(ctx.mix, :manual, [%{start_ms: 100_000, dj_name: "DJ A"}])
      assert {:ok, _} = Mixes.undo_segment_edit(ctx.mix, undo)
      assert positions(ctx.mix) == [{0, 0, 100_000}, {1, 100_000, 396_000}, {2, 396_000, nil}]
    end

    test "undo removes the new half; a later edit makes the undo stale", ctx do
      {:ok, %{undo: undo, segments: [_first, second]}} =
        Mixes.split_segment(ctx.mix, ctx.a.id, 200_000)

      assert {:ok, _} = Mixes.undo_segment_edit(ctx.mix, undo)
      assert positions(ctx.mix) == [{0, 0, 396_000}, {1, 396_000, nil}]
      refute Repo.get(Segment, second.id)

      # The rows the undo would replace are gone (a reanalysis, another undo).
      assert {:error, %Error{code: :segment_changed}} = Mixes.undo_segment_edit(ctx.mix, undo)
      assert positions(ctx.mix) == [{0, 0, 396_000}, {1, 396_000, nil}]
    end

    test "no audio file is read or written by a merge or a split", ctx do
      path = Path.join(System.tmp_dir!(), "mix-#{System.unique_integer([:positive])}.mp3")
      File.write!(path, "áudio intocado")
      on_exit(fn -> File.rm(path) end)
      {:ok, mix} = Mixes.update_mix(ctx.mix, %{audio_path: path})
      before = File.stat!(path)

      {:ok, _} = Mixes.split_segment(mix, ctx.a.id, 200_000)
      {:ok, _} = Mixes.merge_segments(mix, ctx.b.id)

      assert File.read!(path) == "áudio intocado"
      assert File.stat!(path).mtime == before.mtime
      assert Repo.get!(Beatgrid.Mixes.Mix, mix.id).audio_path == path
    end
  end

  test "named_unmatched_segments/0 lists what is still missing across recordings" do
    track = present_track("A", "Tenho")
    mix = insert(:mix, title: "Baile")
    wanted = insert(:mix_segment, mix: mix, position: 0, title: "Taieiras", start_ms: 5_000)
    insert(:mix_segment, mix: mix, position: 1, title: "Tenho", matched_track_id: track.id)
    insert(:mix_segment, mix: mix, position: 2, title: "  ", artist: "Só artista")

    assert [%Segment{id: id, mix: %{title: "Baile"}}] = Mixes.named_unmatched_segments()
    assert id == wanted.id
  end
end
