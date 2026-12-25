defmodule Beatgrid.Audio.Waveform do
  @moduledoc """
  Port for reading how loud a recording is along its length. The real adapter is
  `Beatgrid.Audio.FfmpegWaveform`; tests use `Beatgrid.Audio.WaveformMock`.
  """
  @doc "One byte per point, from silence (0) to full scale (255), evenly spaced over the file."
  @callback read(path :: String.t(), points :: pos_integer()) ::
              {:ok, binary()} | {:error, term()}

  @doc "One byte of RMS per fixed time step, including a final partial step."
  @callback trace(path :: String.t(), step_ms :: pos_integer()) ::
              {:ok, binary()} | {:error, term()}
end
