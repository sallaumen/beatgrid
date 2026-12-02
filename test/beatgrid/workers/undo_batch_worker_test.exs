defmodule Beatgrid.Workers.UndoBatchWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Operations
  alias Beatgrid.Workers.UndoBatchWorker

  test "undoes the batch and broadcasts the undone/failed tally" do
    Operations.subscribe()
    batch_id = Uniq.UUID.uuid7()

    assert :ok = perform_job(UndoBatchWorker, %{batch_id: batch_id})

    assert_receive {:batch_undone, %{batch_id: ^batch_id, undone: 0, failed: 0}}
  end

  test "a crash in the undo is reported to the screens and returned as an error" do
    Operations.subscribe()

    assert {:error, reason} = perform_job(UndoBatchWorker, %{batch_id: "not-a-uuid"})

    assert_receive {:batch_undo_failed, %{batch_id: "not-a-uuid", reason: ^reason}}
    refute_received {:batch_undone, _result}
  end

  test "an undo stays unique per batch until it finishes" do
    batch_id = Uniq.UUID.uuid7()
    assert {:ok, job} = UndoBatchWorker.enqueue(batch_id)

    running =
      job
      |> Ecto.Changeset.change(
        state: "executing",
        inserted_at: DateTime.add(DateTime.utc_now(), -120)
      )
      |> Repo.update!()

    assert {:ok, %Oban.Job{id: active_id, conflict?: true}} = UndoBatchWorker.enqueue(batch_id)
    assert active_id == running.id
    assert {:ok, %Oban.Job{conflict?: false}} = UndoBatchWorker.enqueue(Uniq.UUID.uuid7())

    running |> Ecto.Changeset.change(state: "completed") |> Repo.update!()
    assert {:ok, %Oban.Job{conflict?: false}} = UndoBatchWorker.enqueue(batch_id)
  end

  test "enqueue/1 inserts one job carrying the batch id" do
    batch_id = Uniq.UUID.uuid7()

    assert {:ok, %Oban.Job{}} = UndoBatchWorker.enqueue(batch_id)
    assert [job] = all_enqueued(worker: UndoBatchWorker)
    assert job.args["batch_id"] == batch_id
  end
end
