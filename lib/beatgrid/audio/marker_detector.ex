defmodule Beatgrid.Audio.MarkerDetector do
  @moduledoc """
  Port for detecting cue markers of ONE track via audio analysis — the intro end,
  the outro start, structural sections, and the beat grid. The real adapter is
  `Beatgrid.Audio.MarkerDetectorCli` (librosa); tests use
  `Beatgrid.Audio.MarkerDetectorMock`. Positions are source milliseconds. Each
  repeat carries a beat-aligned first entrance ("ms") and its later acoustic match
  ("repeat_ms"). Audio alone cannot identify a vocal chorus.
  """
  @type detection :: %{
          optional(:opening) => map(),
          optional(:outro_drop_db) => number(),
          optional(:repeats) => [%{required(String.t()) => non_neg_integer()}],
          intro_ms: non_neg_integer() | nil,
          outro_ms: non_neg_integer() | nil,
          beat_ms: non_neg_integer() | nil,
          bpm: float() | nil,
          sections: [non_neg_integer()]
        }

  @callback detect(path :: String.t()) :: {:ok, detection()} | {:error, term()}
end
