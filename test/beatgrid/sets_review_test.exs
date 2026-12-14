defmodule Beatgrid.SetsReviewTest do
  # async: false — readiness checks files under an isolated :library_root.
  use Beatgrid.DataCase, async: false

  import Beatgrid.Factory

  alias Beatgrid.Library
  alias Beatgrid.Sets

  @moduletag :tmp_dir

  setup :isolate_library_root

  defp set_of(tracks) do
    {:ok, set} = Sets.create("Baile")
    for track <- tracks, do: {:ok, _} = Sets.append(set, track)
    set
  end

  defp order(set), do: set |> Sets.entries() |> Enum.map(& &1.track.id)

  defp on_disk(attrs) do
    track = insert(:track, Keyword.merge([status: :present], attrs))
    path = Path.join(Library.library_root(), track.rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "x")
    track
  end

  describe "readiness/1" do
    test "joins the track's health with what only the running order knows" do
      outro = [%{"ms" => 150_000, "type" => "outro", "source" => "auto"}]
      ready = on_disk(bpm_detected: 120.0, cue_points: outro)
      gone = insert(:track, status: :present, bpm_detected: nil, cue_points: [])
      quarantined = on_disk(status: :quarantined, bpm_detected: 100.0, cue_points: outro)
      closing = on_disk(bpm_detected: 100.0, cue_points: [])
      set = set_of([ready, gone, quarantined, closing])

      readiness = set |> Sets.entries() |> Sets.readiness()

      assert Map.keys(readiness) |> Enum.sort() ==
               Enum.sort([ready.id, gone.id, quarantined.id, closing.id])

      refute :missing_file in readiness[ready.id]
      refute :no_exit in readiness[ready.id]
      refute :no_bpm in readiness[ready.id]

      # the file is checked on disk now, not only in the integrity census
      assert [:missing_file | _] = readiness[gone.id]
      assert :no_exit in readiness[gone.id]
      assert :no_bpm in readiness[gone.id]

      assert [:not_in_library | _] = readiness[quarantined.id]

      # the last record plays to its end: no exit marker is not a problem here
      refute :no_exit in readiness[closing.id]
    end
  end

  describe "replace/3" do
    test "the new recording takes the same seat, section and transition type" do
      [a, b, c, other] = insert_list(4, :track, status: :present)
      set = set_of([a, b, c])
      {:ok, _} = Sets.connect(set, b, %{"type" => "echo"})
      Sets.subscribe_set(set.id)

      assert {:ok, _row} = Sets.replace(set, b, other)

      assert order(set) == [a.id, other.id, c.id]
      assert [_, %{position: 2, transition: %{"type" => "echo"}}, _] = Sets.entries(set)
      assert_receive {:set_changed, _}
    end

    test "refuses a recording already in the set and a seat that left" do
      [a, b, c] = insert_list(3, :track, status: :present)
      set = set_of([a, b])

      assert {:error, %{code: :already_in_set}} = Sets.replace(set, a, b)
      assert {:error, %{code: :track_not_in_set}} = Sets.replace(set, c, c)
      assert order(set) == [a.id, b.id]
    end
  end

  describe "move_block/3 and remove_block/2" do
    setup do
      tracks = insert_list(6, :track, status: :present)
      %{tracks: tracks, set: set_of(tracks)}
    end

    test "a block keeps its order and lands on the given place", %{tracks: tracks, set: set} do
      [a, b, c, d, e, f] = Enum.map(tracks, & &1.id)
      Sets.subscribe_set(set.id)

      assert {:ok, 2} = Sets.move_block(set, [e, c], 2)

      assert order(set) == [a, c, e, b, d, f]
      assert Enum.map(Sets.entries(set), & &1.position) == [1, 2, 3, 4, 5, 6]
      assert_receive {:set_changed, _}
      refute_receive {:set_changed, _}
    end

    test "a block can go to the end; a place past it is refused", %{tracks: tracks, set: set} do
      [a, b, c, d, e, f] = Enum.map(tracks, & &1.id)

      assert {:ok, 5} = Sets.move_block(set, [a, b], 5)
      assert order(set) == [c, d, e, f, a, b]

      assert {:error, %{code: :invalid_position}} = Sets.move_block(set, [a, b], 6)
      assert {:error, %{code: :invalid_position}} = Sets.move_block(set, [a], 0)
      assert order(set) == [c, d, e, f, a, b]
    end

    test "ids that left the set are ignored; none left is an error", %{tracks: tracks, set: set} do
      [a, b | _] = Enum.map(tracks, & &1.id)
      stale = Ecto.UUID.generate()

      assert {:ok, 2} = Sets.move_block(set, [a, stale], 2)
      assert [^b, ^a | _] = order(set)
      assert {:error, %{code: :track_not_in_set}} = Sets.move_block(set, [stale], 1)
    end

    test "removes several at once and renumbers", %{tracks: tracks, set: set} do
      [a, b, c, d, e, f] = Enum.map(tracks, & &1.id)

      assert :ok = Sets.remove_block(set, [b, e, Ecto.UUID.generate()])

      assert order(set) == [a, c, d, f]
      assert Enum.map(Sets.entries(set), & &1.position) == [1, 2, 3, 4]
      assert :ok = Sets.remove_block(set, [b])
    end
  end

  describe "restore/2" do
    test "undo restores a legacy exit to the pair it was taught on, not the temporary tail" do
      [a, b, c] = insert_list(3, :track, duration_ms: 200_000)
      set = set_of([a])
      legacy = %{"enabled" => true, "type" => "echo", "learned_from_ms" => 120_000}
      {:ok, _} = Sets.append_quiet(set, b, "pico", legacy)
      {:ok, _} = Sets.append(set, c)

      [_, removed, _] = Sets.entries(set)
      :ok = Sets.remove(set, b)
      :ok = Sets.restore(set, [removed])
      assert Sets.entry_after(set.id, a.id).transition["from_ms"] == 120_000

      :ok = Sets.remove(set, b)
      :ok = Sets.move(set, c, :top)
      :ok = Sets.restore(set, [removed])
      assert Sets.entry_after(set.id, c.id).transition["from_ms"] == 192_000
    end

    test "a block undo reorders survivors only once and a replay stays quiet" do
      tracks = insert_list(8, :track)
      set = set_of(tracks)
      removed = Enum.take(Sets.entries(set), 4)
      :ok = Sets.remove_block(set, Enum.map(removed, & &1.track.id))
      Sets.subscribe_set(set.id)

      count = :counters.new(1, [])
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(handler, [:beatgrid, :repo, :query], &count_updates/4, {self(), count})

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = Sets.restore(set, Enum.reverse(removed))
      assert order(set) == Enum.map(tracks, & &1.id)
      assert_received {:set_changed, _}
      assert :counters.get(count, 1) <= 4
      assert :ok = Sets.restore(set, removed)
      refute_received {:set_changed, _}
    end

    test "a lost track rolls back the entire undo" do
      [a, b, c] = insert_list(3, :track)
      set = set_of([a, b, c])
      removed = Enum.take(Sets.entries(set), 2)
      :ok = Sets.remove_block(set, [a.id, b.id])
      Beatgrid.Repo.delete!(b)
      Sets.subscribe_set(set.id)
      assert {:error, _} = Sets.restore(set, removed)
      assert order(set) == [c.id]
      refute_received {:set_changed, _}
    end

    test "puts removed entries back in place with their transition" do
      [a, b, c, d] = tracks = insert_list(4, :track, status: :present)
      set = set_of(tracks)
      {:ok, _} = Sets.connect(set, b, %{"type" => "fade"})
      removed = set |> Sets.entries() |> Enum.filter(&(&1.track.id in [b.id, d.id]))
      :ok = Sets.remove_block(set, [b.id, d.id])

      assert :ok = Sets.restore(set, removed)

      assert order(set) == [a.id, b.id, c.id, d.id]
      assert %{transition: %{"type" => "fade"}} = Enum.at(Sets.entries(set), 1)
      # restoring twice changes nothing
      assert :ok = Sets.restore(set, removed)
      assert order(set) == [a.id, b.id, c.id, d.id]
    end
  end

  defp count_updates(_, _, %{query: query}, {owner, count}) do
    if self() == owner and query =~ ~s(UPDATE "rec_set_tracks"), do: :counters.add(count, 1, 1)
  end

  describe "passage_reading/4" do
    defp record(attrs), do: build(:track, [soundcharts_song: nil] ++ attrs)

    defp entry(track, transition \\ %{"enabled" => true, "type" => "cut"}),
      do: %{track: track, position: 2, role: nil, transition: transition}

    test "measures tempo, key and loudness and names what deserves a listen" do
      quiet = record(bpm_manual: 100.0, camelot_manual: "8A", loudness_lufs: -10.0)
      loud = record(bpm_manual: 112.0, camelot_manual: "9A", loudness_lufs: -6.5)

      reading = Sets.passage_reading(quiet, entry(loud), %{source: :marker}, nil)

      assert reading.bpm_delta == 12.0
      assert reading.harmony == :neighbor
      assert reading.loudness_delta == 3.5
      assert reading.risks == [:loudness_jump, :tempo_jump]
    end

    test "a calm pair has no risk; unknown measures stay unknown" do
      a = record(bpm_manual: 100.0, camelot_manual: "8A", loudness_lufs: -10.0)
      b = record(bpm_manual: 104.0, camelot_manual: "8A", loudness_lufs: -11.0)
      blank = record(bpm_manual: nil, bpm_detected: nil, camelot_manual: nil)

      assert %{risks: [], harmony: :same} =
               Sets.passage_reading(a, entry(b), %{source: :marker}, nil)

      assert %{risks: [], bpm_delta: nil, harmony: nil, loudness_delta: nil} =
               Sets.passage_reading(a, entry(blank), %{source: :record_end}, nil)
    end

    test "a fallback exit and crossing voices are risks; a respiro forgives the tempo" do
      a = record(bpm_manual: 100.0)
      b = record(bpm_manual: 130.0)
      breather = %{"enabled" => true, "type" => "cut", "breather" => true}

      assert %{risks: [:fallback_exit, :voice_clash, :tempo_jump]} =
               Sets.passage_reading(a, entry(b), %{source: :fallback}, %{status: :clash})

      assert %{risks: []} =
               Sets.passage_reading(a, entry(b, breather), %{source: :breather}, nil)
    end
  end

  describe "summaries/0" do
    test "counts seats, audio length and seats that block or need preparation" do
      ok = insert(:track, status: :present, duration_ms: 120_000)
      gone = insert(:track, status: :quarantined, duration_ms: 60_000)
      set = set_of([ok, gone])
      {:ok, empty} = Sets.create("Vazio")

      summaries = Sets.summaries()

      assert %{count: 2, duration_ms: 180_000, blocking: 1} = summaries[set.id]
      refute Map.has_key?(summaries, empty.id)
    end
  end
end
