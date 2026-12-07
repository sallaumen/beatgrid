defmodule Beatgrid.Workers.ClassifyWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true

  import Mox
  import Beatgrid.Factory

  alias Beatgrid.AI.Mock, as: AIMock
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Organization
  alias Beatgrid.Workers.ClassifyWorker

  setup :verify_on_exit!
  setup :isolate_library_root

  setup do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
    :ok
  end

  defp verdict(folder, confidence),
    do: %{"index" => 1, "folder" => folder, "confidence" => confidence, "rationale" => "r"}

  test "runs on the existing AI queue, once per scope" do
    assert {:ok, %{queue: "ai", conflict?: false}} = ClassifyWorker.enqueue(nil)
    assert {:ok, %{conflict?: true}} = ClassifyWorker.enqueue(nil)
    assert {:ok, %{conflict?: false}} = ClassifyWorker.enqueue("mpb")
  end

  @tag :tmp_dir
  test "a confident verdict becomes a pending suggestion and the file stays put",
       %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "_Inbox"))
    File.write!(Path.join(root, "_Inbox/a.mp3"), "x")
    track = insert(:track, genre_folder: nil, rel_path: "_Inbox/a.mp3", filename: "a.mp3")
    Organization.subscribe_classify()

    expect(AIMock, :complete, fn _p, _s, _o ->
      {:ok, %{"classifications" => [verdict("mpb", 0.99)]}}
    end)

    assert :ok = perform_job(ClassifyWorker, %{folder: nil})

    assert File.exists?(Path.join(root, "_Inbox/a.mp3"))
    assert is_nil(Tracks.get(track.id).genre_folder)
    assert [%{to_genre_folder: "mpb"}] = Organization.list_by(status: :pending, source: :claude)

    assert_receive {:classify_progress, %{folder: nil, status: :running, done: 0, total: 1}}

    assert_receive {:classify_progress,
                    %{folder: nil, status: :done, total: 1, suggested: 1, auto_filed: 0}}
  end

  test "a folder check proposes exits only where the AI disagrees" do
    stays = insert(:track, genre_folder: "mpb", tag_title: "Fica")
    leaves = insert(:track, genre_folder: "mpb", tag_title: "Sai")
    _elsewhere = insert(:track, genre_folder: "forro")
    Organization.subscribe_classify()

    expect(AIMock, :complete, fn _prompt, _s, _o ->
      {:ok,
       %{
         "classifications" => [
           %{"index" => 1, "folder" => "mpb", "confidence" => 0.9, "rationale" => "ok"},
           %{"index" => 2, "folder" => "forro", "confidence" => 0.95, "rationale" => "sanfona"}
         ]
       }}
    end)

    assert :ok = perform_job(ClassifyWorker, %{folder: "mpb"})

    assert [suggestion] = Organization.list_by(status: :pending, source: :claude)
    assert suggestion.track_id in [stays.id, leaves.id]
    assert suggestion.to_genre_folder == "forro"
    assert Enum.all?([stays, leaves], &(Tracks.get(&1.id).genre_folder == "mpb"))

    assert_receive {:classify_progress,
                    %{folder: "mpb", status: :done, classified: 2, agreed: 1, suggested: 1}}
  end

  test "spends nothing when the scope has nothing left to classify" do
    assert :ok = perform_job(ClassifyWorker, %{folder: nil})
  end

  test "an unknown folder is a permanent failure" do
    assert {:cancel, :unknown_genre_folder} = perform_job(ClassifyWorker, %{folder: "nope"})
  end
end
