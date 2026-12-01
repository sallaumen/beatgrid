defmodule Beatgrid.Audio.LyricTranscriber do
  @moduledoc """
  Transcribes a local recording into reviewable lines in its original language.
  Each line carries the estimated start in source milliseconds, optionally its
  estimated end (`"end_ms"`), and the text heard by the model. An adapter may add
  `"voice_end_ms"` and `"gap_ms"` when it can locate the singer's pauses. Empty results contain no reviewable speech.
  """

  alias Beatgrid.Error

  @type line :: %{required(String.t()) => non_neg_integer() | String.t()}
  @type result :: {:ok, [line()]} | {:error, Error.t()}
  @callback transcribe(Path.t()) :: result()

  @adapter Application.compile_env!(:beatgrid, [__MODULE__, :adapter])

  @spec transcribe(Path.t()) :: result()
  defdelegate transcribe(path), to: @adapter
end
