defmodule Beatgrid.Library.TrackQueryTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Library.{TrackLyrics, TrackQuery}
  alias Beatgrid.Repo

  test "the below-target filter keeps quieter tracks that still have peak headroom" do
    # Defaults: target -14 LUFS, tolerance 1 dB, ceiling -1 dBTP.
    room = insert(:track, loudness_lufs: -18.0, true_peak_dbtp: -6.0)
    no_peak = insert(:track, loudness_lufs: -18.0, true_peak_dbtp: nil)
    _at_ceiling = insert(:track, loudness_lufs: -18.0, true_peak_dbtp: -1.5)
    _on_target = insert(:track, loudness_lufs: -14.5, true_peak_dbtp: -6.0)
    _louder = insert(:track, loudness_lufs: -9.0, true_peak_dbtp: -1.0)
    _unmeasured = insert(:track, loudness_lufs: nil)
    # Quiet with headroom, but the file no longer plays: not part of the measured library.
    _corrupt =
      insert(:track, loudness_lufs: -18.0, true_peak_dbtp: -6.0, integrity_status: :corrupt)

    ids = TrackQuery.library_ids(%{gain: "below_target"})
    assert Enum.sort(ids) == Enum.sort([room.id, no_peak.id])
    assert length(ids) == Beatgrid.Loudness.target_reach().below_with_headroom
    assert length(TrackQuery.library_ids(%{gain: "anything-else"})) == 7
  end

  test "instrumental and view counts cover present tracks only" do
    song = &build(:soundcharts_song, instrumentalness: &1)
    insert(:track, soundcharts_song: song.(0.7), youtube_views: 2_000_000)
    insert(:track, soundcharts_song: song.(0.2), youtube_views: 10)
    insert(:track, soundcharts_song: song.(nil))
    insert(:track, status: :missing, soundcharts_song: song.(0.9), youtube_views: 9_000_000)

    assert TrackQuery.instrumental_counts(0.6) == %{present: 3, analyzed: 2, pass: 1}
    assert TrackQuery.view_counts(1_000_000) == %{present: 3, with_views: 2, popular: 1}
  end

  test "library positions and adjacent IDs follow the same filtered ordering and ties as library pages" do
    tracks = [
      insert(:track,
        genre_folder: "mpb",
        norm_artist: "a",
        norm_title: "a",
        bpm_manual: 122.0,
        rating: 5,
        camelot_detected: "2A",
        loudness_lufs: -15.0
      ),
      insert(:track,
        genre_folder: "mpb",
        norm_artist: "a",
        norm_title: "a",
        bpm_detected: 122.0,
        rating: 5,
        camelot_detected: "10A",
        loudness_lufs: -13.0
      ),
      insert(:track,
        genre_folder: "mpb",
        norm_artist: "b",
        norm_title: "b",
        soundcharts_song: build(:soundcharts_song, tempo_bpm: 90.0, energy: 0.8),
        sc_match_confidence: :high
      ),
      insert(:track, genre_folder: "mpb", norm_artist: "c", norm_title: "c")
    ]

    missing = insert(:track, genre_folder: "mpb", status: :missing)
    other = insert(:track, genre_folder: "forro_roots")

    for field <- [:artist, :folder, :bpm, :key, :energy, :rating, :loudness, :confidence],
        direction <- [:asc, :desc] do
      filters = %{genre_folder: "mpb", sort: {field, direction}}
      ordered = TrackQuery.library(filters)
      assert MapSet.new(Enum.map(ordered, & &1.id)) == MapSet.new(Enum.map(tracks, & &1.id))

      ids = Enum.map(ordered, & &1.id)

      for {id, index} <- Enum.with_index(ids) do
        assert TrackQuery.library_position(id, filters) == index
        previous = if index > 0, do: Enum.at(ids, index - 1)

        assert TrackQuery.library_neighbors(id, filters) ==
                 %{previous: previous, next: Enum.at(ids, index + 1)}
      end

      assert TrackQuery.library_position(missing.id, filters) == nil
      assert TrackQuery.library_position(other.id, filters) == nil
      assert TrackQuery.library_neighbors(missing.id, filters) == nil
      assert TrackQuery.library_neighbors(other.id, filters) == nil
    end
  end

  test "exact source lookups exclude absent tracks and retain ambiguous copies" do
    id = "ZvODpklNB2c"
    canonical = "https://www.youtube.com/watch?v=" <> id

    a =
      insert(:track,
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => canonical},
        content_sha256: "same"
      )

    b =
      insert(:track,
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => "https://youtu.be/" <> id},
        content_sha256: "same"
      )

    insert(:track,
      status: :missing,
      source_playlist: "youtube",
      raw_tags: %{"youtube_url" => canonical},
      content_sha256: "same"
    )

    insert(:track,
      source_playlist: "youtube",
      raw_tags: %{"youtube_url" => "https://youtube.com/watch?v=aaaaaaaaaaa&related=" <> id}
    )

    insert(:track, source_playlist: "import", raw_tags: %{"youtube_url" => canonical})

    assert %{^id => matches} = TrackQuery.present_youtube_track_ids([id, "bbbbbbbbbbb"])
    assert Enum.sort(matches) == Enum.sort([a.id, b.id])
    assert %{"same" => matches} = TrackQuery.present_track_ids_by_hashes(["same", "unmatched"])
    assert Enum.sort(matches) == Enum.sort([a.id, b.id])
    assert TrackQuery.present_youtube_track_ids([]) == %{}
    assert TrackQuery.present_track_ids_by_hashes([]) == %{}
  end

  describe "library/1" do
    test "filters present tracks by genre, rating, tag, BPM range and search; preloads song" do
      keep =
        insert(:track,
          status: :present,
          genre_folder: "mpb",
          rating: 8,
          tags: ["festa", "abertura"],
          tag_artist: "Djavan",
          norm_artist: "djavan",
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 120.0, camelot: "8A")
        )

      insert(:track, status: :present, genre_folder: "forro_roots", rating: 8)
      insert(:track, status: :present, genre_folder: "mpb", rating: 3)
      insert(:track, status: :quarantined, genre_folder: "mpb", rating: 9)

      result =
        TrackQuery.library(%{
          genre_folder: "mpb",
          rating_min: 5,
          tag: "festa",
          bpm_min: 100,
          bpm_max: 130,
          search: "djav"
        })

      assert Enum.map(result, & &1.id) == [keep.id]
      assert [%{soundcharts_song: %{camelot: "8A"}}] = result
    end

    test "search is accent-insensitive and accepts a UUID as fallback" do
      t =
        insert(:track,
          status: :present,
          tag_artist: "Marinês",
          tag_title: "Jerimum de Gogó",
          norm_artist: "marines",
          norm_title: "jerimum de gogo"
        )

      insert(:track, status: :present, norm_artist: "outro", norm_title: "coisa")

      assert [%{id: id}] = TrackQuery.library(%{search: "Marinês"})
      assert id == t.id
      assert [%{id: ^id}] = TrackQuery.library(%{search: "Gogó"})
      assert [%{id: ^id}] = TrackQuery.library(%{search: t.id})
    end

    test "artist and title share one phrase in either order across library reads" do
      track =
        insert(:track,
          tag_artist: "João do Vale",
          tag_title: "Pisa na Fulô",
          norm_artist: "joao do vale",
          norm_title: "pisa na fulo"
        )

      insert(:track, norm_artist: "joao do vale", norm_title: "outro")
      insert(:track, norm_artist: "outra", norm_title: "pisa na fulo")

      for phrase <- ["joao do vale — pisa na fulo", "Pisa na Fulô João do Vale"] do
        filters = %{search: phrase, lyrics: true, limit: 1}
        assert %{total: 1, tracks: [%{id: id}]} = TrackQuery.library_page(filters)
        assert id == track.id
        assert TrackQuery.library_ids(filters) == [id]
        assert TrackQuery.library_position(id, filters) == 0
      end
    end

    test "an artist suffix joined to a title prefix cannot hide a lyric cue" do
      track =
        insert(:track,
          tag_artist: "Osmar",
          norm_artist: "osmar",
          tag_title: "Deus",
          norm_title: "deus"
        )

      Repo.insert!(%TrackLyrics{
        track_id: track.id,
        sha256: "a",
        file: %{},
        lines: [%{"ms" => 40_000, "label" => "Mar de rosas"}]
      })

      assert TrackQuery.library(%{search: "mar de"}) == []

      assert %{tracks: [%{lyric_only: true, lyric_hits: [%{ms: 40_000}]}]} =
               TrackQuery.library_page(%{search: "mar de", lyrics: true})

      assert TrackQuery.library_ids(%{search: "osmar de"}) == [track.id]
      assert TrackQuery.library_ids(%{search: "mar"}) == [track.id]
    end

    test "loose words find the song in any order, each one starting a word" do
      track =
        insert(:track,
          tag_artist: "Dominguinhos",
          norm_artist: "dominguinhos",
          tag_title: "Eu Só Quero um Xodó",
          norm_title: "eu so quero um xodo"
        )

      insert(:track, norm_artist: "dominguinhos", norm_title: "lamento sertanejo")
      insert(:track, norm_artist: "outro", norm_title: "xodo")

      for phrase <- ["dominguinhos xodó", "xodó dominguinhos", "Dominguinhos - Xodó", "quero xod"] do
        assert TrackQuery.library_ids(%{search: phrase}) == [track.id]
      end

      assert TrackQuery.library_ids(%{search: "guinhos xodó"}) == []
    end

    test "loose words in the title do not hide that the phrase is sung" do
      track = insert(:track, norm_artist: "dominguinhos", norm_title: "eu so quero um xodo")

      Repo.insert!(%TrackLyrics{
        track_id: track.id,
        sha256: "a",
        file: %{},
        lines: [%{"ms" => 40_000, "label" => "Hoje eu quero xodó"}]
      })

      assert %{tracks: [%{lyric_only: true, lyric_hits: [%{ms: 40_000}]}]} =
               TrackQuery.library_page(%{search: "quero xodó", lyrics: true})
    end

    test "a song name left only in the YouTube title is searchable, with or without accents" do
      track =
        insert(:track,
          tag_title: "Mariana Aydar",
          norm_title: "mariana aydar",
          raw_tags: %{"youtube_title" => "Mariana Aydar | Te Faço um Cafuné (Ao Vivo)"}
        )

      insert(:track, norm_title: "outra", raw_tags: %{"youtube_title" => "Outra"})

      for phrase <- ["cafuné", "cafune", "te faço um cafuné", "vivo mariana"] do
        assert TrackQuery.library_ids(%{search: phrase}) == [track.id]
      end

      assert [%{id: id}] = TrackQuery.find_present("cafune", 5)
      assert id == track.id
    end

    test "a 16-byte artist name is searchable as text" do
      artist = "Forro dos Santos"
      track = insert(:track, tag_artist: artist, norm_artist: "forro dos santos")
      assert [%{id: id}] = TrackQuery.library(%{search: artist})
      assert id == track.id
    end

    test "a file without a title is searchable by its displayed filename" do
      track = insert(:track, filename: "Ensaio de São Luís.wav", norm_title: "")
      insert(:track, filename: "Ensaio de São Luís.mp3", tag_title: "Outro título")
      insert(:track, filename: "Ensaio de São Luís.flac", status: :missing)

      filters = %{search: " ensaio DE São "}
      assert [%{id: id}] = TrackQuery.library(filters)
      assert id == track.id
      assert TrackQuery.library_ids(filters) == [id]
      assert TrackQuery.count_library(filters) == 1
    end

    test "punctuation and non-Latin names match their literal text" do
      track = insert(:track, tag_title: "東京 100%", norm_title: "100")
      insert(:track, tag_title: "Outra 100", norm_title: "outra 100")

      for term <- ["東京", "東京 100", "%"] do
        assert [%{id: id}] = TrackQuery.library(%{search: term})
        assert id == track.id
      end
    end

    test "no filters returns all present tracks" do
      insert(:track, status: :present)
      insert(:track, status: :present)
      insert(:track, status: :missing)

      assert [_, _] = TrackQuery.library(%{})
    end

    test "bpm range uses the effective value (detected when no Soundcharts)" do
      sc =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 128.0)
        )

      detected = insert(:track, status: :present, bpm_detected: 124.0)
      insert(:track, status: :present, bpm_detected: 90.0)

      ids = TrackQuery.library(%{bpm_min: 120, bpm_max: 130}) |> Enum.map(& &1.id)
      assert sc.id in ids
      assert detected.id in ids
      assert [_, _] = ids
    end

    test "the reference pitch range scales with each pulse and uses the effective BPM" do
      half = insert(:track, bpm_detected: 47.0)
      same = insert(:track, bpm_manual: 106.0, bpm_detected: 130.0)
      double = insert(:track, soundcharts_song: build(:soundcharts_song, tempo_bpm: 212.0))
      insert(:track, bpm_manual: 53.1, bpm_detected: 50.0)
      insert(:track, bpm_detected: 93.9)
      insert(:track, bpm_detected: 187.9)
      insert(:track, bpm_detected: 212.1)
      insert(:track, status: :missing, bpm_detected: 100.0)
      insert(:track, bpm_detected: nil)

      filters = %{bpm_reference: {100.0, 6}, sort: {:bpm, :asc}}

      assert %{tracks: [middle], total: 3} =
               TrackQuery.library_page(Map.merge(filters, %{offset: 1, limit: 1}))

      assert middle.id == same.id

      assert Enum.sort(TrackQuery.library_ids(filters)) ==
               Enum.sort([half.id, same.id, double.id])

      assert TrackQuery.count_library(filters) == 3
    end

    test "all three windows respect the other filters and normal BPM bounds stay literal" do
      original = insert(:track, bpm_manual: 70.0, rating: 8, camelot_manual: "8A")
      matched = insert(:track, bpm_manual: 140.0, rating: 9, camelot_manual: "8B")
      insert(:track, bpm_manual: 140.0, rating: 2, camelot_manual: "8A")
      insert(:track, bpm_manual: 35.0, rating: 9, camelot_manual: "3B")
      insert(:track, bpm_manual: 108.0, rating: 9, camelot_manual: "8A")

      filters = %{rating_min: "7", camelot: "8A", camelot_compatible: true}
      ids = TrackQuery.library_ids(Map.put(filters, :bpm_reference, {70.0, 6}))
      assert Enum.sort(ids) == Enum.sort([original.id, matched.id])

      assert TrackQuery.library_ids(Map.merge(filters, %{bpm_min: "65", bpm_max: "75"})) == [
               original.id
             ]
    end

    test "sorts by a chosen field + direction (nils last)" do
      fast =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 150.0),
          norm_artist: "z"
        )

      slow =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 100.0),
          norm_artist: "a"
        )

      nobpm = insert(:track, status: :present, norm_artist: "m")

      ids = TrackQuery.library(%{sort: {:bpm, :desc}}) |> Enum.map(& &1.id)
      # nil bpm last
      assert ids == [fast.id, slow.id, nobpm.id]
    end

    test "sorts by key in Camelot wheel order, not lexically" do
      two_a =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, camelot: "2A"),
          norm_artist: "z"
        )

      ten_a =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, camelot: "10A"),
          norm_artist: "y"
        )

      ten_b =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, camelot: "10B"),
          norm_artist: "x"
        )

      nokey = insert(:track, status: :present, norm_artist: "a")

      ids = TrackQuery.library(%{sort: {:key, :asc}}) |> Enum.map(& &1.id)
      # 2A < 10A < 10B (numeric wheel order, A before B); nil key last.
      assert ids == [two_a.id, ten_a.id, ten_b.id, nokey.id]
    end

    test "filters by compatible key, energy range, rating_max, unclassified" do
      keep =
        insert(:track,
          status: :present,
          genre_folder: "mpb",
          rating: 6,
          soundcharts_song: build(:soundcharts_song, camelot: "8A", energy: 0.7)
        )

      far =
        insert(:track,
          status: :present,
          genre_folder: "mpb",
          rating: 6,
          soundcharts_song: build(:soundcharts_song, camelot: "3B", energy: 0.2)
        )

      inbox = insert(:track, status: :present, genre_folder: nil)

      ids = TrackQuery.library(%{camelot: "8A", camelot_compatible: true}) |> Enum.map(& &1.id)
      assert keep.id in ids and far.id not in ids

      energy_ids = TrackQuery.library(%{energy_min: 50, energy_max: 100}) |> Enum.map(& &1.id)
      assert keep.id in energy_ids and far.id not in energy_ids

      rmax_ids = TrackQuery.library(%{rating_max: 5}) |> Enum.map(& &1.id)
      assert keep.id not in rmax_ids and far.id not in rmax_ids

      assert Enum.map(TrackQuery.library(%{unclassified: true}), & &1.id) == [inbox.id]
    end

    test "a decimal BPM filter value parses instead of crashing" do
      keep =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 128.0)
        )

      insert(:track,
        status: :present,
        soundcharts_song: build(:soundcharts_song, tempo_bpm: 90.0)
      )

      ids = TrackQuery.library(%{bpm_min: "100.5"}) |> Enum.map(& &1.id)
      assert ids == [keep.id]
    end

    test "an unparseable numeric filter is ignored rather than crashing" do
      a = insert(:track, status: :present)
      b = insert(:track, status: :present)

      # "." / "" must not raise; the filter is simply skipped.
      ids = TrackQuery.library(%{bpm_min: ".", rating_max: "abc"}) |> Enum.map(& &1.id)
      assert Enum.sort(ids) == Enum.sort([a.id, b.id])
    end
  end

  describe "pagination, count_library/1, library_ids/1" do
    setup do
      tracks =
        for letter <- ~w(a b c d e) do
          insert(:track, status: :present, norm_artist: letter, norm_title: letter)
        end

      %{tracks: tracks}
    end

    test "library/1 returns a limit+offset page in sort order", %{tracks: [a, b, c, d, e]} do
      page_1 = TrackQuery.library(%{limit: 2, offset: 0}) |> Enum.map(& &1.id)
      page_2 = TrackQuery.library(%{limit: 2, offset: 2}) |> Enum.map(& &1.id)
      page_3 = TrackQuery.library(%{limit: 2, offset: 4}) |> Enum.map(& &1.id)

      assert page_1 == [a.id, b.id]
      assert page_2 == [c.id, d.id]
      assert page_3 == [e.id]
    end

    test "pages contain each tied track exactly once under default and BPM sorting" do
      tracks =
        insert_list(36, :track,
          tags: ["versions"],
          norm_artist: "mesmo artista",
          norm_title: "mesma faixa",
          bpm_manual: 125.0
        )

      for filters <- [%{tag: "versions"}, %{tag: "versions", sort: {:bpm, :desc}}] do
        paged_ids =
          for offset <- 0..35//7,
              track <- TrackQuery.library(Map.merge(filters, %{limit: 7, offset: offset})),
              do: track.id

        assert Enum.sort(paged_ids) == Enum.sort(Enum.map(tracks, & &1.id))
      end
    end

    test "count_library/1 counts all matching rows, ignoring limit/offset" do
      assert TrackQuery.count_library(%{}) == 5
      assert TrackQuery.count_library(%{limit: 2, offset: 0}) == 5
    end

    test "library_ids/1 returns every matching id, ignoring limit/offset", %{tracks: tracks} do
      ids = TrackQuery.library_ids(%{limit: 2})
      assert Enum.sort(ids) == Enum.sort(Enum.map(tracks, & &1.id))
    end

    test "library_ids can restrict an existing selection against all matching filters", %{
      tracks: [unfiled | _]
    } do
      chosen = insert(:track, status: :present, genre_folder: "mpb")
      insert(:track, status: :present, genre_folder: "mpb")
      quarantined = insert(:track, status: :quarantined, genre_folder: "mpb")

      assert TrackQuery.library_ids(%{
               ids: [chosen.id, unfiled.id, quarantined.id],
               genre_folder: "mpb"
             }) == [chosen.id]

      assert TrackQuery.library_ids(%{ids: []}) == []
    end

    test "count_library/1 and library_ids/1 respect filters" do
      insert(:track, status: :present, genre_folder: "mpb", norm_artist: "z")

      assert TrackQuery.count_library(%{genre_folder: "mpb"}) == 1
      assert [_one] = TrackQuery.library_ids(%{genre_folder: "mpb"})
    end
  end

  describe "all_tags/0" do
    test "only includes tags from present tracks" do
      insert(:track, status: :present, tags: ["live"])
      insert(:track, status: :quarantined, tags: ["quarantined-only"])
      insert(:track, status: :missing, tags: ["gone"])

      assert TrackQuery.all_tags() == ["live"]
    end
  end

  describe "library/1 filtro :gold" do
    test "pega manual/popular/raro e exclui gold_manual false" do
      hi = Beatgrid.Gold.view_threshold() + 1
      manual = insert(:track, status: :present, gold_manual: true)
      popular = insert(:track, status: :present, youtube_views: hi)
      raro = insert(:track, status: :present, gold_status: :confirmed)
      rejeitado = insert(:track, status: :present, gold_manual: false, youtube_views: hi)
      comum = insert(:track, status: :present)

      ids = TrackQuery.library(%{gold: true}) |> Enum.map(& &1.id) |> MapSet.new()
      assert manual.id in ids
      assert popular.id in ids
      assert raro.id in ids
      refute rejeitado.id in ids
      refute comum.id in ids
    end
  end

  describe "count :sc_attempted" do
    test "filtra por sc_attempted_at presente/ausente" do
      now = DateTime.truncate(DateTime.utc_now(), :second)
      _never = insert(:track, status: :present)
      _tried = insert(:track, status: :present, sc_attempted_at: now)

      assert TrackQuery.count(status: :present, sc_attempted: false) == 1
      assert TrackQuery.count(status: :present, sc_attempted: true) == 1
    end
  end

  describe "youtube_imports/1" do
    test "só faixas youtube; filtros e ordem por views" do
      a = insert(:track, status: :present, source_playlist: "youtube", youtube_views: 10)
      b = insert(:track, status: :present, source_playlist: "youtube", youtube_views: 999)
      _disk = insert(:track, status: :present, source_playlist: "import")

      ids = TrackQuery.youtube_imports(%{}) |> Enum.map(& &1.id)
      assert a.id in ids and b.id in ids
      assert [_, _] = ids

      [first | _] = TrackQuery.youtube_imports(%{sort: :views})
      assert first.id == b.id
    end

    test "filtro :unresolved" do
      _res =
        insert(:track,
          status: :present,
          source_playlist: "youtube",
          soundcharts_song: build(:soundcharts_song)
        )

      unres = insert(:track, status: :present, source_playlist: "youtube")

      ids = TrackQuery.youtube_imports(%{unresolved: true}) |> Enum.map(& &1.id)
      assert ids == [unres.id]
    end
  end

  describe "mixing_candidates/2 bpm window" do
    test "filters on the effective BPM in SQL — manual override included" do
      inside =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 125.0)
        )

      detected = insert(:track, status: :present, bpm_detected: 122.0)

      # Soundcharts says 125 (inside), but the DJ pinned 90 — the override must win.
      overridden =
        insert(:track,
          status: :present,
          bpm_manual: 90.0,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 125.0)
        )

      outside =
        insert(:track,
          status: :present,
          soundcharts_song: build(:soundcharts_song, tempo_bpm: 90.0)
        )

      # Carries a key signal but no BPM anywhere: a window must drop it.
      no_bpm = insert(:track, status: :present, camelot_detected: "8A")

      ids = TrackQuery.mixing_candidates([], bpm_min: 120, bpm_max: 130) |> Enum.map(& &1.id)

      assert inside.id in ids
      assert detected.id in ids
      refute overridden.id in ids
      refute outside.id in ids
      refute no_bpm.id in ids

      # No window: everyone with a mixing signal stays in.
      all_ids = TrackQuery.mixing_candidates([]) |> Enum.map(& &1.id)
      for t <- [inside, detected, overridden, outside, no_bpm], do: assert(t.id in all_ids)
    end
  end

  describe "library/1 searching sung phrases" do
    defp sung(title, lines, attrs \\ []) do
      defaults = [status: :present, tag_title: title, norm_title: String.downcase(title)]
      track = insert(:track, Keyword.merge(defaults, attrs))

      Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "a", file: %{}, lines: lines})
      track
    end

    test "a page reads matching lines once and only for tracks inside the library filters" do
      verse = [%{"ms" => 400, "label" => "na rua azul"}]
      song = insert(:soundcharts_song, tempo_bpm: 125.0)
      first = sung("A", verse, bpm_detected: 120.0)
      last = sung("Z", verse, soundcharts_song_id: song.id)
      outside = sung("Outside", verse, soundcharts_song_id: song.id, bpm_manual: 125.1)
      sung("Excluded", verse, bpm_detected: 121.0)

      handler = make_ref()

      :telemetry.attach(
        handler,
        [:beatgrid, :repo, :query],
        fn _, _, meta, pid ->
          if self() == pid and meta.source == "track_lyrics" do
            {:ok, result} = meta.result
            send(pid, {:lyric_rows, result.num_rows, meta.query, meta.params})
          end
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      filters = %{
        search: "rua azul",
        lyrics: true,
        ids: [first.id, last.id, outside.id],
        bpm_min: 120,
        bpm_max: 125,
        sort: {:bpm, :asc},
        limit: 1,
        offset: 1
      }

      assert %{total: 2, tracks: [%{id: id}]} = TrackQuery.library_page(filters)
      assert id == last.id
      assert_received {:lyric_rows, 2, query, params}
      refute_received {:lyric_rows, _, _, _}

      # One SQL statement can still rescan the BPM join for every recording
      # after a bulk import. Check for one-time evaluation, independent of timing.
      %{rows: [[[%{"Plan" => plan}]]]} = Repo.query!("EXPLAIN (FORMAT JSON) " <> query, params)
      assert Enum.any?(plan["Plans"], &(&1["Parent Relationship"] == "InitPlan"))
    end

    test "lyric matches count once and retain their position beyond the first page" do
      verse = [%{"ms" => 400, "label" => "na rua azul"}]
      first = sung("Rua azul", verse)
      last = sung("Xote", verse)
      sung("Outra", [%{"ms" => 100, "label" => "na praça"}])
      filters = %{search: "rua azul", lyrics: true, sort: {:title, :asc}, limit: 1, offset: 1}

      assert TrackQuery.count_library(filters) == 2
      assert Enum.sort(TrackQuery.library_ids(filters)) == Enum.sort([first.id, last.id])
      assert TrackQuery.library_position(last.id, filters) == 1
      assert TrackQuery.library_neighbors(first.id, filters).next == last.id
      assert %{tracks: [result], total: 2} = TrackQuery.library_page(filters)
      assert result.id == last.id and result.lyric_only
      assert TrackQuery.library_page(%{filters | offset: 2}) == %{tracks: [], total: 2}
    end

    test "a rating edit after the page read cannot change that page's total" do
      first = insert(:track, rating: 8, tags: ["festa"], norm_title: "xote a")

      last =
        insert(:track,
          rating: 8,
          tags: ["festa"],
          norm_title: "z",
          soundcharts_song: build(:soundcharts_song, camelot: "8A")
        )

      Repo.insert!(%TrackLyrics{
        track_id: last.id,
        sha256: "a",
        file: %{},
        lines: [%{"ms" => 500, "label" => "Dança o xote"}]
      })

      filters = %{
        tag: "festa",
        rating_min: 8,
        search: "xote",
        lyrics: true,
        sort: {:title, :asc},
        offset: 1,
        limit: 1
      }

      handler = make_ref()

      # Deterministically replay a second edit just after PostgreSQL returns the
      # matching rows. Only this test process may trigger the edit.
      :telemetry.attach(
        handler,
        [:beatgrid, :repo, :query],
        fn _, _, meta, pid ->
          if self() == pid and meta.source == "tracks" do
            :telemetry.detach(handler)
            Repo.update!(Ecto.Changeset.change(first, rating: 7))
            send(pid, :edited)
          end
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      page = TrackQuery.library_page(filters)
      assert_received :edited
      assert page.total == 2
      assert [%{id: id, lyric_only: true, soundcharts_song: %{camelot: "8A"}}] = page.tracks
      assert id == last.id
      assert TrackQuery.library_page(filters) == %{total: 1, tracks: []}
      assert TrackQuery.library_page(%{filters | limit: 0, offset: 0}) == %{total: 1, tracks: []}
    end

    test "title and insertion date sort independently of artist with stable ties" do
      a =
        insert(:track,
          status: :present,
          norm_title: "xote",
          norm_artist: "a",
          inserted_at: ~U[2026-03-02 00:00:00Z]
        )

      b =
        insert(:track,
          status: :present,
          norm_title: "baiao",
          norm_artist: "b",
          inserted_at: ~U[2026-03-03 00:00:00Z]
        )

      c =
        insert(:track,
          status: :present,
          norm_title: "baiao",
          norm_artist: "c",
          inserted_at: ~U[2026-03-01 00:00:00Z]
        )

      for {order, expected} <- [
            {{:title, :asc}, Enum.sort([b.id, c.id]) ++ [a.id]},
            {{:added, :desc}, [b.id, a.id, c.id]}
          ] do
        actual =
          for offset <- 0..2 do
            [track] = TrackQuery.library(%{limit: 1, offset: offset, sort: order})
            track.id
          end

        assert expected == actual
      end
    end

    test "a lyric hit carries its lines; a title hit carries none" do
      by_lyric =
        sung("Sem pista", [
          %{"ms" => 4_000, "label" => "Vem dançar comigo"},
          %{"ms" => 62_000, "label" => "Olha, pro CÉU meu amor"},
          %{"ms" => 9_000, "label" => "olha pro ceu"}
        ])

      by_title =
        insert(:track, status: :present, tag_title: "Olha pro céu", norm_title: "olha pro ceu")

      sung("Outra letra", [%{"ms" => 1_000, "label" => "Luz no salão"}])

      found = TrackQuery.library(%{search: " olha pro ceu ", lyrics: true})
      assert Enum.sort(Enum.map(found, & &1.id)) == Enum.sort([by_lyric.id, by_title.id])

      assert %{lyric_hits: [first, second]} = Enum.find(found, &(&1.id == by_lyric.id))
      assert first == %{ms: 9_000, label: "olha pro ceu"}
      assert second == %{ms: 62_000, label: "Olha, pro CÉU meu amor"}
      assert %{lyric_hits: []} = Enum.find(found, &(&1.id == by_title.id))
    end

    test "the matched words are cut out of one line as it was sung, on demand" do
      alias Beatgrid.Library.TrackLyricsQuery

      assert TrackLyricsQuery.split("Olha, pro CÉU meu amor", " olha pro ceu ") ==
               {"", "Olha, pro CÉU", " meu amor"}

      assert TrackLyricsQuery.split("Vem, olha pro céu", "olha pro ceu") ==
               {"Vem, ", "olha pro céu", ""}

      assert TrackLyricsQuery.split("Luz no salão", "olha") == {"Luz no salão", "", ""}
    end

    test "a decomposed Portuguese lyric matches the same words as the displayed line" do
      label = String.normalize("Vem, dançar no salão", :nfd)
      track = sung("Baião", [%{"ms" => 500, "label" => label}])

      for phrase <- ["dançar", "dancar no salao"] do
        assert %{total: 1, tracks: [%{id: id, lyric_only: true, lyric_hits: [hit]}]} =
                 TrackQuery.library_page(%{search: phrase, lyrics: true})

        assert id == track.id
        assert hit == %{ms: 500, label: label}
      end
    end

    test "an accented query finds an unaccented line" do
      track = sung("Baião", [%{"ms" => 500, "label" => "No salao da festa"}])

      assert [%{id: id, lyric_hits: [%{ms: 500}]}] =
               TrackQuery.library(%{search: "salão", lyrics: true})

      assert id == track.id
    end

    test "lyrics stay out of the search unless asked, and out of very short queries" do
      sung("Xote", [%{"ms" => 0, "label" => "Olha pro céu"}])
      assert TrackQuery.library(%{search: "olha pro"}) == []
      assert TrackQuery.library(%{search: "ol", lyrics: true}) == []
    end

    test "a track that left the library is not found by its lyrics" do
      gone = insert(:track, status: :missing)

      Repo.insert!(%TrackLyrics{
        track_id: gone.id,
        sha256: "a",
        file: %{},
        lines: [%{"ms" => 0, "label" => "Olha pro céu"}]
      })

      assert TrackQuery.library(%{search: "olha pro", lyrics: true}) == []
    end
  end
end
