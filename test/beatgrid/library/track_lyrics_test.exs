defmodule Beatgrid.Library.TrackLyricsTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.Library.{TrackLyrics, TrackLyricsQuery}

  describe "carry_edits/3" do
    @edited %{"ms" => 9_000, "end_ms" => 12_000, "label" => "Luz no salão", "edited" => true}

    test "a corrected line lands on the nearest new line and keeps the new timing" do
      heard = [
        %{"ms" => 8_200, "end_ms" => 8_700, "label" => "Ai"},
        %{"ms" => 9_300, "end_ms" => 12_400, "voice_end_ms" => 12_000, "label" => "Lua no salão"},
        %{"ms" => 20_000, "label" => "Fim"}
      ]

      old = [%{"ms" => 2_000, "label" => "Sem correção"}, @edited]

      assert TrackLyrics.carry_edits(heard, old, nil) == [
               %{"ms" => 8_200, "end_ms" => 8_700, "label" => "Ai"},
               %{
                 "ms" => 9_300,
                 "end_ms" => 12_400,
                 "voice_end_ms" => 12_000,
                 "label" => "Luz no salão",
                 "edited" => true,
                 # What the recognizer says now, for a later revert.
                 "heard" => "Lua no salão"
               },
               %{"ms" => 20_000, "label" => "Fim"}
             ]
    end

    test "a correction with no new line within a second stays where the DJ left it" do
      heard = [%{"ms" => 7_999, "label" => "Antes"}, %{"ms" => 10_001, "label" => "Depois"}]

      assert TrackLyrics.carry_edits(heard, [@edited], nil) == [
               %{"ms" => 7_999, "label" => "Antes"},
               @edited,
               %{"ms" => 10_001, "label" => "Depois"}
             ]

      assert TrackLyrics.carry_edits([], [@edited], nil) == [@edited]
    end

    test "two corrections never share one new line: the nearer takes it, the other stays" do
      other = %{"ms" => 9_800, "label" => "Vem pra cá", "edited" => true}
      heard = [%{"ms" => 9_700, "label" => "Bem pra lá"}]

      assert TrackLyrics.carry_edits(heard, [@edited, other], nil) == [
               @edited,
               %{
                 "ms" => 9_700,
                 "label" => "Vem pra cá",
                 "edited" => true,
                 "heard" => "Bem pra lá"
               }
             ]
    end

    test "a missed correction does not take the words of a neighbour that kept its own line" do
      short = %{"ms" => 10_000, "label" => "Ê, saudade", "edited" => true}
      stored = [short, %{"ms" => 10_600, "label" => "Vem dançar"}]
      heard = [%{"ms" => 10_650, "end_ms" => 13_000, "label" => "Vem dançar"}]

      assert TrackLyrics.carry_edits(heard, stored, nil) == [short | heard]
    end

    test "a correction with no new line is dropped once it lies past the end of the recording" do
      assert TrackLyrics.carry_edits([], [@edited], 9_001) == [@edited]
      assert TrackLyrics.carry_edits([], [@edited], 9_000) == []
    end
  end

  describe "normalize_lines/2" do
    test "a label is measured in characters, as the DJ's input is" do
      fits = String.duplicate("ã", 240)

      assert [%{"label" => ^fits}] =
               TrackLyrics.normalize_lines(
                 [%{"ms" => 0, "label" => fits}, %{"ms" => 1, "label" => fits <> "ã"}],
                 nil
               )
    end

    test "the limit counts the trimmed words, not the spaces around them" do
      fits = String.duplicate("ã", 240)

      assert TrackLyrics.normalize_lines([%{"ms" => 0, "label" => "  " <> fits <> "\n"}], nil) ==
               [%{"ms" => 0, "label" => fits}]
    end

    test "the heard words are kept only beside a correction" do
      edited = %{"ms" => 0, "label" => "Luz", "edited" => true, "heard" => " Lua "}

      assert TrackLyrics.normalize_lines(
               [edited, %{"ms" => 1, "label" => "Fim", "heard" => "Sim"}],
               nil
             ) == [%{edited | "heard" => "Lua"}, %{"ms" => 1, "label" => "Fim"}]
    end

    test "keeps only well-formed lines, trimmed, one per start, in order" do
      lines = [
        %{
          "ms" => 9_000,
          "label" => "  Segunda  ",
          "end_ms" => 12_000,
          "extra" => "x",
          "edited" => "yes"
        },
        %{"ms" => 2_000, "label" => "Primeira", "edited" => true},
        %{"ms" => 2_000, "label" => "Repetida"},
        %{"ms" => -1, "label" => "Antes do início"},
        %{"ms" => 95_000, "label" => "Depois do fim"},
        %{"ms" => 3_000, "label" => "   "},
        %{"ms" => 4_000, "label" => String.duplicate("a", 241)},
        %{"ms" => "5000", "label" => "Texto no tempo"},
        %{"label" => "Sem tempo"},
        "ruído"
      ]

      assert TrackLyrics.normalize_lines(lines, 90_000) == [
               %{"ms" => 2_000, "label" => "Primeira", "edited" => true},
               %{"ms" => 9_000, "label" => "Segunda", "end_ms" => 12_000}
             ]
    end

    test "keeps an end after the start, a voice end from the start on and a rest of zero or more" do
      lines = [
        %{
          "ms" => 1_000,
          "label" => "A",
          "end_ms" => 1_000,
          "voice_end_ms" => 999,
          "gap_ms" => -1
        },
        %{
          "ms" => 2_000,
          "label" => "B",
          "end_ms" => 3_000,
          "voice_end_ms" => 2_000,
          "gap_ms" => 0
        },
        %{"ms" => 4_000, "label" => "C", "end_ms" => "5", "voice_end_ms" => 4.5, "gap_ms" => nil},
        # A rest is measured from the voice end, so it goes when that end does.
        %{"ms" => 6_000, "label" => "D", "end_ms" => 7_000, "gap_ms" => 400},
        %{"ms" => 8_000, "label" => "E", "voice_end_ms" => 7_000, "gap_ms" => 400}
      ]

      assert TrackLyrics.normalize_lines(lines, nil) == [
               %{"ms" => 1_000, "label" => "A"},
               %{
                 "ms" => 2_000,
                 "label" => "B",
                 "end_ms" => 3_000,
                 "voice_end_ms" => 2_000,
                 "gap_ms" => 0
               },
               %{"ms" => 4_000, "label" => "C"},
               %{"ms" => 6_000, "label" => "D", "end_ms" => 7_000},
               %{"ms" => 8_000, "label" => "E"}
             ]
    end

    test "caps a transcript at 500 lines and settles on its own output" do
      lines = for ms <- 600..1//-1, do: %{"ms" => ms, "label" => "L#{ms}"}
      kept = TrackLyrics.normalize_lines(lines, nil)

      assert length(kept) == 500
      assert hd(kept)["ms"] == 1
      assert TrackLyrics.normalize_lines(kept, nil) == kept
    end
  end

  describe "changeset/2" do
    setup do
      %{attrs: %{track_id: insert(:track).id, sha256: "abc", file: %{"size" => 1}}}
    end

    test "stores normalized lines", %{attrs: attrs} do
      lines = [%{"ms" => 1_000, "label" => "Vem", "voice_end_ms" => 1_900, "gap_ms" => 300}]
      changeset = TrackLyrics.changeset(%TrackLyrics{}, Map.put(attrs, :lines, lines))

      assert changeset.valid?
      assert {:ok, %{lines: ^lines}} = Repo.insert(changeset)
    end

    test "rejects lines that are not in the stored shape", %{attrs: attrs} do
      for lines <- [
            [%{"ms" => 1_000}],
            [%{"ms" => 1_000, "label" => " Vem "}],
            [%{"ms" => 1_000, "label" => "Vem", "end_ms" => 500}],
            [%{"ms" => 1_000, "label" => "Vem", "end_ms" => 2_000, "gap_ms" => 300}],
            [%{"ms" => 1_000, "label" => "Vem", "note" => "x"}],
            [%{ms: 1_000, label: "Vem"}],
            [%{"ms" => 2_000, "label" => "B"}, %{"ms" => 1_000, "label" => "A"}],
            [%{"ms" => 1_000, "label" => "A"}, %{"ms" => 1_000, "label" => "B"}]
          ] do
        changeset = TrackLyrics.changeset(%TrackLyrics{}, Map.put(attrs, :lines, lines))
        assert %{lines: ["has malformed lyric lines"]} = errors_on(changeset)
      end
    end
  end

  describe "TrackLyricsQuery.files_for/1" do
    test "maps each transcribed track to the file its lyrics were made from" do
      [a, b, never] = insert_list(3, :track)
      other = insert(:track)

      for {track, size} <- [{a, 1}, {b, 2}, {other, 3}] do
        Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "x", file: %{"size" => size}})
      end

      assert TrackLyricsQuery.files_for([a.id, b.id, never.id]) ==
               %{a.id => %{"size" => 1}, b.id => %{"size" => 2}}

      assert TrackLyricsQuery.files_for([]) == %{}
    end
  end
end
