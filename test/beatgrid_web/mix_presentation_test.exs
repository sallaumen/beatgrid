defmodule BeatgridWeb.MixPresentationTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Mixes.Segment
  alias BeatgridWeb.MixPresentation

  test "recordings use padded minute clocks and preserve hours" do
    for {ms, text} <- [
          {nil, "—"},
          {0, "00:00"},
          {62_999, "01:02"},
          {3_599_000, "59:59"},
          {3_600_000, "1:00:00"},
          {10_861_000, "3:01:01"}
        ] do
      assert MixPresentation.format_clock(ms) == text
    end
  end

  test "the four recording states carry the same labels and semantic tones" do
    for {status, label, tone} <- [
          {:downloading, "Baixando…", "bg-primary/10 text-primary"},
          {:analyzing, "Analisando…", "bg-primary/10 text-primary"},
          {:ready, "Pronto", "bg-green/10 text-green"},
          {:failed, "Falhou", "bg-coral/10 text-coral"}
        ] do
      assert MixPresentation.status_label(status) == label
      assert MixPresentation.status_tone(status) == tone
    end
  end

  test "source links and match coverage preserve missing versus zero values" do
    assert MixPresentation.source_link_label("youtube") == "Abrir no YouTube"
    assert MixPresentation.source_link_label("soundcloud") == "Abrir no SoundCloud"
    assert MixPresentation.source_link_label(nil) == "Abrir gravação original"

    matched = %Segment{matched_track_id: "track"}
    unmatched = %Segment{}

    assert MixPresentation.coverage_percent([]) == nil
    assert MixPresentation.coverage_percent([unmatched]) == 0
    assert MixPresentation.coverage_percent([matched, unmatched, unmatched]) == 33
    assert MixPresentation.coverage_percent([matched, matched, unmatched]) == 67
    assert MixPresentation.coverage_percent([matched]) == 100
  end
end
