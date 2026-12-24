defmodule BeatgridWeb.NameDiffTest do
  use ExUnit.Case, async: true

  alias BeatgridWeb.NameDiff

  test "marks only the added words, without the space before them" do
    assert {[same: "Trio - Xote", same: ".mp3"], to} =
             NameDiff.parts("Trio - Xote.mp3", "Trio - Xote (Remasterizado).mp3")

    assert to == [same: "Trio - Xote", same: " ", changed: "(Remasterizado)", same: ".mp3"]
  end

  test "rebuilds both names exactly, accents and double spaces included" do
    from = "Trio Candeeiro  - São João [YouTube].mp3"
    to = "Trio Candeeiro - São João.mp3"
    {old, new} = NameDiff.parts(from, to)

    assert Enum.map_join(old, &elem(&1, 1)) == from
    assert Enum.map_join(new, &elem(&1, 1)) == to
  end

  test "leaves names with little in common unmarked" do
    assert {[same: "03 faixa.mp3"], [same: "Orquestra do Terreiro - Suíte.mp3"]} =
             NameDiff.parts("03 faixa.mp3", "Orquestra do Terreiro - Suíte.mp3")
  end

  test "a missing name shows a dash" do
    assert {[same: "—"], [same: "a.mp3"]} = NameDiff.parts(nil, "a.mp3")
  end
end
