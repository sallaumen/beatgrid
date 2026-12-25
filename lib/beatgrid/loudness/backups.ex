defmodule Beatgrid.Loudness.Backups do
  @moduledoc """
  Limits recent undo steps without retiring original recordings. A backup
  can age out only if the previous gain produced those exact bytes, and
  every newer gain consumed the preceding output. Unknown history, a new
  recording or an adoption breaks the chain.
  """

  alias Beatgrid.Library
  alias Beatgrid.Library.{FileInfo, Track, Tracks}
  alias Beatgrid.Operations
  alias Beatgrid.Repo
  alias Beatgrid.Rescue.Transfer

  @spec prune(Track.t(), pos_integer()) :: :ok
  def prune(track, keep) when keep > 0 do
    # Publication already committed. Reacquire the same lock as restore.
    Repo.transact(fn ->
      if Tracks.lock_at_path(track.id, track.rel_path) do
        track.id |> candidate(keep) |> retire()
      end

      {:ok, :done}
    end)

    :ok
  end

  # Only the one newly expired step is eligible. Never walk unrelated
  # directories, abandoned attempts or other recordings on the same row.
  defp candidate(track_id, keep) do
    chain = Operations.list_by(track_id: track_id, status: :applied, limit: keep + 2)

    if length(chain) == keep + 2 and
         Enum.all?(Enum.chunk_every(chain, 2, 1, :discard), &linked?/1) do
      Enum.at(chain, keep)
    end
  end

  defp linked?([%{kind: :gain, source_sha256: sha}, %{kind: :gain, recording_sha256: sha}]),
    do: is_binary(sha)

  defp linked?(_), do: false

  defp retire(nil), do: :ok

  defp retire(%{track_id: id, batch_id: batch, to: rel, source_sha256: sha}) do
    path = Path.join(Library.library_root(), rel)

    with ["_Backups", "Gain", ^id, ^batch, _attempt | _name] <- Path.split(rel),
         :ok <- Transfer.check_parents(rel),
         {:ok, %{type: :regular} = stat} <- File.lstat(path, time: :posix),
         ^sha <- FileInfo.sha256(path),
         {:ok, :current} <- FileInfo.scan_version(path, stat) do
      File.rm(path)
    end
  end
end
