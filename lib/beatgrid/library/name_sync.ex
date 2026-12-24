defmodule Beatgrid.Library.NameSync do
  @moduledoc """
  Syncs file names to the canonical `"Artist - Title"` — derived from the linked
  Soundcharts song when there is a match, and from the ID3/parsed tags when there
  is none (so a YouTube download named `ekPJXrNwsAc.mp3` with good tags still
  gets a proposal instead of staying invisible forever). Song-backed proposals
  carry the match confidence; tag-backed ones are capped at `:medium`. Everything
  lands as a pending `RenameSuggestion` for review, and every applied rename goes
  through `Library.rename_reviewed/2` (disk move + row update), reversible via `undo/1`.
  """
  import Ecto.Query, only: [from: 2]

  alias Beatgrid.Library

  alias Beatgrid.Library.{
    Filename,
    RenameSuggestion,
    RenameSuggestionQuery,
    Track,
    TrackQuery,
    Tracks
  }

  alias Beatgrid.Repo

  @doc ~S(Canonical filename `"<artist> - <title><ext>"` in the library root.)
  @spec canonical_filename(String.t(), String.t(), String.t()) ::
          String.t() | {:error, Beatgrid.Error.t()}
  def canonical_filename(artist, title, ext) do
    with {:ok, name} <- Filename.canonical(artist, title, ext, "."), do: name
  end

  @spec get(Ecto.UUID.t()) :: RenameSuggestion.t() | nil
  def get(id), do: Repo.get(RenameSuggestion, id)

  @spec list_by(keyword()) :: [RenameSuggestion.t()]
  def list_by(opts \\ []), do: RenameSuggestionQuery.list_by(opts)

  @spec count(keyword()) :: non_neg_integer()
  def count(opts \\ []), do: RenameSuggestionQuery.count(opts)

  @doc """
  Creates a pending rename suggestion for each present track whose file name
  differs from its canonical name — from the Soundcharts match when linked, from
  the tags otherwise. Skips tracks already pending. Returns the batch id, count and per-track errors.
  """
  @spec propose() :: {:ok, %{batch_id: Ecto.UUID.t(), created: non_neg_integer(), errors: list()}}
  def propose do
    batch_id = Uniq.UUID.uuid7()
    pending = MapSet.new(RenameSuggestionQuery.list_by(status: :pending), & &1.track_id)

    collect = fn track, acc ->
      if MapSet.member?(pending, track.id), do: acc, else: collect_proposal(track, acc)
    end

    initial = %{batch_id: batch_id, created: 0, errors: []}
    matched = Enum.reduce(TrackQuery.present_resolved_with_song(), initial, collect)
    {:ok, Enum.reduce(TrackQuery.present_unmatched(), matched, collect)}
  end

  defp collect_proposal(track, result) do
    case propose_track(track, result.batch_id) do
      {:ok, :no_change} -> result
      {:ok, _suggestion} -> %{result | created: result.created + 1}
      {:error, reason} -> %{result | errors: [{track.id, reason} | result.errors]}
    end
  end

  @doc "Applies every pending high-confidence suggestion (auto-rename). Returns counts."
  @spec apply_auto() :: {:ok, %{applied: non_neg_integer(), failed: non_neg_integer()}}
  def apply_auto do
    [status: :pending, confidence: :high]
    |> RenameSuggestionQuery.list_by()
    |> apply_batch()
  end

  @doc "Applies the given suggestions; one failure doesn't abort the batch."
  @spec apply_batch([RenameSuggestion.t()]) ::
          {:ok, %{applied: non_neg_integer(), failed: non_neg_integer()}}
  def apply_batch(suggestions) do
    results = Enum.map(suggestions, &apply_one/1)

    {:ok,
     %{
       applied: Enum.count(results, &(&1 == :applied)),
       failed: Enum.count(results, &(&1 == :failed))
     }}
  end

  @doc "Sets a suggestion's review status (approve/reject/reset)."
  @spec set_status(RenameSuggestion.t(), atom()) ::
          {:ok, RenameSuggestion.t()} | {:error, Ecto.Changeset.t()}
  def set_status(suggestion, status), do: update_status(suggestion, status)

  @doc "Edits the proposed file name and marks the suggestion approved."
  @spec edit_to(RenameSuggestion.t(), String.t()) ::
          {:ok, RenameSuggestion.t()} | {:error, Ecto.Changeset.t()}
  def edit_to(suggestion, to_filename) do
    suggestion
    |> RenameSuggestion.changeset(%{to_filename: to_filename, status: :approved, error: nil})
    |> Repo.update()
  end

  @doc """
  Updates a suggestion's proposed name + AI rationale/confidence (keeps its status).
  The AI takes minutes to answer: a card the DJ changed meanwhile is left as he left it.
  """
  @spec refine(RenameSuggestion.t(), map()) ::
          {:ok, RenameSuggestion.t()} | {:error, :changed | Ecto.Changeset.t()}
  def refine(%{id: id, status: status, to_filename: name}, attrs) do
    Repo.transact(fn ->
      query = from s in RenameSuggestion, where: s.id == ^id, lock: "FOR UPDATE"

      case Repo.one(query) do
        %{status: ^status, to_filename: ^name} = current ->
          current |> RenameSuggestion.changeset(attrs) |> Repo.update()

        _changed ->
          {:error, :changed}
      end
    end)
  end

  @doc "Replaces a suggestion's reason (used to dismiss an audit flag)."
  @spec set_reason(RenameSuggestion.t(), String.t() | nil) ::
          {:ok, RenameSuggestion.t()} | {:error, Ecto.Changeset.t()}
  def set_reason(suggestion, reason) do
    suggestion |> RenameSuggestion.changeset(%{reason: reason}) |> Repo.update()
  end

  @doc """
  Creates a fresh pending suggestion for a single track from its current match
  (used after a re-resolve). Returns `{:ok, :no_change}` when the file name
  already matches the canonical or the track has no usable match.
  """
  @spec repropose(Track.t()) :: {:ok, RenameSuggestion.t() | :no_change} | {:error, term()}
  def repropose(track) do
    track = Repo.preload(track, :soundcharts_song)

    if track.soundcharts_song,
      do: propose_track(track, Uniq.UUID.uuid7()),
      else: {:ok, :no_change}
  end

  @doc """
  Reverses an applied rename, restoring the original file name. A name given to the track
  since then stays.
  """
  @spec undo(RenameSuggestion.t()) :: {:ok, RenameSuggestion.t()} | {:error, term()}
  def undo(%RenameSuggestion{status: :applied} = suggestion) do
    with %Track{} = track <- Tracks.get(suggestion.track_id),
         :ok <- ensure_still_named(track, suggestion),
         {:ok, _moved} <- Library.rename(track, suggestion.from_filename) do
      update_status(suggestion, :undone)
    end
  end

  def undo(%RenameSuggestion{}), do: {:error, :not_applied}

  # --- internals ---

  defp ensure_still_named(track, suggestion) do
    if Filename.same_name?(track.filename, suggestion.to_filename),
      do: :ok,
      else: {:error, :renamed_since}
  end

  defp source_credit(%Track{soundcharts_song: %{credit_name: artist, name: title}})
       when is_binary(artist) and is_binary(title), do: {artist, title}

  defp source_credit(%Track{soundcharts_song_id: id}) when not is_nil(id), do: nil

  defp source_credit(%Track{tag_artist: artist, tag_title: title})
       when is_binary(artist) and artist != "" and is_binary(title) and title != "",
       do: {artist, title}

  defp source_credit(_track), do: nil

  defp propose_track(track, batch_id) do
    with {artist, title} <- source_credit(track),
         {:ok, name} <- filename_for(track, artist, title) do
      if name == track.filename,
        do: {:ok, :no_change},
        else: create_suggestion(track, name, batch_id)
    else
      nil -> {:ok, :no_change}
      {:error, _} = error -> error
    end
  end

  @doc "A filename for this track's directory, including occupants of competing names."
  @spec filename_for(Track.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, Beatgrid.Error.t()}
  def filename_for(track, artist, title) do
    ext = Path.extname(track.filename)
    dir = Path.dirname(track.rel_path)

    # Keep numbered recordings stable without scanning every earlier collision again.
    if Filename.check_path(track.rel_path) == :ok and
         Filename.version(artist, title, ext, dir, track.filename) do
      {:ok, track.filename}
    else
      with {:ok, rel} <- Library.available_credit_path(artist, title, ext, dir, track.rel_path),
           do: {:ok, Path.basename(rel)}
    end
  end

  defp create_suggestion(track, canonical, batch_id) do
    attrs =
      Map.merge(suggestion_source(track), %{
        track_id: track.id,
        from_rel_path: track.rel_path,
        from_filename: track.filename,
        to_filename: canonical,
        status: :pending,
        batch_id: batch_id
      })

    %RenameSuggestion{}
    |> RenameSuggestion.changeset(attrs)
    |> Repo.insert()
  end

  # A Soundcharts-backed proposal carries the match confidence; a tag-backed one
  # is capped at :medium — tags are self-reported, so it never auto-applies.
  defp suggestion_source(%Track{soundcharts_song: %{credit_name: credit, name: name}} = track)
       when is_binary(credit) and is_binary(name) do
    %{confidence: track.sc_match_confidence, reason: "soundcharts: #{credit} - #{name}"}
  end

  defp suggestion_source(track) do
    %{confidence: :medium, reason: "tags: #{track.tag_artist} - #{track.tag_title}"}
  end

  defp apply_one(suggestion) do
    with %Track{} = track <- Tracks.get_with_song(suggestion.track_id),
         {:ok, moved} <- Library.rename_reviewed(track, reviewed_name(suggestion, track)) do
      mark_applied(suggestion, moved.filename)
      :applied
    else
      error ->
        mark_failed(suggestion, error)
        :failed
    end
  end

  defp reviewed_name(suggestion, track) do
    with {artist, title} <- source_credit(track),
         ext = Path.extname(suggestion.from_filename),
         dir = Path.dirname(suggestion.from_rel_path),
         n when is_integer(n) <- Filename.version(artist, title, ext, dir, suggestion.to_filename) do
      {artist, title, n}
    else
      _ -> suggestion.to_filename
    end
  end

  defp mark_applied(suggestion, actual_name) do
    update_status(suggestion, :applied,
      to_filename: actual_name,
      error: nil,
      applied_at: DateTime.truncate(DateTime.utc_now(), :second)
    )
  end

  defp mark_failed(suggestion, {:error, %Beatgrid.Error{code: :filename_too_long}}) do
    update_status(suggestion, :pending,
      error: "O nome não cabe nesta pasta. Edite a sugestão com um nome mais curto."
    )
  end

  defp mark_failed(suggestion, error),
    do: update_status(suggestion, :failed, error: inspect(error))

  defp update_status(suggestion, status, extra \\ []) do
    suggestion
    |> RenameSuggestion.changeset(Enum.into(extra, %{status: status}))
    |> Repo.update()
  end
end
