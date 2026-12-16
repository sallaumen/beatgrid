defmodule Beatgrid.Dedup do
  @moduledoc """
  Detects duplicate tracks in five passes — exact (identical file hash), fuzzy
  (same normalized artist + title), near (same artist + same BASE title with
  decorations stripped + duration within tolerance) and title + duration with the
  artist ignored, then imported titles with displaced credits — and records them as
  reviewable groups, each with a suggested keeper (highest bitrate, then
  longest, then first by path).

  `detect/0` rebuilds the PENDING groups from the current tracks; resolved
  groups (kept or dismissed by the user) are decisions and stay decided — a
  signature only comes back when its member set changed (new evidence).
  """
  import Ecto.Query, only: [where: 3]

  alias Beatgrid.Dedup.{DedupQuery, DuplicateGroup, DuplicateMember, ImportMatch}
  alias Beatgrid.{Library, Operations, Repo, Sets, Settings}
  alias Beatgrid.Library.{Health, Marker, Track, Tracks, Version}

  @topic "dedup"
  @last_scan_key "dedup.last_scan"

  @type scan :: %{
          at: DateTime.t() | nil,
          tracks: non_neg_integer() | nil,
          groups: non_neg_integer() | nil,
          updated_rules?: boolean(),
          new_tracks: non_neg_integer(),
          present: non_neg_integer()
        }

  defdelegate list_groups, to: DedupQuery
  defdelegate count_groups, to: DedupQuery

  @doc """
  Pending (unresolved) duplicate groups, members + tracks + songs preloaded. Groups
  that dropped below 2 members (e.g. a member was hard-deleted, cascading its row)
  are degenerate and filtered out — a group of one isn't a duplicate.
  """
  @spec list_pending() :: [DuplicateGroup.t()]
  def list_pending do
    DedupQuery.list_pending() |> Enum.filter(&(length(&1.members) >= 2))
  end

  @doc "One duplicate group by id, members + tracks + songs preloaded, or nil."
  @spec get_group(Ecto.UUID.t()) :: DuplicateGroup.t() | nil
  def get_group(id), do: DedupQuery.get(id)

  @spec set_group_status(DuplicateGroup.t(), atom()) ::
          {:ok, DuplicateGroup.t()} | {:error, Ecto.Changeset.t()}
  def set_group_status(group, status),
    do: group |> DuplicateGroup.changeset(%{status: status}) |> Repo.update()

  @doc "Subscribe to dedup-progress events (`{:dedup_progress, payload}`)."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a dedup-progress event (contract: `Beatgrid.Events`)."
  @spec broadcast_progress(Beatgrid.Events.dedup_progress()) :: :ok
  def broadcast_progress(payload),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:dedup_progress, payload})

  @doc """
  Attempts to resolve a pending group by keeping `keeper_track_id` and
  quarantining eligible remaining tracks. Each successful move records an
  undoable operation in this attempt's batch. Any failed move leaves the group
  pending; retry skips already-quarantined members. The returned failures name
  the actual member and reason so partial success is not mistaken for completion.
  """
  @spec resolve_group(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, %{quarantined: non_neg_integer(), failed: [map()], batch_id: Ecto.UUID.t()}}
          | {:error, term()}
  def resolve_group(group_id, keeper_track_id) do
    with_group_lock(group_id, fn ->
      resolve_pending_group(group_id, keeper_track_id, Uniq.UUID.uuid7())
    end)
  end

  @doc """
  Resolves every group in `group_ids` that is still `obvious?/1`, each with its
  recommended copy, under ONE batch id so a single undo restores all the moves.
  A group that stopped being obvious since it was listed is left pending.
  """
  @spec resolve_obvious([Ecto.UUID.t()]) ::
          {:ok,
           %{
             resolved: [Ecto.UUID.t()],
             quarantined: non_neg_integer(),
             failed: [map()],
             batch_id: Ecto.UUID.t()
           }}
  def resolve_obvious(group_ids) do
    batch_id = Uniq.UUID.uuid7()

    results =
      for id <- group_ids,
          {:ok, result} <- [with_group_lock(id, fn -> resolve_if_obvious(id, batch_id) end)],
          do: {id, result}

    batch_result(results, batch_id)
  end

  # This is a review threshold, not the looser candidate detection window.
  # Even a matching grid can end in a different fade or a cut-off last phrase.
  @batch_duration_spread_ms 2_000
  @doc "Timing differences that require an individual decision before quarantine."
  @spec timing_warning(DuplicateGroup.t()) :: nil | :unmeasured | {:duration, pos_integer()}
  def timing_warning(%DuplicateGroup{match_type: :exact_hash}), do: nil

  def timing_warning(group) do
    durations = Enum.map(group.members, & &1.track.duration_ms)

    if durations != [] and Enum.all?(durations, &(is_integer(&1) and &1 > 0)) do
      {shortest, longest} = Enum.min_max(durations)
      gap = longest - shortest
      if gap > @batch_duration_spread_ms, do: {:duration, gap}
    else
      :unmeasured
    end
  end

  @doc "Whether a reviewed batch can move every other copy. Show gold overrides before confirmation."
  @spec selectable?(DuplicateGroup.t(), Ecto.UUID.t() | nil) :: boolean()
  def selectable?(group, id) do
    case Enum.split_with(group.members, &(&1.track_id == id)) do
      {[%{track: %{status: :present}} = keeper], [_ | _] = others} ->
        is_nil(timing_warning(group)) and safe_keeper?(keeper.track) and
          Enum.all?(others, fn member ->
            member.track.status == :present and not protected_edits?(member.track) and
              not different_recording?(member, member_isrc(keeper))
          end)

      _ ->
        false
    end
  end

  @doc "Identity and curation of the copies shown in a quarantine preview."
  @spec preview(DuplicateGroup.t()) :: tuple()
  def preview(group) do
    members =
      Map.new(group.members, fn member ->
        fields =
          Map.take(member.track, [
            :rel_path,
            :status,
            :content_sha256,
            :tag_artist,
            :tag_title,
            :rating,
            :integrity_status,
            :youtube_views,
            :bpm_manual,
            :camelot_manual,
            :gold_status,
            :gold_manual,
            :tags,
            :manual_fields,
            :sacred_ending,
            :cue_points,
            :personal_note,
            :soundcharts_song_id,
            :bitrate_kbps,
            :duration_ms,
            :quality_issues
          ])

        {member.track_id, {member_isrc(member), fields}}
      end)

    {group.keeper_track_id, group.match_type, members}
  end

  @doc "Resolve individually selected groups together, checking the reviewed copies again under lock."
  @spec resolve_selected([{DuplicateGroup.t(), Ecto.UUID.t()}]) :: {:ok, map()}
  def resolve_selected(choices) do
    batch_id = Uniq.UUID.uuid7()

    results =
      Enum.map(choices, fn {shown, keeper_id} ->
        result = with_group_lock(shown.id, fn -> resolve_reviewed(shown, keeper_id, batch_id) end)
        {shown.id, selected_result(result, shown, keeper_id)}
      end)

    batch_result(results, batch_id)
  end

  defp resolve_reviewed(shown, keeper_id, batch_id) do
    with {:ok, group} <- fetch_pending_group(shown.id),
         true <- preview(group) == preview(shown) and selectable?(group, keeper_id) do
      resolve_loaded_group(group, keeper_id, batch_id)
    else
      _ -> {:error, :stale}
    end
  end

  defp selected_result({:ok, result}, _, _), do: result

  defp selected_result({:error, reason}, group, keeper_id) do
    keeper = Enum.find(group.members, &(&1.track_id == keeper_id)) || hd(group.members)
    {:error, failure} = quarantine_failure(keeper, reason)
    %{quarantined: 0, failed: [failure]}
  end

  defp batch_result(results, batch_id) do
    {:ok,
     %{
       resolved: for({id, %{failed: []}} <- results, do: id),
       quarantined: results |> Enum.map(fn {_, r} -> r.quarantined end) |> Enum.sum(),
       failed: Enum.flat_map(results, fn {_, r} -> r.failed end),
       batch_id: batch_id
     }}
  end

  defp resolve_if_obvious(group_id, batch_id) do
    case fetch_pending_group(group_id) do
      {:ok, group} ->
        if obvious?(group),
          do: resolve_pending_group(group_id, group.keeper_track_id, batch_id),
          else: {:error, :not_obvious}

      error ->
        error
    end
  end

  @doc """
  True when the recommended copy can be kept without listening: every copy is
  present and the same audio as the recommended one (identical file, or length
  within a second and the same measured tempo), the recommended copy wins or ties
  on bitrate and folder, and no copy that would leave carries curation of its own
  (rating, Selo Ouro, a DJ marker, a note, or a Soundcharts link the kept copy
  lacks). A copy spared for its ISRC makes the group a decision, not a batch item.
  """
  @spec obvious?(DuplicateGroup.t()) :: boolean()
  def obvious?(%DuplicateGroup{match_type: type}) when type in [:title_duration, :import_meta],
    do: false

  def obvious?(%DuplicateGroup{members: members} = group) when is_list(members) do
    case Enum.split_with(members, &(&1.track_id == group.keeper_track_id)) do
      {[keeper], [_ | _] = others} ->
        keeper_isrc = member_isrc(keeper)

        is_nil(timing_warning(group)) and safe_keeper?(keeper.track) and
          Enum.all?(members, &(&1.track.status == :present)) and
          Enum.all?(others, fn other ->
            not different_recording?(other, keeper_isrc) and
              obvious_copy?(group.match_type, keeper.track, other.track)
          end)

      _ ->
        false
    end
  end

  defp obvious_copy?(match_type, keeper, other) do
    same_audio?(match_type, keeper, other) and
      (keeper.bitrate_kbps || 0) >= (other.bitrate_kbps || 0) and
      placement_score(keeper) >= placement_score(other) and
      not curated?(other) and
      (is_nil(other.soundcharts_song_id) or not is_nil(keeper.soundcharts_song_id))
  end

  defp same_audio?(:exact_hash, _keeper, _other), do: true

  # The measured tempo, not the catalogue's: it describes this file's audio.
  defp same_audio?(_type, %{duration_ms: a, bpm_detected: bpm_a}, %{
         duration_ms: b,
         bpm_detected: bpm_b
       })
       when is_integer(a) and is_integer(b) and is_number(bpm_a) and is_number(bpm_b),
       do: abs(a - b) <= 1_000 and abs(bpm_a - bpm_b) < 0.5

  defp same_audio?(_type, _keeper, _other), do: false

  defp safe_keeper?(track), do: is_nil(Health.blocking_problem(track)) and not defective?(track)

  defp defective?(track), do: Enum.any?(track.tags || [], &Health.defect_tag?/1)

  defp has_edits?(t),
    do: t.sacred_ending == true or (t.tags || []) != [] or (t.manual_fields || []) != []

  defp curated?(track) do
    not is_nil(track.gold_status) or not is_nil(track.gold_manual) or protected_edits?(track)
  end

  # Automatic gold and a disabled badge stay on their original file. A manual
  # selection exposes both in the preview but cannot drop positive DJ marks.
  defp protected_edits?(track) do
    not is_nil(track.rating) or track.gold_manual == true or
      not is_nil(track.bpm_manual) or not is_nil(track.camelot_manual) or
      present?(track.personal_note) or has_edits?(track) or
      Enum.any?(track.cue_points || [], &manual_marker?/1)
  end

  defp manual_marker?(marker),
    do: not Marker.source_auto?(marker) or not is_nil(Marker.vocal_label(marker))

  @doc """
  The last duplicate search: when it ran (`at`, nil when none is known), how many
  tracks it compared, how many groups it left pending, how many present tracks
  arrived after it (`new_tracks`) and how many are present now. A search from
  before this record existed is dated by its newest group, without totals.
  """
  @spec last_scan() :: scan()
  def last_scan do
    scan =
      recorded_scan(Settings.get(@last_scan_key, nil)) ||
        %{at: DedupQuery.latest_group_at(), tracks: nil, groups: nil, updated_rules?: false}

    present = Tracks.count(status: :present)

    new_tracks =
      if scan.at, do: Tracks.count(status: :present, inserted_after: scan.at), else: present

    Map.merge(scan, %{present: present, new_tracks: new_tracks})
  end

  defp recorded_scan(%{"at" => at} = scan) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} ->
        %{
          at: at,
          tracks: scan["tracks"],
          groups: scan["groups"],
          updated_rules?: scan["imports"] == true
        }

      _ ->
        nil
    end
  end

  defp recorded_scan(_), do: nil

  @doc "Stores the outcome of a finished `detect/0` as the last search."
  @spec record_scan(%{:tracks => non_neg_integer(), optional(atom()) => term()}) :: :ok
  def record_scan(%{tracks: tracks}) do
    {:ok, _} =
      Settings.put(@last_scan_key, %{
        "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        "imports" => true,
        "tracks" => tracks,
        "groups" => length(DedupQuery.pending_ids())
      })

    :ok
  end

  # Beatgrid is single-node. Serialize decisions before reading the group,
  # without wrapping the separate reversible disk moves in one DB transaction.
  defp with_group_lock(group_id, fun) do
    case :global.trans({{__MODULE__, group_id}, self()}, fun, [node()]) do
      :aborted -> {:error, :group_busy}
      result -> result
    end
  end

  defp resolve_pending_group(group_id, keeper_track_id, batch_id) do
    with {:ok, group} <- fetch_pending_group(group_id),
         do: resolve_loaded_group(group, keeper_track_id, batch_id)
  end

  defp resolve_loaded_group(group, keeper_track_id, batch_id) do
    with {:ok, keeper} <- fetch_member(group, keeper_track_id),
         :ok <- check_keeper(keeper) do
      keeper_isrc = member_isrc(keeper)

      results =
        group.members
        |> Enum.reject(&spared?(&1, keeper_track_id, keeper_isrc))
        |> Enum.sort_by(& &1.track.rel_path)
        |> Enum.map(&quarantine_member(&1, batch_id, keeper.track))

      failed = for {:error, failure} <- results, do: failure
      quarantined = Enum.count(results, &(&1 == :quarantined))
      status = if failed == [], do: :resolved, else: :pending
      finalize_resolution(group, keeper_track_id, status)
      {:ok, %{quarantined: quarantined, failed: failed, batch_id: batch_id}}
    end
  end

  defp fetch_pending_group(group_id) do
    case DedupQuery.get(group_id) do
      nil -> {:error, :group_not_found}
      %DuplicateGroup{status: :pending} = group -> {:ok, group}
      _ -> {:error, :group_not_pending}
    end
  end

  defp fetch_member(group, track_id) do
    case Enum.find(group.members, &(&1.track_id == track_id)) do
      nil -> {:error, :keeper_not_in_group}
      member -> {:ok, member}
    end
  end

  defp check_keeper(%{track: %{status: :present, rel_path: path}}) do
    if File.regular?(Path.join(Library.library_root(), path)),
      do: :ok,
      else: {:error, :keeper_unavailable}
  end

  defp check_keeper(_), do: {:error, :keeper_unavailable}

  # Spared from quarantine: the keeper itself, a DIFFERENT recording (a
  # conflicting ISRC is a distinct version kept on purpose), and members already
  # quarantined — a crashed half-resolution re-run must not move them again.
  defp spared?(member, keeper_track_id, keeper_isrc) do
    member.track_id == keeper_track_id or
      different_recording?(member, keeper_isrc) or
      match?(%{track: %{status: :quarantined}}, member)
  end

  # Bookkeeping last, atomically: a crash mid-quarantine leaves the group
  # pending, and re-resolving converges (already-quarantined members are spared).
  defp finalize_resolution(group, keeper_track_id, status) do
    {:ok, _} =
      Repo.transact(fn ->
        set_keeper(group, group.members, keeper_track_id)
        set_group_status(group, status)
      end)

    :ok
  end

  @doc """
  True when `member` is a different recording than the keeper: it carries an ISRC
  that differs from the keeper's (including when the keeper has none — an ISRC the
  keeper lacks is reason enough to spare it). Spares distinct versions (a live or
  remaster with its own ISRC) from quarantine even when they share a fuzzy title.
  Also used by the UI to mark such members as kept.
  """
  @spec different_recording?(DuplicateMember.t(), String.t() | nil) :: boolean()
  def different_recording?(member, keeper_isrc) do
    member_isrc = member_isrc(member)
    is_binary(member_isrc) and member_isrc != keeper_isrc
  end

  @doc "The track's ISRC for a member (tag ISRC, else the linked Soundcharts song's), upcased; nil if none."
  @spec member_isrc(DuplicateMember.t() | nil) :: String.t() | nil
  def member_isrc(%{track: track}), do: track_isrc(track)
  def member_isrc(_member), do: nil

  defp track_isrc(%{tag_isrc: isrc}) when is_binary(isrc) and isrc != "",
    do: normalize_isrc(isrc)

  defp track_isrc(%{soundcharts_song: %{isrc: isrc}}) when is_binary(isrc) and isrc != "",
    do: normalize_isrc(isrc)

  defp track_isrc(_track), do: nil

  defp normalize_isrc(isrc), do: isrc |> String.trim() |> String.upcase()

  @doc "Marks a group `:resolved` without touching any file (the user dismissed it)."
  @spec ignore_group(Ecto.UUID.t()) ::
          {:ok, DuplicateGroup.t()} | {:error, Ecto.Changeset.t()}
  def ignore_group(group_id) do
    with_group_lock(group_id, fn ->
      with {:ok, group} <- fetch_pending_group(group_id), do: set_group_status(group, :resolved)
    end)
  end

  # Point the group at the chosen keeper and flip each member's is_keeper flag.
  defp set_keeper(group, members, keeper_track_id) do
    {:ok, _} =
      group |> DuplicateGroup.changeset(%{keeper_track_id: keeper_track_id}) |> Repo.update()

    Enum.each(members, fn member ->
      member
      |> DuplicateMember.changeset(%{is_keeper: member.track_id == keeper_track_id})
      |> Repo.update!()
    end)
  end

  # Record only actual moves. The original and actual destination paths identify
  # the exact file for recovery even when multiple copies have the same name.
  defp quarantine_member(member, batch_id, keeper) do
    case Tracks.get(member.track_id) do
      nil ->
        quarantine_failure(member, :track_not_found)

      %Track{status: :quarantined} ->
        :already_quarantined

      %Track{} = track ->
        case Library.quarantine_duplicate(track, member.group_id, keeper) do
          {:ok, moved} ->
            {:ok, _} =
              Operations.record(%{
                track_id: track.id,
                kind: :quarantine,
                from: track.rel_path,
                to: moved.rel_path,
                batch_id: batch_id,
                suggestion_id: nil
              })

            # The selected copy adopts the successful move's set memberships.
            Sets.adopt_memberships(track.id, keeper.id)
            :quarantined

          {:error, reason} ->
            quarantine_failure(member, reason)
        end
    end
  end

  defp quarantine_failure(member, reason),
    do: {:error, %{track_id: member.track_id, path: member.track.rel_path, reason: reason}}

  @spec detect() ::
          {:ok,
           %{
             exact: non_neg_integer(),
             fuzzy: non_neg_integer(),
             near: non_neg_integer(),
             title_duration: non_neg_integer(),
             import_meta: non_neg_integer(),
             tracks: non_neg_integer()
           }}
  def detect do
    Repo.transact(fn ->
      decided = DedupQuery.resolved_member_index()
      clear_pending_groups()

      tracks = Tracks.list_by(status: :present)

      exact = group_exact(tracks)
      taken = member_ids(exact)
      fuzzy = tracks |> Enum.reject(&MapSet.member?(taken, &1.id)) |> group_fuzzy()
      taken = MapSet.union(taken, member_ids(fuzzy))
      near = tracks |> Enum.reject(&MapSet.member?(taken, &1.id)) |> group_near()
      taken = MapSet.union(taken, member_ids(near))
      title = tracks |> Enum.reject(&MapSet.member?(taken, &1.id)) |> group_title_duration()

      taken = MapSet.union(taken, member_ids(title))
      imported = tracks |> Enum.reject(&MapSet.member?(taken, &1.id)) |> ImportMatch.groups()

      persist_new(:import_meta, imported, decided)
      persist_new(:exact_hash, exact, decided)
      persist_new(:fuzzy_meta, fuzzy, decided)
      persist_new(:near_meta, near, decided)
      persist_new(:title_duration, title, decided)

      {:ok,
       %{
         exact: length(exact),
         fuzzy: length(fuzzy),
         near: length(near),
         title_duration: length(title),
         import_meta: length(imported),
         tracks: length(tracks)
       }}
    end)
  end

  defp clear_pending_groups do
    pending_ids = DedupQuery.pending_ids()
    DuplicateMember |> where([m], m.group_id in ^pending_ids) |> Repo.delete_all()
    DuplicateGroup |> where([g], g.id in ^pending_ids) |> Repo.delete_all()
  end

  defp persist_new(match_type, groups, decided) do
    Enum.each(groups, fn {signature, members} ->
      unless decision_stands?(decided, {match_type, signature}, members) do
        persist_group(match_type, signature, members)
      end
    end)
  end

  defp decision_stands?(decided, key, members) do
    ids = MapSet.new(members, & &1.id)
    decided |> Map.get(key, []) |> Enum.any?(&MapSet.equal?(&1, ids))
  end

  defp group_exact(tracks) do
    tracks
    |> Enum.reject(&is_nil(&1.content_sha256))
    |> Enum.group_by(& &1.content_sha256)
    |> Enum.filter(fn {_signature, members} -> length(members) > 1 end)
  end

  defp group_fuzzy(tracks) do
    tracks
    |> Enum.filter(&fuzzy_key?/1)
    |> Enum.group_by(&fuzzy_signature/1)
    |> Enum.filter(fn {_signature, members} -> length(members) > 1 end)
  end

  defp fuzzy_key?(track), do: present?(track.norm_artist) and present?(track.norm_title)
  defp fuzzy_signature(track), do: "#{track.norm_artist} — #{track.norm_title}"
  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # Near-duplicates: same artist + same BASE title (version markers and decorated
  # parentheticals stripped) + durations agreeing within the tolerance. The
  # duration guard is what keeps this honest — a live take or extended mix has a
  # different length and stays out, while the same recording re-imported under a
  # decorated name ("… (Áudio Oficial)") lands in a group.
  @near_duration_tolerance_ms 3_000

  defp group_near(tracks) do
    tracks
    |> Enum.filter(&near_key?/1)
    |> Enum.group_by(&{near_signature(&1), Version.label(&1.norm_title)})
    |> Enum.flat_map(fn {{signature, _version}, members} ->
      duration_clusters(signature, members)
    end)
  end

  defp near_key?(track),
    do: fuzzy_key?(track) and is_integer(track.duration_ms) and track.duration_ms > 0

  defp near_signature(track),
    do: "#{track.norm_artist} — #{near_base_title(track.norm_title)}"

  # Same title + duration with the artist ignored: an import that arrived with no
  # artist, or the wrong one, never meets the passes above. A re-recording can
  # share both, so this match is the softest and never joins a batch by itself.
  defp group_title_duration(tracks) do
    tracks
    |> Enum.filter(
      &(present?(&1.norm_title) and is_integer(&1.duration_ms) and &1.duration_ms > 0)
    )
    |> Enum.group_by(& &1.norm_title)
    |> Enum.flat_map(fn {title, members} -> duration_clusters(title, members) end)
  end

  # Strip decorations for the base key, keeping the version label as a separate guard.
  # Version.base_title then collapses bare markers ("… ao vivo") and qualifiers.
  defp near_base_title(norm_title) do
    norm_title
    |> String.replace(~r/\s*[(\[][^)\]]*[)\]]/u, " ")
    |> Version.base_title()
  end

  # Split a signature's members into duration clusters: sorted, a gap wider than
  # the tolerance starts a new cluster. Only real clusters (2+) become groups; the
  # rounded duration joins the signature so sibling clusters stay distinguishable.
  defp duration_clusters(signature, members) do
    members
    |> Enum.sort_by(& &1.duration_ms)
    |> Enum.chunk_while([], &duration_chunk(&1, &2), fn acc -> {:cont, Enum.reverse(acc), []} end)
    |> Enum.filter(&(length(&1) > 1))
    |> Enum.map(fn [first | _] = cluster ->
      {"#{signature} ~#{div(first.duration_ms, 1000)}s", cluster}
    end)
  end

  defp duration_chunk(track, []), do: {:cont, [track]}

  defp duration_chunk(track, [prev | _] = acc) do
    if track.duration_ms - prev.duration_ms <= @near_duration_tolerance_ms,
      do: {:cont, [track | acc]},
      else: {:cont, Enum.reverse(acc), [track]}
  end

  defp member_ids(groups) do
    for {_signature, members} <- groups, track <- members, into: MapSet.new(), do: track.id
  end

  defp persist_group(match_type, signature, members) do
    keeper = pick_keeper(members)

    {:ok, group} =
      %DuplicateGroup{}
      |> DuplicateGroup.changeset(%{
        match_type: match_type,
        signature: signature,
        keeper_track_id: keeper.id
      })
      |> Repo.insert()

    Enum.each(members, fn track ->
      %DuplicateMember{}
      |> DuplicateMember.changeset(%{
        group_id: group.id,
        track_id: track.id,
        is_keeper: track.id == keeper.id
      })
      |> Repo.insert!()
    end)
  end

  # Prefer a playable copy without a defect tag, then fewer issues, placement
  # (classified folder > present inbox > quarantined), then resolved (Soundcharts
  # match), then rating, bitrate, duration. Ties break deterministically by the
  # lower `rel_path`.
  defp pick_keeper(members) do
    members
    |> Enum.sort_by(fn t ->
      {not is_nil(Health.blocking_problem(t)), defective?(t), -keeper_score(t), t.rel_path}
    end)
    |> List.first()
  end

  defp keeper_score(t) do
    -length(t.quality_issues || []) * 10_000 +
      placement_score(t) * 1_000 +
      if(t.soundcharts_song_id, do: 500, else: 0) +
      (t.rating || 0) * 20 +
      (t.bitrate_kbps || 0) / 10 +
      (t.duration_ms || 0) / 100_000
  end

  defp placement_score(%{status: :quarantined}), do: 0
  defp placement_score(%{genre_folder: nil}), do: 1
  defp placement_score(_classified), do: 2
end
