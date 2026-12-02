defmodule Beatgrid.Workers.RestoreBackupsWorker do
  @moduledoc """
  Resgate's "Restaurar todas": brings each listed track back from its pre-gain
  backup (copy, loudness measure, integrity check per track) in the background,
  so it survives the tab. Broadcasts `{:backups_restored, result}` on the rescue
  topic when done.

  `max_attempts: 1` — the restore counts restored/failed per track and never
  aborts on one failure; the DJ re-runs it explicitly. One restore at a time.
  """
  use Oban.Worker,
    queue: :scan,
    max_attempts: 1,
    unique: [period: :infinity, fields: [:worker], states: :incomplete]

  alias Beatgrid.Rescue

  @spec enqueue([Ecto.UUID.t()]) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_ids), do: %{track_ids: track_ids} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_ids" => track_ids}}) do
    track_ids |> Rescue.restore_from_backups() |> Rescue.broadcast_restored()
  end
end
