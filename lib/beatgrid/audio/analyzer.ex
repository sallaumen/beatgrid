defmodule Beatgrid.Audio.Analyzer do
  @moduledoc """
  Port for local audio analysis (BPM + musical key) of a file on disk — a free,
  offline second opinion alongside the Soundcharts metadata. The real adapter is
  `Beatgrid.Audio.LibrosaCli`; tests use `Beatgrid.Audio.AnalyzerMock`.

  Returns the detected tempo, a pitch-class `key` (0=C … 11=B) + `mode`
  (1=major, 0=minor), which the domain turns into a Camelot code, and the beats
  the record was tracked on (whole ms from its start; empty when none were found).
  """

  @type result :: %{bpm: float(), key: integer(), mode: integer(), beats: [non_neg_integer()]}

  @callback analyze(path :: String.t()) :: {:ok, result()} | {:error, term()}
end
