defmodule Beatgrid.Library.TimedLyricsTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Library.TimedLyrics

  test "an enhanced LRC line starts with its first sung segment and keeps syllables together" do
    tags = %{
      "SYLT-por" => """
      [offset:+120]
      [00:06.00] <00:06.50> <00:07.24>San<00:07.52>fona <00:08>chorou<00:08.80>
      [00:10.000]Forró <00:10.500>de <00:10.90>raiz
      """
    }

    assert TimedLyrics.lines(tags) == [{7_120, "Sanfona chorou"}, {9_880, "Forró de raiz"}]
  end

  test "ambiguous or malformed word timing does not displace valid neighbouring lines" do
    tags = %{
      "lyrics" => """
      [00:01][00:03]Chão de terra
      [00:05]<00:06>Vem <00:05.50>dançar
      [00:08]Vem <00:08.50>dançar <invalid>
      [00:09][00:14]<00:09.50>Vem dançar
      [00:16]<00:16.50>[Instrumental]
      [00:18]<00:18.10> <00:18.40>
      [00:20]<00:20.15>Vem dançar
      """
    }

    assert TimedLyrics.lines(tags) == [
             {1_000, "Chão de terra"},
             {3_000, "Chão de terra"},
             {20_150, "Vem dançar"}
           ]
  end
end
