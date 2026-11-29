defmodule Beatgrid.GoldTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Gold
  alias Beatgrid.Library.Track

  describe "candidate?/1" do
    test "youtube sem ISRC é candidato" do
      assert Gold.candidate?(%{source_playlist: "youtube", tag_isrc: nil})
      assert Gold.candidate?(%{source_playlist: "youtube"})
    end

    test "com ISRC ou não-youtube não é candidato" do
      refute Gold.candidate?(%{source_playlist: "youtube", tag_isrc: "BRABC1234567"})
      refute Gold.candidate?(%{source_playlist: "import", tag_isrc: nil})
    end
  end

  describe "popular?/1 + effective/1" do
    test "gold?/1 is the boolean of effective/1" do
      assert Gold.gold?(%Track{gold_manual: true})
      refute Gold.gold?(%Track{youtube_views: 10})
    end

    test "views acima do limiar é popular" do
      assert Gold.popular?(%Track{youtube_views: Gold.view_threshold()})
      refute Gold.popular?(%Track{youtube_views: 10})
      refute Gold.popular?(%Track{youtube_views: nil})
    end

    test "precedência: manual > popular > confirmado > candidato" do
      hi = Gold.view_threshold() + 1
      assert {true, :manual} = Gold.effective(%Track{gold_manual: true})

      assert {false, nil} =
               Gold.effective(%Track{gold_manual: false, youtube_views: hi})

      assert {true, :popular} = Gold.effective(%Track{youtube_views: hi})

      assert {true, :raro_confirmado} =
               Gold.effective(%Track{gold_status: :confirmed})

      assert {true, :raro_candidato} =
               Gold.effective(%Track{gold_status: :candidate})

      assert {false, nil} = Gold.effective(%Track{})
    end
  end

  describe "resolve_transition/1" do
    test "a match clears the rare axis and no match confirms it" do
      assert Gold.resolve_transition({:ok, %Beatgrid.Soundcharts.Song{}}) == {:set, nil}
      assert Gold.resolve_transition({:error, :no_match}) == {:set, :confirmed}
    end

    test "an existing link preserves the track and other outcomes are ignored" do
      assert Gold.resolve_transition({:ok, :already_linked}) == :keep
      assert Gold.resolve_transition({:error, :budget_exhausted}) == :ignore
      assert Gold.resolve_transition({:error, :timeout}) == :ignore
    end
  end

  describe "candidate_transition/1" do
    test "marks a YouTube track without an ISRC only when both gold fields are unset" do
      candidate = %Track{source_playlist: "youtube", tag_isrc: nil}
      assert Gold.candidate_transition(candidate) == {:set, :candidate}
      assert Gold.candidate_transition(%{candidate | tag_isrc: "  "}) == {:set, :candidate}

      for overrides <- [
            %{gold_status: :candidate},
            %{gold_status: :confirmed},
            %{gold_manual: true},
            %{gold_manual: false},
            %{tag_isrc: "BRABC1234567"},
            %{source_playlist: "import"}
          ] do
        assert Gold.candidate_transition(struct!(candidate, overrides)) == :keep
      end
    end
  end
end
