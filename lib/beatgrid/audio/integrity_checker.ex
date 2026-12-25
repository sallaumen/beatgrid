defmodule Beatgrid.Audio.IntegrityChecker do
  @moduledoc """
  Behaviour for checking whether an audio file is playable end to end. The
  console freezing mid-track traced back to half-written files from the old
  in-place gain writer — this is the detector that finds them before a set does.
  """

  @doc """
  Returns `{:ok, decoded_ms}` for a clean decode materially longer than its header.
  Fully decodes the file. `:ok` when the song plays whole; `{:error, :enoent}`
  when the file is gone from disk; `{:error, {:corrupt, message}}` when the decoder
  refuses it or a second or more of the music it declares is missing.

  `{:error, {:unchecked, reason}}` is NOT a verdict: the decoder never judged
  the file (`:timeout`, `:tool_missing`, or the run's own failure as text), or
  `Beatgrid.Rescue` found the whole library out of reach (`:library_unavailable`). The
  caller must leave the stored verdict alone — a healthy file read as corrupt
  invites a backup restore over good audio.
  """
  @type unchecked ::
          {:unchecked, :timeout | :tool_missing | :library_unavailable | String.t()}
  @callback check(path :: String.t()) ::
              :ok
              | {:ok, pos_integer()}
              | {:error, :enoent | {:corrupt, String.t()} | unchecked()}
end
