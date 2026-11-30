defmodule Beatgrid.Audio.MixCutter do
  @moduledoc """
  Cuts a time range out of a mix's audio file into a standalone tagged MP3 —
  the engine behind "Recortes" (turning a slice of an imported set into a real
  library track when the original song can't be found anywhere).
  """

  @adapter Application.compile_env(:beatgrid, [__MODULE__, :adapter], Beatgrid.Audio.MixCutterCli)

  @doc "Decodes up to five seconds of source audio to stereo, 48 kHz signed little-endian PCM16."
  @callback preview_pcm(Path.t(), non_neg_integer(), pos_integer()) ::
              {:ok, binary()} | {:error, term()}

  @type cut_opts :: [
          start_ms: non_neg_integer(),
          end_ms: pos_integer(),
          artist: String.t(),
          title: String.t()
        ]

  @callback cut(src :: String.t(), dest :: String.t(), opts :: cut_opts()) ::
              :ok | {:error, term()}

  @spec cut(String.t(), String.t(), cut_opts()) :: :ok | {:error, term()}
  defdelegate cut(src, dest, opts), to: @adapter

  @spec preview_pcm(Path.t(), non_neg_integer(), pos_integer()) ::
          {:ok, binary()} | {:error, term()}
  defdelegate preview_pcm(path, start_ms, length_ms), to: @adapter
end
