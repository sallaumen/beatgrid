defmodule BeatgridWeb.RescueLive do
  @moduledoc "Says which tracks will not play, why, and which click repairs each one."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Analysis
  alias Beatgrid.Library
  alias Beatgrid.Library.{Marker, Normalize, Tracks}
  alias Beatgrid.Playback
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue
  alias BeatgridWeb.TrackNavigation

  @census_reload_ms 300
  # shortcut: a check that stops reporting (playback pauses the queue, a file the
  # checker cannot judge) frees the button after this long; ask Oban if it matters.
  @check_idle_ms 30_000

  @tabs [
    {"decide", "A decidir"},
    {"only", "Única cópia"},
    {"fixes", "Conserta ausente"},
    {"duplicate", "Já toca na biblioteca"},
    {"unknown", "Sem origem"},
    {"all", "Todas"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Rescue.subscribe()
      Analysis.subscribe_grids()
      Playback.subscribe()
      Playback.subscribe_show_start()
    end

    {:ok,
     socket
     |> assign(
       page_title: "Recuperação de arquivos",
       note: nil,
       query: "",
       availability: "all",
       damaged_query: "",
       census_timer: nil,
       check: nil,
       armed: nil,
       comparison: nil,
       quiet_timer: nil,
       selected: MapSet.new(),
       resolved: [],
       failed: %{},
       folders: Rescue.destinations()
     )
     |> load()}
  end

  defp load(socket) do
    quarantined = Rescue.quarantined()
    restorable = restorable_ids(quarantined)

    assign(socket,
      progress: Rescue.progress(),
      last_checked_at: Rescue.last_checked_at(),
      damaged: Rescue.damaged(),
      quarantined: quarantined,
      selected: MapSet.intersection(socket.assigns.selected, restorable),
      blocked: BeatgridWeb.Navigation.blocked_count()
    )
    |> update_playback()
    |> advance_check()
  end

  # A pause can keep the same player pointer. While the show is on, check
  # for release without reloading the census or waking a silent page.
  defp update_playback(socket) do
    quiet = QuietMode.sounding?()
    timer = socket.assigns.quiet_timer

    if quiet and connected?(socket) and is_nil(timer) do
      assign(socket, quiet: true, quiet_timer: Process.send_after(self(), :check_playback, 1_000))
    else
      assign(socket, quiet: quiet)
    end
  end

  defp advance_check(
         %{assigns: %{check: %{started_at: started_at, total: total} = check}} = socket
       ) do
    done = Rescue.checked_since(started_at)

    cond do
      done >= total ->
        Process.cancel_timer(check.idle)
        assign(socket, check: nil, note: "Verificação concluída: #{total} faixa(s) conferida(s).")

      done > check.done ->
        Process.cancel_timer(check.idle)
        assign(socket, check: %{check | done: done, idle: idle_timer(started_at)})

      true ->
        socket
    end
  end

  defp advance_check(socket), do: socket

  defp idle_timer(started_at),
    do: Process.send_after(self(), {:check_idle, started_at}, @check_idle_ms)

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, assign(socket, TrackNavigation.rescue_filters(params))}
  end

  defp with_track(socket, track_id, fun) do
    case Tracks.get(track_id) do
      nil -> socket |> put_flash(:error, "Faixa não encontrada — atualize a página.") |> load()
      track -> fun.(track)
    end
  end

  # A library-wide check lands one verdict per track. The first tick of a burst
  # schedules one reload; the ticks that follow ride on it.
  @impl true
  def handle_info({:integrity_checked, _track_id}, %{assigns: %{census_timer: nil}} = socket) do
    timer = Process.send_after(self(), :reload_census, @census_reload_ms)
    {:noreply, assign(socket, census_timer: timer)}
  end

  def handle_info({:integrity_checked, _track_id}, socket), do: {:noreply, socket}

  def handle_info(:show_started, socket), do: {:noreply, update_playback(socket)}
  def handle_info({:now_playing, _pointer}, socket), do: {:noreply, update_playback(socket)}

  def handle_info(:check_playback, socket),
    do: {:noreply, socket |> assign(quiet_timer: nil) |> update_playback()}

  def handle_info({:beat_grid_ready, id, _bpm, _beats}, socket) do
    waiting? =
      Enum.any?(socket.assigns.damaged, fn row ->
        Enum.any?(row.candidates, &match?(%{source: :library, track: %{id: ^id}}, &1))
      end)

    if waiting?, do: handle_info({:integrity_checked, id}, socket), else: {:noreply, socket}
  end

  def handle_info(:reload_census, socket),
    do: {:noreply, socket |> assign(census_timer: nil) |> load()}

  def handle_info(
        {:check_idle, started_at},
        %{assigns: %{check: %{started_at: started_at} = check}} = socket
      ) do
    note =
      "A verificação parou em #{check.done} de #{check.total}. As restantes seguem na fila de tarefas e entram aqui quando terminarem."

    {:noreply, assign(socket, check: nil, note: note)}
  end

  def handle_info({:check_idle, _stale}, socket), do: {:noreply, socket}

  def handle_info({:backups_restored, %{restored: restored, failed: failed}}, socket) do
    message =
      if failed == 0,
        do: "#{restored} faixa(s) restaurada(s) do backup.",
        else: "#{restored} restaurada(s); #{failed} falharam — veja cada linha."

    {:noreply, socket |> assign(note: nil) |> put_flash(:info, message) |> load()}
  end

  @impl true
  def handle_event("check_all", _params, %{assigns: %{check: %{}}} = socket),
    do: {:noreply, socket}

  def handle_event("check_all", _params, socket) do
    started_at = DateTime.truncate(DateTime.utc_now(), :second)
    {:ok, count} = Rescue.enqueue_check_all()

    socket =
      if count > 0 do
        check = %{started_at: started_at, total: count, done: 0, idle: idle_timer(started_at)}
        assign(socket, check: check, note: nil)
      else
        assign(socket, note: "Nenhuma faixa nova entrou na fila de verificação.")
      end

    {:noreply, load(socket)}
  end

  def handle_event("filter_quarantine", params, socket) do
    %{query: query, availability: availability} = TrackNavigation.rescue_filters(params)

    {:noreply,
     push_patch(socket,
       to: TrackNavigation.rescue_path(query, availability, socket.assigns.damaged_query),
       replace: true
     )}
  end

  def handle_event("clear_quarantine_filter", _params, socket),
    do:
      {:noreply,
       push_patch(socket,
         to: TrackNavigation.rescue_path("", "all", socket.assigns.damaged_query),
         replace: true
       )}

  def handle_event("filter_damaged", params, socket) do
    {:noreply, patch_damaged(socket, params["damaged"])}
  end

  def handle_event("clear_damaged", _params, socket), do: {:noreply, patch_damaged(socket, "")}

  def handle_event("restore", %{"track" => id}, socket) do
    {:noreply,
     with_track(socket, id, fn track ->
       case Rescue.restore_from_backup(track) do
         {:ok, restored} ->
           socket
           |> resolve(
             restored,
             :damaged,
             nil,
             "Restaurada do backup pré-ganho. Confira o áudio antes de reaplicar o ganho em Manutenção."
           )
           |> load()

         {:error, :file_healthy} ->
           socket
           |> put_flash(:info, "O arquivo no disco está íntegro. Nada foi trocado.")
           |> load()

         {:error, reason} ->
           fail(socket, id, restore_error(reason))
       end
     end)}
  end

  def handle_event("restore_all", _params, %{assigns: %{damaged_query: query}} = socket)
      when query != "", do: {:noreply, socket}

  def handle_event("restore_all", _params, socket) do
    note =
      case Rescue.enqueue_restore_all() do
        {:ok, 0} ->
          "Nenhuma faixa com backup para restaurar."

        {:ok, count} ->
          "Restaurando #{count} faixa(s) em segundo plano. A lista se atualiza conforme cada uma volta."

        {:error, :already_running} ->
          "A restauração já está em andamento."

        {:error, _reason} ->
          "Não consegui enfileirar a restauração. Consulte a fila de tarefas."
      end

    {:noreply, socket |> assign(note: note) |> load()}
  end

  def handle_event("compare", %{"track" => id, "ref" => ref}, socket) do
    with %{candidates: copies} <- Enum.find(socket.assigns.damaged, &(&1.track.id == id)),
         %{track: copy} <- Enum.find(copies, &match?(%{source: :library, track: %{id: ^ref}}, &1)) do
      panel = %{
        id: id,
        ref: ref,
        copy: copy,
        seats: Rescue.seats(id)
      }

      {:noreply, socket |> assign(comparison: panel) |> update_playback()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_comparison", _, socket), do: {:noreply, assign(socket, comparison: nil)}

  def handle_event("preview_copy", %{"track" => id, "ref" => ref}, socket) do
    socket = update_playback(socket)
    allowed = not socket.assigns.quiet and comparing?(socket.assigns.comparison, id, ref)
    {:reply, %{allowed: allowed}, socket}
  end

  def handle_event("adopt", %{"track" => id, "source" => "library", "ref" => ref}, socket) do
    panel = socket.assigns.comparison

    if comparing?(panel, id, ref) do
      {:noreply, with_track(socket, id, &swap(socket, panel, &1))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("adopt", %{"track" => id, "source" => source, "ref" => ref}, socket)
      when source in ["quarantine", "folder"] do
    {:noreply,
     with_track(socket, id, fn ghost ->
       case Rescue.adopt(ghost, String.to_existing_atom(source), ref) do
         {:ok, adopted} ->
           socket
           |> resolve(adopted, :damaged, :adopt, "Cópia adotada: #{ref_label(ref, source)}.")
           |> load()

         {:error, reason} ->
           socket |> fail(id, adopt_error(reason)) |> load()
       end
     end)}
  end

  def handle_event("arm", %{"track" => id} = params, socket) do
    {:noreply,
     with_track(socket, id, fn track ->
       folder = if params["folder"] not in [nil, ""], do: params["folder"]

       case Rescue.preview_restore(track, folder) do
         {:ok, preview} ->
           assign(socket, armed: Map.merge(preview, %{id: id, folder: folder}))

         {:error, _reason} ->
           fail(socket, id, "Escolha a pasta de destino: esta cópia não tem origem registrada.")
       end
     end)}
  end

  def handle_event("disarm", _params, socket), do: {:noreply, assign(socket, armed: nil)}

  def handle_event("unquarantine", %{"track" => id}, socket) do
    folder =
      case socket.assigns.armed do
        %{id: ^id, folder: folder} -> folder
        _not_armed -> nil
      end

    {:noreply,
     with_track(socket, id, fn track ->
       result =
         if folder,
           do: Rescue.restore_from_quarantine(track, folder),
           else: Rescue.restore_from_quarantine(track)

       socket |> assign(armed: nil) |> settle_restore(track, result) |> load()
     end)}
  end

  def handle_event("toggle_select", %{"track" => id}, socket) do
    selected = socket.assigns.selected

    selected =
      cond do
        not MapSet.member?(visible_ids(socket.assigns), id) -> selected
        MapSet.member?(selected, id) -> MapSet.delete(selected, id)
        true -> MapSet.put(selected, id)
      end

    {:noreply, assign(socket, selected: selected)}
  end

  def handle_event("select_visible", _params, socket) do
    ids = visible_ids(socket.assigns)
    {:noreply, update(socket, :selected, &MapSet.union(&1, ids))}
  end

  def handle_event("keep_visible", _params, socket) do
    ids = visible_ids(socket.assigns)
    {:noreply, update(socket, :selected, &MapSet.intersection(&1, ids))}
  end

  def handle_event("clear_selection", _params, socket),
    do: {:noreply, assign(socket, selected: MapSet.new())}

  def handle_event("restore_selected", params, socket) do
    selected = socket.assigns.selected

    if MapSet.size(selected) > 0 and MapSet.subset?(selected, visible_ids(socket.assigns)) do
      restore_selected(socket, params)
    else
      {:noreply, socket}
    end
  end

  def handle_event("undo", %{"track" => id} = params, socket) do
    operation = params["operation"]
    entry = Enum.find(socket.assigns.resolved, &(&1.track.id == id))

    {:noreply,
     with_track(socket, id, fn track ->
       result =
         case entry do
           %{undo: :adopt, track: %{adoption_id: ^operation} = receipt}
           when is_binary(operation) ->
             Rescue.undo_adoption(receipt)

           %{undo: :requarantine} ->
             Rescue.requarantine(track)

           _nothing_to_undo ->
             {:error, :nothing_to_undo}
         end

       case result do
         {:ok, _track} ->
           socket
           |> assign(resolved: List.delete(socket.assigns.resolved, entry))
           |> put_flash(:info, "Desfeito: o arquivo voltou para onde estava.")
           |> load()

         {:error, _reason} ->
           socket
           |> put_flash(
             :error,
             "Não consegui desfazer: o arquivo ou o destino mudou desde a ação. Nada foi movido."
           )
           |> load()
       end
     end)}
  end

  defp comparing?(%{id: id, ref: ref}, id, ref), do: true
  defp comparing?(_, _, _), do: false

  defp swap(socket, panel, ghost) do
    case Rescue.adopt_compared(ghost, panel.copy) do
      {:ok, adopted} ->
        text = "A cópia assumiu o lugar. Os sets, a curadoria e as marcas manuais foram mantidos."

        socket
        |> assign(comparison: nil)
        |> resolve(adopted, :damaged, :adopt, text)
        |> load()

      {:error, reason} ->
        socket = if reason == :copy_changed, do: assign(socket, comparison: nil), else: socket
        socket |> fail(ghost.id, adopt_error(reason)) |> load()
    end
  end

  defp restore_selected(socket, params) do
    folder = if params["folder"] in socket.assigns.folders, do: params["folder"]
    ids = MapSet.to_list(socket.assigns.selected)
    before = Map.new(socket.assigns.quarantined, &{&1.track.id, &1.track})
    %{restored: restored, failed: failed} = Rescue.restore_many(ids, folder)

    socket =
      Enum.reduce(failed, socket, fn {id, reason}, acc ->
        fail(acc, id, quarantine_error(reason))
      end)

    socket =
      Enum.reduce(restored, socket, fn track, acc ->
        undo = if Map.has_key?(before, track.id), do: :requarantine, else: :adopt
        resolve(acc, track, :quarantine, undo, restored_text(undo))
      end)

    message =
      if failed == [],
        do: "#{length(restored)} faixa(s) de volta à biblioteca.",
        else:
          "#{length(restored)} restaurada(s); #{length(failed)} ficaram na quarentena — o motivo está em cada linha."

    {:noreply,
     socket
     |> assign(selected: MapSet.new(), armed: nil)
     |> put_flash(if(failed == [], do: :info, else: :error), message)
     |> load()}
  end

  defp settle_restore(socket, track, {:ok, restored}) do
    undo = if restored.id == track.id, do: :requarantine, else: :adopt

    socket
    |> put_flash(:info, "De volta da quarentena: #{restored.rel_path}")
    |> resolve(restored, :quarantine, undo, restored_text(undo))
  end

  defp settle_restore(socket, track, {:error, reason}),
    do: fail(socket, track.id, quarantine_error(reason))

  defp restored_text(:adopt),
    do: "Consertou a faixa que estava sem arquivo; nota, marcadores e sets mantidos."

  defp restored_text(:requarantine), do: "De volta à biblioteca."

  # A finished action stays on the page as a row with its result and its undo.
  defp resolve(socket, track, section, undo, text) do
    entry = %{track: track, section: section, undo: undo, text: text}
    kept = Enum.reject(socket.assigns.resolved, &(&1.track.id == track.id))
    assign(socket, resolved: [entry | kept], failed: Map.delete(socket.assigns.failed, track.id))
  end

  # A failure stays on its row with the reason; the toast alone scrolls away.
  defp fail(socket, track_id, message) do
    socket
    |> assign(failed: Map.put(socket.assigns.failed, track_id, message))
    |> put_flash(:error, message)
  end

  defp patch_damaged(socket, query) do
    path = TrackNavigation.rescue_path(socket.assigns.query, socket.assigns.availability, query)
    push_patch(socket, to: path, replace: true)
  end

  defp restore_error(:no_backup), do: "Sem backup no disco para esta faixa."
  defp restore_error(:backup_corrupt), do: "O backup também está danificado. Nada foi trocado."
  defp restore_error(_reason), do: "A restauração falhou — o arquivo de backup está íntegro?"

  defp adopt_error(:sounding), do: "Tem música no ar. A troca libera quando ela parar."

  defp adopt_error(:copy_corrupt),
    do: "Esta cópia também não decodifica até o fim. Nada foi trocado."

  defp adopt_error(:copy_changed),
    do: "Nada foi trocado: esta cópia mudou no disco. Confira e escolha de novo."

  defp adopt_error(:source_missing), do: adopt_error(:no_candidate)

  defp adopt_error(:unverified_copy),
    do: "Não foi possível verificar esta cópia. Confira o arquivo."

  defp adopt_error(:in_set),
    do: "A cópia já está em um set ou grupo. A troca perderia esse vínculo."

  defp adopt_error(:format_mismatch),
    do: "A cópia usa outro formato. A troca só aceita o mesmo formato."

  defp adopt_error(:late_mark),
    do: "Uma das marcas manuais fica no fim da cópia ou depois dele. Escolha outra gravação."

  defp adopt_error(:unsafe_folder),
    do: "Confira as pastas da biblioteca. A troca não segue atalhos para outras pastas."

  defp adopt_error(:transfer_incomplete),
    do: "Não foi possível concluir a troca. Confira os dois caminhos antes de tentar de novo."

  defp adopt_error(:different_take), do: "Outra versão. As marcas não servem nela."

  defp adopt_error(:no_candidate),
    do: "Esta cópia não está mais no disco. A lista foi atualizada."

  defp adopt_error(:path_occupied),
    do:
      "Já existe um arquivo no caminho da faixa. Verifique a biblioteca para atualizar o diagnóstico."

  defp adopt_error(_reason),
    do: "Não consegui mover a cópia para o lugar da faixa. Nada foi alterado."

  defp quarantine_error(:no_quarantine_origin),
    do: "Sem origem registrada: escolha a pasta de destino."

  defp quarantine_error(reason) when reason in [:copy_changed, :copy_corrupt, :different_take],
    do: adopt_error(reason)

  defp quarantine_error(:unknown_folder), do: "Pasta de destino desconhecida."
  defp quarantine_error(:no_candidate), do: "O arquivo não está mais na quarentena."

  defp quarantine_error(_reason),
    do:
      "Não consegui restaurar. Confira se o arquivo ainda está na quarentena e se a pasta de origem está acessível."

  defp ref_label(_ref, "quarantine"), do: "a que estava na quarentena"
  defp ref_label(ref, "folder"), do: Path.basename(ref)

  defp count(progress, status), do: Map.get(progress, status, 0)

  # Nothing found is only good news about the files that were checked.
  attr :progress, :map, required: true

  defp clean_verdict(assigns) do
    {tone, text} =
      cond do
        count(assigns.progress, :unchecked) > 0 -> {"text-ink", "Nenhum defeito até agora"}
        count(assigns.progress, :ok) > 0 -> {"text-green", "Biblioteca íntegra"}
        true -> {"text-ink", "Biblioteca vazia"}
      end

    assigns = assign(assigns, tone: tone, text: text)

    ~H"""
    <span class={["font-semibold", @tone]}>{@text}</span>
    """
  end

  defp title(track), do: track.tag_title || track.filename

  defp restorable_count(damaged), do: Enum.count(damaged, &is_binary(&1.backup_rel))

  defp quarantine_status(%{file?: false}), do: "missing"
  defp quarantine_status(%{restore_rel: nil}), do: "unknown"
  defp quarantine_status(_), do: "ready"

  defp in_tab?(_copy, "all"), do: true
  defp in_tab?(copy, "decide"), do: copy.verdict in [:fixes, :only]
  defp in_tab?(copy, tab) when tab in ["ready", "missing"], do: quarantine_status(copy) == tab
  defp in_tab?(copy, tab), do: Atom.to_string(copy.verdict) == tab

  defp visible_ids(assigns) do
    assigns.quarantined
    |> quarantine_results(assigns.query, assigns.availability)
    |> restorable_ids()
  end

  defp restorable_ids(copies) do
    for %{file?: true, track: track} <- copies, into: MapSet.new(), do: track.id
  end

  defp quarantine_results(quarantined, query, tab) do
    query = Normalize.normalize(query)

    Enum.filter(quarantined, fn q ->
      in_tab?(q, tab) and matches_track?(q.track, q.restore_rel, query)
    end)
  end

  defp matches_track?(_track, _path, ""), do: true

  defp matches_track?(track, path, query) do
    [title(track), track.tag_artist, track.rel_path, path]
    |> Enum.join(" ")
    |> Normalize.normalize()
    |> String.contains?(query)
  end

  defp clock(ms) when is_integer(ms) and ms > 0,
    do:
      "#{div(ms, 60_000)}:#{ms |> rem(60_000) |> div(1000) |> Integer.to_string() |> String.pad_leading(2, "0")}"

  defp clock(_ms), do: nil

  defp kbytes(bytes) when is_integer(bytes) and bytes > 0, do: "#{div(bytes + 512, 1024)} kB"
  defp kbytes(_bytes), do: nil

  # Mono-Data: what was measured, and only what was measured.
  defp facts(track) do
    [
      clock(track.duration_ms),
      track.bitrate_kbps && "#{track.bitrate_kbps} kbps",
      kbytes(track.file_size_bytes)
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "sem medidas"
      parts -> Enum.join(parts, " · ")
    end
  end

  defp checked_at(nil), do: nil
  defp checked_at(%DateTime{} = at), do: local_time(at)

  # How a quarantined copy differs from the library track of the same recording.
  defp difference(%{duration_ms: a}, %{duration_ms: b})
       when is_integer(a) and is_integer(b) and abs(a - b) > 2000,
       do: "Duração difere #{clock(abs(a - b))} — pode ser outra gravação."

  defp difference(%{bitrate_kbps: a}, %{bitrate_kbps: b})
       when is_integer(a) and is_integer(b) and a > b,
       do: "A cópia da quarentena tem taxa maior."

  defp difference(_copy, _twin), do: nil

  defp size_note(%{file_size_bytes: expected}, %{size: size}) when is_integer(expected) do
    if size == expected,
      do: {"text-green", "mesmo tamanho do esperado"},
      else: {"text-amber", "tamanho difere do esperado"}
  end

  defp size_note(_track, _candidate), do: {"text-ink-muted", "sem tamanho esperado para comparar"}

  defp candidate_label(%{source: :library}), do: "Na biblioteca"
  defp candidate_label(%{source: :quarantine}), do: "Quarentena"
  defp candidate_label(%{rel: "_Quarantine/" <> _}), do: "Solto na quarentena"
  defp candidate_label(_folder), do: "Mesma pasta"

  defp candidate_audio(_ghost, %{source: source, track: copy})
       when source in [:quarantine, :library], do: ~p"/audio/#{copy.id}"

  defp candidate_audio(ghost, %{rel: rel}), do: ~p"/audio/#{ghost.id}/candidate?#{%{rel: rel}}"

  defp candidate_ref(%{source: source, track: copy}) when source in [:quarantine, :library],
    do: copy.id

  defp candidate_ref(%{rel: rel}), do: rel

  defp quiet_button,
    do:
      "booth-feedback booth-press inline-flex min-h-8 items-center gap-1.5 rounded-md border border-white/10 bg-input px-2.5 py-1 text-body-sm font-semibold text-ink-secondary hover:text-ink"

  defp tint_button,
    do:
      "booth-feedback booth-press inline-flex min-h-8 items-center rounded-md border border-primary/35 bg-primary/10 px-3 py-1.5 text-body-sm font-semibold text-primary-soft hover:bg-primary/15"

  attr :label, :string, required: true
  attr :color, :string, required: true

  defp chip(assigns) do
    ~H"""
    <span
      class="bg-token-chip inline-flex items-center whitespace-nowrap rounded-xs px-1.5 py-0.5 text-caption font-bold uppercase tracking-wide"
      style={"--c:var(--color-#{@color})"}
    >{@label}</span>
    """
  end

  attr :src, :string, required: true
  attr :name, :string, required: true
  attr :quiet, :boolean, required: true

  # Never plays by itself: the player only exists once the DJ opens it, and it
  # loads nothing before the play button.
  defp listen(assigns) do
    ~H"""
    <button
      :if={@quiet}
      type="button"
      disabled
      title="Um set está tocando: a prévia fica desligada para não disputar a saída de áudio."
      class={[quiet_button(), "opacity-40"]}
    >
      <.icon name="hero-play-mini" class="size-3.5" /> Ouvir
    </button>
    <details :if={!@quiet} class="group/listen relative">
      <summary aria-label={"Ouvir #{@name}"} class={[quiet_button(), "cursor-pointer list-none"]}>
        <.icon name="hero-play-mini" class="size-3.5" /> Ouvir
      </summary>
      <audio controls preload="none" src={@src} class="mt-1.5 h-8 w-64 max-w-full"></audio>
    </details>
    """
  end

  attr :entry, :map, required: true
  attr :track_path, :string, required: true

  defp resolved_row(assigns) do
    assigns = assign(assigns, damaged?: assigns.entry.track.integrity_status == :corrupt)

    ~H"""
    <li
      id={"resolvida-#{@entry.track.id}"}
      class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 px-3 py-2.5"
    >
      <div class="min-w-0">
        <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
          <span class="break-words text-body-lg font-semibold text-ink">{title(@entry.track)}</span>
          <span :if={@entry.track.tag_artist not in [nil, ""]} class="text-body text-ink-secondary">
            {@entry.track.tag_artist}
          </span>
          <.chip :if={@damaged?} label="Ainda danificada" color="amber" />
          <.chip
            :if={!@damaged?}
            label={if @entry.undo == :adopt, do: "Consertada", else: "Restaurada"}
            color="green"
          />
        </div>
        <p class="break-words font-mono text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
          {@entry.track.rel_path}
        </p>
        <p class="text-body-sm text-ink-muted">
          {@entry.text}
          <span :if={@entry.track.integrity_status == :ok}>Íntegra.</span>
          <span :if={@damaged?}>Esta cópia também não decodifica até o fim.</span>
        </p>
      </div>
      <div class="flex flex-wrap items-center gap-2">
        <.link navigate={@track_path} class={quiet_button()}>Abrir faixa</.link>
        <button
          :if={@entry.undo}
          type="button"
          phx-click="undo"
          phx-value-track={@entry.track.id}
          phx-value-operation={@entry.track.adoption_id}
          aria-label={"Desfazer: #{title(@entry.track)}"}
          class={quiet_button()}
        >
          Desfazer
        </button>
      </div>
    </li>
    """
  end

  attr :section, :atom, required: true
  attr :resolved, :list, required: true
  attr :query, :string, required: true
  attr :availability, :string, required: true
  attr :damaged_query, :string, required: true

  defp resolved_list(assigns) do
    assigns =
      assign(assigns, entries: Enum.filter(assigns.resolved, &(&1.section == assigns.section)))

    ~H"""
    <ul
      :if={@entries != []}
      aria-label="Resolvidas nesta visita"
      class="mt-3 divide-y divide-white/6 rounded-xl border border-green/30 bg-surface"
    >
      <.resolved_row
        :for={entry <- @entries}
        entry={entry}
        track_path={
          TrackNavigation.from_rescue(entry.track.id, @query, @availability, @damaged_query)
        }
      />
    </ul>
    """
  end

  attr :copy, :map, required: true
  attr :query, :string, required: true
  attr :availability, :string, required: true
  attr :damaged_query, :string, required: true
  attr :selected, :boolean, required: true
  attr :armed, :map, default: nil
  attr :failure, :string, default: nil
  attr :folders, :list, required: true
  attr :quiet, :boolean, required: true

  defp quarantine_copy(assigns) do
    %{track: track} = assigns.copy

    assigns =
      assign(assigns,
        track: track,
        twin: assigns.copy.twin,
        fixes: assigns.copy.fixes,
        verdict: assigns.copy.verdict,
        destination: assigns.copy.restore_rel,
        file?: assigns.copy.file?,
        outside?: not String.starts_with?(track.rel_path, "_Quarantine/")
      )

    ~H"""
    <li
      id={"arquivo-#{@track.id}"}
      data-verdict={@verdict}
      class="grid min-w-0 gap-x-4 gap-y-2 px-3 py-2.5 md:grid-cols-[auto_minmax(0,1fr)_minmax(0,1fr)_auto] md:items-start"
    >
      <input
        :if={@file?}
        type="checkbox"
        checked={@selected}
        phx-click="toggle_select"
        phx-value-track={@track.id}
        aria-label={"Selecionar #{title(@track)}"}
        class="mt-1 size-4 rounded-xs border-white/20 bg-input accent-primary"
      />
      <span :if={!@file?} class="hidden size-4 md:block" aria-hidden="true"></span>

      <div class="min-w-0">
        <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
          <.link
            navigate={TrackNavigation.from_rescue(@track.id, @query, @availability, @damaged_query)}
            class="break-words text-body-lg font-semibold text-ink hover:text-primary-soft hover:underline"
          >{title(@track)}</.link>
          <span
            :if={@track.tag_artist not in [nil, ""]}
            class="break-words text-body text-ink-secondary"
          >
            {@track.tag_artist}
          </span>
          <.chip :if={@verdict == :only} label="Única cópia" color="amber" />
          <.chip :if={@verdict == :fixes} label="Conserta ausente" color="coral" />
          <.chip :if={@outside?} label="Fora da pasta de quarentena" color="amber" />
        </div>
        <p class={[
          "break-words font-mono text-body-sm [overflow-wrap:anywhere]",
          if(@outside?, do: "text-amber", else: "text-ink-secondary")
        ]}>
          {@track.rel_path}
        </p>
        <p class="font-mono text-caption tabular-nums text-ink-muted">{facts(@track)}</p>
        <p :if={!@file?} class="text-body-sm font-medium text-amber">Arquivo ausente na quarentena</p>
      </div>

      <div class="min-w-0 text-body-sm">
        <%= cond do %>
          <% @fixes -> %>
            <p class="font-medium text-coral">A faixa da biblioteca está sem arquivo.</p>
            <.link
              navigate={TrackNavigation.from_rescue(@fixes.id, @query, @availability, @damaged_query)}
              class="break-words font-mono text-ink-secondary hover:text-ink hover:underline [overflow-wrap:anywhere]"
            >{@fixes.rel_path}</.link>
          <% @twin -> %>
            <.link
              navigate={TrackNavigation.from_rescue(@twin.id, @query, @availability, @damaged_query)}
              aria-label={"Abrir a faixa que toca na biblioteca: #{@twin.rel_path}"}
              class="break-words font-mono text-ink-secondary hover:text-ink hover:underline [overflow-wrap:anywhere]"
            >{@twin.rel_path}</.link>
            <p class="font-mono text-caption tabular-nums text-ink-muted">{facts(@twin)}</p>
            <p :if={note = difference(@track, @twin)} class="text-amber">{note}</p>
          <% @destination -> %>
            <p class="font-medium text-amber">Nenhuma outra faixa com este título toca hoje.</p>
            <p class="text-ink-muted">Volta para</p>
            <p class="break-words font-mono text-ink-secondary [overflow-wrap:anywhere]">
              {@destination}
            </p>
          <% true -> %>
            <p class="text-ink-secondary">Origem não registrada.</p>
        <% end %>
      </div>

      <div :if={@file?} class="flex flex-wrap items-start gap-2 md:justify-end">
        <.listen src={~p"/audio/#{@track.id}"} name={title(@track)} quiet={@quiet} />
        <button
          :if={@destination}
          type="button"
          phx-click="arm"
          phx-value-track={@track.id}
          aria-expanded={to_string(@armed != nil)}
          aria-label={"Conferir a restauração de #{title(@track)}"}
          class={tint_button()}
        >
          {cond do
            @fixes -> "Usar para consertar"
            @twin -> "Restaurar…"
            true -> "Restaurar à origem"
          end}
        </button>
        <form
          :if={!@destination}
          id={"restore-to-#{@track.id}"}
          phx-submit="arm"
          class="flex flex-wrap items-center gap-2"
        >
          <input type="hidden" name="track" value={@track.id} />
          <label for={"folder-#{@track.id}"} class="sr-only">
            Pasta de destino para {title(@track)}
          </label>
          <select
            id={"folder-#{@track.id}"}
            name="folder"
            class="h-8 rounded-md border border-white/10 bg-input px-2 font-mono text-body-sm"
          >
            <option :for={folder <- @folders} value={folder} selected={folder == "_Inbox"}>
              {folder}
            </option>
          </select>
          <button type="submit" class={tint_button()}>Restaurar para…</button>
        </form>
      </div>

      <p :if={@failure} role="alert" class="text-body-sm font-medium text-coral md:col-span-full">
        {@failure}
      </p>

      <div
        :if={@armed}
        id={"armed-#{@track.id}"}
        phx-window-keydown="disarm"
        phx-key="Escape"
        class="rounded-md border border-primary/35 bg-primary/10 px-3 py-2.5 md:col-span-full"
      >
        <p class="text-caption font-semibold uppercase tracking-wide text-ink-muted">
          O que vai acontecer
        </p>
        <dl class="mt-1.5 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 text-body-sm">
          <dt class="text-ink-muted">De</dt>
          <dd class="break-words font-mono text-ink-secondary [overflow-wrap:anywhere]">
            {@armed.from}
          </dd>
          <dt class="text-ink-muted">Para</dt>
          <dd class="break-words font-mono text-ink [overflow-wrap:anywhere]">{@armed.final}</dd>
          <dt class="text-ink-muted">Efeito</dt>
          <dd>
            <%= cond do %>
              <% @armed.fixes -> %>
                Conserta “{title(@armed.fixes)}”, que está sem arquivo. Nota, marcadores e sets
                da faixa ficam como estão; esta linha da quarentena sai da lista.
              <% @armed.final != @armed.to -> %>
                <span class="text-amber">
                  O caminho {@armed.to} está ocupado<span :if={@armed.occupied_by}> por “{title(@armed.occupied_by)}”</span>; a restaurada entra com outro nome, como segunda faixa.
                </span>
              <% true -> %>
                Volta a aparecer na biblioteca neste caminho.
            <% end %>
          </dd>
        </dl>
        <div class="mt-2.5 flex flex-wrap items-center gap-2">
          <button
            type="button"
            phx-click="unquarantine"
            phx-value-track={@track.id}
            phx-mounted={JS.focus()}
            class="booth-feedback booth-press inline-flex min-h-8 items-center rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white"
          >
            Confirmar restauração
          </button>
          <button type="button" phx-click="disarm" class={quiet_button()}>
            Cancelar <kbd class="font-mono text-caption text-ink-muted">Esc</kbd>
          </button>
          <span class="text-body-sm text-ink-muted">Dá para desfazer logo depois.</span>
        </div>
      </div>
    </li>
    """
  end

  defp verdict({:same, percent}),
    do: "Parece a mesma gravação · #{percent}% das batidas no mesmo lugar"

  defp verdict({:length, delta}) do
    direction = if delta > 0, do: "mais longa", else: "mais curta"
    "Outra versão · #{round(abs(delta) / 1_000)} s #{direction}"
  end

  defp verdict(:other_take), do: "Outra gravação. As batidas não coincidem."
  defp verdict(:unread), do: "Faltam as medidas do arquivo ausente para conferir as marcas."
  defp verdict(:reading), do: "Lendo as batidas para conferir as marcas"

  defp swap_note(%{blocked: nil}),
    do: "A cópia muda de pasta. Desfazer devolve o arquivo à origem."

  defp swap_note(%{take: take}) when take in [:unread, :reading],
    do: "Sem as duas leituras, a troca fica bloqueada."

  defp swap_note(%{blocked: reason}), do: adopt_error(reason)

  defp hand_marks(track, duration) do
    marks =
      for %{"ms" => ms} = mark <- track.cue_points,
          is_integer(ms) and ms >= 0 and ms <= duration,
          not Marker.auto?(mark) or Marker.vocal_label(mark) != nil,
          do: mark

    sorted = Enum.sort_by(marks, & &1["ms"])

    Enum.zip(sorted, Enum.map(Enum.drop(sorted, 1), & &1["ms"]) ++ [duration])
    |> Enum.map(fn {point, next} ->
      ms = point["ms"]
      label = Marker.vocal_label(point) || point["label"] || mark_name(Marker.type(point))

      %{
        label: label,
        clock: format_ms(ms),
        style:
          "--mark:#{Marker.color(point)};left:#{100 * ms / duration}%;width:#{100 * (next - ms) / duration}%"
      }
    end)
  end

  defp mark_name("intro"), do: "Entrada"
  defp mark_name("outro"), do: "Saída"
  defp mark_name("vocal"), do: "Voz"
  defp mark_name(_), do: "Marca"

  attr :track, :map, required: true
  attr :candidate, :map, required: true
  attr :comparison, :map, required: true
  attr :quiet, :boolean, required: true

  defp swap_panel(assigns) do
    track = assigns.track
    copy = assigns.candidate.track
    duration = max(max(track.duration_ms || 0, copy.duration_ms || 0), 1)
    marks = hand_marks(track, duration)
    {gold?, _} = Library.gold(track)

    assigns =
      assign(assigns,
        copy: copy,
        duration: duration,
        marks: marks,
        compatible: is_nil(assigns.candidate.blocked),
        gold: gold?,
        manual: Enum.reject([track.bpm_manual, track.camelot_manual], &is_nil/1)
      )

    ~H"""
    <section
      id={"swap-#{@track.id}-#{@copy.id}"}
      data-swap-panel
      data-track={@track.id}
      data-ref={@copy.id}
      data-duration={@duration}
      data-quiet={to_string(@quiet)}
      data-compatible={to_string(@compatible)}
      aria-label={"Comparar #{title(@track)} com #{@candidate.rel}"}
      class="rescue-swap booth-context"
      phx-hook=".SwapWave"
    >
      <div class="swap-ruler">
        <div class="swap-time">
          <strong class="text-coral-soft">Hoje</strong>
          <span>{clock(@track.duration_ms) || "—"}</span>
        </div>
        <div class="swap-missing">
          <span>O arquivo não está mais no disco</span>
          <div class="swap-marks">
            <span :for={mark <- @marks} style={mark.style} title={"#{mark.label} · #{mark.clock}"}>
              <span>{mark.label} <b class="font-mono font-normal text-ink-muted">{mark.clock}</b></span>
            </span>
          </div>
        </div>
        <div role="status" class="swap-verdict">
          <span>{verdict(@candidate.take)}</span>
        </div>
        <div class="swap-time">
          <strong class="text-green">Depois</strong>
          <span>{clock(@copy.duration_ms) || "—"}</span>
        </div>
        <button
          type="button"
          class="swap-file"
          disabled={@quiet}
          aria-label="Ouvir a cópia a partir deste ponto"
          aria-describedby="swap-keys"
          data-swap-wave
        >
          <canvas
            :if={(@copy.duration_ms || 0) > 0}
            id={"swap-wave-#{@track.id}-#{@copy.id}"}
            phx-update="ignore"
            data-url={~p"/audio/#{@copy.id}/waveform"}
            data-to={@duration / @copy.duration_ms}
            aria-hidden="true"
          />
          <span :if={(@copy.duration_ms || 0) <= 0}>Sem duração medida</span>
          <span data-swap-needle hidden></span>
        </button>
      </div>

      <dl class="swap-facts">
        <div>
          <dt>Sets</dt>
          <dd>
            <span :if={@comparison.seats == []}>Fora dos sets</span>
            <span :for={{name, position} <- @comparison.seats} class="block">
              {name}, <span class="font-mono">nº {position}</span>
            </span>
          </dd>
          <dd>{if @comparison.seats == [], do: "Sem mudança", else: "Mesmas posições"}</dd>
        </div>
        <div>
          <dt>Curadoria</dt>
          <dd>
            <span :if={@track.rating} class="font-mono">Nota {@track.rating}</span>
            <span :if={@gold} class="text-gold"><.icon name="hero-star-solid" class="size-3" />
            Dourada</span>
            <span :if={@track.personal_note}>“{@track.personal_note}”</span>
            <span :if={@track.tags != []}>{Enum.join(@track.tags, ", ")}</span>
            <span :if={!@gold and !@track.rating and !@track.personal_note and @track.tags == []}>Sem anotações</span>
          </dd>
          <dd>Sem mudança</dd>
        </div>
        <div>
          <dt>Marcas</dt>
          <dd>
            <span :if={@marks == []}>Sem marcas manuais</span>
            <span :for={mark <- @marks} class="block">
              <span class="font-mono">{mark.clock}</span> {mark.label}
            </span>
          </dd>
          <dd>{if @compatible, do: "Nos mesmos tempos", else: "Ficam no arquivo ausente"}</dd>
        </div>
        <div>
          <dt>BPM e tom</dt>
          <dd>
            <span :if={@manual == []}>Sem ajustes manuais</span>
            <span :if={@track.bpm_manual} class="font-mono">{format_decimal(@track.bpm_manual)} BPM</span>
            <span :if={@track.camelot_manual} class="font-mono">{@track.camelot_manual}</span>
          </dd>
          <dd>{if @manual == [], do: "Sem mudança", else: "Ajustes mantidos"}</dd>
        </div>
        <div :if={@compatible}>
          <dt>Medidas</dt>
          <dd>Volume, duração e batidas</dd>
          <dd>Medidos de novo</dd>
        </div>
      </dl>

      <audio :if={!@quiet} preload="none" src={candidate_audio(@track, @candidate)}></audio>
      <div class="swap-actions">
        <p role="status" data-swap-status>
          {if @quiet, do: adopt_error(:sounding), else: swap_note(@candidate)}
        </p>
        <p id="swap-keys" class="sr-only">
          Espaço ouve ou pausa. Setas esquerda e direita avançam ou voltam cinco segundos.
        </p>
        <button type="button" data-swap-listen disabled={@quiet} class={quiet_button()}>
          <.icon name="hero-play-mini" class="size-3.5" />
          <span data-swap-caption>Ouvir a cópia</span> <kbd>Espaço</kbd>
        </button>
        <button type="button" data-swap-close phx-click="close_comparison" class={quiet_button()}>
          Fechar <kbd>Esc</kbd>
        </button>
        <button
          :if={@compatible}
          type="button"
          data-swap-confirm
          disabled={@quiet}
          phx-click="adopt"
          phx-disable-with="Conferindo a cópia…"
          phx-value-source="library"
          phx-value-track={@track.id}
          phx-value-ref={@copy.id}
          class="booth-feedback booth-press min-h-8 rounded-md bg-primary-deep px-3 py-1.5 text-body font-semibold text-white"
        >
          Trocar pela cópia boa
        </button>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SwapWave">
        import {mountTrackWave} from "@/js/track_wave.js"
        export default {
          mounted() {
            this.find = key => this.el.querySelector("[data-swap-" + key + "]")
            this.close = this.find("close")
            this.el.addEventListener("keydown", e => {
              if (e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return
              if (e.key === "Escape") {
                e.preventDefault()
                this.close.click()
              } else if (e.key === " " && e.target !== this.close) {
                e.preventDefault()
                if (!e.repeat) this.listen()
              } else if (this.audio && ["ArrowLeft", "ArrowRight"].includes(e.key)) {
                e.preventDefault()
                this.seek(this.audio.currentTime + (e.key === "ArrowRight" ? 5 : -5))
              }
            })
            this.find("wave").addEventListener("click", e => {
              const rect = e.currentTarget.getBoundingClientRect()
              const offset = e.detail ? (e.clientX - rect.left) / rect.width : 0
              this.listen(offset * this.scale())
            })
            this.find("listen").addEventListener("click", () => this.listen())
            this.el.addEventListener("click", e => {
              if (e.target.closest("[data-swap-confirm]")) this.rect = this.canvas?.getBoundingClientRect()
              if (e.target.closest("[data-swap-confirm],[data-swap-close]")) this.stop()
            })
            this.updated()
            const listen = this.find("listen")
            const target = listen.disabled ? this.close : listen
            target.focus({preventScroll: true})
            this.el.scrollIntoView({block: "nearest"})
          },
          scale() { return Number(this.el.dataset.duration) / 1000 },
          seek(t) {
            if (!this.audio) return
            const limit = this.audio.duration || this.scale() / Number(this.canvas?.dataset.to || 1)
            this.audio.currentTime = Math.min(Math.max(0, limit - 0.05), Math.max(0, t))
          },
          listen(at) {
            const audio = this.audio
            if (!audio || this.el.dataset.quiet === "true") return
            if (!audio.paused && at == null) return this.stop()
            const request = ++this.request
            const {track, ref} = this.el.dataset
            this.pushEvent("preview_copy", {track, ref}, async ({allowed}) => {
              if (!allowed || audio !== this.audio || request !== this.request) return
              try {
                if (at != null) this.seek(at)
                await audio.play()
              } catch {
                if (audio === this.audio && request === this.request)
                  this.find("status").textContent = "Não consegui ouvir a cópia. Confira o arquivo."
              }
            })
          },
          stop() {
            this.request = (this.request || 0) + 1
            this.audio?.pause()
          },
          updated() {
            const canvas = this.el.querySelector("canvas")
            if (canvas !== this.canvas || this.to !== canvas?.dataset.to) {
              this.wave?.destroy()
              this.canvas = canvas
              this.to = canvas?.dataset.to
              if (canvas) {
                this.wave = mountTrackWave(canvas, {from: 0, to: Number(this.to)})
                this.wave.show(canvas.dataset.url)
              }
            }
            const audio = this.el.querySelector("audio")
            if (audio === this.audio) return
            this.stop()
            this.audio = audio
            const caption = this.find("caption")
            const needle = this.find("needle")
            const icon = this.find("listen").querySelector(".hero-play-mini, .hero-pause-mini")
            const paint = () => {
              if (this.audio !== audio) return
              const playing = audio && !audio.paused
              caption.textContent = playing ? "Pausar" : "Ouvir a cópia"
              icon?.classList.toggle("hero-play-mini", !playing)
              icon?.classList.toggle("hero-pause-mini", !!playing)
              needle.hidden = !audio || !(playing || audio.currentTime)
              if (audio) needle.style.left = Math.min(100, 100 * audio.currentTime / this.scale()) + "%"
            }
            for (const name of ["play", "pause", "timeupdate", "seeked"]) audio?.addEventListener(name, paint)
            paint()
          },
          disconnected() { this.stop() },
          destroyed() {
            this.stop()
            this.wave?.destroy()
            const {track, ref} = this.el.dataset
            const undo = document.querySelector("#resolvida-" + track + " [phx-click=undo]")
            if (!undo) {
              if (!document.querySelector("[data-swap-panel]"))
                document.getElementById("compare-" + track + "-" + ref)?.focus()
              return
            }
            undo.focus()
            if (!this.canvas || !this.rect || matchMedia("(prefers-reduced-motion: reduce)").matches) return
            const {left, top, width, height} = this.rect
            const canvas = this.canvas
            canvas.removeAttribute("id")
            canvas.className = "rescue-swap-lift"
            Object.assign(canvas.style, {left: left + "px", top: top + "px", width: width + "px", height: height + "px"})
            document.body.append(canvas)
            canvas.animate([
              {transform: "translateY(0)", opacity: 1},
              {transform: "translateY(-" + (height + 24) + "px)", opacity: 0}
            ], {duration: 240, easing: "ease-out"}).finished.finally(() => canvas.remove())
          }
        }
      </script>
    </section>
    """
  end

  attr :comparison, :map, default: nil
  attr :item, :map, required: true
  attr :query, :string, required: true
  attr :availability, :string, required: true
  attr :damaged_query, :string, required: true
  attr :failure, :string, default: nil
  attr :quiet, :boolean, required: true

  defp damaged_card(assigns) do
    assigns =
      assign(assigns,
        track: assigns.item.track,
        missing?: assigns.item.track.integrity_status == :missing_file
      )

    ~H"""
    <li id={"arquivo-#{@track.id}"} class="min-w-0 px-4 py-3">
      <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
        <div class="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1">
          <.link
            navigate={TrackNavigation.from_rescue(@track.id, @query, @availability, @damaged_query)}
            class="min-w-0 break-words text-body-lg font-semibold text-ink hover:text-primary hover:underline"
          >
            {title(@track)}
          </.link>
          <span
            :if={@track.tag_artist not in [nil, ""]}
            class="break-words text-body text-ink-secondary"
          >
            {@track.tag_artist}
          </span>
          <.health_chips problems={[if(@missing?, do: :missing_file, else: :corrupt)]} />
        </div>
        <span
          :if={at = checked_at(@track.integrity_checked_at)}
          class="font-mono text-caption tabular-nums text-ink-muted"
        >
          verificada {at}
        </span>
      </div>
      <p class="mt-1 break-words font-mono text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
        {@track.rel_path}
      </p>
      <p class="font-mono text-caption tabular-nums text-ink-muted">Esperado: {facts(@track)}</p>
      <details :if={@track.integrity_error not in [nil, ""]} class="mt-2 text-body text-ink-secondary">
        <summary class="cursor-pointer text-ink-muted">Diagnóstico</summary>
        <p class="booth-panel mt-1 whitespace-pre-wrap break-words [overflow-wrap:anywhere]">
          {@track.integrity_error}
        </p>
      </details>
      <p :if={@failure} role="alert" class="mt-2 text-body-sm font-medium text-coral">{@failure}</p>

      <ul
        aria-label={"Cópias encontradas de #{title(@track)}"}
        class="mt-2 divide-y divide-white/6 border-t border-white/8"
      >
        <li
          :if={@item.backup_rel}
          class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 px-3 py-2"
        >
          <div class="min-w-0">
            <.chip label="Backup de ganho" color="primary-soft" />
            <p class="mt-1 break-words font-mono text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
              {@item.backup_rel}
            </p>
            <p class="text-body-sm text-ink-muted">
              O arquivo de antes do ganho. Restaurar zera o ganho aplicado.
            </p>
          </div>
          <div class="flex flex-wrap items-start gap-2">
            <.listen
              src={~p"/audio/#{@track.id}/original"}
              name={"o backup de #{title(@track)}"}
              quiet={@quiet}
            />
            <button
              phx-click="restore"
              phx-value-track={@track.id}
              data-confirm={"Restaurar “#{title(@track)}” do backup pré-ganho no caminho #{@track.rel_path}?"}
              aria-label={"Restaurar do backup: #{title(@track)}"}
              class={tint_button()}
            >
              Restaurar do backup
            </button>
          </div>
        </li>
        <li
          :for={candidate <- @item.candidates}
          data-candidate={candidate.source}
          class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 py-2"
        >
          <div class="min-w-0">
            <.chip
              label={candidate_label(candidate)}
              color={if candidate.source == :library, do: "green", else: "primary-soft"}
            />
            <p class="mt-1 break-words font-mono text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
              {candidate.rel}
            </p>
            <p class="font-mono text-caption tabular-nums text-ink-muted">
              {if candidate.track,
                do: facts(%{candidate.track | file_size_bytes: candidate.size}),
                else: kbytes(candidate.size)}
              <%= if candidate.source == :library do %>
                <span :if={candidate.track.inserted_at}> · na biblioteca desde {local_time(
                  candidate.track.inserted_at
                )}</span>
              <% else %>
                <% {tone, note} = size_note(@track, candidate) %> · <span class={tone}>{note}</span>
              <% end %>
            </p>
          </div>
          <button
            :if={candidate.source == :library}
            type="button"
            id={"compare-#{@track.id}-#{candidate.track.id}"}
            data-swap-open
            phx-click="compare"
            phx-value-track={@track.id}
            phx-value-ref={candidate_ref(candidate)}
            aria-expanded={to_string(comparing?(@comparison, @track.id, candidate.track.id))}
            class={[tint_button(), "gap-2 max-sm:min-h-11"]}
          >
            {if candidate.blocked, do: "Comparar", else: "Comparar e trocar"}
            <kbd class="font-mono text-caption">Enter</kbd>
          </button>
          <.swap_panel
            :if={
              candidate.source == :library and comparing?(@comparison, @track.id, candidate.track.id)
            }
            track={@track}
            candidate={candidate}
            comparison={@comparison}
            quiet={@quiet}
          />
          <div :if={candidate.source != :library} class="flex flex-wrap items-start gap-2">
            <.listen src={candidate_audio(@track, candidate)} name={candidate.rel} quiet={@quiet} />
            <button
              phx-click="adopt"
              phx-value-track={@track.id}
              phx-value-source={candidate.source}
              phx-value-ref={candidate_ref(candidate)}
              aria-label={"Usar esta cópia para #{title(@track)}: #{candidate.rel}"}
              class={tint_button()}
            >
              Usar esta cópia
            </button>
          </div>
        </li>
        <li
          :if={is_nil(@item.backup_rel) and @item.candidates == []}
          class="px-3 py-2 text-body-sm text-ink-secondary"
        >
          <%= if @missing? do %>
            Nenhuma cópia encontrada no disco, na quarentena ou na biblioteca.
          <% else %>
            Sem backup de ganho para este arquivo.
          <% end %>
          <.link
            navigate={~p"/importados?faixa=#{@item.track.id}"}
            class="booth-feedback ml-1 inline-flex items-center gap-1 font-semibold text-primary-soft hover:underline"
          >
            Buscar outra versão <.icon name="hero-arrow-right-mini" class="size-4" />
          </.link>
        </li>
      </ul>
      <p
        :if={Enum.any?(@item.candidates, &(&1.source != :library))}
        class="mt-1.5 text-body-sm text-ink-muted"
      >
        “Usar esta cópia” move o arquivo para o caminho da faixa e verifica a integridade. Nota, marcadores e sets ficam; as outras cópias não são tocadas.
      </p>
    </li>
    """
  end

  @impl true
  def render(assigns) do
    damaged_term = Normalize.normalize(assigns.damaged_query)
    copies = quarantine_results(assigns.quarantined, assigns.query, assigns.availability)
    visible = MapSet.intersection(assigns.selected, restorable_ids(copies))

    assigns =
      assign(assigns,
        tabs:
          for(
            {value, label} <- @tabs,
            do: {value, label, Enum.count(assigns.quarantined, &in_tab?(&1, value))}
          ),
        restorable_count: restorable_count(assigns.damaged),
        visible_damaged:
          Enum.filter(assigns.damaged, &matches_track?(&1.track, &1.backup_rel, damaged_term)),
        visible_quarantined: copies,
        visible_count: MapSet.size(visible),
        hidden_count: MapSet.size(assigns.selected) - MapSet.size(visible),
        needs_folder?:
          Enum.any?(
            assigns.quarantined,
            &(is_nil(&1.restore_rel) and MapSet.member?(assigns.selected, &1.track.id))
          )
      )

    ~H"""
    <.app_shell flash={@flash} active={:resgate} socket={@socket} blocked={@blocked} viewport>
      <div
        id="rescue-workspace"
        class="mx-auto w-full max-w-5xl px-3 py-5 sm:px-6 desk:min-h-0 desk:max-w-[1600px] desk:flex-1 desk:overflow-y-auto desk:px-4 desk:py-3"
      >
        <header class="border-b border-white/8 pb-2">
          <h1 class="text-title font-semibold tracking-tight">Recuperação de arquivos</h1>
        </header>

        <section
          id="veredito"
          aria-label="Estado da biblioteca"
          class="mt-3 rounded-xl border border-white/8 bg-surface px-4 py-2.5"
        >
          <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
            <p :if={@check} role="status" class="text-body text-ink-secondary">
              <span class="font-semibold text-ink">
                Verificando
                <span class="font-mono tabular-nums">{@check.done} de {@check.total}</span>
              </span>
              <span class="ms-2 text-ink-muted">
                <span class="font-mono tabular-nums">{length(@damaged)}</span> não toca(m) até agora
              </span>
            </p>
            <p
              :if={!@check}
              class="flex flex-wrap items-baseline gap-x-4 gap-y-1 text-body text-ink-secondary"
            >
              <span :if={@damaged != []} class="font-semibold text-ink">
                <span class="font-mono text-heading tabular-nums text-coral">{length(@damaged)}</span>
                {if length(@damaged) == 1, do: "faixa não toca", else: "faixas não tocam"}
              </span>
              <.clean_verdict :if={@damaged == []} progress={@progress} />
              <span>
                <span class="font-mono tabular-nums">{length(@quarantined)}</span>
                na quarentena<span :if={
                  (decide = Enum.count(@quarantined, &in_tab?(&1, "decide"))) > 0
                }>, <span class="font-mono tabular-nums text-amber">{decide}</span>
                {if decide == 1, do: "pede decisão", else: "pedem decisão"}</span>
              </span>
              <span class="text-ink-muted">
                <span class="font-mono tabular-nums">{count(@progress, :ok)}</span>
                {if count(@progress, :ok) == 1, do: "íntegra", else: "íntegras"}<span :if={
                  count(@progress, :unchecked) > 0
                }> · <span class="font-mono tabular-nums">{count(
                  @progress,
                  :unchecked
                )}</span> sem verificação</span><span :if={at = checked_at(@last_checked_at)}> · verificada em <span class="font-mono tabular-nums">{at}</span></span>
              </span>
            </p>
            <button
              phx-click="check_all"
              disabled={@check != nil}
              class={[quiet_button(), "disabled:opacity-40"]}
            >
              <.icon name="hero-magnifying-glass" class="size-4" />
              {if @check, do: "Verificando…", else: "Verificar biblioteca"}
            </button>
          </div>
          <progress
            :if={@check}
            max={@check.total}
            value={@check.done}
            aria-label="Faixas verificadas"
            class="mt-2 block h-1 w-full overflow-hidden rounded-full border-0 bg-pill text-primary accent-primary [&::-moz-progress-bar]:bg-primary [&::-webkit-progress-bar]:bg-pill [&::-webkit-progress-value]:bg-primary"
          />
        </section>

        <p :if={@note} role="status" class="mt-3 text-body text-ink-secondary">{@note}</p>

        <section id="arquivos-danificados" phx-hook=".SwapKeys" tabindex="-1" class="mt-6 min-w-0">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div>
              <h2 class="text-heading font-semibold">
                Não tocam
                <span class={[
                  "font-mono tabular-nums",
                  if(@damaged == [], do: "text-ink-muted", else: "text-coral")
                ]}>{length(@damaged)}</span>
              </h2>
              <p :if={@damaged != []} class="mt-0.5 text-body-sm text-ink-muted">
                Arquivo ausente ou que não decodifica. Cada faixa lista as cópias que o Beatgrid encontrou.
              </p>
            </div>
            <button
              :if={@restorable_count > 0 && @damaged_query == ""}
              phx-click="restore_all"
              data-confirm={"Restaurar #{@restorable_count} faixa(s) a partir do backup pré-ganho? Depois confira o áudio antes de reaplicar o ganho em Manutenção."}
              class={tint_button()}
            >
              Restaurar todas com backup ({@restorable_count})
            </button>
          </div>

          <form
            :if={length(@damaged) > 1 or @damaged_query != ""}
            id="damaged-search"
            phx-change="filter_damaged"
            phx-submit="filter_damaged"
            role="search"
            aria-label="Localizar arquivo com problema"
            class="mt-3"
          >
            <label for="damaged-query" class="text-body-sm font-semibold text-ink-secondary">
              Buscar nas faixas que não tocam
            </label>
            <div class="mt-1 flex items-center gap-2 rounded-md border border-white/10 bg-input px-2.5 focus-within:border-primary">
              <.icon name="hero-magnifying-glass" class="size-4 shrink-0 text-ink-muted" />
              <input
                id="damaged-query"
                type="search"
                name="damaged"
                value={@damaged_query}
                phx-debounce="200"
                placeholder="Título, artista ou caminho"
                class="h-9 min-w-0 flex-1 bg-transparent text-body text-ink"
              />
              <button
                :if={@damaged_query != ""}
                id="clear-damaged-search"
                type="button"
                phx-click={JS.focus(to: "#damaged-query") |> JS.push("clear_damaged")}
                class="rounded-sm px-1.5 py-1 text-body-sm font-semibold text-primary-soft"
              >Limpar</button>
            </div>
          </form>
          <p
            :if={@damaged_query != ""}
            id="damaged-result"
            role="status"
            class="mt-1.5 text-body-sm text-ink-muted"
          >
            <%= if @visible_damaged == [] do %>
              Nenhum arquivo corresponde à busca.
            <% else %>
              <span class="font-mono tabular-nums text-ink-secondary">{length(@visible_damaged)}</span>
              de {length(@damaged)} arquivos
            <% end %>
          </p>

          <p :if={@damaged == [] and @damaged_query == ""} class="mt-2 text-body text-ink-muted">
            Nenhum arquivo ausente ou corrompido identificado. Verifique a biblioteca para atualizar o diagnóstico.
          </p>

          <.resolved_list
            section={:damaged}
            resolved={@resolved}
            query={@query}
            availability={@availability}
            damaged_query={@damaged_query}
          />

          <ul
            :if={@visible_damaged != []}
            aria-label="Faixas que não tocam"
            class="mt-3 divide-y divide-white/6 rounded-xl border border-white/8 bg-surface"
          >
            <.damaged_card
              :for={item <- @visible_damaged}
              item={item}
              comparison={@comparison}
              query={@query}
              availability={@availability}
              damaged_query={@damaged_query}
              failure={@failed[item.track.id]}
              quiet={@quiet}
            />
          </ul>
        </section>

        <script :type={Phoenix.LiveView.ColocatedHook} name=".SwapKeys">
          export default {
            mounted() {
              this.keys = e => {
                if (e.defaultPrevented || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return
                if (e.target !== document.body && !e.target.matches("[data-swap-open]")) return
                if (!["ArrowUp", "ArrowDown"].includes(e.key)) return
                const buttons = Array.from(this.el.querySelectorAll("[data-swap-open]"))
                if (!buttons.length) return
                e.preventDefault()
                const start = buttons.indexOf(e.target)
                const next = start + (e.key === "ArrowDown" ? 1 : -1)
                buttons[Math.max(0, Math.min(next, buttons.length - 1))].focus()
              }
              document.addEventListener("keydown", this.keys)
            },
            destroyed() { document.removeEventListener("keydown", this.keys) }
          }
        </script>

        <section id="quarentena" tabindex="-1" class="mt-8 min-w-0">
          <div class="flex flex-wrap items-end justify-between gap-3">
            <h2 class="text-heading font-semibold">
              Quarentena
              <span class="font-mono tabular-nums text-ink-muted">{length(@quarantined)}</span>
            </h2>
            <form
              :if={@quarantined != []}
              id="quarantine-search"
              phx-change="filter_quarantine"
              phx-submit="filter_quarantine"
              role="search"
              class="min-w-0 flex-1 sm:max-w-xs"
            >
              <input type="hidden" name="availability" value={@availability} />
              <label for="quarantine-query" class="sr-only">Buscar arquivo na quarentena</label>
              <input
                id="quarantine-query"
                type="search"
                name="query"
                value={@query}
                placeholder="Título, artista ou caminho"
                phx-debounce="250"
                class="w-full rounded-md border border-white/10 bg-input px-3 py-2 text-body"
              />
            </form>
          </div>

          <nav
            :if={@quarantined != []}
            aria-label="Quarentena por veredito"
            class="mt-3 flex flex-wrap items-center gap-1.5"
          >
            <.link
              :for={{value, label, total} <- @tabs}
              id={"veredito-#{value}"}
              patch={TrackNavigation.rescue_path(@query, value, @damaged_query)}
              replace
              aria-current={@availability == value && "true"}
              class={[
                "booth-feedback inline-flex min-h-8 items-center gap-1.5 rounded-md border px-2.5 py-1 text-body-sm font-semibold",
                if(@availability == value,
                  do: "border-primary/35 bg-primary/10 text-primary-soft",
                  else: "border-white/10 bg-input text-ink-secondary hover:text-ink"
                )
              ]}
            >
              {label} <span class="font-mono tabular-nums">{total}</span>
            </.link>
            <button
              :if={Enum.any?(@visible_quarantined, & &1.file?)}
              id="select-visible"
              type="button"
              phx-click="select_visible"
              class="ms-auto text-body-sm font-medium text-primary-soft hover:underline"
            >
              Selecionar as {Enum.count(@visible_quarantined, & &1.file?)} desta lista
            </button>
          </nav>

          <div
            :if={@quarantined != [] && @query != ""}
            id="quarantine-filter-status"
            phx-remove={
              JS.focus(to: "#quarentena:has(#clear-quarantine-filter:focus) #quarantine-query")
            }
            class="mt-2 flex flex-wrap items-center justify-between gap-2 text-body-sm text-ink-muted"
          >
            <p role="status">
              <span class="font-mono tabular-nums text-ink-secondary">{length(@visible_quarantined)}</span>
              de {length(@quarantined)} faixas
            </p>
            <button
              id="clear-quarantine-filter"
              type="button"
              phx-click={JS.focus() |> JS.push("clear_quarantine_filter")}
              class="text-primary hover:underline"
            >Limpar filtros</button>
          </div>

          <div id="quarantine-actions" class="sticky top-0 z-10">
            <form
              :if={MapSet.size(@selected) > 0}
              id="quarantine-batch"
              phx-submit="restore_selected"
              class="mt-3 flex flex-wrap items-center gap-x-3 gap-y-2 rounded-md border border-primary/35 bg-surface px-3 py-2"
            >
              <p
                id="quarantine-selection"
                tabindex="-1"
                role="status"
                class="text-body font-semibold text-ink"
              >
                <span class="font-mono tabular-nums">{MapSet.size(@selected)}</span>
                {if MapSet.size(@selected) == 1, do: "selecionada", else: "selecionadas"}
              </p>
              <div
                :if={@hidden_count > 0}
                class="flex flex-wrap items-center gap-x-3 gap-y-1 text-body"
              >
                <p class="text-amber" role="status">{@hidden_count} fora do filtro</p>
                <button
                  id="review-hidden"
                  type="button"
                  phx-click={
                    JS.focus(to: "#quarantine-selection") |> JS.push("clear_quarantine_filter")
                  }
                  class={quiet_button()}
                >Mostrar todas</button>
                <button
                  :if={@visible_count > 0}
                  id="keep-visible"
                  type="button"
                  phx-click={JS.focus(to: "#quarantine-selection") |> JS.push("keep_visible")}
                  class={quiet_button()}
                >
                  {if @visible_count == 1,
                    do: "Manter só a visível",
                    else: "Manter só as #{@visible_count} visíveis"}
                </button>
              </div>
              <label
                :if={@needs_folder?}
                class="flex items-center gap-2 text-body-sm text-ink-secondary"
              >
                As sem origem vão para
                <select
                  disabled={@hidden_count > 0}
                  name="folder"
                  class="h-8 rounded-md border border-white/10 bg-input px-2 font-mono text-body-sm"
                >
                  <option :for={folder <- @folders} value={folder} selected={folder == "_Inbox"}>
                    {folder}
                  </option>
                </select>
              </label>
              <button
                disabled={@hidden_count > 0}
                type="submit"
                class="booth-feedback booth-press disabled:opacity-40 inline-flex min-h-8 items-center rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white"
              >
                Restaurar {MapSet.size(@selected)}
              </button>
              <button
                type="button"
                phx-click={JS.focus(to: "#quarantine-query") |> JS.push("clear_selection")}
                class={quiet_button()}
              >
                Limpar seleção
              </button>
              <span class="ms-auto text-body-sm text-ink-muted">
                <%= cond do %>
                  <% @hidden_count > 0 -> %>
                    Confira a seleção antes de restaurar.
                  <% @needs_folder? -> %>
                    As demais voltam à origem. Nada é apagado.
                  <% true -> %>
                    Cada uma volta à origem. Nada é apagado.
                <% end %>
              </span>
            </form>
          </div>

          <p :if={@quarantined == []} class="mt-2 text-body text-ink-muted">Quarentena vazia.</p>
          <p
            :if={@quarantined != [] && @visible_quarantined == []}
            class="mt-3 text-body text-ink-muted"
          >
            Nenhuma faixa corresponde à busca e aos filtros.
          </p>

          <.resolved_list
            section={:quarantine}
            resolved={@resolved}
            query={@query}
            availability={@availability}
            damaged_query={@damaged_query}
          />

          <ul
            :if={@visible_quarantined != []}
            id="quarantine-rows"
            aria-label="Arquivos na quarentena"
            class="mt-3 divide-y divide-white/6 rounded-xl border border-white/8 bg-surface"
          >
            <.quarantine_copy
              :for={copy <- @visible_quarantined}
              copy={copy}
              damaged_query={@damaged_query}
              query={@query}
              availability={@availability}
              selected={MapSet.member?(@selected, copy.track.id)}
              armed={if @armed && @armed.id == copy.track.id, do: @armed}
              failure={@failed[copy.track.id]}
              folders={@folders}
              quiet={@quiet}
            />
          </ul>
        </section>
      </div>
    </.app_shell>
    """
  end
end
