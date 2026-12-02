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

  test "enqueue/1 inserts one job carrying the batch id" do
    batch_id = Uniq.UUID.uuid7()

    assert {:ok, %Oban.Job{}} = UndoBatchWorker.enqueue(batch_id)
    assert [job] = all_enqueued(worker: UndoBatchWorker)
    assert job.args["batch_id"] == batch_id
  end
end
