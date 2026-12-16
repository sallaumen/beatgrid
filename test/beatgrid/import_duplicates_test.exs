defmodule Beatgrid.ImportDuplicatesTest do
  use Beatgrid.DataCase, async: true
  alias Beatgrid.Dedup
  alias Beatgrid.Library.{Normalize, Tracks}

  defp song(artist, title, ms, more \\ []) do
    insert(
      :track,
      Keyword.merge(
        [
          tag_artist: artist,
          tag_title: title,
          norm_artist: Normalize.normalize(artist),
          norm_title: Normalize.normalize(title),
          duration_ms: ms,
          bpm_detected: 133.2,
          bitrate_kbps: 320
        ],
        more
      )
    )
  end

  test "embedded credits, swapped fields and a short video tail produce review-only suggestions" do
    for {title, artist, video, ms} <- [
          {"Tarde Azul", "Ana Vale Cantora", "TARDE AZUL — Ana Vale, @luoficial e Leo (Disco)",
           183_033},
          {"A Noite / Sol", "A NOITE / SOL", "Ana Vale, @luoficial e Leo (Disco)", 180_500}
        ] do
      song("Ana Vale/Lu/Leo", title, 180_000)
      song(artist, video, ms, source_playlist: "youtube", bitrate_kbps: 130)
    end

    song("Ana Vale Cantora", "OUTRA FAIXA - Ana Vale, @luoficial e Leo (Disco)", 180_011,
      source_playlist: "youtube"
    )

    assert {:ok, %{import_meta: 2}} = Dedup.detect()
    assert [a, b] = Dedup.list_pending()

    for group <- [a, b] do
      assert group.match_type == :import_meta
      assert length(group.members) == 2
      refute Dedup.obvious?(group)
      assert Enum.find(group.members, & &1.is_keeper).track.bitrate_kbps == 320
    end

    assert {:ok, _} = Dedup.ignore_group(a.id)
    assert {:ok, _} = Dedup.detect()
    assert [remaining] = Dedup.list_pending()
    assert remaining.signature == b.signature
  end

  test "title and artist reversed with a spelling variant require supporting timing evidence" do
    grid = for i <- 1..180, do: i * 500 + rem(i * i, 77)
    song("Banda Azul", "O Cheiro da Serra", 90_000, beat_times_ms: grid)

    song("O Chêro da Serra", "Banda Azul", 91_620,
      source_playlist: "youtube",
      beat_times_ms: Enum.map(grid, &(&1 + 196))
    )

    assert {:ok, %{import_meta: 1}} = Dedup.detect()
    assert [group] = Dedup.list_pending()
    refute Dedup.obvious?(group)
  end

  test "an artist mention, different version, mismatched tempo or short generic fragments are insufficient" do
    song("Ana Vale", "Meu Sol", 180_000)
    song("Ana Vale", "Dia", 180_000)
    song("Ana Vale", "Dia (Ao vivo)", 180_200)

    for {name, ms, bpm} <- [
          {"Meu Sol (Ao vivo) - Ana Vale", 180_100, 133.2},
          {"Meu Sol — Ana Vale", 180_200, 114.0},
          {"Meu Sol - Ana Vale", 184_000, 114.0},
          {"Meu Sol - Ana Vale", 195_000, 133.2},
          {"Meu Sol de Verão - Ana Vale", 180_900, 133.2}
        ] do
      song("Canal #{ms}", name, ms, source_playlist: "youtube", bpm_detected: bpm)
    end

    assert {:ok, _} = Dedup.detect()
    assert [] == Dedup.list_pending()
  end

  test "a tagged copy and title-only matches stay out of obvious batches" do
    song("Ana Vale", "Manhã", 181_000)
    song("Ana Vale", "Manhã", 181_000, tags: ["pista"], bitrate_kbps: 128)
    song("Outra Banda", "Azul", 161_000)
    song("Outro Nome", "Azul", 161_000)
    {:ok, _} = Dedup.detect()
    assert [_, _] = groups = Dedup.list_pending()
    refute Enum.any?(groups, &Dedup.obvious?/1)
  end

  test "a defect tag outweighs bitrate and requires an individual decision" do
    song("Grupo Azul", "Chuva", 181_000, tags: ["Com defeito"])

    good =
      song("Grupo Azul", "Chuva", 181_000,
        bitrate_kbps: 125,
        quality_issues: [:missing_tags, :low_bitrate]
      )

    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    assert group.keeper_track_id == good.id
    refute Dedup.obvious?(group)
    refute Dedup.selectable?(group, good.id)
  end

  test "rechecking a manual batch under lock refuses stale curator data" do
    keep = song("Banda Luz", "Meu dia", 180_000)
    other = song("Banda Luz", "Meu dia", 180_000, bitrate_kbps: 100, gold_manual: false)
    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    refute Dedup.obvious?(group)
    assert Dedup.selectable?(group, keep.id)
    {:ok, _} = Tracks.update(other, %{rating: 10})

    assert {:ok, %{quarantined: 0, failed: [%{reason: :stale}]}} =
             Dedup.resolve_selected([{group, keep.id}])

    assert Dedup.get_group(group.id).status == :pending
  end

  test "a longer video ending needs individual review even when credits and tempo agree" do
    keep = song("Banda Luz", "Luar Novo", 180_000)
    song("Canal", "Luar Novo - Banda Luz", 183_033, source_playlist: "youtube", bitrate_kbps: 130)
    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    refute Dedup.selectable?(group, keep.id)
    assert {:ok, %{quarantined: 0, failed: [_]}} = Dedup.resolve_selected([{group, keep.id}])
  end

  test "protect a DJ's ending even on byte-identical files" do
    keep = song("Banda Luz", "Sol", 180_000, content_sha256: "same")

    song("Banda Luz", "Sol", 180_000,
      content_sha256: "same",
      bitrate_kbps: 100,
      sacred_ending: true
    )

    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    refute Dedup.obvious?(group)
    refute Dedup.selectable?(group, keep.id)
  end
end
