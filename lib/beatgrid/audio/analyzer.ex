defmodule Beatgrid.Audio.Analyzer do
  @moduledoc """
  Port for local audio analysis (BPM + musical key) of a file on disk — a free,
  offline second opinion alongside the Soundcharts metadata. The real adapter is
  `Beatgrid.Audio.LibrosaCli`; tests use `Beatgrid.Audio.AnalyzerMock`.

  Returns the detected tempo (nil when no pulse was found), a pitch-class `key` (0=C … 11=B) + `mode`
  (1=major, 0=minor; both nil for silence), which the domain turns into a Camelot code, and the beats
  the record was tracked on (whole ms from its start; empty when none were found).
  """

  @type result :: %{
          bpm: float() | nil,
          key: integer() | nil,
          mode: integer() | nil,
          beats: [non_neg_integer()]
        }

  @callback analyze(path :: String.t()) :: {:ok, result()} | {:error, term()}
end
