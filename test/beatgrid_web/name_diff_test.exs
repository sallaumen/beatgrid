defmodule BeatgridWeb.NameDiffTest do
  use ExUnit.Case, async: true

  alias BeatgridWeb.NameDiff

  defp text(parts), do: Enum.map_join(parts, &elem(&1, 1))
  defp column(parts, word), do: parts |> text() |> :binary.match(word) |> elem(0)

  defp name(rows, side) do
    for row <- rows, {kind, text} <- elem(row, side), kind != :gap, into: "", do: text
  end

  test "marks only the added words and leaves the extension apart" do
    assert [{from, to}] = NameDiff.rows("Trio - Xote.mp3", "Trio - Xote (Remasterizado).mp3")
    assert from == [same: "Trio - Xote", extension: ".mp3"]
    assert to == [same: "Trio - Xote ", changed: "(Remasterizado)", extension: ".mp3"]
  end

  test "what stays sits in the same column when words come in before it" do
    assert [{from, to}] = NameDiff.rows("Luar do rio.mp3", "Trio do Norte - Luar do rio.mp3")
    assert [{:gap, _}, {:same, "Luar do rio"}, {:extension, ".mp3"}] = from
    assert column(from, "Luar") == column(to, "Luar")
  end

  test "what stays sits in the same column after a word grows or shrinks" do
    {short, long} = {"Zefa do Acordeom - Maré.mp3", "Zefa do Acordeon e Nena - Maré.mp3"}

    for {from, to} <- [{short, long}, {long, short}] do
      assert [{old, new}] = NameDiff.rows(from, to)
      assert String.length(text(old)) == String.length(text(new))
      assert {:changed, _} = List.keyfind(old, :changed, 0)
      assert {:changed, _} = List.keyfind(new, :changed, 0)
    end
  end

  test "a long name breaks both lines at the same word" do
    from = "Orquestra Sanfônica da Zona da Mata - Suíte das águas em três movimentos.mp3"
    to = "Orquestra Sanfônica da Zona da Mata - Suíte das águas (Ao Vivo) em três movimentos.mp3"

    assert [_, _ | _] = rows = NameDiff.rows(from, to, 40)
    assert name(rows, 0) == from
    assert name(rows, 1) == to

    for {old, new} <- rows do
      assert String.length(text(old)) <= 40
      assert String.length(text(new)) <= 40
    end

    {old, new} = Enum.find(rows, fn {old, _} -> text(old) =~ "movimentos" end)
    assert column(old, "movimentos") == column(new, "movimentos")
  end

  test "words added at the end of a long name go to a line of their own" do
    from = "Orquestra da Zona da Mata - Suíte das águas.mp3"
    to = "Orquestra da Zona da Mata - Suíte das águas (Ao Vivo no Teatro).mp3"

    assert [{[same: old, extension: ".mp3"], [same: new]}, {[], added}] =
             NameDiff.rows(from, to, 50)

    assert old <> ".mp3" == from
    assert String.trim_trailing(new) == old
    assert added == [changed: "(Ao Vivo no Teatro)", extension: ".mp3"]
  end

  test "a change longer than a line still shows whole" do
    to = "Xote do vale (gravado ao vivo na praça da matriz de Campina Grande em junho).mp3"
    rows = NameDiff.rows("Xote do vale.mp3", to, 30)
    assert name(rows, 1) == to
  end

  test "rebuilds both names exactly, accents and double spaces included" do
    from = "Trio Candeeiro  - São João [YouTube].mp3"
    to = "Trio Candeeiro - São João.mp3"
    rows = NameDiff.rows(from, to)

    assert name(rows, 0) == from
    assert name(rows, 1) == to
  end

  test "leaves names with little in common unmarked" do
    assert [{[same: "03 faixa", extension: ".mp3"], to}] =
             NameDiff.rows("03 faixa.mp3", "Orquestra do Terreiro - Suíte.mp3")

    assert to == [same: "Orquestra do Terreiro - Suíte", extension: ".mp3"]
  end

  test "a missing name shows a dash" do
    assert [{[same: "—"], [same: "a", extension: ".mp3"]}] = NameDiff.rows(nil, "a.mp3")
  end
end
