defmodule Beatgrid.DedupTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Dedup

  describe "detect/0" do
    test "groups exact duplicates by content hash, keeping the highest-bitrate copy" do
      keeper = insert(:track, content_sha256: "abc", bitrate_kbps: 320, rel_path: "MPB/a.mp3")
      _other = insert(:track, content_sha256: "abc", bitrate_kbps: 128, rel_path: "MPB/b.mp3")
      _unique = insert(:track, content_sha256: "xyz", rel_path: "MPB/c.mp3")

      assert {:ok, %{exact: 1, fuzzy: 0, near: 0}} = Dedup.detect()

      assert [group] = Dedup.list_groups()
      assert group.match_type == :exact_hash
      assert [_, _] = group.members

      assert %{is_keeper: true} = kept = Enum.find(group.members, & &1.is_keeper)
      assert kept.track_id == keeper.id
    end

    test "groups fuzzy duplicates by normalized artist + title" do
      insert(:track,
        content_sha256: "1",
        norm_artist: "chico buarque",
        norm_title: "sabia",
        rel_path: "x/a.mp3"
      )

      insert(:track,
        content_sha256: "2",
        norm_artist: "chico buarque",
        norm_title: "sabia",
        rel_path: "y/b.mp3"
      )

      assert {:ok, %{exact: 0, fuzzy: 1, near: 0}} = Dedup.detect()
      assert [%{match_type: :fuzzy_meta, members: [_, _]}] = Dedup.list_groups()
    end

    test "does not group tracks with blank normalized fields" do
      insert(:track, norm_artist: "", norm_title: "", content_sha256: "a")
      insert(:track, norm_artist: "", norm_title: "", content_sha256: "b")

      assert {:ok, %{exact: 0, fuzzy: 0, near: 0}} = Dedup.detect()
      assert Dedup.list_groups() == []
    end

    test "groups near-duplicates: same base title + duration within tolerance" do
      insert(:track,
        content_sha256: "n1",
        norm_artist: "luiz gonzaga",
        norm_title: "asa branca",
        duration_ms: 182_000,
        rel_path: "x/a.mp3"
      )

      insert(:track,
        content_sha256: "n2",
        norm_artist: "luiz gonzaga",
        norm_title: "asa branca (audio oficial)",
        duration_ms: 183_500,
        rel_path: "y/b.mp3"
      )

      assert {:ok, %{exact: 0, fuzzy: 0, near: 1}} = Dedup.detect()
      assert [%{match_type: :near_meta, members: [_, _]}] = Dedup.list_groups()
    end

    test "spares a live take: same base title but a different length stays out" do
      insert(:track,
        content_sha256: "l1",
        norm_artist: "luiz gonzaga",
        norm_title: "asa branca",
        duration_ms: 182_000,
        rel_path: "x/a.mp3"
      )

      insert(:track,
        content_sha256: "l2",
        norm_artist: "luiz gonzaga",
        norm_title: "asa branca (ao vivo)",
        duration_ms: 347_000,
        rel_path: "y/b.mp3"
      )

      assert {:ok, %{exact: 0, fuzzy: 0, near: 0}} = Dedup.detect()
    end

    test "near-duplicates without a duration are never grouped" do
      insert(:track,
        content_sha256: "d1",
        norm_artist: "luiz gonzaga",
        norm_title: "asa branca",
        duration_ms: nil,
        rel_path: "x/a.mp3"
      )

      insert(:track,
        content_sha256: "d2",
        norm_artist: "luiz gonzaga",
        norm_title: "asa branca (audio oficial)",
        duration_ms: nil,
        rel_path: "y/b.mp3"
      )

      assert {:ok, %{exact: 0, fuzzy: 0, near: 0}} = Dedup.detect()
    end

    test "pick_keeper prefers fewer quality issues, then classified placement, then resolved, then bitrate" do
      best =
        insert(:track,
          content_sha256: "h",
          bitrate_kbps: 128,
          genre_folder: "mpb",
          soundcharts_song: build(:soundcharts_song),
          rel_path: "MPB/a.mp3"
        )

      _worse =
        insert(:track,
          content_sha256: "h",
          bitrate_kbps: 320,
          genre_folder: nil,
          quality_issues: [:truncated],
          rel_path: "_Inbox/b.mp3"
        )

      {:ok, _} = Dedup.detect()
      [group] = Dedup.list_groups()
      # classified + resolved + clean beats raw bitrate
      assert group.keeper_track_id == best.id
    end

    test "is idempotent across re-runs" do
      insert(:track, content_sha256: "abc", rel_path: "a.mp3")
      insert(:track, content_sha256: "abc", rel_path: "b.mp3")

      {:ok, _} = Dedup.detect()
      {:ok, _} = Dedup.detect()

      assert [_] = Dedup.list_groups()
    end

    test "a dismissed group stays dismissed across re-detections" do
      insert(:track, content_sha256: "abc", rel_path: "a.mp3")
      insert(:track, content_sha256: "abc", rel_path: "b.mp3")

      {:ok, _} = Dedup.detect()
      [group] = Dedup.list_pending()
      {:ok, _} = Dedup.ignore_group(group.id)

      {:ok, _} = Dedup.detect()

      assert Dedup.list_pending() == []
    end

    test "a dismissed group reopens when a new copy appears (new evidence)" do
      insert(:track, content_sha256: "abc", rel_path: "a.mp3")
      insert(:track, content_sha256: "abc", rel_path: "b.mp3")

      {:ok, _} = Dedup.detect()
      [group] = Dedup.list_pending()
      {:ok, _} = Dedup.ignore_group(group.id)

      insert(:track, content_sha256: "abc", rel_path: "c.mp3")
      {:ok, _} = Dedup.detect()

      assert [reopened] = Dedup.list_pending()
      assert length(reopened.members) == 3
    end

    test "groups copies with the same title and duration when the artist differs or is blank" do
      insert(:track,
        content_sha256: "t1",
        norm_artist: "edson duarte",
        norm_title: "cha de aroeira",
        duration_ms: 154_000,
        rel_path: "x/a.mp3"
      )

      insert(:track,
        content_sha256: "t2",
        norm_artist: "",
        norm_title: "cha de aroeira",
        duration_ms: 155_200,
        rel_path: "_Inbox/b.mp3"
      )

      # Same title, another length: a different recording stays out.
      insert(:track,
        content_sha256: "t3",
        norm_artist: "luiz gonzaga",
        norm_title: "cha de aroeira",
        duration_ms: 190_000,
        rel_path: "y/c.mp3"
      )

      assert {:ok, %{exact: 0, fuzzy: 0, near: 0, title_duration: 1, tracks: 3}} =
               Dedup.detect()

      assert [%{match_type: :title_duration, members: [_, _]}] = Dedup.list_groups()
    end

    test "the title pass only sees tracks the stricter passes left over" do
      for {sha, path} <- [{"s1", "x/a.mp3"}, {"s2", "y/b.mp3"}] do
        insert(:track,
          content_sha256: sha,
          norm_artist: "chico buarque",
          norm_title: "sabia",
          duration_ms: 180_000,
          rel_path: path
        )
      end

      assert {:ok, %{fuzzy: 1, title_duration: 0}} = Dedup.detect()
    end
  end

  describe "obvious?/1" do
    defp pair(keeper_attrs, other_attrs) do
      base = [norm_artist: "a", norm_title: "t", duration_ms: 180_000, bpm_detected: 96.0]

      insert(
        :track,
        base ++
          [content_sha256: "k", bitrate_kbps: 320, rel_path: "MPB/k.mp3", genre_folder: "mpb"] ++
          keeper_attrs
      )

      insert(
        :track,
        base ++ [content_sha256: "o", bitrate_kbps: 128, rel_path: "_Inbox/o.mp3"] ++ other_attrs
      )

      {:ok, _} = Dedup.detect()
      [group] = Dedup.list_pending()
      group
    end

    test "same length and tempo, better keeper, nothing curated on the copy that leaves" do
      assert Dedup.obvious?(pair([], []))
    end

    test "an identical file is obvious without tempo" do
      assert Dedup.obvious?(
               pair([content_sha256: "same", bpm_detected: nil],
                 content_sha256: "same",
                 bpm_detected: nil
               )
             )
    end

    test "a different tempo is not obvious" do
      refute Dedup.obvious?(pair([], bpm_detected: 99.0))
    end

    test "a length more than a second apart is not obvious" do
      refute Dedup.obvious?(pair([], duration_ms: 182_000))
    end

    test "an unmeasured tempo is not obvious" do
      refute Dedup.obvious?(pair([], bpm_detected: nil))
    end

    test "curation only on the copy that leaves is not obvious" do
      refute Dedup.obvious?(pair([], rating: 8))
    end

    test "a DJ marker on the copy that leaves is not obvious" do
      manual = %{"ms" => 1000, "label" => "entra", "type" => "cue", "source" => "manual"}
      refute Dedup.obvious?(pair([], cue_points: [manual]))
    end

    test "an automatic marker on the copy that leaves stays obvious" do
      auto = %{"ms" => 1000, "label" => nil, "type" => "intro", "source" => "auto"}
      assert Dedup.obvious?(pair([], cue_points: [auto]))
    end

    test "a Soundcharts link only on the copy that leaves is not obvious" do
      song = insert(:soundcharts_song)
      refute Dedup.obvious?(pair([], soundcharts_song_id: song.id))
    end
  end

  describe "resolve_group/2 stale references" do
    test "a vanished group is an error, not a crash" do
      assert {:error, :group_not_found} =
               Dedup.resolve_group(Ecto.UUID.generate(), Ecto.UUID.generate())
    end

    test "a keeper outside the group is an error" do
      insert(:track, content_sha256: "abc", rel_path: "a.mp3")
      insert(:track, content_sha256: "abc", rel_path: "b.mp3")
      outsider = insert(:track, content_sha256: "zzz", rel_path: "c.mp3")

      {:ok, _} = Dedup.detect()
      [group] = Dedup.list_pending()

      assert {:error, :keeper_not_in_group} = Dedup.resolve_group(group.id, outsider.id)
    end
  end
end
