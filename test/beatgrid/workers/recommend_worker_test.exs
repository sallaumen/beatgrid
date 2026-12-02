defmodule Beatgrid.Workers.RecommendWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true
  import Mox
  alias Beatgrid.Repertoire
  alias Beatgrid.Workers.RecommendWorker
  setup :set_mox_global

  test "folder scope persists deduped recommendations and broadcasts done" do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok, %{"gaps" => [%{"artist" => "Elis", "song" => "Madalena", "reason" => "canon"}]}}
    end)

    Repertoire.subscribe()

    assert :ok =
             perform_job(RecommendWorker, %{
               "scope" => "folder",
               "folder" => "mpb",
               "batch_id" => "b1"
             })

    assert_receive {:recommend_progress, %{batch_id: "b1", status: :done}}

    assert [%{artist: "Elis", youtube_query: "Elis Madalena", source: :gaps}] =
             Repertoire.list_recommendations(genre_folder: "mpb")

    # re-run dedups → still 1
    assert :ok =
             perform_job(RecommendWorker, %{
               "scope" => "folder",
               "folder" => "mpb",
               "batch_id" => "b2"
             })

    assert Repertoire.count_recommendations(genre_folder: "mpb") == 1
  end

  test "a dismissed suggestion is not suggested again, whatever its case or surrounding whitespace" do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "gaps" => [
           %{"artist" => "\u00A0Elis\u00A0", "song" => "\tMadalena\n", "reason" => "canon"}
         ]
       }}
    end)

    args = %{"scope" => "folder", "folder" => "mpb", "batch_id" => "b1"}
    assert :ok = perform_job(RecommendWorker, args)
    [rec] = Repertoire.list_recommendations(genre_folder: "mpb")
    assert {:ok, _} = Repertoire.set_recommendation_status(rec, :dismissed)

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "gaps" => [
           %{"artist" => " elis ", "song" => "MADALENA", "reason" => "again"},
           %{"artist" => "Elis", "song" => "Madalena (Ao Vivo)", "reason" => "another version"}
         ]
       }}
    end)

    assert :ok = perform_job(RecommendWorker, %{args | "batch_id" => "b2"})
    assert [%{id: old_id}] = Repertoire.list_recommendations(status: :dismissed)
    assert old_id == rec.id
    assert [%{song: "Madalena (Ao Vivo)"}] = Repertoire.list_recommendations(status: :new)
  end

  test "unknown folder cancels" do
    assert {:cancel, :unknown_folder} =
             perform_job(RecommendWorker, %{
               "scope" => "folder",
               "folder" => "nope",
               "batch_id" => "b"
             })
  end
end
