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

  test "a segment is in the library, missing from it, or still untitled" do
    owned = %Segment{title: "Mossoró", matched_track_id: "track"}
    missing = %Segment{title: "Taieiras"}
    untitled = %Segment{artist: "Marinês", title: " "}

    assert Enum.map([owned, missing, untitled], &MixPresentation.segment_state/1) ==
             [:in_library, :missing, :untitled]

    assert MixPresentation.state_counts([owned, missing, missing]) ==
             %{in_library: 1, missing: 2, untitled: 0}

    for state <- MixPresentation.states() do
      assert state |> MixPresentation.state_param() |> MixPresentation.state_from_param() == state
    end

    assert MixPresentation.state_from_param("outra") == nil
    assert MixPresentation.state_from_param(nil) == nil
  end

  test "AudD counts are the queries paid and the queries a batch click would make" do
    paid = ~U[2026-11-01 10:00:00Z]

    segments = [
      %Segment{title: "Via AudD", name_source: :fingerprint, audd_attempted_at: paid},
      %Segment{title: "Digitada depois", name_source: :manual, audd_attempted_at: paid},
      %Segment{audd_attempted_at: paid},
      %Segment{},
      %Segment{title: "Digitada, nunca consultada", name_source: :manual}
    ]

    assert MixPresentation.audd_counts(segments) ==
             %{consulted: 3, named: 1, no_result: 2, fresh: 1, repeat: 1}
  end

  test "a BPM change reads as a signed pt-BR measurement" do
    assert MixPresentation.bpm_delta_label(-30.8) == "−30,8"
    assert MixPresentation.bpm_delta_label(4.0) == "+4,0"
    assert MixPresentation.bpm_delta_label(0.0) == nil
    assert MixPresentation.bpm_delta_label(nil) == nil
  end
end
