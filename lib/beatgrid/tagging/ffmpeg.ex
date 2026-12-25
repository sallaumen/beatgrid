defmodule Beatgrid.Tagging.Ffmpeg do
  @moduledoc """
  Tagging adapter backed by `ffmpeg`. Writes the ID3 genre with a stream copy
  (`-c copy`, no re-encode) into a sibling temp file, then atomically replaces the
  original. The audio bytes are untouched — only the metadata changes — and a
  failed write leaves the original intact. Without `-xerror`, ffmpeg takes a disk
  read error for the end of the song and reports success.
  """
  @behaviour Beatgrid.Tagging.Writer

  alias Beatgrid.Audio.StagedFile
  alias Beatgrid.Cli

  # A stream copy is fast even for large files; a minute is generous headroom.
  @default_timeout_ms 60_000

  # Covers are copied too, so only lost audio makes the result this much smaller.
  @smallest_copy 0.9

  @impl Beatgrid.Tagging.Writer
  def write_genre(path, genre) do
    StagedFile.replace(path, fn tmp ->
      args =
        ["-y", "-xerror", "-i", path, "-map", "0", "-c", "copy"] ++
          ["-metadata", "genre=#{genre}", tmp]

      case Cli.command(executable(), args, timeout(), stderr_to_stdout: true) do
        {:ok, {_out, 0}} -> check_whole(tmp, path)
        {:ok, {out, code}} -> {:error, {:ffmpeg_exit, code, String.slice(out, 0, 500)}}
        {:error, _} = error -> error
      end
    end)
  rescue
    error -> {:error, {:ffmpeg_exception, Exception.message(error)}}
  end

  defp check_whole(copy, original) do
    with {:ok, %{size: size}} <- File.stat(copy),
         {:ok, %{size: expected}} <- File.stat(original),
         do: if(size < expected * @smallest_copy, do: {:error, :short_copy}, else: :ok)
  end

  defp executable, do: config()[:executable] || "ffmpeg"
  defp timeout, do: config()[:timeout_ms] || @default_timeout_ms
  defp config, do: Application.get_env(:beatgrid, __MODULE__, [])
end
