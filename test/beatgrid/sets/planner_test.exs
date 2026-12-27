defmodule Beatgrid.Sets.PlannerTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Sets
  alias Beatgrid.Sets.{PlanConfig, Planner}

  defp track(attrs) do
    {song_attrs, track_attrs} = Keyword.split(attrs, [:camelot, :tempo_bpm, :energy])

    song =
      build(
        :soundcharts_song,
        Keyword.merge([camelot: "8A", tempo_bpm: 120.0, energy: 0.6], song_attrs)
      )

    insert(
      :track,
      Keyword.merge(
        [soundcharts_song: song, status: :present, genre_folder: "forro"],
        track_attrs
      )
    )
  end

  defp plan(set, params), do: Sets.plan(set, params)

  setup do
    for i <- 1..30, do: track(tag_artist: "Artist #{i}", tag_title: "Song #{i}")
    {:ok, set} = Sets.create("Set")
    %{set: set}
  end

  test "a whole plan broadcasts exactly once after all tracks are written", %{set: set} do
    id = set.id
    Sets.subscribe_set(id)

    assert {:ok, %{entries: [], order: order}} =
             plan(set, %{"mode" => "tracks", "track_count" => "12"})

    assert order == Enum.map(Sets.tracks(set), & &1.id)

    assert_receive {:set_changed, ^id}, 500
    assert length(Sets.entries(set)) == 12
    refute_receive {:set_changed, ^id}, 100
  end

  test "candidate fetching hits the tracks table a fixed number of times, not once per slot",
       %{set: set} do
    test_pid = self()
    handler_id = "planner-query-count-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:beatgrid, :repo, :query],
        fn _event, _measurements, meta, _config ->
          # Handlers run in the emitting process — only count THIS test's queries
          # (async siblings emit from their own processes).
          if self() == test_pid, do: send(test_pid, {:repo_query, meta.query})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "2"})
    small = drain_queries([])

    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "8", "fill_mode" => "replace"})
    large = drain_queries([])

    assert small == [:lock, :pool, :clear] ++ List.duplicate(:append, 2)
    assert large == [:lock, :pool, :clear] ++ List.duplicate(:append, 8)
  end

  defp drain_queries(acc) do
    receive do
      {:repo_query, q} ->
        kind =
          cond do
            q =~ ~s(FROM "rec_sets") and q =~ "FOR UPDATE" -> :lock
            String.starts_with?(q, "SELECT") and q =~ ~s(FROM "tracks") -> :pool
            String.starts_with?(q, ~s(DELETE FROM "rec_set_tracks")) -> :clear
            String.starts_with?(q, ~s(INSERT INTO "rec_set_tracks")) -> :append
            true -> nil
          end

        drain_queries(if(kind, do: [kind | acc], else: acc))
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "the planner yields ordered choices without mutating memberships or broadcasting", %{
    set: set
  } do
    seed = track(tag_title: "Seed")
    {:ok, _} = Sets.append(set, seed)
    before = Sets.entries(set)
    id = set.id
    Sets.subscribe_set(id)

    config =
      PlanConfig.from_params(%{"mode" => "tracks", "track_count" => "3", "fill_mode" => "append"})

    assert {:ok, selections} = Planner.selections(set, config)

    assert [{previous, first, _}, {next_previous, second, _}, {last_previous, third, _}] =
             Enum.to_list(selections)

    assert {previous.id, next_previous.id, last_previous.id} == {seed.id, first.id, second.id}
    assert MapSet.size(MapSet.new([seed.id, first.id, second.id, third.id])) == 4
    assert Sets.entries(set) == before
    refute_receive {:set_changed, ^id}, 100
  end

  test "two recordings of one song never share a plan, nor join the one already in the set", %{
    set: set
  } do
    song = fn title, attrs ->
      track(
        [tag_artist: "Gonzaga", norm_artist: "gonzaga", tag_title: title, rating: 10] ++ attrs
      )
    end

    seated = song.("Asa Branca", [])
    song.("Asa Branca (Ao Vivo)", [])
    xotes = for title <- ["Xote", "Xote", "Xote (Ao Vivo)"], do: song.(title, [])
    ids = MapSet.new(xotes, & &1.id)
    {:ok, _} = Sets.append(set, seated)

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "60", "fill_mode" => "append"})

    planned = Sets.tracks(set)
    assert Enum.count(planned, &(&1.tag_title =~ "Asa Branca")) == 1
    assert Enum.count(planned, &(&1.id in ids)) == 1
    assert length(planned) == 32
    assert List.last(Sets.entries(set)).role == "queda"
  end

  test "a remix keeps both recordings of a song the DJ put in the set", %{set: set} do
    both =
      for title <- ["Xote", "Xote (Ao Vivo)"],
          do: track(tag_artist: "Gonzaga", norm_artist: "gonzaga", tag_title: title)

    {:ok, [_, _]} = Sets.append_many(set, both)
    {:ok, _} = Sets.remix(set)
    assert length(Sets.tracks(set)) == 2
  end

  test "a DJ's opening tag brings a fitting warm-up forward in the full candidate pool", %{
    set: set
  } do
    opener = track(tags: ["Abertura"], energy: 0.62, genre_folder: "ensaio")
    for n <- 1..7, do: track(tag_title: "Pista #{n}", energy: 0.7, genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "3", "allow_styles" => ["ensaio"]})

    assert [%{track: %{id: id}, role: "abertura"} | _] = Sets.entries(set)
    assert id == opener.id
  end

  test "an embedded lyric line can connect two tracks outside the initial shortlist", %{set: set} do
    seed =
      track(
        raw_tags: %{"lyrics-por" => "Abri a janela de manhã\nO jardim respondeu"},
        genre_folder: "ensaio"
      )

    {:ok, _} = Sets.append(set, seed)

    answer =
      track(
        raw_tags: %{"LYRICS" => "[00:14.50]ABRI a janela de manhã!"},
        genre_folder: "ensaio",
        energy: 0.62
      )

    for n <- 1..7 do
      track(
        tag_title: "Abri a janela de manhã #{n}",
        personal_note: "Abri a janela de manhã",
        genre_folder: "ensaio",
        energy: 0.7
      )
    end

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "allow_styles" => ["ensaio"]
      })

    assert [_, next, following] = Sets.entries(set)
    assert next.track.id == answer.id
    assert next.transition["reason"] =~ "verso em comum nas letras do arquivo"
    refute following.transition["reason"] =~ "verso em comum"
  end

  test "a close musical tie can move around the Camelot wheel without forcing every pick to match",
       %{set: set} do
    {:ok, _} = Sets.append(set, track(camelot: "12A"))
    neighbor = track(camelot: "1A", genre_folder: "ensaio")
    for _ <- 1..7, do: track(camelot: "6B", rating: 1, genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "allow_styles" => ["ensaio"]
      })

    assert Enum.at(Sets.tracks(set), 1).id == neighbor.id
  end

  test "harmonic planning allows a rated relative major to lead an equally fitting same-key pool",
       %{set: set} do
    {:ok, _} = Sets.append(set, track(camelot: "8A"))
    relative = track(camelot: "8B", rating: 10, genre_folder: "ensaio")
    for _ <- 1..7, do: track(camelot: "8A", genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "allow_styles" => ["ensaio"],
        "match_keys" => "true"
      })

    assert Enum.at(Sets.tracks(set), 1).id == relative.id
  end

  test "a timed vocal answer outranks an untimed verse or a curator's shared theme", %{set: set} do
    phrase = "A praça acendeu"
    line = %{"lyrics" => "Hoje a praça se acendeu"}
    cue = fn ms -> %{"type" => "vocal", "source" => "manual", "label" => phrase, "ms" => ms} end

    seed =
      track(
        duration_ms: 150_000,
        cue_points: [cue.(137_000)],
        raw_tags: line,
        tags: ["Tema: Carnaval"]
      )

    {:ok, _} = Sets.append(set, seed)
    vocal = track(duration_ms: 180_000, cue_points: [cue.(13_000)], genre_folder: "ensaio")
    verse = track(raw_tags: line, genre_folder: "ensaio")
    theme = track(personal_note: "Tema: carnaval", genre_folder: "ensaio")
    title = track(tag_title: "A praça acendeu", personal_note: phrase, genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "allow_styles" => ["ensaio"]
      })

    assert [_, next, _] = Sets.entries(set)
    assert next.track.id == vocal.id
    assert next.transition["reason"] =~ phrase

    assert Sets.suggest_transition(seed, verse)["reason"] =~ "verso em comum"

    assert Sets.suggest_transition(seed, theme)["reason"] =~
             "Tema marcado nas duas faixas: Carnaval."

    refute Sets.suggest_transition(seed, title)["reason"] =~ ~r/verso|frase|tema/i
  end

  test "artist spread checks beyond five tracks by the same artist before repeating one", %{
    set: set
  } do
    {:ok, _} = Sets.append(set, track(tag_artist: "Trio da Casa"))
    for _ <- 1..7, do: track(tag_artist: "Trio da Casa", rating: 10, genre_folder: "ensaio")
    guest = track(tag_artist: "Convidado", genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "allow_styles" => ["ensaio"],
        "avoid_artist_repeat" => "true"
      })

    assert [_, next, fallback] = Sets.tracks(set)
    assert next.id == guest.id and fallback.tag_artist == "Trio da Casa"
  end

  test "extending a rising set builds tempo inside the unfinished trio and records its intention",
       %{set: set} do
    opener = track(tempo_bpm: 120.0)
    {:ok, _} = Sets.append(set, opener)
    for _ <- 1..5, do: track(tempo_bpm: 120.0, genre_folder: "ensaio")
    second = track(tempo_bpm: 124.0, genre_folder: "ensaio")
    third = track(tempo_bpm: 128.0, genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "5",
        "fill_mode" => "append",
        "arc_shape" => "rise",
        "allow_styles" => ["ensaio"]
      })

    entries = Sets.entries(set)
    assert Enum.map(Enum.take(entries, 3), & &1.track.id) == [opener.id, second.id, third.id]

    assert [%{intent: "Subida", contour: "Andamento em subida", positions: [1, 2, 3]}, _] =
             Sets.trios(entries)
  end

  test "summaries distinguish high and low runs, a return in tempo and a partial trio", %{
    set: set
  } do
    bpms = [110, 110, 110, 115, 115, 115, 100, 109, 99, 108]
    energies = [0.86, 0.91, 0.88, 0.32, 0.34, 0.31, 0.5, 0.5, 0.5, 0.5]

    for {bpm, energy} <- Enum.zip(bpms, energies) do
      {:ok, _} = Sets.append(set, track(tempo_bpm: bpm * 1.0, energy: energy))
    end

    assert [
             %{intent: nil, contour: "Três faixas de energia alta"},
             %{intent: nil, contour: "Três faixas de energia baixa"},
             %{intent: nil, contour: "Acelera e volta"},
             %{positions: [10], intent: nil, contour: "Trio incompleto"}
           ] = Sets.trios(Sets.entries(set))
  end

  test "a new trio stays within reach of the outgoing tempo when both starts have partners", %{
    set: set
  } do
    for _ <- 1..3, do: Sets.append(set, track(tempo_bpm: 92.0))
    for bpm <- [92, 94, 96], do: track(tempo_bpm: bpm * 1.0, energy: 0.05, genre_folder: "ponte")

    for bpm <- [145, 147, 149],
        do: track(tempo_bpm: bpm * 1.0, energy: 0.93, genre_folder: "ponte")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "3",
        "fill_mode" => "append",
        "arc_shape" => "rise",
        "allow_styles" => ["ponte"]
      })

    assert Enum.map(Enum.drop(Sets.tracks(set), 3), &Beatgrid.Library.effective(&1).bpm)
           |> Enum.sort() == [92.0, 94.0, 96.0]
  end

  test "a depleted reference uses its last nearby record before the single unavoidable tempo change",
       %{
         set: set
       } do
    for bpm <- [91.0, 90.0, 89.0], do: Sets.append(set, track(tempo_bpm: bpm))
    isolated = track(tempo_bpm: 86.0, genre_folder: "ensaio")
    for bpm <- [121.0, 123.0, 125.0], do: track(tempo_bpm: bpm, genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "4",
        "fill_mode" => "append",
        "arc_shape" => "steady",
        "allow_styles" => ["ensaio"]
      })

    added = Enum.drop(Sets.tracks(set), 3)
    assert hd(added).id == isolated.id
    assert Enum.all?(tl(added), &(Beatgrid.Library.effective(&1).bpm >= 121))
  end

  test "an unavoidable tempo change uses the smallest measured jump even when a distant track scores better",
       %{set: set} do
    {:ok, _} = Sets.append(set, track(tempo_bpm: 95.0))
    nearest = track(tempo_bpm: 112.0, energy: 0.1, genre_folder: "lacuna")
    track(tempo_bpm: 155.0, energy: 0.9, rating: 10, genre_folder: "lacuna")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => 2,
        "fill_mode" => "append",
        "prioritize_rating" => true,
        "allow_styles" => ["lacuna"]
      })

    assert Enum.at(Sets.tracks(set), 1).id == nearest.id
  end

  test "remix ranks only its records, links the tagged opening to a matching verse and phrases its trios" do
    lyrics = %{"lyrics" => "A lua rodou no terreiro"}
    opener = track(tempo_bpm: 100.0, tags: ["Abertura"], raw_tags: lyrics)
    answer = track(tempo_bpm: 103.0, raw_tags: lyrics)
    slow = [opener, answer, track(tempo_bpm: 105.0)]
    fast = for bpm <- [148, 149, 151], do: track(tempo_bpm: bpm * 1.0)
    pool = slow ++ fast

    for seed <- [9, 27] do
      :rand.seed(:exsss, {seed, 2, 5})
      picks = Planner.remix_selections(pool, nil) |> Enum.to_list()
      assert [{nil, ^opener, _, 1, nil}, {^opener, ^answer, _, 2, nil} | _] = picks
      assert MapSet.new(picks, fn {_, t, _, _, _} -> t.id end) == MapSet.new(pool, & &1.id)

      for group <- Enum.chunk_every(picks, 3) do
        [{_, a, _, _, _}, {_, b, _, _, _}, {_, _, _, _, trio}] = group
        assert trio["from"] == [a.id, b.id]
      end
    end
  end

  test "remixing an entire tempo ladder saves its only bridge tracks for when the set crosses them" do
    pool =
      for bpm <- [90, 99, 109, 120, 132, 145] do
        track(tempo_bpm: bpm * 1.0, tags: if(bpm == 109, do: ["Abertura"], else: []))
      end

    for seed <- [9, 27] do
      :rand.seed(:exsss, {seed, 2, 5})

      bpms =
        Planner.remix_selections(pool, nil)
        |> Enum.map(fn {_, track, _, _, _} -> Beatgrid.Library.effective(track).bpm end)

      assert Enum.sort(bpms) == [90, 99, 109, 120, 132, 145]

      for [a, b] <- Enum.chunk_every(bpms, 2, 1, :discard) do
        assert max(a, b) <= min(a, b) * 1.12, "stranded records in #{inspect(bpms)}"
      end
    end
  end

  test "a remix crosses a disconnected tempo band only at the two nearest records" do
    pool =
      for bpm <- [89.0, 97.0, 105.0, 114.0, 124.0, 134.0, 143.6, 161.9, 166.0, 174.0] do
        track(tempo_bpm: bpm, tags: if(bpm == 143.6, do: ["Abertura"], else: []))
      end

    for seed <- [9, 27, 42] do
      :rand.seed(:exsss, {seed, 2, 5})

      bpms =
        Planner.remix_selections(pool, nil)
        |> Enum.map(fn {_, track, _, _, _} -> Beatgrid.Library.effective(track).bpm end)

      gaps =
        for [a, b] <- Enum.chunk_every(bpms, 2, 1, :discard),
            max(a, b) > min(a, b) * 1.12,
            do: Enum.sort([a, b])

      assert gaps == [[143.6, 161.9]]
    end
  end

  test "a dense repertoire can open in the middle and still leave a smooth route across every recording" do
    pool =
      for bpm <- 90..150//2 do
        track(tempo_bpm: bpm * 1.0, tags: if(bpm == 120, do: ["Abertura"], else: []))
      end

    for seed <- [9, 27, 42] do
      :rand.seed(:exsss, {seed, 2, 5})

      bpms =
        Planner.remix_selections(pool, nil)
        |> Enum.map(fn {_, track, _, _, _} -> Beatgrid.Library.effective(track).bpm end)

      assert hd(bpms) == 120.0
      assert Enum.sort(bpms) == Enum.to_list(90..150//2)

      for [a, b] <- Enum.chunk_every(bpms, 2, 1, :discard),
          do: assert(max(a, b) <= min(a, b) * 1.12)
    end
  end

  test "section fill respects its energy role, harmonic filter and the audible trio boundary" do
    members = [track(tempo_bpm: 98.0, camelot: "8A")]
    close = for bpm <- [100, 102], do: track(tempo_bpm: bpm * 1.0, camelot: "8A")
    far = track(tempo_bpm: 145.0, camelot: "8A")
    incompatible = track(tempo_bpm: 101.0, camelot: "3B")
    pool = [far, incompatible | close]

    picks =
      Planner.section_selections(members, pool, 2, "pico", nil,
        harmonic_only: true,
        target_intensity: 0.95
      )
      |> Enum.to_list()

    assert [{_, first, "pico", 2, nil}, {_, second, "pico", 3, trio}] = picks
    assert MapSet.new([first.id, second.id]) == MapSet.new(close, & &1.id)
    assert trio["from"] == [hd(members).id, first.id]
  end

  test "saving gold for a later peak cannot force a large tempo jump inside a trio", %{set: set} do
    {:ok, _} = Sets.append(set, track(tempo_bpm: 100.0))
    neighbor = track(tempo_bpm: 103.0, genre_folder: "ensaio", gold_status: :confirmed)
    track(tempo_bpm: 150.0, genre_folder: "ensaio")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "arc_shape" => "fall",
        "allow_styles" => ["ensaio"]
      })

    assert Enum.at(Sets.tracks(set), 1).id == neighbor.id
  end

  test "plans exactly the requested number of tracks", %{set: set} do
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "12"})
    assert length(Sets.tracks(set)) == 12
  end

  test "fill_mode :replace clears the set before planning", %{set: set} do
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "10"})
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "8", "fill_mode" => "replace"})
    assert length(Sets.tracks(set)) == 8
  end

  test "fill_mode :append keeps the current tracks and adds more", %{set: set} do
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "6"})
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "5", "fill_mode" => "append"})
    assert length(Sets.tracks(set)) == 11
  end

  test "excludes tracks that already live in another playlist", %{set: set} do
    {:ok, other} = Sets.create("Other")
    {:ok, _} = plan(other, %{"mode" => "tracks", "track_count" => "10"})
    other_ids = other |> Sets.tracks() |> MapSet.new(& &1.id)

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "15", "exclude_set_ids" => [other.id]})

    planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
    assert MapSet.disjoint?(planned, other_ids)
  end

  test "another recording of a song from an excluded set is the same song", %{set: set} do
    {:ok, other} = Sets.create("Bloco 1")
    seated = track(tag_artist: "Gonzaga", tag_title: "Asa Branca")
    track(tag_artist: "Gonzaga", tag_title: "Asa Branca (Ao Vivo)")
    {:ok, _} = Sets.append(other, seated)

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "60", "exclude_set_ids" => [other.id]})

    planned = Sets.tracks(set)
    assert length(planned) == 30
    refute Enum.any?(planned, &(&1.tag_title =~ "Asa Branca"))
  end

  test "a style the DJ marked enters even when the preset excludes it", %{set: set} do
    for i <- 1..5, folder <- ["forro_roots", "mpb"] do
      track(tag_artist: "#{folder} #{i}", tag_title: "#{folder} #{i}", genre_folder: folder)
    end

    for mark <- ["primary", "secondary"] do
      {:ok, _} =
        plan(set, %{
          "mode" => "tracks",
          "track_count" => "10",
          "preset" => "roots_to_forro_mpb",
          "style_tier" => %{"forro_roots" => "primary", "mpb" => mark}
        })

      assert Enum.frequencies_by(Sets.tracks(set), & &1.genre_folder) ==
               %{"forro_roots" => 5, "mpb" => 5}
    end
  end

  test "allow_styles pins the pool to the whitelisted folders", %{set: set} do
    track(tag_artist: "MPB One", genre_folder: "mpb")

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "10", "allow_styles" => ["forro"]})

    folders = set |> Sets.tracks() |> Enum.map(& &1.genre_folder) |> Enum.uniq()
    assert folders == ["forro"]
  end

  test "secondary styles lose to primaries when nothing sets them apart", %{set: set} do
    # 7 roots (primary) vs 7 forró (secondary), all otherwise identical: the
    # tiered style score (20 vs 8) keeps every top-5 all-roots.
    roots =
      for i <- 1..7, into: MapSet.new() do
        track(tag_artist: "Roots #{i}", genre_folder: "forro_roots").id
      end

    for i <- 1..7, do: track(tag_artist: "Sec #{i}", genre_folder: "forro_secundario")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "style_tier" => %{"forro_roots" => "primary", "forro_secundario" => "secondary"}
      })

    planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
    assert MapSet.subset?(planned, roots)
  end

  test "a standout secondary-style track DOES get in (rating pulls it past the tier)", %{
    set: set
  } do
    for i <- 1..7, do: track(tag_artist: "Roots #{i}", genre_folder: "forro_roots")

    standouts =
      for i <- 1..7, into: MapSet.new() do
        track(tag_artist: "Standout #{i}", genre_folder: "forro_secundario", rating: 10).id
      end

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "prioritize_rating" => "true",
        "style_tier" => %{"forro_roots" => "primary", "forro_secundario" => "secondary"}
      })

    planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
    assert MapSet.subset?(planned, standouts)
  end

  test "styles outside the tiers stay out of the pool", %{set: set} do
    for i <- 1..7, do: track(tag_artist: "Roots #{i}", genre_folder: "forro_roots")

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "10",
        "style_tier" => %{"forro_roots" => "primary"}
      })

    folders = set |> Sets.tracks() |> Enum.map(& &1.genre_folder) |> Enum.uniq()
    assert folders == ["forro_roots"]
  end

  describe "reference set as the pool" do
    test "restricts the plan to the reference set's tracks", %{set: set} do
      {:ok, ref} = Sets.create("Referência")

      ref_ids =
        for i <- 1..5, into: MapSet.new() do
          t = track(tag_artist: "Ref #{i}")
          {:ok, _} = Sets.append(ref, t)
          t.id
        end

      # The setup's 30 other library tracks must be ignored — the pool is the set.
      {:ok, _} =
        plan(set, %{"mode" => "tracks", "track_count" => "5", "reference_set_id" => ref.id})

      planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
      assert MapSet.size(planned) == 5
      assert MapSet.subset?(planned, ref_ids)
    end

    test "marked styles escape to the whole library, layered on the reference", %{set: set} do
      {:ok, ref} = Sets.create("Referência")
      {:ok, _} = Sets.append(ref, track(tag_artist: "Ref only"))

      psic =
        for i <- 1..5, into: MapSet.new() do
          track(tag_artist: "Psic #{i}", genre_folder: "forro_psicodelico").id
        end

      {:ok, _} =
        plan(set, %{
          "mode" => "tracks",
          "track_count" => "6",
          "reference_set_id" => ref.id,
          "style_tier" => %{"forro_psicodelico" => "primary"}
        })

      planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
      # Pool = the 1 reference track ∪ the 5 psicodélico from the library; the
      # setup's plain-forró tracks (not referenced, not psicodélico) stay out.
      assert MapSet.size(MapSet.intersection(planned, psic)) >= 1
      assert Enum.all?(planned, &(&1 in MapSet.put(psic, hd(Sets.tracks(ref)).id)))
    end

    test "referencing the set being replaced re-plans from its own tracks", %{set: set} do
      seeds =
        for i <- 1..4, into: MapSet.new() do
          t = track(tag_artist: "Seed #{i}")
          {:ok, _} = Sets.append(set, t)
          t.id
        end

      {:ok, _} =
        plan(set, %{
          "mode" => "tracks",
          "track_count" => "4",
          "fill_mode" => "replace",
          "reference_set_id" => set.id
        })

      planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
      assert MapSet.equal?(planned, seeds)
    end
  end

  test "bpm window bounds the pool", %{set: set} do
    track(tag_artist: "Fast", tempo_bpm: 165.0)

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "10",
        "bpm_min" => "100",
        "bpm_max" => "140"
      })

    refute "Fast" in (set |> Sets.tracks() |> Enum.map(& &1.tag_artist))
  end

  test "avoid_artist_repeat spreads artists when alternatives exist", %{set: set} do
    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "12", "avoid_artist_repeat" => "true"})

    artists = set |> Sets.tracks() |> Enum.map(& &1.tag_artist)
    assert length(Enum.uniq(artists)) == length(artists)
  end

  test "by default the key does NOT chain the plan (no 9A-only playlists)", %{set: set} do
    # Seed the set on 9A, then offer 7 rated far-key (3B) tracks against the 30
    # unrated 9A-compatible pool. With harmony OFF (default) the rating is the
    # only tiebreak, so the picks must be the far-key rated ones.
    {:ok, _} = Sets.append(set, track(tag_artist: "Seed", camelot: "9A"))

    far =
      for i <- 1..7, into: MapSet.new() do
        track(tag_artist: "Far #{i}", camelot: "3B", rating: 10).id
      end

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "2", "fill_mode" => "append"})

    [_seed | planned] = Sets.tracks(set)
    assert length(planned) == 2
    assert Enum.all?(planned, &MapSet.member?(far, &1.id))
  end

  test "match_keys re-enables harmonic chaining", %{set: set} do
    {:ok, _} = Sets.append(set, track(tag_artist: "Seed", camelot: "9A"))

    far =
      for i <- 1..7, into: MapSet.new() do
        track(tag_artist: "Far #{i}", camelot: "3B", rating: 10).id
      end

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "match_keys" => "true"
      })

    # Harmony (25) dwarfs the far tracks' rating edge (2 + 2.5 harmony), so the
    # compatible pool wins every slot — none of the far-key tracks get in.
    [_seed | planned] = Sets.tracks(set)
    refute Enum.any?(planned, &MapSet.member?(far, &1.id))
  end

  test "connects consecutive pairs with transitions", %{set: set} do
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "5"})
    [_first | rest] = Sets.entries(set)
    assert rest != []
    assert Enum.all?(rest, & &1.transition)
  end

  test "gold_every guarantees at least one Selo Ouro in every window", %{set: set} do
    golden =
      for i <- 1..6, into: MapSet.new() do
        track(tag_artist: "Gold #{i}", gold_status: :confirmed).id
      end

    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "15", "gold_every" => "5"})

    flags = set |> Sets.tracks() |> Enum.map(&MapSet.member?(golden, &1.id))
    assert length(flags) == 15

    for window <- Enum.chunk_every(flags, 5, 1, :discard) do
      assert true in window, "toda janela de 5 faixas deve ter pelo menos um ouro"
    end
  end

  test "gold_every keeps golds for the windows still to come", %{set: set} do
    # Rated on top, the six golds win every slot they may: spent from the opening on,
    # they were gone by the sixth track and the end had none.
    golden =
      for i <- 1..6, into: MapSet.new() do
        track(tag_artist: "Gold #{i}", rating: 10, gold_status: :confirmed).id
      end

    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "15", "gold_every" => "5"})

    flags = set |> Sets.tracks() |> Enum.map(&MapSet.member?(golden, &1.id))
    assert length(flags) == 15
    assert Enum.all?(Enum.chunk_every(flags, 5, 1, :discard), &(true in &1))
  end

  test "holding a gold back also holds the other recordings of its song", %{set: set} do
    # Two golds for ten tracks: both are due later, so the well-rated studio take of
    # each song must not be played in its place.
    golden =
      for i <- 1..2, into: MapSet.new() do
        track(tag_artist: "Gold", tag_title: "Sina #{i}", rating: 10)
        live = [tag_title: "Sina #{i} (ao vivo)", gold_status: :confirmed]
        track([tag_artist: "Gold"] ++ live).id
      end

    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "10", "gold_every" => "5"})

    flags = set |> Sets.tracks() |> Enum.map(&MapSet.member?(golden, &1.id))
    assert Enum.all?(Enum.chunk_every(flags, 5, 1, :discard), &(true in &1))
  end

  test "gold gravitates to the pico slots and is saved elsewhere", %{set: set} do
    # Top-5 pinned by rating (2 gold + 3 non-gold); everything else identical.
    # A 3-slot :steady arc is [abertura, pico, abertura] — the single gold pick
    # must land exactly on the pico, the openers must spend the non-golds.
    golden =
      for i <- 1..2, into: MapSet.new() do
        track(tag_artist: "GoldTop #{i}", rating: 10, gold_status: :confirmed).id
      end

    for i <- 1..3, do: track(tag_artist: "PlainTop #{i}", rating: 10)

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "3", "arc_shape" => "steady"})

    entries = Sets.entries(set)
    assert [first, %{role: "pico"} = peak, last] = entries
    assert MapSet.member?(golden, peak.track.id), "o pico deve receber uma música ouro"
    refute MapSet.member?(golden, first.track.id), "a abertura deve poupar o ouro"
    refute MapSet.member?(golden, last.track.id), "o fecho deve poupar o ouro"
  end

  test "gold_every never stalls when the gold pool runs dry", %{set: set} do
    # No gold tracks at all — the quota falls back to normal picks.
    {:ok, _} = plan(set, %{"mode" => "tracks", "track_count" => "10", "gold_every" => "3"})
    assert length(Sets.tracks(set)) == 10
  end

  test "prioritize_rating surfaces the rated tracks without excluding unrated", %{set: set} do
    # 10 rated >= topk (5) + count (5): with identical camelot/bpm/energy only
    # the rating differentiates the score, so EVERY slot's top-5 pool is made of
    # rated tracks — deterministic even with the top-K random pick.
    rated =
      for i <- 1..10, into: MapSet.new() do
        track(tag_artist: "Rated #{i}", rating: 10).id
      end

    {:ok, _} =
      plan(set, %{"mode" => "tracks", "track_count" => "5", "prioritize_rating" => "true"})

    planned = set |> Sets.tracks() |> MapSet.new(& &1.id)
    assert MapSet.size(planned) == 5
    assert MapSet.subset?(planned, rated)
  end

  test "an hour, three hours and five hours give the same repertoire different wave pacing", %{
    set: set
  } do
    for n <- 1..78 do
      track(
        tag_title: "Faixa #{n}",
        duration_ms: 240_000,
        genre_folder: "maratona",
        tempo_bpm: 116.0 + rem(n, 9)
      )
    end

    for {minutes, expected_count, peaks} <- [{60, 15, 1}, {180, 45, 3}, {300, 75, 5}] do
      params = %{
        "mode" => "duration",
        "duration_minutes" => minutes,
        "allow_styles" => ["maratona"]
      }

      orders =
        for seed <- [9, 27] do
          :rand.seed(:exsss, {seed, 2, 5})
          {:ok, _} = plan(set, params)
          entries = Sets.entries(set)
          assert length(entries) == expected_count
          assert Enum.sum(Enum.map(entries, & &1.track.duration_ms)) == minutes * 60_000
          runs = Enum.chunk_by(entries, & &1.role)
          assert Enum.count(runs, &(hd(&1).role == "pico")) == peaks
          assert Enum.all?(Sets.trios(entries), & &1.intent)

          assert Enum.all?(Enum.chunk_every(entries, 2, 1, :discard), fn [a, b] ->
                   abs(
                     Beatgrid.Library.effective(a.track).bpm -
                       Beatgrid.Library.effective(b.track).bpm
                   ) <= 8
                 end)

          ids = Enum.map(entries, & &1.track.id)
          assert Enum.uniq(ids) == ids
          ids
        end

      assert Enum.uniq(orders) == orders
    end
  end

  test "duration planning balances actual chosen lengths when the best rated tracks are all long",
       %{set: set} do
    for length <- [120_000, 480_000], n <- 1..16 do
      track(
        tag_title: "Duração #{length} #{n}",
        duration_ms: length,
        genre_folder: "relogio",
        rating: if(length == 480_000, do: 10, else: 4)
      )
    end

    {:ok, _} =
      plan(set, %{
        "mode" => "duration",
        "duration_minutes" => 60,
        "allow_styles" => ["relogio"],
        "prioritize_rating" => true
      })

    durations = Enum.map(Sets.tracks(set), & &1.duration_ms)
    assert length(durations) == 12
    assert Enum.sum(durations) == 3_600_000
  end

  test "duration mode fills roughly the requested minutes", %{set: set} do
    {:ok, _} = plan(set, %{"mode" => "duration", "duration_minutes" => "30"})
    assert length(Sets.tracks(set)) >= 2
  end

  test "extending the set carries the gold quota across its existing tail", %{set: set} do
    {:ok, _} = Sets.append(set, track(tag_artist: "Opening"))
    gold = track(tag_artist: "Next", gold_status: :confirmed)

    {:ok, _} =
      plan(set, %{
        "mode" => "tracks",
        "track_count" => "2",
        "fill_mode" => "append",
        "gold_every" => "2"
      })

    assert Enum.at(Sets.tracks(set), 1).id == gold.id
  end

  test "duration planning measures the available reference tracks", %{set: set} do
    for i <- 1..20, do: track(tag_title: "Curta #{i}", duration_ms: 60_000)
    {:ok, ref_set} = Sets.create("Longas")

    for i <- 1..6 do
      {:ok, _} = Sets.append(ref_set, track(tag_title: "Longa #{i}", duration_ms: 600_000))
    end

    {:ok, _} =
      plan(set, %{
        "mode" => "duration",
        "duration_minutes" => "20",
        "reference_set_id" => ref_set.id
      })

    assert length(Sets.tracks(set)) == 2
  end

  test "an obsolete reference cannot broaden a replacement plan or clear the set", %{set: set} do
    original = track(tag_title: "Manter")
    {:ok, _} = Sets.append(set, original)
    second = track(tag_title: "Manter também")
    {:ok, _} = Sets.append(set, second)
    {:ok, _} = Sets.connect(set, second, %{"type" => "fade", "enabled" => false})
    before = Sets.entries(set)
    id = set.id
    Sets.subscribe_set(id)

    assert {:error, %{code: :no_candidates}} =
             Sets.plan(set, %{"reference_set_id" => "referência antiga"})

    assert Sets.entries(set) == before
    assert original.id in Sets.cross_set_track_ids(["desconhecido", set.id])
    refute_receive {:set_changed, ^id}, 100
  end

  test "planning a deleted set fails before publishing any change", %{set: set} do
    {:ok, _} = Sets.delete(set)
    id = set.id
    Sets.subscribe_set(id)

    assert {:error, %{code: :set_not_found}} =
             plan(set, %{"mode" => "tracks", "track_count" => "2"})

    refute_receive {:set_changed, ^id}, 100
  end
end
