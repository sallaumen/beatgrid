defmodule BeatgridWeb.DedupLive do
  @moduledoc """
  Duplicatas — review duplicate groups and resolve each one by keeping the best
  copy and quarantining the rest (reversibly; never a delete). The header dates
  the last search and counts the tracks that arrived after it. A group is one
  table: attributes down, copies across, the better value named in each row.
  Resolved groups carry a one-shot "Desfazer" that restores the quarantined files
  and re-opens them.

  Picks (the chosen keeper per group) are ephemeral UI state: switching a radio
  never writes to the DB, so the cards never reorder mid-review. Every move to
  the quarantine takes two steps on the page: ask, then confirm (`@confirm`).
  Batches use either the explicitly selected copies or the visible obvious
  recommendations. Changes to the selection invalidate the preview.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Dedup, Library, Operations, Sets}
  alias Beatgrid.Library.{MusicalOpening, Normalize}
  alias Beatgrid.Workers.DedupWorker
  alias BeatgridWeb.TrackNavigation

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Dedup.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: "Duplicatas",
       scanning?: false,
       undo: nil,
       query: "",
       filter: nil,
       confirm: nil
     )
     |> load()}
  end

  # Keep a review choice while the same pending group still contains that member.
  defp load(socket) do
    groups = Dedup.list_pending()
    previous = socket.assigns[:picks] || %{}

    picks =
      Map.new(groups, fn group ->
        selected = previous[group.id]
        {group.id, if(eligible_keeper?(group, selected), do: selected, else: keeper_of(group))}
      end)

    obvious = for group <- groups, Dedup.obvious?(group), into: MapSet.new(), do: group.id
    filter = socket.assigns.filter

    socket =
      assign(socket,
        groups: groups,
        selected: MapSet.new(),
        confirm: nil,
        picks: picks,
        obvious: obvious,
        sets:
          Sets.names_by_track(for group <- groups, member <- group.members, do: member.track_id),
        scan: Dedup.last_scan()
      )

    # After the last resolution, remove the empty type from the URL too.
    if filter && visible_groups(groups, filter, obvious) == [],
      do: change_scope(socket, socket.assigns.query, nil),
      else: socket
  end

  @impl true
  def handle_params(params, _uri, socket) do
    %{query: query, filter: filter} = TrackNavigation.dedup_filters(params)
    socket = assign(socket, query: query, filter: filter, selected: MapSet.new(), confirm: nil)

    # A different window may have resolved the last group of this type.
    if filter && visible_groups(socket.assigns.groups, filter, socket.assigns.obvious) == [] do
      socket = assign(socket, filter: nil)
      {:noreply, if(connected?(socket), do: change_scope(socket, query, nil), else: socket)}
    else
      {:noreply, socket}
    end
  end

  defp change_scope(socket, query, type) do
    %{query: query, filter: filter} =
      TrackNavigation.dedup_filters(%{"q" => query, "tipo" => type})

    push_patch(socket, to: TrackNavigation.dedup_path(query, filter), replace: true)
  end

  defp visible_groups(groups, nil, _obvious), do: groups

  defp visible_groups(groups, :obvious, obvious),
    do: Enum.filter(groups, &MapSet.member?(obvious, &1.id))

  defp visible_groups(groups, :tagged, _obvious), do: Enum.filter(groups, &tagged?/1)

  defp visible_groups(groups, type, _obvious), do: Enum.filter(groups, &(&1.match_type == type))

  defp repairable?(track, sets) do
    track.status == :present and track.integrity_status in [:missing_file, :corrupt] and
      (Map.has_key?(sets, track.id) or track.rating != nil or
         track.personal_note not in [nil, ""] or track.cue_points != [] or track.tags != [] or
         elem(Library.gold(track), 0))
  end

  defp tagged?(group), do: Enum.any?(group.members, &((&1.track.tags || []) != []))

  defp source(track), do: if(MusicalOpening.youtube?(track), do: "YouTube", else: "Arquivo local")

  defp visible(assigns) do
    terms = assigns.query |> Normalize.normalize() |> String.split()
    filtered = visible_groups(assigns.groups, assigns.filter, assigns.obvious)
    if terms == [], do: filtered, else: Enum.filter(filtered, &matches?(&1, terms))
  end

  defp matches?(group, terms) do
    text =
      Enum.map_join(group.members, " ", fn %{track: t} ->
        Enum.join(
          [
            t.tag_artist,
            t.tag_title,
            t.norm_artist,
            t.norm_title,
            t.tag_album,
            t.rel_path,
            source(t),
            present_str((t.raw_tags || %{})["youtube_title"]) | t.tags || []
          ],
          " "
        )
      end)
      |> Normalize.normalize()

    Enum.all?(terms, &String.contains?(text, &1))
  end

  defp batch_groups(assigns, visible) do
    if MapSet.size(assigns.selected) > 0 do
      Enum.filter(visible, &MapSet.member?(assigns.selected, &1.id))
    else
      Enum.filter(
        visible,
        &(MapSet.member?(assigns.obvious, &1.id) and assigns.picks[&1.id] == &1.keeper_track_id)
      )
    end
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, change_scope(socket, q, to_string(socket.assigns.filter))}
  end

  def handle_event("select", %{"group" => gid}, socket) do
    a = socket.assigns
    group = Enum.find(visible(a), &(&1.id == gid))

    selected =
      cond do
        MapSet.member?(a.selected, gid) -> MapSet.delete(a.selected, gid)
        group && Dedup.selectable?(group, a.picks[gid]) -> MapSet.put(a.selected, gid)
        true -> a.selected
      end

    {:noreply, assign(socket, selected: selected, confirm: nil)}
  end

  def handle_event("review_selected", _, socket) do
    if MapSet.size(socket.assigns.selected) > 0,
      do: {:noreply, assign(socket, confirm: :selected)},
      else: {:noreply, socket}
  end

  def handle_event("apply_selected", _, %{assigns: %{confirm: :selected}} = socket),
    do: apply_batch(socket, :selected)

  def handle_event("apply_selected", _, socket), do: {:noreply, socket}

  def handle_event("filter", %{"type" => type}, socket) do
    {:noreply, change_scope(socket, socket.assigns.query, type)}
  end

  def handle_event("cancel_confirm", _params, socket),
    do: {:noreply, assign(socket, confirm: nil)}

  # --- manual scan ---

  def handle_event("scan", _params, socket) do
    DedupWorker.enqueue(Uniq.UUID.uuid7())
    {:noreply, assign(socket, scanning?: true)}
  end

  # --- per-group keeper choice (ephemeral; no DB write) ---

  def handle_event("pick_keeper", %{"group" => gid, "track" => tid}, socket) do
    with %{} = group <- visible_group(socket, gid),
         true <- eligible_keeper?(group, tid) do
      selected = socket.assigns.selected

      remaining =
        if Dedup.selectable?(group, tid), do: selected, else: MapSet.delete(selected, gid)

      {:noreply,
       socket
       |> update(:picks, &Map.put(&1, gid, tid))
       |> assign(selected: remaining, confirm: nil)}
    else
      _ -> {:noreply, socket}
    end
  end

  # --- resolve / ignore ---

  # The first click on a group that moves files only asks; the second, on the
  # confirmation rendered for that same group and keeper, moves them.
  def handle_event(event, %{"group" => gid, "track" => keeper_id}, socket)
      when event in ["resolve", "confirm_group"] do
    # The confirmation must correspond to the rendered keeper, not to a newer
    # server-side radio choice the browser has not rendered yet.
    with %{} = displayed <- visible_group(socket, gid),
         true <- socket.assigns.picks[gid] == keeper_id,
         %{status: :pending} = group <- Dedup.get_group(gid),
         true <- eligible_keeper?(group, keeper_id),
         true <- Dedup.preview(displayed) == Dedup.preview(group) do
      confirmed? = event == "confirm_group" and socket.assigns.confirm == {:group, gid}

      cond do
        confirmed? or non_keeper_count(group, keeper_id) == 0 ->
          {:noreply, socket |> assign(confirm: nil) |> resolve(gid, keeper_id)}

        event == "resolve" ->
          {:noreply, assign(socket, confirm: {:group, gid})}

        true ->
          {:noreply, socket}
      end
    else
      :hidden -> {:noreply, socket}
      _ -> {:noreply, socket |> load() |> assign(undo: {:stale, gid}, confirm: nil)}
    end
  end

  def handle_event("confirm_batch", _, %{assigns: %{confirm: :batch}} = socket),
    do: apply_batch(socket, :batch)

  def handle_event("confirm_batch", _, socket), do: {:noreply, socket}

  def handle_event("resolve_batch", _, socket) do
    a = socket.assigns

    if MapSet.size(a.selected) == 0 and batch_groups(a, visible(a)) != [],
      do: {:noreply, assign(socket, confirm: :batch)},
      else: {:noreply, socket}
  end

  def handle_event("ignore", %{"group" => gid}, socket) do
    with %{} <- visible_group(socket, gid),
         %{status: :pending} <- Dedup.get_group(gid),
         {:ok, _} <- Dedup.ignore_group(gid) do
      {:noreply, socket |> assign(undo: nil, confirm: nil) |> load()}
    else
      :hidden -> {:noreply, socket}
      _ -> {:noreply, socket |> load() |> assign(undo: {:stale, gid}, confirm: nil)}
    end
  end

  # --- undo: restore the quarantined files + re-open the group ---

  def handle_event("undo", _params, socket) do
    case undo_batch_info(socket.assigns.undo) do
      {gid, batch_id} ->
        result = Operations.undo_batch(batch_id)
        {:noreply, finish_undo(socket, gid, batch_id, result)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_undo", _params, socket), do: {:noreply, assign(socket, undo: nil)}

  # --- background scan progress ---

  @impl true
  def handle_info({:dedup_progress, %{status: :done}}, socket) do
    {:noreply, socket |> assign(scanning?: false) |> load()}
  end

  def handle_info({:dedup_progress, %{status: :failed}}, socket) do
    {:noreply,
     socket
     |> assign(scanning?: false)
     |> put_flash(
       :error,
       "A busca por duplicatas falhou. Veja a fila de tarefas e tente de novo."
     )
     |> load()}
  end

  def handle_info({:dedup_progress, %{status: :running}}, socket) do
    {:noreply, assign(socket, scanning?: true)}
  end

  def handle_info({:dedup_progress, _payload}, socket), do: {:noreply, socket}

  defp resolve(socket, gid, keeper_id) do
    case Dedup.resolve_group(gid, keeper_id) do
      {:ok, %{quarantined: n, failed: failures, batch_id: batch_id}} ->
        socket |> assign(undo: {:resolution, gid, batch_id, n, failures}) |> load()

      {:error, :keeper_unavailable} ->
        socket |> load() |> assign(undo: {:keeper_unavailable, gid})

      {:error, _reason} ->
        assign(socket, undo: {:error, gid})
    end
  end

  # `gid` is one group, or every group a batch resolved.
  defp finish_undo(socket, gid, _batch_id, {:ok, %{failed: 0}}) do
    for id <- List.wrap(gid),
        group = Dedup.get_group(id),
        do: Dedup.set_group_status(group, :pending)

    socket |> assign(undo: nil) |> load()
  end

  defp finish_undo(socket, gid, batch_id, {:ok, %{undone: n, failed: failed}}),
    do: socket |> assign(undo: {:undo_partial, gid, batch_id, n, failed}) |> load()

  defp undo_batch_info({:resolution, gid, batch_id, n, failures}) when n > 0 or failures == [],
    do: {gid, batch_id}

  defp undo_batch_info({:undo_partial, gid, batch_id, _n, _failed}), do: {gid, batch_id}
  defp undo_batch_info(_), do: nil

  # --- helpers ---

  defp apply_batch(socket, mode) do
    a = socket.assigns
    groups = batch_groups(a, visible(a))

    fresh? =
      Enum.all?(groups, fn shown ->
        match?(%{status: :pending}, group = Dedup.get_group(shown.id)) and
          Dedup.preview(shown) == Dedup.preview(group)
      end)

    if groups != [] and fresh? do
      {:ok, result} =
        case mode do
          :selected -> Dedup.resolve_selected(Enum.map(groups, &{&1, a.picks[&1.id]}))
          :batch -> Dedup.resolve_obvious(Enum.map(groups, & &1.id))
        end

      undo = {:resolution, result.resolved, result.batch_id, result.quarantined, result.failed}
      {:noreply, socket |> assign(undo: undo) |> load()}
    else
      {:noreply, socket |> load() |> assign(undo: {:stale, nil})}
    end
  end

  defp eligible_keeper?(%{members: members}, tid),
    do: Enum.any?(members, &(&1.track_id == tid and &1.track.status == :present))

  # Ignore a delayed event from a card that is no longer in the review.
  defp visible_group(socket, gid),
    do: Enum.find(visible(socket.assigns), &(&1.id == gid)) || :hidden

  defp keeper_of(%{keeper_track_id: id} = group) when not is_nil(id) do
    if eligible_keeper?(group, id), do: id, else: keeper_of(%{members: group.members})
  end

  defp keeper_of(%{members: members}) do
    present = Enum.filter(members, &(&1.track.status == :present))

    case Enum.find(present, & &1.is_keeper) || List.first(present) do
      nil -> nil
      member -> member.track_id
    end
  end

  # How many will actually be quarantined: non-keepers MINUS the ones spared as a
  # different recording (different ISRC), which we keep on purpose.
  defp non_keeper_count(group, keeper_id) do
    keeper_isrc = group.members |> Enum.find(&(&1.track_id == keeper_id)) |> Dedup.member_isrc()

    Enum.count(group.members, fn m ->
      m.track_id != keeper_id and m.track.status != :quarantined and
        not Dedup.different_recording?(m, keeper_isrc)
    end)
  end

  defp match_label(:exact_hash), do: "exata"
  defp match_label(:fuzzy_meta), do: "parecida"
  defp match_label(:near_meta), do: "quase igual"
  defp match_label(:title_duration), do: "mesmo título e duração"
  defp match_label(:import_meta), do: "Nomes diferentes"
  defp match_label(_other), do: "duplicada"

  defp match_description(:exact_hash), do: "Mesmo hash de arquivo."
  defp match_description(:fuzzy_meta), do: "Artista e título normalizados coincidem."
  defp match_description(:near_meta), do: "Artista e título-base iguais, durações próximas."

  defp match_description(:title_duration),
    do: "Título e duração iguais, artista ignorado. Pode ser outra gravação: ouça antes."

  defp match_description(:import_meta),
    do: "Título e duração próximos. Confira os créditos e ouça as duas cópias antes de unificar."

  defp match_description(_), do: "Compare as gravações antes de decidir."

  # Exact-hash matches are certain (amber); fuzzy meta-matches are softer
  # (violet); near matches (base title + duration) are the softest (teal).
  defp match_color(:exact_hash), do: "var(--color-amber)"
  defp match_color(:near_meta), do: "var(--color-green)"
  defp match_color(:title_duration), do: "var(--color-info)"
  defp match_color(_fuzzy), do: "var(--color-primary)"

  defp artist_title(track) do
    artist =
      present_str(track.tag_artist) || present_str(track.norm_artist) || "Artista desconhecido"

    title = present_str(track.tag_title) || present_str(track.norm_title) || track.filename
    {artist, title}
  end

  # Names the group for its heading and for the buttons that act on it. Copies
  # matched by title alone can disagree on the artist, so only the title is safe.
  defp group_title(%{match_type: :import_meta}, members) do
    best = Enum.min_by(members, &{MusicalOpening.youtube?(&1.track), not &1.is_keeper})
    {artist, title} = artist_title(best.track)
    "#{title} · #{artist}"
  end

  defp group_title(_, members), do: group_label(members)

  defp leaving_tags(members, keeper) do
    members
    |> Enum.reject(
      &(&1.track_id == keeper.track_id or &1.track.status != :present or
          Dedup.different_recording?(&1, Dedup.member_isrc(keeper)))
    )
    |> Enum.flat_map(&(&1.track.tags || []))
    |> Enum.uniq()
    |> Kernel.--(keeper.track.tags || [])
  end

  defp group_label([]), do: "grupo sem faixas"

  defp group_label([first | _] = members) do
    {artist, title} = artist_title(first.track)
    if artist_divergence(members), do: title, else: "#{artist} — #{title}"
  end

  # What disagrees about the artist, in one line, or nil when the copies agree.
  defp artist_divergence(members) do
    artists =
      Enum.map(members, &(present_str(&1.track.tag_artist) || present_str(&1.track.norm_artist)))

    case {Enum.count(artists, &is_nil/1), artists |> Enum.reject(&is_nil/1) |> Enum.uniq()} do
      {0, [_one]} -> nil
      {0, names} -> "Artista diverge: #{Enum.join(names, " × ")}"
      {blank, []} when blank == length(members) -> nil
      {1, _names} -> "Artista vazio em 1 cópia"
      {blank, _names} -> "Artista vazio em #{blank} cópias"
    end
  end

  defp present_str(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_str(_), do: nil

  # One row per attribute, one cell per copy. `rank` orders the values where one
  # is plainly better; the top rank is named in the cell, never left to colour.
  defp comparison_rows(members, sets) do
    tracks = Enum.map(members, & &1.track)
    in_sets = fn track -> Map.get(sets, track.id, []) end

    identity =
      Enum.filter(
        [
          row("Artista", tracks, &elem(artist_title(&1), 0)),
          row("Título", tracks, &elem(artist_title(&1), 1))
        ],
        & &1.different?
      )

    isrc =
      if Enum.any?(members, &Dedup.member_isrc/1),
        do: [row("ISRC", members, &Dedup.member_isrc/1)],
        else: []

    personal =
      [
        row("Tags do DJ", tracks, &Enum.join(&1.tags || [], " · ")),
        row("Nota pessoal", tracks, & &1.personal_note),
        row("Final protegido", tracks, &if(&1.sacred_ending, do: "Sim"))
      ]
      |> Enum.filter(fn row -> Enum.any?(row.cells, &(&1.text not in ["", "—"])) end)

    personal ++
      identity ++
      [
        row("Origem", tracks, &source/1),
        row("Bitrate", tracks, &bitrate_part(&1.bitrate_kbps), &(&1.bitrate_kbps || 0)),
        row("Tamanho", tracks, &size_part(&1.file_size_bytes)),
        row("Duração", tracks, &duration_part(&1.duration_ms)),
        row("Formato", tracks, &format_part(&1.format)),
        row("Loudness", tracks, &loudness_part/1),
        row("BPM · tom", tracks, &tempo_part/1),
        row("Pasta", tracks, &placement_part/1, &placement_rank/1),
        row("Em sets", tracks, &sets_part(in_sets.(&1)), &length(in_sets.(&1))),
        row("Marcadores", tracks, &length(&1.cue_points || []), &length(&1.cue_points || [])),
        row("Sua avaliação", tracks, & &1.rating, &(&1.rating || -1)),
        row("Selo Ouro", tracks, &gold_part/1, &gold_rank/1),
        row("Soundcharts", tracks, &resolved_part/1, &if(&1.soundcharts_song_id, do: 1, else: 0)),
        row("Alertas", tracks, &quality_summary/1),
        row("Integridade", tracks, &integrity_part(&1.integrity_status), &integrity_rank/1),
        row("Entrou em", tracks, &local_time(&1.inserted_at, "%d/%m/%Y"))
      ] ++ isrc
  end

  defp row(label, items, text, rank \\ nil) do
    texts = Enum.map(items, &to_cell(text.(&1)))
    ranks = if rank, do: Enum.map(items, rank), else: []
    best = if ranks != [] and Enum.uniq(ranks) != [hd(ranks)], do: Enum.max(ranks)

    %{
      label: label,
      different?: Enum.uniq(texts) != [hd(texts)],
      cells:
        texts
        |> Enum.with_index()
        |> Enum.map(fn {cell, index} ->
          %{text: cell, best?: best != nil and Enum.at(ranks, index) == best, class: nil}
        end)
    }
  end

  defp to_cell(""), do: "—"
  defp to_cell(nil), do: "—"
  defp to_cell(value), do: to_string(value)

  # Where each copy ends up with the current choice: always shown, it is the decision.
  defp outcome_row(members, keeper_id, keeper_isrc) do
    cells =
      Enum.map(members, fn member ->
        chosen? = member.track_id == keeper_id
        different? = not chosen? and Dedup.different_recording?(member, keeper_isrc)
        status = member.track.status

        class =
          cond do
            chosen? -> "text-green"
            different? or status != :present -> "text-ink-secondary"
            true -> "text-amber"
          end

        %{text: copy_outcome(status, chosen?, different?), best?: false, class: class}
      end)

    %{label: "Destino", different?: true, cells: cells}
  end

  # Why this copy is the suggestion, in the terms the keeper score weighs first.
  defp recommendation(nil), do: nil

  defp recommendation(%{track: track}) do
    place =
      case track do
        %{genre_folder: nil} -> "ainda no Inbox"
        %{genre_folder: key} -> "arquivada em #{folder_label(key)}"
      end

    [place, bitrate_part(track.bitrate_kbps), track.quality_issues == [] && "sem problemas"]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp size_part(bytes) when is_integer(bytes) and bytes > 0,
    do: "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 1)} MB"

  defp size_part(_), do: nil

  defp loudness_part(%{loudness_lufs: nil}), do: nil

  defp loudness_part(%{gain_applied_db: gain} = track) when is_number(gain) and gain != 0,
    do: "#{format_lufs(track.loudness_lufs)} · ganho #{format_gain(gain)}"

  defp loudness_part(track), do: format_lufs(track.loudness_lufs)

  defp tempo_part(track) do
    case {effective_bpm(track), effective_camelot(track)} do
      {"—", nil} -> nil
      {bpm, nil} -> "#{bpm} BPM"
      {"—", key} -> key
      {bpm, key} -> "#{bpm} BPM · #{key}"
    end
  end

  defp sets_part([]), do: "0"
  defp sets_part(names), do: "#{length(names)} · #{Enum.join(names, ", ")}"

  defp gold_part(%{gold_manual: false}), do: "desativado por você"

  defp gold_part(track) do
    case Library.gold(track) do
      {true, :manual} -> "marcado por você"
      {true, :popular} -> "popular"
      {true, :raro_confirmado} -> "raro confirmado"
      {true, :raro_candidato} -> "candidata"
      _ -> nil
    end
  end

  defp gold_rank(track), do: if(elem(Library.gold(track), 0), do: 1, else: 0)

  @issues %{
    truncated: "Mais curta que no catálogo",
    low_bitrate: "Bitrate baixo",
    missing_tags: "Tags incompletas",
    not_audio: "Sem áudio",
    corrupt: "Arquivo corrompido",
    too_short: "Muito curta",
    silent: "Silêncio"
  }

  defp quality_summary(track),
    do: Enum.map_join(track.quality_issues || [], " · ", &Map.fetch!(@issues, &1))

  defp integrity_part(:ok), do: "ok"

  defp integrity_part(problem) when problem in [:corrupt, :missing_file],
    do: problem |> health_label() |> String.downcase()

  defp integrity_part(_), do: "não verificada"

  defp integrity_rank(%{integrity_status: :ok}), do: 2
  defp integrity_rank(%{integrity_status: :unchecked}), do: 1
  defp integrity_rank(_), do: 0

  defp placement_rank(%{status: :quarantined}), do: 0
  defp placement_rank(%{genre_folder: nil}), do: 1
  defp placement_rank(_classified), do: 2

  defp bitrate_part(kbps) when is_integer(kbps) and kbps > 0, do: "#{kbps} kbps"
  defp bitrate_part(_), do: nil

  # Tenths: two copies a second apart are the difference worth seeing.
  defp duration_part(ms) when is_integer(ms) and ms > 0 do
    secs = div(ms, 1000)

    "#{div(secs, 60)}:#{String.pad_leading(to_string(rem(secs, 60)), 2, "0")}.#{div(rem(ms, 1000), 100)}"
  end

  defp duration_part(_), do: nil

  defp timing_message(nil), do: nil
  defp timing_message(:unmeasured), do: "Duração incompleta. Compare as cópias individualmente."

  defp timing_message({:duration, gap}) do
    fraction = rem(gap, 1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    "Diferença de #{div(gap, 1000)},#{fraction} s. Confira o início e o fim antes de unificar."
  end

  defp format_part(format) when is_atom(format) and not is_nil(format),
    do: format |> to_string() |> String.upcase()

  defp format_part(_), do: nil

  defp placement_part(%{status: :quarantined}), do: "quarentena"
  defp placement_part(%{genre_folder: nil}), do: "Inbox"
  defp placement_part(%{genre_folder: key}), do: folder_label(key)

  defp resolved_part(%{soundcharts_song_id: id}) when not is_nil(id), do: "vinculada"
  defp resolved_part(_), do: "sem vínculo"

  @impl true
  def render(assigns) do
    visible = visible(assigns)

    assigns =
      assign(assigns,
        visible: visible,
        batch: batch_groups(assigns, visible),
        manual?: MapSet.size(assigns.selected) > 0
      )

    ~H"""
    <.app_shell flash={@flash} active={:dedup} socket={@socket} viewport>
      <div class="dedup-page flex min-w-0 flex-col desk:min-h-0 desk:flex-1">
        <header class="border-b border-white/6 bg-rail desk:shrink-0">
          <div class="dedup-workspace mx-auto flex max-w-[1600px] flex-wrap items-center justify-between gap-3 px-3 py-3 sm:px-6">
            <div class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1">
              <h1 class="text-[22px] font-semibold">Duplicatas</h1>
              <span class="font-mono text-body-sm text-ink-muted">{group_count(@groups)}</span>
              <.scan_status scan={@scan} scanning?={@scanning?} />
            </div>
            <button
              phx-click="scan"
              disabled={@scanning?}
              class="booth-feedback booth-press flex items-center gap-2 rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white disabled:cursor-not-allowed disabled:opacity-60"
            >
              <span class="hero-magnifying-glass size-4" aria-hidden="true" />
              {if @scanning?, do: "Procurando…", else: "Procurar duplicatas"}
            </button>
          </div>
        </header>

        <div class="dedup-workspace mx-auto w-full max-w-[1600px] px-3 py-4 sm:px-6 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:gap-2 desk:px-4 desk:py-3">
          <.undo_toast :if={@undo} undo={@undo} />
          <div
            :if={@groups != []}
            class="mb-4 flex flex-wrap items-center justify-between gap-x-4 gap-y-2 text-body desk:mb-0 desk:shrink-0"
          >
            <form
              id="dedup-search"
              role="search"
              phx-change="search"
              phx-submit="search"
              class="flex min-w-0 flex-wrap items-center gap-2"
            >
              <input
                type="search"
                name="q"
                value={@query}
                phx-debounce="150"
                maxlength="180"
                aria-label="Buscar artista, título, arquivo ou tag"
                placeholder="Artista, título, arquivo ou tag"
                class="w-64 min-w-0 max-w-full rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink placeholder:text-ink-muted focus-visible:outline-primary"
              />
              <button
                :if={@query != ""}
                type="button"
                id="dedup-clear"
                phx-click="search"
                phx-value-q=""
                class="text-body-sm font-medium text-primary"
              >Limpar</button>
              <span :if={@query != ""} role="status" class="font-mono text-body-sm text-ink-secondary">{length(
                @visible
              )} de {length(@groups)}</span>
            </form>
            <div
              role="group"
              aria-label="Filtrar por tipo"
              class="flex flex-wrap items-center gap-1.5"
            >
              <button
                :for={{key, value, label, count} <- filter_options(@groups, @obvious)}
                type="button"
                phx-click="filter"
                phx-value-type={key}
                aria-pressed={to_string(@filter == value)}
                disabled={count == 0}
                class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm text-ink-secondary hover:text-ink disabled:cursor-not-allowed disabled:opacity-60 aria-pressed:border-primary/40 aria-pressed:text-ink"
              >
                {label} <span class="font-mono text-ink-muted">{count}</span>
              </button>
            </div>
            <.recovery_link />
          </div>

          <.batch_bar
            :if={@batch != []}
            groups={@batch}
            picks={@picks}
            manual?={@manual?}
            total={length(@visible)}
            confirming?={@confirm in [:batch, :selected]}
          />

          <section
            id="duplicate-decisions"
            role="region"
            aria-label="Grupos de duplicatas"
            tabindex="0"
            phx-hook=".DedupKeys"
            class="desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:px-1"
          >
            <div :if={@groups != []} class="space-y-3">
              <p
                :if={@visible == []}
                id="dedup-no-results"
                role="status"
                class="py-4 text-body text-ink-secondary"
              >
                Nenhum grupo com esses filtros. Limpe a busca ou procure duplicatas novamente.
              </p>
              <.group_card
                :for={group <- @visible}
                group={group}
                query={@query}
                filter={@filter}
                pick={@picks[group.id]}
                selected?={MapSet.member?(@selected, group.id)}
                sets={@sets}
                confirming?={@confirm == {:group, group.id}}
              />
            </div>

            <div
              :if={@groups == []}
              id="dedup-empty"
              class="rounded-xl border border-white/8 bg-surface px-4 py-4"
            >
              <div role="status">
                <h2 class="text-body-lg font-semibold text-ink">{empty_title(@scan, @scanning?)}</h2>
                <p class="mt-1 text-body text-ink-muted">{empty_detail(@scan, @scanning?)}</p>
              </div>
              <button
                :if={@scan.new_tracks > 0 and not @scanning?}
                phx-click="scan"
                class="booth-feedback booth-press mt-3 rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white"
              >
                Procurar agora
              </button>
              <div class="mt-1">
                <.recovery_link />
              </div>
            </div>
          </section>

          <p
            :if={@groups != []}
            id="dedup-keys"
            class="hidden flex-wrap items-center gap-x-4 gap-y-1 text-caption text-ink-muted desk:flex desk:shrink-0"
          >
            <span><.key>J</.key>

            <.key>K</.key>
            grupo seguinte e anterior</span>
            <span><.key>1</.key>–<.key>9</.key>
            escolher a cópia</span>
            <span><.key>Espaço</.key>
            ouvir a escolhida</span>
            <span><.key>Enter</.key>
            manter e mover, e de novo para confirmar</span>
            <span><.key>Esc</.key>
            cancelar</span>
            <span><.key>M</.key>
            manter todas</span>
            <span><.key>Z</.key>
            desfazer a última</span>
          </p>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".DedupKeys">
        export default {
          mounted() {
            this.index = -1;
            this.onFocus = (event) => {
              const group = event.target.closest("[data-dedup-group]");
              if (group) this.index = this.groups().indexOf(group);
            };
            // Focus taken somewhere else on purpose ends the keyboard run.
            this.onBlur = (event) => {
              if (event.relatedTarget && !this.el.contains(event.relatedTarget)) this.index = -1;
            };
            this.onKey = (event) => {
              if (event.altKey || event.ctrlKey || event.metaKey) return;
              const groups = this.groups();
              const group = event.target.closest("[data-dedup-group]");
              const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
              // A held key can outlive a preview patch or even the current group.
              if (event.repeat && ["Enter", "m", "z", " "].includes(key)) {
                event.preventDefault();
                return;
              }
              const press = (root, selector) => {
                const control = root && root.querySelector(selector);
                if (control && !control.disabled) control.click();
              };

              if (key === "j" || key === "k") {
                const at = groups.indexOf(group);
                const next = groups[at < 0 ? 0 : Math.max(0, Math.min(groups.length - 1, at + (key === "j" ? 1 : -1)))];
                if (next) next.focus();
              } else if (key === "z") {
                press(document, "[data-dedup-undo]");
              } else if (!group) {
                return;
              } else if (/^[1-9]$/.test(key)) {
                const radio = group.querySelectorAll("input[type=radio]")[Number(key) - 1];
                if (radio && !radio.disabled) {
                  group.focus({preventScroll: true});
                  radio.click();
                  radio.closest("th").scrollIntoView({block: "nearest", inline: "nearest"});
                }
              } else if (key === "m") {
                press(group, "[data-dedup-keep-all]");
              } else if (key === "Escape") {
                press(group, "[data-dedup-cancel]");
              } else if (key === "Enter" || key === " ") {
                // A focused control keeps its own Enter and Space.
                if (event.target.closest("button, a, input, label, summary")) return;
                if (key === "Enter") press(group, "[data-dedup-primary]");
                else press(group, "[data-chosen] .cover-preview button");
              } else {
                return;
              }
              event.preventDefault();
            };
            this.el.addEventListener("focusin", this.onFocus);
            this.el.addEventListener("focusout", this.onBlur);
            this.el.addEventListener("keydown", this.onKey);
          },
          // A resolved group leaves the list: the keyboard stays on its neighbour.
          updated() {
            if (this.index < 0 || document.activeElement !== document.body) return;
            const groups = this.groups();
            (groups[Math.min(this.index, groups.length - 1)] || this.el).focus();
          },
          destroyed() {
            this.el.removeEventListener("focusin", this.onFocus);
            this.el.removeEventListener("focusout", this.onBlur);
            this.el.removeEventListener("keydown", this.onKey);
          },
          groups() { return Array.from(this.el.querySelectorAll("[data-dedup-group]")); }
        }
      </script>
    </.app_shell>
    """
  end

  slot :inner_block, required: true

  defp key(assigns) do
    ~H"""
    <kbd class="rounded-xs border border-white/10 bg-input px-1 font-mono text-caption text-ink-secondary">{render_slot(
      @inner_block
    )}</kbd>
    """
  end

  defp filter_options(groups, obvious) do
    counts = Enum.frequencies_by(groups, & &1.match_type)

    [{"all", nil, "Todas", length(groups)}] ++
      for type <- [:exact_hash, :fuzzy_meta, :near_meta, :title_duration, :import_meta] do
        {Atom.to_string(type), type, String.capitalize(match_label(type)),
         Map.get(counts, type, 0)}
      end ++
      [
        {"tagged", :tagged, "Com tags", Enum.count(groups, &tagged?/1)},
        {"obvious", :obvious, "Óbvias", MapSet.size(obvious)}
      ]
  end

  attr :scan, :map, required: true
  attr :scanning?, :boolean, required: true

  # When the library was last compared, and what arrived since: "0 grupos" alone
  # reads as "clean" five months after the only search.
  defp scan_status(assigns) do
    ~H"""
    <p
      id="dedup-scan-status"
      role="status"
      class="flex flex-wrap items-baseline gap-x-2 text-body-sm text-ink-muted"
    >
      <%= cond do %>
        <% @scanning? -> %>
          Comparando <span class="font-mono text-ink-secondary">{@scan.present}</span>
          {track_label(@scan.present)}…
        <% is_nil(@scan.at) -> %>
          <.stale_chip :if={@scan.new_tracks > 0} /> Nenhuma busca registrada
        <% @scan.new_tracks > 0 -> %>
          <.stale_chip />
          <span>Última busca <.scan_time at={@scan.at} /></span>
          <span>
            · <span class="font-mono text-amber">{@scan.new_tracks}</span>
            {entered_label(@scan.new_tracks)} depois
          </span>
        <% true -> %>
          <span>Busca de <.scan_time at={@scan.at} /></span>
          <span :if={@scan.tracks}>
            · <span class="font-mono text-ink-secondary">{@scan.tracks}</span>
            {track_label(@scan.tracks)} {if @scan.tracks == 1, do: "comparada", else: "comparadas"}
          </span>
      <% end %>
      <span :if={@scan.at && !@scanning? && !@scan.updated_rules?} class="text-amber">Refaça a busca para comparar créditos do YouTube.</span>
    </p>
    """
  end

  defp stale_chip(assigns) do
    ~H"""
    <span
      class="bg-token-chip inline-flex items-center rounded-xs px-[7px] py-[2px] text-[9.5px] font-bold uppercase tracking-wide"
      style="--c:var(--color-amber)"
    >
      desatualizada
    </span>
    """
  end

  attr :at, DateTime, required: true

  defp scan_time(assigns) do
    ~H"""
    <time datetime={DateTime.to_iso8601(@at)} class="font-mono text-ink-secondary">{scan_date(@at)}</time>
    """
  end

  defp scan_date(at), do: local_time(at, "%d/%m/%Y %H:%M")

  defp track_label(1), do: "faixa"
  defp track_label(_), do: "faixas"
  defp entered_label(1), do: "faixa entrou"
  defp entered_label(_), do: "faixas entraram"

  defp empty_title(_scan, true), do: "Busca em andamento"
  defp empty_title(%{at: nil, present: 0}, _), do: "Nenhuma faixa na biblioteca para comparar."

  defp empty_title(%{new_tracks: 1}, _), do: "1 faixa ainda não foi comparada."

  defp empty_title(%{new_tracks: n}, _) when n > 0, do: "#{n} faixas ainda não foram comparadas."

  defp empty_title(%{at: at}, _), do: "Nenhuma duplicata na busca de #{scan_date(at)}."

  defp empty_detail(_scan, true), do: "Os grupos aparecem ao concluir a busca."

  defp empty_detail(%{new_tracks: n, present: present}, _) when n > 0,
    do:
      "A busca compara #{present} #{track_label(present)} #{if present == 1, do: "presente", else: "presentes"}. Nada é movido sem a sua confirmação."

  defp empty_detail(_scan, _), do: "A busca roda de novo ao fim de cada importação."

  attr :groups, :list, required: true
  attr :total, :integer, required: true
  attr :confirming?, :boolean, required: true

  attr :manual?, :boolean, required: true
  attr :picks, :map, required: true

  defp batch_bar(assigns) do
    moves =
      for group <- assigns.groups do
        {keeper, others} =
          Enum.split_with(group.members, &(&1.track_id == assigns.picks[group.id]))

        {List.first(keeper), others}
      end

    assigns =
      assign(assigns,
        moves: moves,
        count: length(assigns.groups),
        copies: moves |> Enum.map(fn {_keeper, others} -> length(others) end) |> Enum.sum()
      )

    ~H"""
    <section
      id="dedup-batch"
      aria-label={if @manual?, do: "Grupos selecionados", else: "Grupos óbvios"}
      class="mb-4 rounded-xl border border-white/8 bg-surface px-4 py-3 desk:mb-0 desk:shrink-0"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <p :if={@manual?} class="min-w-0 flex-1 text-body text-ink">
          <strong>{@count} {if @count == 1, do: "grupo selecionado", else: "grupos selecionados"}</strong>
          · {@copies} {copy_label(@copies)} para a quarentena
        </p>
        <p :if={!@manual?} class="min-w-0 flex-1 text-body text-ink-secondary">
          <b class="font-semibold text-ink">
            <span class="font-mono">{@count}</span>
            de <span class="font-mono">{@total}</span>
            {if @total == 1, do: "grupo", else: "grupos"} {if @count == 1,
              do: "é óbvio.",
              else: "são óbvios."}
          </b>
          Arquivos idênticos ou com duração e BPM próximos. Confira a recomendação de cada grupo.
        </p>
        <div :if={!@confirming?} class="flex flex-wrap items-center gap-2">
          <button
            :if={!@manual?}
            type="button"
            phx-click="filter"
            phx-value-type="obvious"
            class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink"
          >
            Rever {@count}
          </button>
          <button
            type="button"
            phx-click={if @manual?, do: "review_selected", else: "resolve_batch"}
            class="booth-feedback booth-press rounded-md bg-green px-3 py-2 text-body font-semibold text-[#0b0c10] hover:bg-green/90"
          >
            {if @manual?,
              do: "Revisar seleção",
              else: "Resolver #{@count} · mover #{@copies} #{copy_label(@copies)} para a quarentena"}
          </button>
        </div>
      </div>
      <div :if={@confirming?} id="dedup-batch-confirm" class="mt-3 border-t border-white/6 pt-3">
        <p class="text-body font-semibold text-ink">
          Mover {@copies} {copy_label(@copies)} para <span class="font-mono">_Quarantine/</span>?
        </p>
        <p class="mt-1 text-body-sm text-ink-muted">
          A cópia escolhida assume os lugares nos sets. Desfazer restaura os arquivos e mantém a troca nos sets.
        </p>
        <ul class="mt-2 max-h-48 space-y-1 overflow-y-auto font-mono text-body-sm">
          <li :for={{keeper, others} <- @moves} class="[overflow-wrap:anywhere]">
            <span class="text-green">fica</span>
            <span class="text-ink">{keeper.track.rel_path}</span>
            <span :for={other <- others} class="block pl-4 text-ink-secondary">
              <span class="text-amber">sai</span> {other.track.rel_path}
              <span :if={gold_part(other.track)} class="block text-amber">
                Ouro {gold_part(other.track)} · fica só nesta cópia
              </span>
            </span>
          </li>
        </ul>
        <div class="mt-3 flex flex-wrap justify-end gap-2">
          <button
            type="button"
            phx-click="cancel_confirm"
            class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink"
          >
            Cancelar
          </button>
          <button
            type="button"
            phx-click={if @manual?, do: "apply_selected", else: "confirm_batch"}
            class="booth-feedback booth-press rounded-md bg-green px-3 py-2 text-body font-semibold text-[#0b0c10] hover:bg-green/90"
          >
            Confirmar e mover {@copies}
          </button>
        </div>
      </div>
    </section>
    """
  end

  defp recovery_link(assigns) do
    ~H"""
    <.link
      navigate={~p"/resgate" <> "#quarentena"}
      class="booth-context inline-flex items-center gap-1.5 py-1 text-body font-medium text-primary-soft hover:underline"
    >
      Recuperar cópias da quarentena <.icon name="hero-arrow-right-mini" class="size-4" />
    </.link>
    """
  end

  attr :group, :map, required: true
  attr :query, :string, required: true
  attr :filter, :atom, default: nil
  attr :pick, :string, default: nil
  attr :selected?, :boolean, required: true
  attr :sets, :map, required: true
  attr :confirming?, :boolean, default: false

  defp group_card(assigns) do
    members = assigns.group.members
    recommended_id = keeper_of(assigns.group)
    keeper_id = assigns.pick || recommended_id
    keeper = Enum.find(members, &(&1.track_id == keeper_id))
    quarantine_count = non_keeper_count(assigns.group, keeper_id)
    rows = comparison_rows(members, assigns.sets)

    assigns =
      assign(assigns,
        keeper_id: keeper_id,
        recommended_id: recommended_id,
        recommendation: recommendation(Enum.find(members, &(&1.track_id == recommended_id))),
        keeper_path: keeper && keeper.track.rel_path,
        rows: rows ++ [outcome_row(members, keeper_id, Dedup.member_isrc(keeper))],
        equal_count: Enum.count(rows, &(not &1.different?)),
        different_count: Enum.count(rows, & &1.different?),
        divergence: artist_divergence(members),
        members: members,
        longest_ms: members |> Enum.map(&(&1.track.duration_ms || 0)) |> Enum.max(fn -> 0 end),
        group_label: group_title(assigns.group, members),
        leaving_tags: if(keeper, do: leaving_tags(members, keeper), else: []),
        timing_warning: timing_message(Dedup.timing_warning(assigns.group)),
        selectable?: Dedup.selectable?(assigns.group, keeper_id),
        spared?:
          Enum.any?(
            members,
            &(&1.track_id != keeper_id and
                Dedup.different_recording?(&1, Dedup.member_isrc(keeper)))
          ),
        previously_quarantined: Enum.count(members, &(&1.track.status == :quarantined)),
        kept_count: Enum.count(members, &(&1.track.status != :quarantined)) - quarantine_count,
        quarantine_count: quarantine_count
      )

    ~H"""
    <article
      id={"dedup-group-#{@group.id}"}
      aria-labelledby={"group-#{@group.id}"}
      tabindex="0"
      data-dedup-group
      data-wide={length(@members) > 2}
      class="group/duplicates duplicate-group overflow-hidden rounded-xl border border-white/8 bg-surface"
    >
      <header class="border-b border-white/6 px-4 py-3">
        <div class="flex flex-wrap items-center gap-2">
          <h2
            id={"group-#{@group.id}"}
            title={@group_label}
            class="min-w-0 line-clamp-2 [overflow-wrap:anywhere] text-body-lg font-semibold text-ink"
          >
            {@group_label}
          </h2>
          <span
            class="bg-token-chip inline-flex items-center rounded-xs px-[7px] py-[2px] text-[9.5px] font-bold uppercase tracking-wide"
            style={"--c:#{match_color(@group.match_type)}"}
          >
            {match_label(@group.match_type)}
          </span>
          <span class="ml-auto shrink-0 font-mono text-body-sm text-ink-muted">
            {length(@members)} {copy_label(length(@members))}
          </span>
          <button
            :if={@selectable?}
            id={"dedup-select-#{@group.id}"}
            type="button"
            phx-click="select"
            phx-value-group={@group.id}
            aria-pressed={to_string(@selected?)}
            class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-medium text-ink-secondary aria-pressed:border-primary aria-pressed:text-primary"
          >
            {if @selected?, do: "No lote · retirar", else: "Incluir no lote"}
          </button>
        </div>
        <div class="mt-1 flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
          <div class="min-w-0 text-body-sm text-ink-muted">
            <p title={@group.signature}>{match_description(@group.match_type)}</p>
            <p
              :if={@divergence}
              title={@divergence}
              class="font-medium text-amber [overflow-wrap:anywhere]"
            >
              {if String.length(@divergence) > 75,
                do: "Créditos diferentes nas cópias",
                else: @divergence}
            </p>
            <p :if={@spared?} class="text-amber">A cópia com outro ISRC também fica na biblioteca.</p>
            <p :if={@recommendation} class="text-ink-secondary">Recomendada: {@recommendation}.</p>
          </div>
          <label
            :if={@equal_count > 0 and @different_count > 0}
            class="inline-flex cursor-pointer items-center gap-2 text-body font-medium text-ink-secondary"
          >
            <span id={"comparison-filter-#{@group.id}"} phx-update="ignore" class="contents">
              <input
                type="checkbox"
                id={"compare-differences-#{@group.id}"}
                aria-controls={"compare-copies-#{@group.id}"}
                checked
                class="quality-diff-toggle size-4 accent-primary"
              />
            </span>
            Só diferenças
            <span class="font-mono text-caption text-ink-muted">
              ({@equal_count} {if @equal_count == 1, do: "igual", else: "iguais"})
            </span>
          </label>
          <span :if={@different_count == 0} class="text-body-sm text-ink-muted">
            Sem diferenças nos dados exibidos
          </span>
        </div>
      </header>

      <%!-- No popover lives in this table, so the horizontal scroll five or six copies need clips nothing. --%>
      <div class="relative overflow-x-auto scroll-pl-24 sm:scroll-pl-28">
        <%!-- Equal columns: a value sits at the same distance in every copy. --%>
        <table
          id={"compare-copies-#{@group.id}"}
          class="duplicate-table w-full table-fixed border-collapse text-body"
          style={"min-width:#{7 + 15 * length(@members)}rem"}
        >
          <colgroup>
            <col class="w-24 sm:w-28" />
            <col :for={_member <- @members} />
          </colgroup>
          <caption class="sr-only">Cópias de {@group_label}: escolha a que fica</caption>
          <thead>
            <tr>
              <td class="sticky left-0 z-10 bg-surface"></td>
              <th
                :for={{member, index} <- Enum.with_index(@members, 1)}
                id={"copy-#{member.track_id}"}
                scope="col"
                data-chosen={member.track_id == @keeper_id}
                class={[
                  "px-3 py-3 text-left align-top font-normal",
                  member.track_id == @keeper_id && "bg-green/5"
                ]}
              >
                <.copy_heading
                  track_path={TrackNavigation.from_dedup(member.track_id, @query, @filter)}
                  group_id={@group.id}
                  member={member}
                  index={index}
                  chosen={member.track_id == @keeper_id}
                  recommended?={member.track_id == @recommended_id}
                />
                <.link
                  :if={repairable?(member.track, @sets)}
                  navigate={~p"/resgate#arquivo-#{member.track_id}"}
                  class="mt-1 inline-flex min-h-8 items-center gap-1 text-body-sm font-semibold text-primary-soft hover:underline"
                >
                  Trocar em Recuperação <.icon name="hero-arrow-right-mini" class="size-4" />
                </.link>
              </th>
            </tr>
          </thead>
          <tbody>
            <%!-- The copies on one time scale: the same recording, a cut one and another
                  version each look like what they are. --%>
            <tr :if={@longest_ms > 0} data-copy-waves class="border-t border-white/6">
              <th
                scope="row"
                class="sticky left-0 z-10 whitespace-nowrap bg-surface px-4 py-1.5 text-left text-body-sm font-normal text-ink-muted"
              >
                Onda
              </th>
              <td
                :for={member <- @members}
                class={["px-3 py-1.5", member.track_id == @keeper_id && "bg-green/5"]}
              >
                <canvas
                  :if={(member.track.duration_ms || 0) > 0}
                  id={"copy-wave-#{@group.id}-#{member.track_id}"}
                  phx-hook=".CopyWave"
                  phx-update="ignore"
                  data-src={
                    ~p"/audio/#{member.track_id}/waveform?v=#{DateTime.to_unix(member.track.updated_at)}"
                  }
                  data-to={@longest_ms / member.track.duration_ms}
                  aria-hidden="true"
                  class="block h-9 w-full text-ink-secondary"
                />
                <span class="sr-only">Desenho do volume ao longo da gravação</span>
              </td>
            </tr>
            <tr
              :for={row <- @rows}
              data-quality={if row.different?, do: "different", else: "equal"}
              class={[
                "border-t border-white/6",
                @different_count > 0 &&
                  "group-has-[.quality-diff-toggle:checked]/duplicates:data-[quality=equal]:hidden"
              ]}
            >
              <th
                scope="row"
                class="sticky left-0 z-10 whitespace-nowrap bg-surface px-4 py-1.5 text-left text-body-sm font-normal text-ink-muted"
              >
                {row.label}
              </th>
              <td
                :for={{cell, member} <- Enum.zip(row.cells, @members)}
                class={[
                  "px-3 py-1.5 text-right font-mono font-medium [overflow-wrap:anywhere]",
                  cell.class || "text-ink-secondary",
                  member.track_id == @keeper_id && "bg-green/5"
                ]}
              >
                <span :if={cell.best?} class="mr-1.5 text-caption font-semibold text-green">
                  ▲ melhor
                </span>
                <%= if String.length(cell.text) > 60 do %>
                  <details>
                    <summary class="cursor-pointer text-ink-secondary">
                      {String.slice(cell.text, 0, 46)}…
                    </summary>
                    {cell.text}
                  </details>
                <% else %>
                  {cell.text}
                <% end %>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyWave">
        import {mountTrackWave} from "@/js/track_wave.js"
        // Many groups can wait below: a copy is read when its row comes near the screen.
        export default {
          mounted() {
            this.wave = mountTrackWave(this.el, {from: 0, to: Number(this.el.dataset.to)});
            this.near = new IntersectionObserver(entries => {
              if (!entries.some(entry => entry.isIntersecting)) return;
              this.near.disconnect();
              this.wave.show(this.el.dataset.src);
            }, {rootMargin: "200px"});
            this.near.observe(this.el);
          },
          destroyed() {
            this.near.disconnect();
            this.wave.destroy();
          },
        };
      </script>
      <footer class="flex flex-wrap items-center justify-end gap-2 border-t border-white/6 px-4 py-3">
        <p
          :if={@leaving_tags != []}
          data-dedup-warning
          class="w-full text-body-sm text-amber [overflow-wrap:anywhere]"
        >
          Tags que ficam apenas na quarentena · {Enum.join(@leaving_tags, " · ")}
        </p>
        <p
          :if={@timing_warning && @quarantine_count > 0}
          data-duration-warning
          class="w-full text-body-sm text-amber"
        >
          {@timing_warning}
        </p>
        <p
          :if={!@selectable? && !@timing_warning && @quarantine_count > 0}
          class="w-full text-body-sm text-ink-secondary"
        >
          Revise este grupo individualmente para preservar os dados de cada cópia.
        </p>
        <p :if={!@keeper_id} class="mr-auto text-body text-coral">
          Nenhuma cópia disponível para manter. Confira os arquivos antes de procurar duplicatas novamente.
        </p>
        <p :if={@keeper_id && !@confirming?} class="mr-auto min-w-0 text-body text-ink-secondary">
          Fica <b class="font-mono font-medium text-ink [overflow-wrap:anywhere]">{@keeper_path}</b>
          <span class="mx-1.5 text-ink-muted">·</span>
          <span class="font-mono text-green">{@kept_count}</span>
          {if @kept_count == 1, do: "cópia será mantida", else: "cópias serão mantidas"}
          <span class="mx-1.5 text-ink-muted">·</span>
          <span class="font-mono text-amber">{@quarantine_count}</span>
          {copy_label(@quarantine_count)} para a quarentena
          <span :if={@previously_quarantined > 0}> · {@previously_quarantined} já na quarentena</span>
        </p>
        <p
          :if={@keeper_id && @confirming?}
          id={"dedup-confirm-#{@group.id}"}
          role="status"
          class="mr-auto min-w-0 text-body text-ink"
        >
          Mover <span class="font-mono text-amber">{@quarantine_count}</span>
          {copy_label(@quarantine_count)} para <span class="font-mono">_Quarantine/</span>
          e manter <b class="font-mono font-medium [overflow-wrap:anywhere]">{@keeper_path}</b>?
          <span class="block text-body-sm text-ink-muted">
            Tags, Selo Ouro, notas e marcadores ficam no arquivo de origem. Desfazer restaura os arquivos e mantém a troca nos sets.
          </span>
        </p>
        <button
          :if={@confirming?}
          type="button"
          phx-click="cancel_confirm"
          data-dedup-cancel
          class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink"
        >
          Cancelar
        </button>
        <button
          :if={@keeper_id && @quarantine_count > 0 && !@confirming?}
          type="button"
          phx-click="ignore"
          phx-value-group={@group.id}
          data-dedup-keep-all
          aria-label={"#{keep_all_label(@previously_quarantined)} — #{@group_label}"}
          class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink"
        >
          {keep_all_label(@previously_quarantined)}
        </button>
        <button
          :if={@keeper_id}
          type="button"
          phx-click={if @confirming?, do: "confirm_group", else: "resolve"}
          phx-value-group={@group.id}
          phx-value-track={@keeper_id}
          data-dedup-primary
          aria-label={"#{resolve_label(@quarantine_count, @confirming?)} — #{@keeper_path}"}
          class="booth-feedback booth-press rounded-md bg-green px-3 py-2 text-body font-semibold text-[#0b0c10] hover:bg-green/90"
        >
          {resolve_label(@quarantine_count, @confirming?)}
        </button>
      </footer>
    </article>
    """
  end

  attr :group_id, :string, required: true
  attr :track_path, :string, required: true
  attr :member, :map, required: true
  attr :index, :integer, required: true
  attr :chosen, :boolean, required: true
  attr :recommended?, :boolean, default: false

  # A column's heading is the file itself: the path tells the archived copy from
  # the one still in the Inbox when artist and title are the same.
  defp copy_heading(assigns) do
    {artist, title} = artist_title(assigns.member.track)
    track = assigns.member.track

    assigns =
      assign(assigns,
        artist: artist,
        title: title,
        track: track,
        dir: track.rel_path |> Path.dirname() |> then(&if(&1 == ".", do: "", else: &1 <> "/"))
      )

    ~H"""
    <div class="flex min-w-0 items-start gap-3">
      <.cover_play
        src={cover_src(@track)}
        artist={@artist}
        size={40}
        play_src={~p"/audio/#{@track.id}"}
        track_id={@track.id}
      />
      <div class="min-w-0">
        <.link
          navigate={@track_path}
          aria-label={"Abrir #{@title}: #{@track.rel_path}"}
          title={@track.rel_path}
          class="line-clamp-2 font-mono text-body font-medium text-ink [overflow-wrap:anywhere] hover:text-primary hover:underline"
        >
          <span class="text-ink-secondary">{@dir}</span>{Path.basename(@track.rel_path)}
        </.link>
        <p
          :if={(@track.tags || []) != []}
          class="mt-1 text-body-sm text-amber [overflow-wrap:anywhere]"
        >
          {Enum.join(@track.tags, " · ")}
        </p>
        <p :if={@recommended?} class="mt-0.5 text-body-sm font-medium text-primary">Recomendada</p>
      </div>
    </div>
    <label class={[
      "booth-feedback mt-2 inline-flex min-h-8 cursor-pointer items-center gap-2 rounded-md border px-2.5 py-1 text-body font-medium",
      @chosen && "border-green/40 bg-green/10 text-green",
      !@chosen && "border-white/10 bg-input text-ink-secondary hover:text-ink",
      @track.status != :present && "cursor-not-allowed opacity-60"
    ]}>
      <input
        type="radio"
        id={"keeper-#{@track.id}"}
        name={"keeper-#{@group_id}"}
        phx-click="pick_keeper"
        phx-value-group={@group_id}
        phx-value-track={@track.id}
        checked={@chosen}
        disabled={@track.status != :present}
        aria-label={"Manter esta cópia: #{@track.rel_path}"}
        class="size-4 shrink-0 accent-green"
      />
      {if @track.status == :present, do: "Manter esta", else: "Indisponível"}
      <.key :if={@index <= 9}>{@index}</.key>
    </label>
    """
  end

  defp copy_outcome(:quarantined, _chosen, _different?), do: "Já na quarentena"
  defp copy_outcome(:missing, _chosen, _different?), do: "Arquivo não encontrado"
  defp copy_outcome(:present, true, _different?), do: "Fica na biblioteca"
  defp copy_outcome(:present, false, true), do: "Manter · ISRC diferente"
  defp copy_outcome(:present, false, false), do: "Vai para a quarentena"

  defp copy_label(1), do: "cópia"
  defp copy_label(_), do: "cópias"

  defp keep_all_label(0), do: "Manter todas"
  defp keep_all_label(_previously_quarantined), do: "Manter as restantes"

  defp resolve_label(0, _confirming?), do: "Encerrar grupo sem mover arquivos"
  defp resolve_label(count, false), do: "Manter e mover #{count}"
  defp resolve_label(count, true), do: "Confirmar e mover #{count}"

  attr :undo, :any, required: true

  defp undo_toast(assigns) do
    ~H"""
    <div
      role="status"
      class={[
        "mb-4 flex flex-wrap items-center justify-between gap-3 rounded-lg border px-4 py-3 desk:mb-0 desk:shrink-0",
        if(undo_problem?(@undo),
          do: "border-coral/30 bg-coral/10",
          else: "border-green/30 bg-green/10"
        )
      ]}
    >
      <div class="min-w-0 flex-1">
        <p class="text-body-sm text-ink">{undo_message(@undo)}</p>
        <ul :if={undo_failures(@undo) != []} class="mt-1 space-y-1 text-body-sm text-ink-secondary">
          <li :for={failure <- undo_failures(@undo)} class="break-words">
            {failure.path} — {failure_label(failure.reason)}
          </li>
        </ul>
        <.link
          :if={undo_problem?(@undo)}
          navigate={~p"/resgate" <> "#quarentena"}
          class="mt-1 inline-block text-body-sm text-primary hover:underline"
        >Recuperação de arquivos</.link>
      </div>
      <div class="flex items-center gap-6">
        <button
          :if={undo_batch_info(@undo)}
          phx-click="undo"
          data-dedup-undo
          class="rounded-md border border-green/40 bg-green/15 px-2.5 py-1 text-body-sm font-semibold text-green hover:bg-green/25"
        >
          {if match?({:undo_partial, _, _, _, _}, @undo),
            do: "Tentar desfazer novamente",
            else: "Desfazer"}
        </button>
        <button
          phx-click="dismiss_undo"
          aria-label="Fechar aviso"
          class="booth-feedback booth-press inline-flex size-6 shrink-0 items-center justify-center rounded-md text-ink-muted hover:text-ink"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>
    """
  end

  defp undo_problem?({:resolution, _, _, _, failures}), do: failures != []
  defp undo_problem?({:undo_partial, _, _, _, _}), do: true
  defp undo_problem?({kind, _}) when kind in [:stale, :error, :keeper_unavailable], do: true
  defp undo_problem?(_), do: false

  defp undo_failures({:resolution, _, _, _, failures}), do: failures
  defp undo_failures(_), do: []

  defp undo_message({:stale, _gid}),
    do: "A seleção mudou. Confira as cópias e confirme novamente."

  defp undo_message({:resolution, [_ | _] = gids, _, n, []}),
    do: "#{moved_message(n)}. #{resolved_groups(length(gids))}."

  defp undo_message({:resolution, gids, _, n, failures}) when is_list(gids) do
    "#{moved_message(n)} · #{failure_count(length(failures))}. #{resolved_groups(length(gids))}; os demais permanecem pendentes."
  end

  defp undo_message({:keeper_unavailable, _gid}),
    do:
      "A cópia escolhida está indisponível. Escolha outra ou recupere o arquivo antes de tentar novamente."

  defp undo_message({:error, _gid}), do: "Falha ao resolver o grupo. Nada foi movido."

  defp undo_message({:resolution, _, _, 0, []}), do: "Grupo resolvido — nenhum arquivo movido."

  defp undo_message({:resolution, _, _, n, []}), do: "#{moved_message(n)}. Grupo resolvido."

  defp undo_message({:resolution, _, _, n, failures}) do
    "#{moved_message(n)} · #{failure_count(length(failures))}. O grupo permanece pendente."
  end

  defp undo_message({:undo_partial, _, _, n, failed}),
    do:
      "#{n} #{if n == 1, do: "restaurada", else: "restauradas"} · #{failure_count(failed)}. Tente recuperar as cópias pendentes novamente."

  defp resolved_groups(1), do: "1 grupo resolvido"
  defp resolved_groups(n), do: "#{n} grupos resolvidos"
  defp moved_message(0), do: "Nenhum arquivo movido"
  defp moved_message(1), do: "1 cópia movida para a quarentena"
  defp moved_message(n), do: "#{n} cópias movidas para a quarentena"
  defp failure_count(1), do: "1 falha"
  defp failure_count(n), do: "#{n} falhas"

  defp failure_label(reason) when reason in [:source_missing, :enoent, :track_not_found],
    do: "arquivo não encontrado"

  defp failure_label(reason) when reason in [:eacces, :eperm], do: "sem permissão para mover"
  defp failure_label(:enospc), do: "sem espaço em disco"
  defp failure_label(:stale), do: "cópias alteradas, confira o grupo"
  defp failure_label(_), do: "não foi possível mover o arquivo"

  defp group_count(groups) do
    case length(groups) do
      1 -> "· 1 grupo"
      n -> "· #{n} grupos"
    end
  end
end
