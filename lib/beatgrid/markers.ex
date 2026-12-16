defmodule Beatgrid.Markers do
  @moduledoc """
  Automatic cue-marker detection. Runs the `Audio.MarkerDetector` port on a track's
  file and writes the detected intro/outro/section markers (`source: "auto"`) onto
  its `cue_points` — replacing any prior auto markers but PRESERVING manual ones —
  then broadcasts so the player and the track page refresh.
  """
  import Ecto.Query, only: [from: 2]

  alias Beatgrid.Audio.MarkerDetector
  alias Beatgrid.Library
  alias Beatgrid.Library.{EndingVoice, MusicalOpening, RepeatedCue, Track, Tracks}
  alias Beatgrid.Lyrics
  alias Beatgrid.Playback
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Repo
  alias Beatgrid.Workers.MarkerAnalyzeWorker

  # NOT "markers": that topic already carries {:markers_changed, id} to the
  # player and the track page (NowPlaying) — a tick there crashes their views.
  @topic "markers_progress"

  @doc "Subscribe to marker-mapping progress (`{:markers_tick}` — contract: `Beatgrid.Events`)."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a progress tick so the Painel refreshes its marker counts."
  @spec broadcast_tick() :: :ok
  def broadcast_tick, do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:markers_tick})

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Audio.MarkerDetector, :adapter],
             Beatgrid.Audio.MarkerDetectorCli
           )

  @doc "Detects markers for a track and persists them (auto markers), then broadcasts."
  @spec detect(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def detect(track) do
    with {:ok, detection} <- QuietMode.run_analysis(fn -> @adapter.detect(abs_path(track)) end),
         lines = Lyrics.lines(track.id),
         {:ok, updated} <-
           Tracks.replace_auto_markers(track, fn cues ->
             auto_markers(detection, %{track | cue_points: cues}, lines)
           end) do
      Playback.broadcast_markers_changed(updated.id)
      broadcast_tick()
      {:ok, updated}
    end
  end

  @doc "Builds auto-marker maps from a detection (intro/outro + section cues)."
  @spec auto_markers(MarkerDetector.detection(), map(), list()) :: [map()]
  def auto_markers(
        detection,
        track \\ %{raw_tags: %{}, cue_points: [], duration_ms: nil},
        lines \\ []
      ) do
    sections =
      if Map.has_key?(detection, :repeats) do
        RepeatedCue.from_detection(detection, track, lines)
      else
        for ms <- detection[:sections] || [], do: marker(ms, "cue")
      end

    outro = marker(detection[:outro_ms], "outro")

    measured =
      cond do
        is_nil(outro) or not is_number(detection[:outro_drop_db]) -> outro
        # An untranscribed recording gives no evidence that its ending is free of voice.
        not EndingVoice.heard?(track, lines) -> nil
        EndingVoice.protected?(track, lines, outro["ms"]) -> nil
        true -> Map.put(outro, "drop_db", detection.outro_drop_db)
      end

    [intro(detection, track, lines), measured | sections]
    |> Enum.reject(&is_nil/1)
  end

  defp intro(detection, track, lines) do
    if MusicalOpening.youtube?(track) and Map.has_key?(detection, :opening),
      do: MusicalOpening.marker(track, detection.opening, lines),
      else: marker(detection[:intro_ms], "intro")
  end

  defp marker(ms, type) when is_integer(ms) and ms >= 0,
    do: %{"ms" => ms, "label" => nil, "type" => type, "source" => "auto"}

  defp marker(_ms, _type), do: nil

  defp abs_path(track), do: Path.join(Library.library_root(), track.rel_path)

  # ---- bulk mapping (Painel) ----

  @doc "Ids of `present` tracks that have no automatic marker yet."
  @spec unmapped_ids() :: [binary()]
  def unmapped_ids, do: Tracks.marker_track_ids(:unmapped)

  @doc "How many `present` tracks still lack automatic markers."
  @spec unmapped_count() :: non_neg_integer()
  def unmapped_count do
    %{mapped: mapped, total: total} = progress()
    total - mapped
  end

  @doc "Mapped-vs-total counts over present tracks (for the Painel's progress bar)."
  @spec progress() :: %{mapped: non_neg_integer(), total: non_neg_integer()}
  defdelegate progress(), to: Tracks, as: :marker_progress

  @doc "Marker-analysis jobs still in flight — the live feedback for a re-map."
  @spec queued_count() :: non_neg_integer()
  def queued_count do
    Repo.aggregate(
      from(j in Oban.Job,
        where: j.worker == "Beatgrid.Workers.MarkerAnalyzeWorker",
        where: j.state in ["available", "scheduled", "executing", "retryable"]
      ),
      :count
    )
  end

  @doc """
  Enqueues a `MarkerAnalyzeWorker` for every present track without auto markers
  (manual markers are preserved by the worker). Returns `{:ok, enqueued_count}`.
  """
  @spec enqueue_unmapped() :: {:ok, non_neg_integer()}
  def enqueue_unmapped, do: enqueue_ids(unmapped_ids())

  @doc """
  Re-enqueues marker analysis for EVERY present track — the rollout path after
  a detector upgrade. Auto markers are replaced; manual ones survive.
  """
  @spec enqueue_all() :: {:ok, non_neg_integer()}
  def enqueue_all, do: enqueue_ids(Tracks.marker_track_ids(:all))

  @doc "Enqueues marker analysis for the given tracks; manual markers survive."
  @spec enqueue_tracks([Ecto.UUID.t()]) :: {:ok, non_neg_integer()}
  def enqueue_tracks(ids) when is_list(ids), do: enqueue_ids(ids)

  defp enqueue_ids(ids) do
    count =
      Enum.reduce(ids, 0, fn id, acc ->
        case MarkerAnalyzeWorker.enqueue(id) do
          {:ok, %Oban.Job{conflict?: false}} -> acc + 1
          _conflict_or_error -> acc
        end
      end)

    {:ok, count}
  end
end
