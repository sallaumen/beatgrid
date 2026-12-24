defmodule Beatgrid.Workers.RerunUniquenessTest do
  @moduledoc """
  A re-run button must queue real work after the previous run finished.
  Uniqueness only guards a job that is still in flight.
  """
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    DedupWorker,
    GainApplyWorker,
    IntegrityCheckWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    ScanWorker
  }

  @track_id "0198a0c8-0000-7000-8000-000000000001"

  for worker <- [
        AnalyzeWorker,
        MarkerAnalyzeWorker,
        IntegrityCheckWorker,
        LoudnessWorker,
        GainApplyWorker,
        ScanWorker,
        DedupWorker
      ] do
    test "#{inspect(worker)} dedups in flight and runs again after finishing" do
      changeset = unquote(worker).new(%{track_id: @track_id})

      first = Oban.insert!(changeset)
      assert Oban.insert!(changeset).conflict?

      for state <- ~w(completed cancelled discarded) do
        first |> Ecto.Changeset.change(state: state) |> Repo.update!()
        again = Oban.insert!(changeset)
        refute again.conflict?
        Repo.delete!(again)
      end
    end
  end

  # A library-wide sweep takes far longer than any window counted from the click.
  for worker <- [
        AnalyzeWorker,
        MarkerAnalyzeWorker,
        IntegrityCheckWorker,
        LoudnessWorker,
        GainApplyWorker
      ] do
    test "#{inspect(worker)} does not queue again a track that waited an hour" do
      changeset = unquote(worker).new(%{track_id: @track_id})

      changeset
      |> Oban.insert!()
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -1, :hour))
      |> Repo.update!()

      assert Oban.insert!(changeset).conflict?
    end
  end
end
