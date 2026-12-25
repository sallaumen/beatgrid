defmodule Beatgrid.MixingTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Mixing

  defp sc_track(attrs) do
    {song_attrs, track_attrs} =
      Keyword.split(attrs, [:camelot, :tempo_bpm, :energy, :instrumentalness])

    song =
      build(
        :soundcharts_song,
        Keyword.merge([camelot: "8A", tempo_bpm: 120.0, energy: 0.5], song_attrs)
      )

    insert(:track, Keyword.merge([soundcharts_song: song, status: :present], track_attrs))
  end

  # The four ways a track relates to the Selo Ouro (mirrors Beatgrid.Gold).
  defp gold(track, :manual), do: update!(track, %{gold_manual: true})
  defp gold(track, :status), do: update!(track, %{gold_status: :confirmed})

  defp gold(track, :views),
    do: update!(track, %{youtube_views: Beatgrid.Gold.view_threshold() + 1})

  defp gold(track, :vetoed),
    do: update!(track, %{gold_manual: false, gold_status: :confirmed})

  defp update!(track, attrs) do
    {:ok, t} = track |> Ecto.Changeset.change(attrs) |> Beatgrid.Repo.update()
    t
  end

  describe "config exposed to the UI" do
    test "weights/0 puts style and harmony above the rest" do
      w = Mixing.weights()
      assert w.style >= w.harmony
      assert w.harmony > w.intensity
      assert w.bpm > 0 and w.rating > 0
    end

    test "sections/0 lists the energy arc, peak being the most intense" do
      sections = Mixing.sections()
      pico = Enum.find(sections, &(&1.key == "pico"))
      abertura = Enum.find(sections, &(&1.key == "abertura"))
      assert pico.target_intensity == 0.95
      assert abertura.target_intensity > 0.5
      assert pico.target_intensity > abertura.target_intensity
    end
  end

  describe "intensity/1" do
    test "uses Soundcharts energy when present" do
      assert Mixing.intensity(sc_track(energy: 0.9)) == 0.9
    end

    test "falls back to a BPM proxy when only local analysis exists" do
      local =
        insert(:track, soundcharts_song_id: nil, bpm_detected: 160.0, camelot_detected: "8A")

      # (160 - 90) / 70 = 1.0
      assert Mixing.intensity(local) == 1.0
    end
  end

  describe "harmony/2" do
    test "grades from same key down to distant, neutral when unknown" do
      assert Mixing.harmony("8A", "8A") == 1.0
      assert Mixing.harmony("8A", "9A") == 0.8
      assert Mixing.harmony("8A", "8B") == 0.8
      assert Mixing.harmony("8A", "10A") == 0.4
      assert Mixing.harmony("8A", "3A") == 0.1
      assert Mixing.harmony(nil, "8A") == 0.5
    end
  end

  describe "rank/1" do
    test "the shortlist offers new recordings even when the closest matches are copies" do
      current = sc_track(content_sha256: String.duplicate("a", 64))
      sc_track(content_sha256: current.content_sha256, rating: 10)
      other = String.duplicate("b", 64)
      sc_track(content_sha256: other, rating: 1)
      favorite = sc_track(content_sha256: other, rating: 9)
      neighbor = sc_track(content_sha256: String.duplicate("c", 64), camelot: "9A")

      next = Mixing.rank(prev: current, exclude: [current.id], limit: 2)
      assert Enum.map(next, & &1.track.id) == [favorite.id, neighbor.id]
    end

    test "the same title does not identify a recording, especially with missing hashes" do
      tracks =
        for hash <- [nil, nil, String.duplicate("a", 64), String.duplicate("b", 64)] do
          sc_track(tag_title: "São João", content_sha256: hash)
        end

      ids = Enum.map(tracks, & &1.id)

      assert Mixing.rank(restrict_ids: ids) |> Enum.map(& &1.track.id) |> Enum.sort() ==
               Enum.sort(ids)
    end

    test "a hard filter can leave only the lower rated copy and explicit pools retain both" do
      hash = String.duplicate("d", 64)
      keep = sc_track(content_sha256: hash, rating: 3)
      omit = sc_track(content_sha256: hash, rating: 8)

      assert [%{track: %{id: id}}] = Mixing.rank(restrict_ids: [keep.id])
      assert id == keep.id
      assert length(Mixing.rank_pool([keep, omit])) == 2
    end

    test "style affinity orders candidates relative to the set's target style" do
      compatible = sc_track(energy: 0.7) |> set_folder("forro_classico")
      incompatible = sc_track(energy: 0.7) |> set_folder("mpb")

      ids =
        Mixing.rank(target_style: "forro_roots", limit: 10) |> Enum.map(& &1.track.id)

      assert Enum.find_index(ids, &(&1 == compatible.id)) <
               Enum.find_index(ids, &(&1 == incompatible.id))
    end

    test "intensity target pulls the right-energy track to the top of a section" do
      peak = sc_track(energy: 0.95)
      chill = sc_track(energy: 0.30)

      ids = Mixing.rank(target_intensity: 0.95, limit: 10) |> Enum.map(& &1.track.id)
      assert Enum.find_index(ids, &(&1 == peak.id)) < Enum.find_index(ids, &(&1 == chill.id))
    end

    test "opening (no previous track) ranks without harmony and never crashes" do
      a = sc_track(energy: 0.7)
      result = Mixing.rank(prev: nil, target_intensity: 0.70, limit: 5)
      assert a.id in Enum.map(result, & &1.track.id)
      assert [%{breakdown: %{style: _, harmony: _, intensity: _, bpm: _}} | _] = result
    end

    test "harmony is soft: still returns candidates with no neighbor of the previous key" do
      prev = sc_track(camelot: "8A")
      far = sc_track(camelot: "3B")

      ids = Mixing.rank(prev: prev, exclude: [prev.id], limit: 10) |> Enum.map(& &1.track.id)
      assert far.id in ids
    end

    test "respects :exclude and :limit" do
      keep = sc_track([])
      skip = sc_track([])
      for _ <- 1..5, do: sc_track([])

      ids = Mixing.rank(exclude: [skip.id], limit: 3) |> Enum.map(& &1.track.id)
      assert keep.id not in [skip.id]
      refute skip.id in ids
      assert [_, _, _] = ids
    end

    test "weights override re-orders candidates (bpm-heavy surfaces the bpm-closest track)" do
      prev = sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Prev")
      bpm_match = sc_track(camelot: "11A", tempo_bpm: 121.0, tag_title: "BpmMatch")
      key_match = sc_track(camelot: "8A", tempo_bpm: 150.0, tag_title: "KeyMatch")

      bpm_heavy = %{style: 0, harmony: 0, intensity: 0, bpm: 100, rating: 0}

      ids =
        Mixing.rank(prev: prev, weights: bpm_heavy, exclude: [prev.id], limit: 10)
        |> Enum.map(& &1.track.id)

      assert Enum.find_index(ids, &(&1 == bpm_match.id)) <
               Enum.find_index(ids, &(&1 == key_match.id))
    end

    test "default weights (no :weights opt) reproduce the harmony-led order" do
      prev = sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Prev")
      bpm_match = sc_track(camelot: "11A", tempo_bpm: 121.0, tag_title: "BpmMatch2")
      key_match = sc_track(camelot: "8A", tempo_bpm: 150.0, tag_title: "KeyMatch2")

      ids =
        Mixing.rank(prev: prev, exclude: [prev.id], limit: 10) |> Enum.map(& &1.track.id)

      assert Enum.find_index(ids, &(&1 == key_match.id)) <
               Enum.find_index(ids, &(&1 == bpm_match.id))
    end

    test "clamp_weights coerces strings, drops negatives/unknowns, fills missing from defaults" do
      assert %{style: 12.0, harmony: 30, bpm: 8} =
               Mixing.clamp_weights(%{style: "12", harmony: -5})

      assert Mixing.clamp_weights(nil) == Mixing.weights()
    end
  end

  describe "rank/1 filters" do
    test "harmonic_only keeps only key-compatible candidates" do
      prev = sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "P")
      compat = sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Compat")
      far = sc_track(camelot: "3B", tempo_bpm: 120.0, tag_title: "Far")

      ids =
        Mixing.rank(prev: prev, harmonic_only: true, exclude: [prev.id], limit: 50)
        |> Enum.map(& &1.track.id)

      assert compat.id in ids
      refute far.id in ids
    end

    test "manually entered tempo or key makes an offline track available to the set picker" do
      tap = insert(:track, bpm_manual: 118.0)
      keyed = insert(:track, camelot_manual: "8A")
      insert(:track)
      insert(:track, bpm_manual: 118.0, status: :missing)

      candidates = Mixing.candidate_pool([])
      assert MapSet.new(candidates, & &1.id) == MapSet.new([tap.id, keyed.id])
      assert [%{id: id}] = Mixing.candidate_pool([], bpm_min: 115, bpm_max: 120)
      assert id == tap.id
    end

    test "bpm_min/bpm_max bound the pool by effective bpm" do
      in_range = sc_track(camelot: "8A", tempo_bpm: 122.0, tag_title: "InRange")
      too_fast = sc_track(camelot: "8A", tempo_bpm: 150.0, tag_title: "TooFast")

      ids = Mixing.rank(bpm_min: 110, bpm_max: 130, limit: 50) |> Enum.map(& &1.track.id)
      assert in_range.id in ids
      refute too_fast.id in ids
    end

    test "min_rating drops only LOW-rated tracks — unrated pass (sparse ratings)" do
      keep =
        sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Keep", rating: 9)
        |> set_folder("forro")

      unrated =
        sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Unrated")
        |> set_folder("forro")

      low =
        sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Low", rating: 2)
        |> set_folder("forro")

      banned =
        sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Banned", rating: 9)
        |> set_folder("mpb")

      ids =
        Mixing.rank(min_rating: 7, exclude_styles: ["mpb"], limit: 50) |> Enum.map(& &1.track.id)

      assert keep.id in ids
      assert unrated.id in ids
      refute low.id in ids
      refute banned.id in ids
    end

    test "gold_only keeps only Selo Ouro tracks (manual, status, or views over the threshold)" do
      manual = sc_track(tag_title: "Manual") |> gold(:manual)
      status = sc_track(tag_title: "Status") |> gold(:status)
      views = sc_track(tag_title: "Views") |> gold(:views)
      plain = sc_track(tag_title: "Plain")
      vetoed = sc_track(tag_title: "Vetoed") |> gold(:vetoed)

      ids = Mixing.rank(gold_only: true, limit: 50) |> Enum.map(& &1.track.id)
      assert manual.id in ids
      assert status.id in ids
      assert views.id in ids
      refute plain.id in ids
      refute vetoed.id in ids
    end

    test "less_vocals keeps only tracks whose song is instrumental enough" do
      instrumental = sc_track(tag_title: "Instr", instrumentalness: 0.4)
      sung = sc_track(tag_title: "Sung", instrumentalness: 0.0)
      unknown = insert(:track, soundcharts_song_id: nil, bpm_detected: 120.0)

      ids = Mixing.rank(less_vocals: true, limit: 50) |> Enum.map(& &1.track.id)
      assert instrumental.id in ids
      refute sung.id in ids
      refute unknown.id in ids
    end

    test "excluding a genre still admits unfiled tracks unless an allowed genre is required" do
      unfiled = insert(:track, bpm_detected: 110.0)
      roots = insert(:track, bpm_detected: 115.0, genre_folder: "forro_roots")
      insert(:track, bpm_detected: 114.0, genre_folder: "mpb")

      pool = Mixing.candidate_pool([], exclude_styles: ["mpb"])
      assert MapSet.new(pool, & &1.id) == MapSet.new([unfiled.id, roots.id])

      assert [%{id: id}] =
               Mixing.candidate_pool([], exclude_styles: ["mpb"], allow_styles: ["forro_roots"])

      assert id == roots.id
    end

    test "allow_styles keeps only the whitelisted folders (empty = no restriction)" do
      roots =
        sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Roots") |> set_folder("forro_roots")

      mpb = sc_track(camelot: "8A", tempo_bpm: 120.0, tag_title: "Mpb") |> set_folder("mpb")

      only_roots =
        Mixing.rank(allow_styles: ["forro_roots"], limit: 50) |> Enum.map(& &1.track.id)

      assert roots.id in only_roots
      refute mpb.id in only_roots

      all = Mixing.rank(allow_styles: [], limit: 50) |> Enum.map(& &1.track.id)
      assert roots.id in all and mpb.id in all
    end
  end

  defp set_folder(track, folder) do
    {:ok, t} = Tracks.update(track, %{genre_folder: folder})
    t
  end
end
