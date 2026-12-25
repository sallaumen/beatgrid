defmodule Beatgrid.NextChoiceTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.NextChoice

  test "credit a tie across third and twelfth without using catalogue order" do
    ranked = for id <- 1..14, do: %{score: if(id == 1, do: 10, else: 8), track: %{id: id}}
    chosen = %{id: 14}
    result = NextChoice.credit(ranked, chosen)
    assert result == NextChoice.credit(Enum.reverse(ranked), chosen)
    assert_in_delta result.hit3, 2 / 13, 1.0e-8
    expected = Enum.sum_by(2..12, &(1 / &1)) / 13
    assert_in_delta result.mrr12, expected, 1.0e-8
  end

  test "a copy counts, a namesake without the digest does not" do
    track = %{id: 1, content_sha256: "copy", tag_title: "Dois"}
    ranked = [%{score: 1, track: track}]
    assert NextChoice.credit(ranked, %{track | id: 2}) == %{hit3: 1.0, mrr12: 1.0}

    assert NextChoice.credit(ranked, %{track | id: 2, content_sha256: nil}) == %{
             hit3: 0.0,
             mrr12: 0.0
           }

    assert NextChoice.credit([], track) == %{hit3: 0.0, mrr12: 0.0}
  end

  test "average sets equally and refuse a gain that sacrifices a cohort" do
    miss = %{hit3: 0.0, mrr12: 0.0}
    win = %{hit3: 1.0, mrr12: 1.0}
    first = NextChoice.mean(List.duplicate(miss, 20))
    assert NextChoice.mean([first, win]).hit3 == 0.5
    pairs = [{:a, miss, win}, {:a, miss, win}]
    assert NextChoice.wins?(pairs ++ [{:b, miss, miss}])
    refute NextChoice.wins?(pairs ++ [{:b, win, miss}])
    refute NextChoice.wins?([{:a, miss, %{win | hit3: 0.09}}])
    refute NextChoice.wins?([{:a, miss, %{win | mrr12: 0.04}}])
    refute NextChoice.wins?([{:a, miss, win}, {:a, miss, miss}])
  end
end
