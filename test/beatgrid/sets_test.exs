defmodule Beatgrid.SetsTest do
  # async: false — export_m3u/1 writes under the (overridden) library root.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Library.Health
  alias Beatgrid.Sets

  setup :isolate_library_root

  defp track_with(camelot, bpm, attrs \\ []) do
    song = build(:soundcharts_song, camelot: camelot, tempo_bpm: bpm, energy: 0.5)
    insert(:track, Keyword.merge([soundcharts_song: song], attrs))
  end

  test "create, append in order, then remove with reindex" do
    {:ok, set} = Sets.create("Sunset")
    a = track_with("8A", 120.0)
    b = track_with("8A", 121.0)
    c = track_with("9A", 122.0)

    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)
    {:ok, _} = Sets.append(set, c)
    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id, c.id]

    :ok = Sets.remove(set, b)
    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, c.id]

    assert [%{name: "Sunset"}] = Sets.list()
  end

  test "append_many keeps the given order, skips members and announces the set once" do
    {:ok, set} = Sets.create("Baile")
    [a, b, c] = for bpm <- [120.0, 121.0, 122.0], do: track_with("8A", bpm)
    {:ok, _} = Sets.append(set, b)
    Sets.subscribe_set(set.id)

    assert {:ok, [%{id: first}, %{id: last}]} = Sets.append_many(set, [c, b, a])
    assert {first, last} == {c.id, a.id}
    assert Enum.map(Sets.tracks(set), & &1.id) == [b.id, c.id, a.id]
    assert_receive {:set_changed, _}
    refute_receive {:set_changed, _}, 20

    assert {:ok, []} = Sets.append_many(set, [a])
    refute_receive {:set_changed, _}, 20
  end

  test "duplicate copies the set with a fresh name and every entry preserved" do
    {:ok, orig} = Sets.create("Meu set bom")
    {:ok, _} = Sets.set_target_style(orig, "forro_roots")
    a = track_with("8A", 120.0)
    b = track_with("9A", 122.0)
    {:ok, _} = Sets.append(orig, a, "abertura")
    {:ok, _} = Sets.append(orig, b, "pico")
    {:ok, _} = Sets.connect(orig, b, %{"type" => "echo"})

    {:ok, copy} = Sets.duplicate(orig)

    assert copy.id != orig.id
    assert copy.name == "Meu set bom (cópia)"
    assert copy.target_style == "forro_roots"

    orig_entries = Sets.entries(orig)
    copy_entries = Sets.entries(copy)
    assert Enum.map(copy_entries, & &1.track.id) == Enum.map(orig_entries, & &1.track.id)
    assert Enum.map(copy_entries, & &1.position) == [1, 2]
    assert Enum.map(copy_entries, & &1.role) == ["abertura", "pico"]
    assert List.last(copy_entries).transition["type"] == "echo"

    # Editing the copy leaves the original untouched (it's a real backup).
    :ok = Sets.remove(copy, a)
    assert length(Sets.tracks(orig)) == 2
    assert length(Sets.tracks(copy)) == 1
  end

  test "a vanished request cannot interrupt the queue when the DJ picks Próxima" do
    {:ok, set} = Sets.create("Fila")
    track = insert(:track)
    Beatgrid.Repo.delete!(track)
    Sets.subscribe_set(set.id)

    assert {:error, %Beatgrid.Error{code: :track_not_found}} = Sets.play_next(set, track, nil)
    assert Sets.entries(set) == []
    refute_received {:set_changed, _}
  end

  test "play_next makes a track the Próxima right after the record on air, adding it when new" do
    {:ok, set} = Sets.create("Fila")
    [a, b, c, d] = for bpm <- [120.0, 121.0, 122.0, 123.0], do: track_with("8A", bpm)
    Enum.each([a, b, c], &Sets.append(set, &1))
    ids = fn -> Sets.tracks(set) |> Enum.map(& &1.id) end
    Sets.subscribe_set(set.id)

    # A member further down moves up to play right after the one on air (a).
    assert {:ok, 2} = Sets.play_next(set, c, a.id)
    assert ids.() == [a.id, c.id, b.id]
    assert_receive {:set_changed, _}

    # A record from the library joins the set as the Próxima.
    assert {:ok, 3} = Sets.play_next(set, d, c.id)
    assert ids.() == [a.id, c.id, d.id, b.id]

    # Moving an earlier member down still lands it right after the record on air.
    assert {:ok, 4} = Sets.play_next(set, a, b.id)
    assert ids.() == [c.id, d.id, b.id, a.id]

    # Nothing of the set on air: the Próxima is the first record.
    assert {:ok, 1} = Sets.play_next(set, b, nil)
    assert ids.() == [b.id, c.id, d.id, a.id]
    # Already the Próxima: nothing to do, the order stands.
    assert {:ok, 2} = Sets.play_next(set, c, b.id)
    assert ids.() == [b.id, c.id, d.id, a.id]
  end

  test "play_next resolves its anchor in the locked order when edits overtake the booth" do
    [a, b, c, d, e, request] = insert_list(6, :track)
    {:ok, set} = Sets.create_filled("Fila", [a, b, c, d, e])
    outgoing = Enum.at(Sets.tracks(set), 2)
    predecessors = [b.id, a.id]

    :ok = Sets.remove_block(set, [b.id, c.id])
    :ok = Sets.move(set, d, :top)

    assert {:ok, 3} = Sets.play_next(set, request, c.id, predecessors)
    entries = Sets.entries(set)
    assert Enum.map(entries, & &1.track.id) == [d.id, a.id, request.id, e.id]
    assert Sets.live_hint(entries, outgoing, predecessors).track.id == request.id
  end

  test "move :top and :bottom jump a track to the ends" do
    {:ok, set} = Sets.create("Reorder")
    a = track_with("8A", 120.0)
    b = track_with("8A", 121.0)
    c = track_with("8A", 122.0)
    Enum.each([a, b, c], &Sets.append(set, &1))

    ids = fn -> Sets.tracks(set) |> Enum.map(& &1.id) end
    assert ids.() == [a.id, b.id, c.id]

    :ok = Sets.move(set, c, :top)
    assert ids.() == [c.id, a.id, b.id]

    :ok = Sets.move(set, c, :bottom)
    assert ids.() == [a.id, b.id, c.id]
  end

  test "remix reorders the existing tracks along the arc, keeping the same set" do
    {:ok, set} = Sets.create("Remix")

    e = fn energy, attrs ->
      song = build(:soundcharts_song, camelot: "8A", tempo_bpm: 120.0, energy: energy)
      insert(:track, Keyword.merge([soundcharts_song: song, status: :present], attrs))
    end

    lo = e.(0.2, [])
    mid = e.(0.6, [])
    hi = e.(0.95, [])
    gold = e.(0.9, gold_manual: true)
    Enum.each([lo, hi, gold, mid], &Sets.append(set, &1))

    {:ok, _} = Sets.remix(set)
    entries = Sets.entries(set)

    # same tracks, now arc-shaped + connected
    assert MapSet.new(entries, & &1.track.id) == MapSet.new([lo.id, mid.id, hi.id, gold.id])
    assert [%{role: "abertura"} | _] = entries
    assert List.last(entries).role == "queda"
    assert Enum.all?(tl(entries), &(&1.transition && &1.transition["enabled"]))
  end

  test "remix keeps a legacy learned fire with its original outgoing record" do
    track = fn energy ->
      insert(:track,
        duration_ms: 200_000,
        soundcharts_song: build(:soundcharts_song, energy: energy)
      )
    end

    peak = track.(0.98)
    opening = track.(0.48)
    closing = track.(0.10)
    {:ok, set} = Sets.create("Virada antiga")
    {:ok, _} = Sets.append(set, peak)
    {:ok, _} = Sets.append(set, opening)
    legacy = %{"enabled" => true, "type" => "echo", "learned_from_ms" => 120_000}
    {:ok, _} = Sets.append_quiet(set, closing, nil, legacy)
    assert Sets.entry_after(set.id, opening.id).transition["from_ms"] == 120_000

    {:ok, _} = Sets.remix(set)
    assert Enum.map(Sets.tracks(set), & &1.id) == [opening.id, peak.id, closing.id]

    assert %{"type" => "echo", "from_ms" => 192_000} =
             Sets.entry_after(set.id, peak.id).transition

    :ok = Sets.move(set, opening, :down)
    assert Sets.entry_after(set.id, opening.id).transition["from_ms"] == 120_000
  end

  describe "a looping set" do
    setup do
      {:ok, set} = Sets.create("Volta")
      tracks = for bpm <- [120.0, 121.0, 122.0], do: track_with("8A", bpm, duration_ms: 200_000)
      for track <- tracks, do: {:ok, _} = Sets.append(set, track)
      %{set: set, tracks: tracks}
    end

    test "the last entry leads back into the first with an automatic passage", %{
      set: set,
      tracks: [first, second, last]
    } do
      assert Sets.entry_after(set.id, last.id) == nil

      first_id = first.id

      assert %{track: %{id: ^first_id}, position: 1, transition: %{"enabled" => true} = passage} =
               Sets.entry_after(set.id, last.id, nil, loop: true)

      assert passage["type"] == Sets.suggest_transition(last, first)["type"]
      assert is_integer(passage["from_ms"])
      assert Sets.entry_after(set.id, first.id, nil, loop: true).track.id == second.id
    end

    test "a refreshed queue loops too, also after the playing record left the set", %{
      set: set,
      tracks: [first, _second, last]
    } do
      entries = Sets.entries(set)
      assert Sets.live_hint(entries, last, nil) == nil
      assert Sets.live_hint(entries, last, nil, loop: true).track.id == first.id

      :ok = Sets.remove(set, last)
      survivors = Sets.entries(set)
      predecessors = survivors |> Enum.map(& &1.track.id) |> Enum.reverse()
      assert Sets.live_hint(survivors, last, predecessors) == nil
      assert Sets.live_hint(survivors, last, predecessors, loop: true).track.id == first.id
    end

    test "a one-record set never arms itself as its own next record" do
      {:ok, solo} = Sets.create("Solo")
      only = track_with("8A", 120.0)
      {:ok, _} = Sets.append(solo, only)

      assert Sets.entry_after(solo.id, only.id, nil, loop: true) == nil
      assert Sets.live_hint(Sets.entries(solo), only, nil, loop: true) == nil
    end
  end

  test "remix varies the order across clicks" do
    {:ok, set} = Sets.create("Vary")
    for i <- 0..9, do: Sets.append(set, track_with("8A", 118.0 + i))

    orders =
      for _ <- 1..20 do
        {:ok, _} = Sets.remix(set)
        Sets.tracks(set) |> Enum.map(& &1.id)
      end

    assert orders |> Enum.uniq() |> length() > 1
  end

  test "remix puts the strongest track in the middle, never at the edges" do
    {:ok, set} = Sets.create("Peak")

    e = fn energy, attrs ->
      song = build(:soundcharts_song, camelot: "8A", tempo_bpm: 120.0, energy: energy)
      insert(:track, Keyword.merge([soundcharts_song: song, status: :present], attrs))
    end

    star = e.(0.98, gold_manual: true)
    others = for _ <- 1..10, do: e.(0.3, [])
    Enum.each([star | others], &Sets.append(set, &1))
    n = 11

    positions =
      for _ <- 1..15 do
        {:ok, _} = Sets.remix(set)
        Sets.tracks(set) |> Enum.map(& &1.id) |> Enum.find_index(&(&1 == star.id))
      end

    # the standout never opens/closes the set and sits around the middle
    refute Enum.any?(positions, &(&1 <= 1 or &1 >= n - 2))
    avg = Enum.sum(positions) / length(positions)
    assert avg > n * 0.3 and avg < n * 0.7
  end

  test "the next present member skips what cannot play and follows a reorder" do
    {:ok, set} = Sets.create("Chain")
    current = insert(:track, status: :quarantined)
    missing = insert(:track, status: :missing)
    playable = insert(:track, status: :present)
    for track <- [current, missing, playable], do: {:ok, _} = Sets.append(set, track)

    assert Sets.next_present_after(set.id, current.id).id == playable.id
    assert Sets.next_present_after(set.id, playable.id) == nil
    assert Sets.next_present_after(set.id, Ecto.UUID.generate()) == nil
    assert Sets.next_present_after(set.id, "not-a-member") == nil

    for _step <- 1..2, do: :ok = Sets.move(set, playable, :up)
    assert Sets.next_present_after(set.id, current.id) == nil
  end

  test "next_candidates suggests compatible tracks not already in the set" do
    {:ok, set} = Sets.create("X")
    seed = track_with("8A", 120.0)
    compat = track_with("8A", 120.5)
    {:ok, _} = Sets.append(set, seed)

    cand_ids = set |> Sets.next_candidates(limit: 10) |> Enum.map(& &1.track.id)
    assert compat.id in cand_ids
    refute seed.id in cand_ids

    {:ok, _} = Sets.append(set, compat)
    refute compat.id in (set |> Sets.next_candidates(limit: 10) |> Enum.map(& &1.track.id))
  end

  test "next_candidates threads weights + filters into the ranking" do
    {:ok, set} = Sets.create("Console")
    prev = track_with("8A", 120.0)
    {:ok, _} = Sets.append(set, prev)
    bpm_match = track_with("11A", 121.0)
    key_match = track_with("8A", 150.0)

    ids =
      Sets.next_candidates(set,
        weights: %{style: 0, harmony: 0, intensity: 0, bpm: 100, rating: 0},
        bpm_min: 110,
        bpm_max: 130,
        limit: 10
      )
      |> Enum.map(& &1.track.id)

    assert bpm_match.id in ids
    refute key_match.id in ids
  end

  test "move reorders a track up and down, clamping at the edges" do
    {:ok, set} = Sets.create("Reorder")
    a = track_with("8A", 120.0)
    b = track_with("8A", 121.0)
    c = track_with("9A", 122.0)
    for t <- [a, b, c], do: Sets.append(set, t)

    ids = fn -> Enum.map(Sets.tracks(set), & &1.id) end

    :ok = Sets.move(set, b, :up)
    assert ids.() == [b.id, a.id, c.id]

    :ok = Sets.move(set, b, :down)
    assert ids.() == [a.id, b.id, c.id]

    # moving the first one up is a no-op
    :ok = Sets.move(set, a, :up)
    assert ids.() == [a.id, b.id, c.id]
  end

  test "set_target_style anchors the set's style" do
    {:ok, set} = Sets.create("Roots")
    assert {:ok, set} = Sets.set_target_style(set, "forro_roots")
    assert Sets.get(set.id).target_style == "forro_roots"
  end

  test "suggest_opening ranks tracks for an empty set without a previous track" do
    {:ok, set} = Sets.create("Opener")
    a = track_with("8A", 120.0)

    ids = set |> Sets.suggest_opening(limit: 5) |> Enum.map(& &1.track.id)
    assert a.id in ids
  end

  test "fill_section appends N tracks tagged with the role, excluding members" do
    {:ok, set} = Sets.create("Pico")
    seed = track_with("8A", 120.0)
    track_with("8A", 120.5)
    track_with("8A", 121.0)
    {:ok, _} = Sets.append(set, seed)

    {:ok, _} = Sets.fill_section(set, "pico", 2)

    entries = Sets.entries(set)
    assert [_, _, _] = entries
    appended = Enum.filter(entries, &(&1.track.id != seed.id))
    assert [_, _] = appended
    assert Enum.all?(appended, &(&1.role == "pico"))

    for [a, b] <- Enum.chunk_every(entries, 2, 1, :discard) do
      expected = Sets.suggest_transition(a.track, b.track, b.position)
      assert Map.take(b.transition || %{}, Map.keys(expected)) == expected
    end
  end

  test "nothing the app picks seats a recording the booth refuses" do
    playable = track_with("8A", 120.0)

    broken = [
      track_with("8A", 120.0, integrity_status: :missing_file),
      track_with("8A", 120.0, integrity_status: :corrupt),
      track_with("8A", 120.0, integrity_status: :ok, quality_issues: [:corrupt])
    ]

    assert Enum.all?(broken, &Health.blocking_problem/1)
    {:ok, set} = Sets.create("Baile")

    assert [%{track: %{id: id}}] = Sets.next_candidates(set)
    assert id == playable.id
    assert [%{track: %{id: ^id}}] = Sets.suggest_opening(set)

    {:ok, _} = Sets.auto_fill(set, count: 4)
    assert Enum.map(Sets.tracks(set), & &1.id) == [id]

    {:ok, _} = Sets.plan(set, %{"mode" => "tracks", "track_count" => "4"})
    assert Enum.map(Sets.tracks(set), & &1.id) == [id]
  end

  test "auto_fill greedily extends the set harmonically" do
    {:ok, set} = Sets.create("Auto")
    seed = track_with("8A", 120.0)
    track_with("8A", 120.5)
    track_with("8A", 121.0)
    {:ok, _} = Sets.append(set, seed)

    {:ok, _} = Sets.auto_fill(set, count: 2)
    assert [_, _, _] = Sets.tracks(set)
  end

  test "plan_presets exposes configurable long-set directions" do
    presets = Sets.plan_presets()

    assert Enum.map(presets, & &1.key) == [
             "forro_roots_marathon",
             "roots_to_forro_mpb",
             "roots_to_classic",
             "forro_orbit",
             "mpb_set",
             "custom"
           ]

    roots = Enum.find(presets, &(&1.key == "forro_roots_marathon"))
    assert roots.target_style == "forro_roots"
    assert "mpb" in roots.exclude_styles
    assert roots.max_tracks >= 180
  end

  test "plan_set with the roots marathon preset keeps MPB out of the plan" do
    {:ok, set} = Sets.create("Roots Marathon")

    for i <- 0..11 do
      track_with("8A", 118.0 + i, genre_folder: "forro_roots", tag_title: "Roots #{i}")
    end

    for i <- 0..5 do
      track_with("8A", 119.0 + i, genre_folder: "mpb", tag_title: "MPB #{i}")
      track_with("8A", 119.0 + i, genre_folder: "forro_mpb", tag_title: "Forro MPB #{i}")
    end

    assert {:ok, _set} =
             Sets.plan(set, %{
               "preset" => "forro_roots_marathon",
               "mode" => "tracks",
               "track_count" => "10"
             })

    entries = Sets.entries(set)
    assert length(entries) == 10
    assert Enum.all?(entries, &(&1.track.genre_folder == "forro_roots"))
  end

  test "plan_set with a transition preset changes the style target across the set" do
    {:ok, set} = Sets.create("Transition")

    for i <- 0..7 do
      track_with("8A", 118.0 + i, genre_folder: "forro_roots", tag_title: "Roots #{i}")
      track_with("8A", 119.0 + i, genre_folder: "forro_mpb", tag_title: "Forro MPB #{i}")
      track_with("8A", 120.0 + i, genre_folder: "mpb", tag_title: "MPB #{i}")
    end

    assert {:ok, _set} =
             Sets.plan(set, %{
               "preset" => "roots_to_forro_mpb",
               "mode" => "tracks",
               "track_count" => "12"
             })

    genres = set |> Sets.entries() |> Enum.map(& &1.track.genre_folder)
    # The preset bans mpb outright and walks the style journey roots → forro_mpb.
    refute "mpb" in genres
    # The opening slot has no previous track, so its score is style-pure → roots.
    assert hd(genres) == "forro_roots"

    {first_half, second_half} = Enum.split(genres, 6)
    roots = &Enum.count(&1, fn g -> g == "forro_roots" end)
    mpb = &Enum.count(&1, fn g -> g == "forro_mpb" end)
    assert roots.(first_half) >= mpb.(first_half)
    assert mpb.(second_half) >= roots.(second_half)
  end

  test "plan_set builds an arc-shaped, fully-connected set of the requested size" do
    {:ok, set} = Sets.create("Planned")
    {:ok, set} = Sets.set_target_style(set, "forro_roots")

    # Plenty of candidates so no slot runs dry; varied BPM/key + intro/outro
    # markers so connections become real DJ transitions.
    for i <- 0..19 do
      track_with("8A", 118.0 + i,
        genre_folder: "forro_roots",
        cue_points: [
          %{"ms" => 2_000, "type" => "intro", "source" => "auto"},
          %{"ms" => 150_000, "type" => "outro", "source" => "auto"}
        ]
      )
    end

    assert {:ok, _set} = Sets.plan(set, %{"mode" => "tracks", "track_count" => "12"})

    entries = Sets.entries(set)
    assert length(entries) == 12
    assert [%{role: "abertura"} | _] = entries
    assert List.last(entries).role == "queda"
    assert Enum.all?(entries, &(&1.role in ~w(abertura pico respiro queda)))
    # Every consecutive pair is connected.
    assert Enum.all?(tl(entries), &(&1.transition && &1.transition["enabled"]))
  end

  test "arc_series returns energy + bpm + role per entry, in order" do
    {:ok, set} = Sets.create("Arc")
    s_1 = insert(:soundcharts_song, camelot: "8A", tempo_bpm: 120.0, energy: 0.9)
    s_2 = insert(:soundcharts_song, camelot: "8A", tempo_bpm: 100.0, energy: 0.3)
    t_1 = insert(:track, soundcharts_song_id: s_1.id, status: :present)
    t_2 = insert(:track, soundcharts_song_id: s_2.id, status: :present)
    {:ok, _} = Sets.append(set, t_1, "pico")
    {:ok, _} = Sets.append(set, t_2, "respiro")

    assert [
             %{role: "pico", energy: e_1, bpm: 120.0},
             %{role: "respiro", energy: e_2, bpm: 100.0}
           ] = Sets.arc_series(set)

    assert_in_delta e_1, 0.9, 0.001
    assert_in_delta e_2, 0.3, 0.001

    displayed = Sets.entries(set)
    :ok = Sets.remove(set, t_2)
    assert Enum.map(Sets.arc_series(displayed), & &1.bpm) == [120.0, 100.0]
    assert Enum.map(Sets.arc_series(set), & &1.bpm) == [120.0]
  end

  @tag :tmp_dir
  test "exporting from a stale editor uses the current name and preserves the last export after deletion",
       %{tmp_dir: root} do
    {:ok, set} = Sets.create("Rascunho")
    {:ok, _} = Sets.append(set, track_with("8A", 118.0, tag_title: "Baião"))
    {:ok, renamed} = Sets.rename(set, "Baile")
    assert {:ok, %{path: path, skipped: 0}} = Sets.export_m3u(set)
    assert path == Path.join([root, "_Sets", "Baile.m3u"])
    content = File.read!(path)
    assert content =~ "Baião"

    {:ok, _} = Sets.delete(renamed)
    assert {:error, %Beatgrid.Error{code: :set_not_found}} = Sets.export_m3u(renamed)
    assert File.read!(path) == content
  end

  @tag :tmp_dir
  test "export_m3u writes an .m3u with EXTINF + absolute paths under _Sets", %{tmp_dir: root} do
    {:ok, set} = Sets.create("My Set")

    t =
      track_with("8A", 120.0,
        rel_path: "MPB/song.mp3",
        filename: "song.mp3",
        tag_artist: "Jobim",
        tag_title: "Wave",
        duration_ms: 180_000
      )

    {:ok, _} = Sets.append(set, t)

    assert {:ok, %{path: path, skipped: 0}} = Sets.export_m3u(set)
    assert path == Path.join([root, "_Sets", "My Set.m3u"])

    body = File.read!(path)
    assert body =~ "#EXTM3U"
    assert body =~ "#EXTINF:180,Jobim - Wave"
    assert body =~ Path.join(root, "MPB/song.mp3")
  end

  @tag :tmp_dir
  test "line breaks in local paths occupy one entry and retain playback order", %{tmp_dir: root} do
    paths = ["MPB/São João #1?.mp3", "Baião/Café\n100%20 #2?.mp3", "MPB/Tarde\rfria.mp3"]

    tracks =
      for rel <- paths do
        path = Path.join(root, rel)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, rel)
        insert(:track, rel_path: rel, filename: Path.basename(path))
      end

    {:ok, first} = Sets.create_filled("São João", tracks)
    {:ok, second} = Sets.create_filled("São João", [hd(tracks)])
    assert {:ok, %{path: a, skipped: 0, uses_file_uri?: true}} = Sets.export_m3u(first)
    assert {:ok, %{path: b, skipped: 0, uses_file_uri?: false}} = Sets.export_m3u(second)
    refute a == b

    [plain, newline, carriage] =
      a
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "#"))

    assert plain == Path.join(root, hd(paths))
    assert File.read!(b) =~ plain
    assert newline =~ "%0A100%2520%20%232%3F.mp3"
    assert carriage =~ "%0D"

    for {entry, rel} <- Enum.zip([newline, carriage], tl(paths)) do
      assert %URI{scheme: "file", path: encoded, query: nil, fragment: nil} = URI.parse(entry)
      assert File.read!(URI.decode(encoded)) == rel
    end
  end

  @tag :tmp_dir
  test "export_m3u lists only present tracks and counts the ones left out", %{tmp_dir: root} do
    {:ok, set} = Sets.create("Baile")
    {:ok, _} = Sets.append(set, track_with("8A", 118.0, rel_path: "MPB/aqui.mp3"))
    gone = track_with("8A", 118.0, rel_path: "MPB/sumiu.mp3")
    {:ok, _} = Sets.append(set, gone)
    gone |> Ecto.Changeset.change(status: :quarantined) |> Repo.update!()

    assert {:ok, %{path: path, skipped: 1}} = Sets.export_m3u(set)
    body = File.read!(path)
    assert body =~ Path.join(root, "MPB/aqui.mp3")
    refute body =~ "sumiu.mp3"
  end

  @tag :tmp_dir
  test "two sets with the same name export to two files", %{tmp_dir: root} do
    {:ok, first} = Sets.create("Novo set")
    {:ok, second} = Sets.create("Novo set")

    assert {:ok, %{path: a}} = Sets.export_m3u(first)
    assert {:ok, %{path: b}} = Sets.export_m3u(second)
    assert a != b
    assert Path.dirname(a) == Path.join(root, "_Sets")
    assert Path.basename(b) == "Novo set · #{String.slice(second.id, -6, 6)}.m3u"
  end

  @tag :tmp_dir
  test "case and Unicode aliases export distinct recordings on the DJ's filesystem", %{
    tmp_dir: root
  } do
    {:ok, first} = Sets.create("São João")
    {:ok, second} = Sets.create("SA\u0303O JOA\u0303O")
    {:ok, _} = Sets.append(first, track_with("8A", 110.0, rel_path: "MPB/primeira.mp3"))
    {:ok, _} = Sets.append(second, track_with("9A", 120.0, rel_path: "MPB/segunda.mp3"))

    assert {:ok, %{path: a}} = Sets.export_m3u(first)
    assert {:ok, %{path: b}} = Sets.export_m3u(second)
    assert Path.basename(a) == "#{first.name} · #{String.slice(first.id, -6, 6)}.m3u"
    assert File.read!(a) =~ Path.join(root, "MPB/primeira.mp3")
    assert File.read!(b) =~ Path.join(root, "MPB/segunda.mp3")
  end

  @tag :tmp_dir
  test "a set named after another set's exported filename leaves that playlist intact" do
    {:ok, owner} = Sets.create("Baile")
    {:ok, _homonym} = Sets.create("Baile")
    {:ok, _} = Sets.append(owner, track_with("8A", 110.0, rel_path: "MPB/dono.mp3"))
    assert {:ok, %{path: original}} = Sets.export_m3u(owner)
    original_body = File.read!(original)

    {:ok, namesake} = Sets.create(Path.basename(original, ".m3u"))
    assert {:ok, %{path: other}} = Sets.export_m3u(namesake)
    assert other != original
    assert File.read!(original) == original_body
    assert File.read!(other) == "#EXTM3U\n"
    assert {:ok, %{path: ^original}} = Sets.export_m3u(owner)
  end

  describe "replace/3" do
    test "replacing the outgoing recording cannot borrow its legacy fire time" do
      {:ok, set} = Sets.create("Outra gravação")
      [old, incoming, replacement] = for _ <- 1..3, do: insert(:track, duration_ms: 200_000)
      {:ok, _} = Sets.append(set, old)
      legacy = %{"enabled" => true, "type" => "echo", "learned_from_ms" => 120_000}
      {:ok, _} = Sets.append_quiet(set, incoming, nil, legacy)

      assert Sets.entry_after(set.id, old.id).transition["from_ms"] == 120_000
      assert {:ok, _} = Sets.replace(set, old, replacement)

      assert %{"type" => "echo", "from_ms" => 192_000} =
               Sets.entry_after(set.id, replacement.id).transition

      assert {:ok, _} = Sets.replace(set, replacement, old)
      assert Sets.entry_after(set.id, old.id).transition["from_ms"] == 120_000
    end

    test "another recording takes the seat; role and the DJ's choices stay, measurements go" do
      {:ok, set} = Sets.create("Baile")
      [a, old, c, new] = for _ <- 1..4, do: insert(:track)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, old, "pico")
      {:ok, _} = Sets.append(set, c)

      {:ok, _} = Sets.connect(set, old, %{"type" => "echo"})

      Sets.subscribe_set(set.id)
      assert {:ok, _seat} = Sets.replace(set, old, new)
      assert_receive {:set_changed, _}

      assert [%{track: %{id: a_id}}, seat, %{track: %{id: c_id}}] = Sets.entries(set)
      assert {a_id, c_id} == {a.id, c.id}
      assert seat.track.id == new.id
      assert seat.position == 2
      assert seat.role == "pico"
      assert seat.transition == %{"enabled" => true, "type" => "echo"}
    end

    test "a suggested pair stays a suggestion for the new recording and keeps its ending" do
      {:ok, set} = Sets.create("Baile")
      [a, old, new] = for _ <- 1..3, do: insert(:track, duration_ms: 200_000)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, old)
      {:ok, _} = Sets.connect_all(set)
      assert %{"finish_at_end" => true} = Sets.entry_after(set.id, a.id).transition

      assert {:ok, _seat} = Sets.replace(set, old, new)

      assert %{"finish_at_end" => true, "from_ms" => 200_000, "reason" => reason} =
               Sets.entry_after(set.id, a.id).transition

      assert is_binary(reason)
    end

    test "a recording already in the set, or a seat that is gone, changes nothing" do
      {:ok, set} = Sets.create("Baile")
      [a, b, outsider] = for _ <- 1..3, do: insert(:track)
      {:ok, _} = Sets.append(set, a)
      {:ok, _} = Sets.append(set, b)

      assert {:error, %Beatgrid.Error{code: :already_in_set}} = Sets.replace(set, a, b)
      assert {:error, %Beatgrid.Error{code: :track_not_in_set}} = Sets.replace(set, outsider, a)
      assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
    end
  end
end
