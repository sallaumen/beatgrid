defmodule Beatgrid.Organization.ClassificationAI do
  @moduledoc """
  AI genre classification. Builds a rubric prompt from the genre folders + each track's
  tags and Soundcharts data, asks the AI client for a verdict, and turns disagreements
  with the current folder into pending `:claude` `MoveSuggestion`s — reusing approve →
  apply → undo. Nothing moves on disk until approved.
  """
  require Logger
  import Ecto.Query

  alias Beatgrid.AI
  alias Beatgrid.AI.Schema
  alias Beatgrid.Library.{GenreFolders, Track, Tracks}
  alias Beatgrid.Organization
  alias Beatgrid.Repo
  alias Beatgrid.Review
  alias Beatgrid.Settings

  defmodule Verdict do
    @moduledoc "Per-track classification verdict."
    @type t :: %__MODULE__{}
    defstruct [:track, :folder, :confidence, :rationale]
  end

  @auto_file_confidence Application.compile_env(
                          :beatgrid,
                          [Beatgrid.Organization, :auto_file_confidence],
                          0.80
                        )

  @doc "Confiança mínima pra ARQUIVAR sozinho (Settings em runtime; default da config)."
  @spec auto_file_confidence() :: float()
  def auto_file_confidence, do: Settings.get(:auto_file_confidence, @auto_file_confidence)

  @doc "Classifies a batch of tracks into genre folders via the AI client."
  @spec classify_tracks([Track.t()]) :: {:ok, [Verdict.t()]} | {:error, term()}
  def classify_tracks(tracks) when is_list(tracks) do
    tracks = Repo.preload(tracks, :soundcharts_song)
    folders = GenreFolders.list()
    prompt = build_prompt(folders, tracks)
    schema = classification_schema(Enum.map(folders, & &1.key))

    with {:ok, %{"classifications" => list}} <- AI.complete(prompt, schema) do
      {:ok, to_results(list, tracks)}
    end
  end

  @doc """
  Classifies every present track (in batches) and proposes a `:claude` move where the AI
  disagrees with the current folder. `opts`: `:limit`, `:batch_size`, `:tracks`,
  `:on_progress` (`fn done, total -> ... end`, fired after each batch so long runs
  show live movement instead of a stalled bar), and `:auto_file` (default `true`;
  `false` leaves every verdict as a pending suggestion, whatever its confidence).
  """
  @spec reclassify(keyword()) :: %{
          classified: non_neg_integer(),
          suggested: non_neg_integer(),
          auto_filed: non_neg_integer(),
          agreed: non_neg_integer(),
          errors: non_neg_integer()
        }
  def reclassify(opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, AI.batch_size())
    on_progress = Keyword.get(opts, :on_progress, fn _done, _total -> :ok end)
    auto_file? = Keyword.get(opts, :auto_file, true)
    batch_id = Uniq.UUID.uuid7()
    pending = pending_claude_track_ids()
    acc0 = %{classified: 0, suggested: 0, auto_filed: 0, agreed: 0, errors: 0, done: 0}

    tracks = opts[:tracks] || present_tracks(opts)
    total = length(tracks)

    tracks
    |> Enum.chunk_every(batch_size)
    |> Enum.reduce(acc0, fn batch, acc ->
      acc =
        case classify_tracks(batch) do
          {:ok, results} ->
            Enum.reduce(results, acc, &apply_result(&1, &2, pending, batch_id, auto_file?))

          {:error, _reason} ->
            %{acc | errors: acc.errors + length(batch)}
        end

      acc = %{acc | done: acc.done + length(batch)}
      on_progress.(acc.done, total)
      acc
    end)
    |> Map.delete(:done)
  end

  @doc """
  Present tracks of one folder (`nil` = no folder yet) that have no pending AI
  suggestion: the ones a classification run can still say something new about.
  """
  @spec candidates(String.t() | nil) :: [Track.t()]
  def candidates(folder) do
    pending = pending_claude_track_ids()

    [status: :present, genre_folder: folder]
    |> Tracks.list_by()
    |> Enum.reject(&MapSet.member?(pending, &1.id))
  end

  # --- internals (moved verbatim from Beatgrid.AI) ---

  defp apply_result(
         %Verdict{track: track, folder: folder} = result,
         acc,
         pending,
         batch_id,
         auto_file?
       ) do
    acc = %{acc | classified: acc.classified + 1}

    cond do
      folder == track.genre_folder ->
        %{acc | agreed: acc.agreed + 1}

      MapSet.member?(pending, track.id) ->
        acc

      true ->
        {:ok, suggestion} =
          Organization.create_suggestion(%{
            track_id: track.id,
            from_rel_path: track.rel_path,
            to_genre_folder: folder,
            source: :claude,
            confidence: result.confidence,
            reason: String.slice(result.rationale || "", 0, 250),
            batch_id: batch_id
          })

        auto_filed? =
          auto_file? and maybe_auto_file(suggestion, result.confidence, track, folder)

        %{
          acc
          | suggested: acc.suggested + 1,
            auto_filed: acc.auto_filed + if(auto_filed?, do: 1, else: 0)
        }
    end
  end

  # True only when the suggestion was auto-applied (moved on disk) successfully.
  # A folder the DJ chose, even while this run was asking the AI, is never overruled:
  # that suggestion waits in Revisão.
  defp maybe_auto_file(suggestion, confidence, track, folder) do
    if is_number(confidence) and confidence >= auto_file_confidence() and unfiled?(track.id) do
      case Review.file_track(suggestion, suggestion.batch_id) do
        :failed ->
          Logger.warning("auto-arquivar falhou para track #{track.id} (#{folder})",
            track_id: track.id
          )

          false

        :ok ->
          true
      end
    else
      false
    end
  end

  defp unfiled?(id), do: match?(%{genre_folder: nil}, Tracks.get(id))

  defp to_results(list, tracks) do
    list
    |> Enum.map(fn item ->
      case Enum.at(tracks, (item["index"] || 0) - 1) do
        nil ->
          nil

        track ->
          %Verdict{
            track: track,
            folder: item["folder"],
            confidence: item["confidence"],
            rationale: item["rationale"]
          }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp present_tracks(opts) do
    query = from(t in Track, where: t.status == :present, order_by: [asc: :rel_path])
    query = if limit = opts[:limit], do: limit(query, ^limit), else: query

    query
    |> preload(:soundcharts_song)
    |> Repo.all()
  end

  defp pending_claude_track_ids do
    [status: :pending, source: :claude]
    |> Organization.list_by()
    |> MapSet.new(& &1.track_id)
  end

  defp build_prompt(folders, tracks) do
    rubric =
      Enum.map_join(folders, "\n", fn f -> "- #{f.key} — #{f.display_name}: #{f.description}" end)

    lines = tracks |> Enum.with_index(1) |> Enum.map_join("\n", fn {t, i} -> track_line(i, t) end)

    """
    You are classifying a DJ's Brazilian music library (forró / MPB / samba and related) into
    genre folders. Assign each track to EXACTLY ONE folder by its `key`.

    How to decide:
    - The folder DESCRIPTIONS below are the rubric and the authority — match each track's actual
      sound, era and instrumentation to the description that fits best, not just the artist name.
    - Weight the Soundcharts signals heavily when present: subgenres first, then BPM, energy and
      year. With sparse signals, lean on artist/title knowledge and lower the confidence.
    - Distinguish the forró sub-styles by the rubric (e.g. traditional pé-de-serra/roots with
      zabumba–triângulo–sanfona vs. later/electronic/universitário vs. the classics era). When
      torn between two forró folders, pick the better fit and lower the confidence.
    - A singer-songwriter / MPB act belongs in `mpb` UNLESS the specific track is clearly a
      forró arrangement — then follow the rubric (a forró-scene recording stays in forró).

    Folders:
    #{rubric}

    Tracks (classify each by its number):
    #{lines}

    For each track return {index, folder (one of the keys above), confidence 0.0–1.0,
    rationale (one short phrase explaining the fit)}.

    Write the rationale in Brazilian Portuguese. It is the only part of your answer the DJ
    reads, on the card where he decides whether to move the file.
    """
  end

  defp track_line(index, track) do
    song = track.soundcharts_song

    "#{index}. artist=#{inspect(track.tag_artist)} title=#{inspect(track.tag_title)} current_folder=#{inspect(track.genre_folder)}#{song_signals(song)}"
  end

  defp song_signals(%{} = song) do
    year = song.release_date && song.release_date.year

    " subgenres=#{inspect(song.subgenres)} bpm=#{inspect(song.tempo_bpm)}" <>
      " energy=#{inspect(song.energy)} year=#{inspect(year)}"
  end

  defp song_signals(_song), do: ""

  defp classification_schema(keys) do
    Schema.list_of("classifications", %{
      "index" => Schema.integer(),
      "folder" => Schema.string(enum: keys),
      "confidence" => Schema.number(),
      "rationale" => Schema.string()
    })
  end
end
