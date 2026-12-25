defmodule Beatgrid.Library.Health do
  @moduledoc """
  What stands between a track and the dance floor, in one place. Every screen
  that marks a track as broken, unprepared or awaiting a decision asks here, so
  the Library, the booth, the set editor and the dashboard cannot disagree.

  Each problem has one severity:

    * `:blocking` — the track will not play
    * `:preparation` — it plays, but something should be heard or prepared first
    * `:curation` — a decision is waiting; nothing wrong with the audio

  `:low_bitrate` and `:missing_tags` are deliberately absent: they mark a fifth
  and a half of the library and say nothing about the floor.
  """

  alias Beatgrid.Library.{HealthQuery, Track, Version}
  alias Beatgrid.Loudness
  alias Beatgrid.Sets.TransitionTiming

  @type severity :: :blocking | :preparation | :curation
  @type problem ::
          :not_in_library
          | :missing_file
          | :corrupt
          | :truncated
          | :defective
          | :gain_pending
          | :no_lyrics
          | :no_exit
          | :no_bpm
          | :move_pending
          | :rename_pending
          | :duplicate_suspect

  # Gravest first; every list of problems this module returns keeps this order.
  @severities [
    not_in_library: :blocking,
    missing_file: :blocking,
    corrupt: :blocking,
    truncated: :preparation,
    defective: :preparation,
    gain_pending: :preparation,
    no_lyrics: :preparation,
    no_exit: :preparation,
    no_bpm: :preparation,
    move_pending: :curation,
    rename_pending: :curation,
    duplicate_suspect: :curation
  ]
  @problems Keyword.keys(@severities)

  @defect_tag "com defeito"

  @doc "Every problem, gravest first."
  @spec problems() :: [problem()]
  def problems, do: @problems

  @doc "How much a problem matters on the floor."
  @spec severity(problem()) :: severity()
  def severity(problem), do: Keyword.fetch!(@severities, problem)

  @doc "The first reason a recording cannot play, from the track alone without a query."
  @spec blocking_problem(Track.t()) :: problem() | nil
  def blocking_problem(%Track{} = track), do: List.first(blocking_problems(track))

  defp blocking_problems(facts) do
    checks = [
      not_in_library: facts.status != :present,
      missing_file: facts.integrity_status == :missing_file,
      corrupt: facts.integrity_status == :corrupt or :corrupt in facts.quality_issues
    ]

    for {problem, true} <- checks, do: problem
  end

  @doc "The tag the DJ puts on a recording that plays badly; the manual defect mark."
  @spec defect_tag() :: String.t()
  def defect_tag, do: @defect_tag

  @doc "Whether a tag is the defect mark, however the DJ typed its case and spacing."
  @spec defect_tag?(String.t()) :: boolean()
  def defect_tag?(tag), do: tag |> String.trim() |> String.downcase() == @defect_tag

  @doc """
  The problems of each track, gravest first, read fresh in one query. Accepts
  tracks or ids; a healthy track maps to `[]` and an unknown id is absent.
  """
  @spec for_tracks([Track.t() | Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [problem()]}
  def for_tracks(tracks_or_ids) do
    tracks_or_ids
    |> Enum.map(fn
      %Track{id: id} -> id
      id -> id
    end)
    |> HealthQuery.facts()
    |> Map.new(&{&1.id, diagnose(&1)})
  end

  @doc "The problems of one track, gravest first."
  @spec for_track(Track.t() | Ecto.UUID.t()) :: [problem()]
  def for_track(track_or_id) do
    [track_or_id] |> for_tracks() |> Map.values() |> List.first([])
  end

  @doc "Number of blocking problems among present tracks."
  @spec blocked_count() :: non_neg_integer()
  defdelegate blocked_count(), to: HealthQuery

  @doc "How many present tracks have each problem; every problem is a key."
  @spec counts() :: %{problem() => non_neg_integer()}
  def counts do
    found = :present |> HealthQuery.facts() |> Enum.flat_map(&diagnose/1) |> Enum.frequencies()
    Map.new(@problems, &{&1, Map.get(found, &1, 0)})
  end

  @doc "The present tracks behind one of `counts/0`."
  @spec track_ids(problem()) :: [Ecto.UUID.t()]
  def track_ids(problem) when problem in @problems do
    for facts <- HealthQuery.facts(:present), problem in diagnose(facts), do: facts.id
  end

  # shortcut: the present library is judged in memory so SQL never restates the gain,
  # exit and BPM rules; move the counts to SQL if the library outgrows a few thousand tracks.
  defp diagnose(facts) do
    checks = [
      truncated: :truncated in facts.quality_issues,
      defective: Enum.any?(facts.tags, &defect_tag?/1),
      gain_pending: is_nil(facts.gain_applied_at) and Loudness.needs_gain?(facts),
      no_lyrics: not facts.transcribed? and not instrumental?(facts),
      # Without an early exit the automatic ending lets the record play out, so only a
      # recording with no known end has nowhere to leave from.
      no_exit: match?({nil, :fallback}, TransitionTiming.exit_point(facts, nil)),
      no_bpm: is_nil(facts.bpm),
      move_pending: facts.move_pending?,
      rename_pending: facts.rename_pending?,
      duplicate_suspect: facts.duplicate_suspect?
    ]

    blocking_problems(facts) ++ for {problem, true} <- checks, do: problem
  end

  # The only instrumental the model knows: a version label in the title or filename.
  defp instrumental?(facts),
    do: Version.label(facts.tag_title || facts.filename) == "instrumental"
end
