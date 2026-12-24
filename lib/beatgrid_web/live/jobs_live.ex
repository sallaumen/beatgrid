defmodule BeatgridWeb.JobsLive do
  @moduledoc """
  The task queue: what each queue is doing now, running batches with their pace
  and forecast, the failures that need the DJ grouped by track and cause, and
  the history by lot. Rows lead with the track; module and queue names stay in
  the technical details.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Error, Jobs, Playback}
  alias Beatgrid.Library.Tracks
  alias BeatgridWeb.MaintenanceNavigation

  @refresh_ms 2_000
  @page 100

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)

    {:ok,
     assign(socket,
       page_title: "Fila de tarefas",
       page: @page,
       expanded: MapSet.new(),
       open_groups: MapSet.new()
     )}
  end

  # URL-driven filters (`?state=failed&worker=DownloadWorker&q=sabiá`) so callers
  # can deep-link straight to "the downloads that gave up" and the view survives
  # refresh/back. "active" covers unfinished work; "failed" covers discarded +
  # cancelled; "all" is the whole history. A bare `/jobs` opens on what is running.
  @impl true
  def handle_params(params, _uri, socket) do
    worker = valid_worker(params["worker"])
    query = valid_query(params["q"])
    filter = filter_param(params)

    {:noreply,
     socket
     |> assign(filter: filter, group: state_group(filter) || "all", worker: worker)
     |> assign(q: query, search: search_scope(query), limit: @page)
     |> assign(minute: worker && valid_minute(params["lote"]))
     |> assign(context_link: worker_destination(worker))
     |> assign_jobs()}
  end

  defp filter_param(%{"state" => "all"}), do: nil
  defp filter_param(%{"state" => state}), do: valid_state(state)

  defp filter_param(params) when map_size(params) == 0 do
    if Jobs.counts(Jobs.tallies()).active > 0, do: "active"
  end

  defp filter_param(_params), do: nil

  defp valid_state(state) do
    if state in ["active", "failed"] or state in Jobs.states(), do: state
  end

  defp valid_worker(worker) when is_binary(worker) do
    if Regex.match?(~r/^[A-Za-z]+$/, worker), do: worker
  end

  defp valid_worker(_worker), do: nil

  defp valid_query(query) when is_binary(query) do
    case query |> String.trim() |> String.slice(0, 120) do
      "" -> nil
      query -> query
    end
  end

  defp valid_query(_query), do: nil

  defp valid_minute(minute) when is_binary(minute) do
    if Regex.match?(~r/^\d{4}-\d\d-\d\dT\d\d:\d\d$/, minute), do: minute
  end

  defp valid_minute(_minute), do: nil

  # Resolved once per search, not on every refresh. A printed track id (the link
  # from an imported track's lot) needs no lookup.
  defp search_scope(nil), do: nil

  defp search_scope(query) do
    ids =
      case Ecto.UUID.cast(query) do
        {:ok, id} when byte_size(query) == 36 -> [id]
        # shortcut: matches present tracks only; a track already gone from the
        # library is still found through its printed id.
        _ -> Tracks.library_ids(%{search: query})
      end

    %{track_ids: ids, text: query}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, assign_jobs(socket)}
  end

  @impl true
  def handle_event("filter_worker", %{"worker" => name}, socket) do
    {:noreply, push_patch(socket, to: page_path(socket.assigns, worker: valid_worker(name)))}
  end

  def handle_event("search", %{"q" => query}, socket) do
    {:noreply, push_patch(socket, to: page_path(socket.assigns, q: valid_query(query)))}
  end

  def handle_event("load_more", _params, socket) do
    {:noreply, socket |> assign(limit: socket.assigns.limit + @page) |> assign_jobs()}
  end

  def handle_event("retry", params, socket) do
    control_job(
      socket,
      params,
      &Jobs.retry/1,
      "Pedido de nova tentativa enviado. Acompanhe em andamento."
    )
  end

  def handle_event("cancel", params, socket) do
    control_job(
      socket,
      params,
      &Jobs.cancel/1,
      "Pedido de cancelamento enviado. Confira o estado em Todas."
    )
  end

  def handle_event("retry_all_failed", _params, socket) do
    count = Jobs.retry_failed(socket.assigns.worker)

    {:noreply,
     socket |> put_flash(:info, "Tarefas recolocadas na fila: #{count}.") |> assign_jobs()}
  end

  def handle_event("clear_all_failed", _params, socket) do
    count = Jobs.clear_failed(socket.assigns.worker)
    {:noreply, socket |> put_flash(:info, "#{count} falha(s) limpa(s).") |> assign_jobs()}
  end

  def handle_event("clear_cancelled", _params, socket) do
    count = Jobs.clear_cancelled(socket.assigns.worker)

    {:noreply,
     socket |> put_flash(:info, "Canceladas sem erro limpas: #{count}.") |> assign_jobs()}
  end

  # The ids come from the group the server rendered, never from the client.
  def handle_event("retry_group", params, socket) do
    id = parse_job_id(params)

    socket =
      case Enum.find(socket.assigns.failure_groups, &(&1.id == id)) do
        nil ->
          put_flash(socket, :error, "Esta falha não está mais na lista.")

        group ->
          count = group.jobs |> Enum.map(& &1.id) |> Jobs.retry_group()
          put_flash(socket, :info, "Tarefas recolocadas na fila: #{count}.")
      end

    {:noreply, assign_jobs(socket)}
  end

  def handle_event("toggle_group", params, socket) do
    {:noreply, update(socket, :open_groups, &toggle(&1, parse_job_id(params)))}
  end

  def handle_event("cancel_batch", %{"worker" => worker}, socket) do
    socket =
      if Enum.any?(socket.assigns.batches, &(&1.worker == worker)) do
        put_flash(socket, :info, "Tarefas canceladas: #{Jobs.cancel_batch(worker)}.")
      else
        put_flash(socket, :error, "Este lote não está mais em andamento.")
      end

    {:noreply, assign_jobs(socket)}
  end

  def handle_event("toggle_details", params, socket) do
    id = parse_job_id(params)

    if Enum.any?(socket.assigns.jobs, &(&1.id == id and &1.errors != [])) do
      {:noreply, update(socket, :expanded, &toggle(&1, id))}
    else
      {:noreply, socket}
    end
  end

  defp toggle(set, id),
    do: if(MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id))

  defp control_job(socket, params, action, message) do
    socket = clear_flash(socket)

    socket =
      case action.(parse_job_id(params)) do
        :ok -> put_flash(socket, :info, message)
        {:error, %Error{message: detail}} -> put_flash(socket, :error, detail)
      end

    {:noreply, assign_jobs(socket)}
  end

  defp parse_job_id(%{"id" => id}) when is_binary(id) do
    case Integer.parse(id) do
      {value, ""} -> value
      _ -> nil
    end
  end

  defp parse_job_id(_params), do: nil

  # Measured: one refresh is about eight reads of a table that keeps seven days
  # of jobs (20 ms in total on 5.8 thousand rows), plus one local producer call
  # per queue that has work (3.6 µs each, none while idle). No PubSub carries
  # job state changes, so the page keeps its 2 s poll.
  defp assign_jobs(socket) do
    tallies = Jobs.tallies()
    overview = Jobs.queue_overview()

    socket
    |> assign(
      counts: Jobs.counts(tallies, socket.assigns.worker),
      worker_counts: Jobs.worker_counts(tallies),
      overview: overview,
      idle_since: if(overview == [], do: Jobs.last_completed_at()),
      quiet?: Enum.any?(overview, & &1.paused) and Playback.quiet_mode_active?()
    )
    |> assign(view: view(socket.assigns))
    |> assign(failure_groups: [], batches: [], lots: [], jobs: [])
    |> assign_view()
    |> assign_tracks()
  end

  defp view(%{q: query}) when is_binary(query), do: :search
  defp view(%{minute: minute}) when is_binary(minute), do: :lot
  defp view(%{filter: "failed"}), do: :failures
  defp view(%{filter: "active"}), do: :active
  defp view(%{filter: nil}), do: :history
  defp view(_assigns), do: :flat

  defp assign_view(%{assigns: %{view: :failures, worker: worker}} = socket),
    do: assign(socket, failure_groups: Jobs.failure_groups(worker))

  defp assign_view(%{assigns: %{view: :active, worker: worker}} = socket) do
    batches = Jobs.active_batches(worker)
    # Filtering by type is how a batch opens: its rows show under its own line.
    folded = if worker, do: [], else: Enum.map(batches, & &1.worker)
    assign(socket, batches: batches, jobs: recent(socket, outside_batches: folded))
  end

  defp assign_view(%{assigns: %{view: :history, worker: worker}} = socket),
    do: assign(socket, lots: Jobs.lots(worker), jobs: recent(socket, loose: true))

  defp assign_view(%{assigns: %{view: :search, search: search}} = socket),
    do: assign(socket, jobs: recent(socket, search: search))

  defp assign_view(%{assigns: %{view: :lot, minute: minute}} = socket),
    do: assign(socket, jobs: recent(socket, minute: minute))

  defp assign_view(socket), do: assign(socket, jobs: recent(socket, []))

  defp recent(%{assigns: assigns}, opts) do
    Jobs.list_recent(
      [limit: assigns.limit, states: filter_states(assigns.filter), worker: assigns.worker] ++
        opts
    )
  end

  defp filter_states(nil), do: nil
  defp filter_states("active"), do: Jobs.active_states()
  defp filter_states("failed"), do: Jobs.failed_states()
  defp filter_states(state), do: [state]

  defp state_group(state) do
    cond do
      Jobs.active_state?(state) -> "active"
      Jobs.failed_state?(state) -> "failed"
      true -> state
    end
  end

  defp group_phases("active"), do: Jobs.active_states()
  defp group_phases("failed"), do: Jobs.failed_states()
  defp group_phases(_), do: []

  defp worker_destination(worker) when worker in ~w(DownloadWorker ExpandWorker),
    do: {~p"/importados", "Importações"}

  defp worker_destination("ImportWorker"), do: {~p"/importados?origem=local", "Arquivos locais"}

  defp worker_destination(worker)
       when worker in ~w(MixDownloadWorker MixAnalyzeWorker MixDjAudioWorker MixDjVisionWorker MixRecognizeWorker MixCutWorker),
       do: {~p"/sets-online", "Sets gravados"}

  defp worker_destination(worker), do: MaintenanceNavigation.destination(worker)

  # Resolve every track the page references in one batched query, so a row
  # reads "Asa Branca · Luiz Gonzaga" instead of a bare UUID.
  defp assign_tracks(%{assigns: assigns} = socket) do
    jobs =
      assigns.jobs ++
        Enum.flat_map(assigns.failure_groups, & &1.jobs) ++
        Enum.flat_map(assigns.overview, & &1.executing) ++
        Enum.flat_map(assigns.batches, &List.wrap(&1.executing))

    ids =
      Enum.flat_map(jobs, &job_track_ids/1) ++
        Enum.flat_map(assigns.lots, &List.wrap(&1.track_id)) ++
        if(assigns.search, do: Enum.take(assigns.search.track_ids, 1), else: [])

    tracks =
      case Enum.uniq(ids) do
        [] ->
          %{}

        ids ->
          Map.new(Tracks.list_by(ids: ids), fn track ->
            {track.id,
             %{
               title: track.tag_title || track.filename,
               artist: track.tag_artist,
               status: track.status
             }}
          end)
      end

    assign(socket, tracks: tracks)
  end

  # Workers whose args carry a plain track id under this key; the scoped workers
  # (Enrich/Recommend) only reference a track when their scope says so.
  @track_id_arg %{
    "AnalyzeWorker" => "track_id",
    "ResolveSongWorker" => "track_id",
    "GainApplyWorker" => "track_id",
    "IntegrityCheckWorker" => "track_id",
    "LoudnessWorker" => "track_id",
    "MarkerAnalyzeWorker" => "track_id",
    "VocalReviewWorker" => "track_id"
  }

  defp job_track_ids(%Oban.Job{worker: worker, args: args}) do
    case worker_name(worker) do
      "EnrichWorker" -> scoped_track_id(args, "id")
      "RecommendWorker" -> scoped_track_id(args, "track_id")
      name -> args |> Map.get(@track_id_arg[name] || "") |> List.wrap()
    end
  end

  defp scoped_track_id(%{"scope" => "track"} = args, key), do: List.wrap(args[key])
  defp scoped_track_id(_args, _key), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:jobs} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto max-w-[1600px] desk:min-[120rem]:max-w-[112rem] px-3 py-3 sm:px-6">
          <h1 class="text-title font-semibold">Fila de tarefas</h1>
          <.now overview={@overview} idle_since={@idle_since} quiet?={@quiet?} tracks={@tracks} />
        </div>
      </header>
      <div class="mx-auto w-full max-w-[1600px] desk:min-[120rem]:max-w-[112rem] px-3 py-5 sm:px-6 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:py-4 desk:min-[120rem]:grid desk:min-[120rem]:grid-cols-[17rem_minmax(0,1fr)] desk:min-[120rem]:grid-rows-[auto_minmax(0,1fr)] desk:min-[120rem]:gap-x-6">
        <aside
          aria-label="Filtros e ações da fila"
          class="shrink-0 desk:min-[120rem]:row-span-2 desk:min-[120rem]:min-h-0 desk:min-[120rem]:overflow-y-auto desk:min-[120rem]:border-r desk:min-[120rem]:border-white/8 desk:min-[120rem]:pr-4"
        >
          <div class="grid gap-3 border-b border-white/8 pb-3 lg:grid-cols-[minmax(0,1fr)_14rem_16rem] lg:items-start desk:shrink-0 desk:min-[120rem]:grid-cols-1">
            <div class="min-w-0 space-y-1">
              <p id="job-state-label" class="text-body-sm font-semibold text-ink-secondary">
                Estado da tarefa
              </p>
              <nav
                id="job-state-groups"
                aria-labelledby="job-state-label"
                class="flex flex-wrap items-center gap-1.5"
              >
                <.link
                  :for={
                    {state, label, count} <-
                      [
                        {"active", "Em andamento", @counts.active},
                        {"failed", "Precisa de você", @counts.needs_you},
                        {"completed", "Concluídas", @counts.completed},
                        {"all", "Todas", @counts.all}
                      ]
                  }
                  patch={page_path(assigns, state: state, lote: nil)}
                  aria-current={@group == state && "true"}
                  class={[
                    "booth-feedback booth-press rounded-md border px-2.5 py-1.5 text-body",
                    chip_class(@group == state)
                  ]}
                >
                  {label}
                  <span class={[
                    "ml-1 font-mono tabular-nums",
                    if(count == 0, do: "text-ink-faint", else: "text-ink-secondary")
                  ]}>{n(count)}</span>
                </.link>
              </nav>
              <nav
                :if={group_phases(@group) != []}
                id="job-state-phases"
                aria-label="Filtrar por etapa"
                class="flex flex-wrap items-center gap-1.5 pt-1"
              >
                <span class="text-body-sm text-ink-muted">Etapa:</span>
                <.link
                  :for={state <- group_phases(@group)}
                  patch={page_path(assigns, state: state, lote: nil)}
                  aria-current={@filter == state && "true"}
                  class={[
                    "booth-feedback booth-press rounded-md border px-2 py-1 text-body-sm",
                    chip_class(@filter == state)
                  ]}
                >
                  {state_label(state)}
                </.link>
              </nav>
            </div>

            <form id="jobs-search" phx-change="search" phx-submit="search" class="min-w-0">
              <label
                for="jobs-search-input"
                class="mb-1 block text-body-sm font-semibold text-ink-secondary"
              >
                Buscar faixa
              </label>
              <input
                id="jobs-search-input"
                type="search"
                name="q"
                value={@q}
                phx-debounce="300"
                placeholder="Título ou artista"
                autocomplete="off"
                class="h-8 w-full rounded-md border border-white/10 bg-input px-3 py-1.5 text-body placeholder:text-ink-faint"
              />
            </form>

            <form
              id="task-type"
              phx-change="filter_worker"
              class="min-w-0"
            >
              <label
                for="worker-filter"
                class="mb-1 block text-body-sm font-semibold text-ink-secondary"
              >Tipo de tarefa</label>
              <select
                id="worker-filter"
                name="worker"
                class="h-8 w-full rounded-md border border-white/10 bg-input px-3 py-1.5 text-body"
              >
                <option value="">Todos os tipos</option>
                <option
                  :for={{name, count} <- worker_options(@worker_counts, @worker)}
                  value={name}
                  selected={name == @worker}
                >
                  {worker_label(name)} · {n(count)}
                </option>
              </select>
              <.link
                :if={@context_link}
                id="jobs-context-link"
                navigate={elem(@context_link, 0)}
                class="mt-1.5 inline-flex items-center gap-1 text-body-sm text-primary hover:underline"
              >
                Abrir {elem(@context_link, 1)} <.icon name="hero-arrow-right-mini" class="size-4" />
              </.link>
            </form>
          </div>

          <div
            :if={@view == :failures and @counts.needs_you + @counts.cancelled_clean > 0}
            class="mt-3 flex flex-wrap items-start justify-between gap-3 border-b border-white/8 pb-3 desk:shrink-0"
          >
            <div>
              <p class="text-body font-semibold">
                Ações em lote · {if @worker, do: worker_label(@worker), else: "Todos os tipos"}
              </p>
              <p class="mt-0.5 text-body-sm text-ink-muted">
                Incluem tarefas descartadas e canceladas, com ou sem erro.
              </p>
              <p id="bulk-retry-paid-note" class="mt-0.5 text-body-sm text-ink-muted">
                Tarefas pagas (AudD, Soundcharts) e reanálises de set ficam fora de "Tentar todas novamente". Tente cada uma em Detalhes.
              </p>
            </div>
            <div class="flex flex-wrap gap-2">
              <button
                :if={not Jobs.paid_worker?(@worker)}
                phx-click="retry_all_failed"
                phx-disable-with="Recolocando…"
                data-confirm="Recolocar na fila as tarefas descartadas e canceladas deste filtro? As pagas (AudD, Soundcharts) e as reanálises de set ficam de fora."
                class="booth-feedback booth-press rounded-md border border-primary/30 bg-primary/10 px-3 py-1.5 text-body-sm font-semibold text-primary hover:bg-primary/15"
              >
                Tentar todas novamente
              </button>
              <button
                phx-click="clear_all_failed"
                phx-disable-with="Limpando…"
                data-confirm="Limpar do histórico todas as falhas e cancelamentos deste filtro?"
                class="booth-feedback booth-press rounded-md border border-coral/25 bg-coral/10 px-3 py-1.5 text-body-sm font-medium text-coral hover:bg-coral/15"
              >
                Limpar histórico de falhas
              </button>
            </div>
          </div>
        </aside>

        <div class="mt-4 flex flex-wrap items-baseline justify-between gap-2 desk:shrink-0 desk:min-[120rem]:mt-0">
          <h2 id="jobs-results-title" class="text-heading font-semibold">
            {results_heading(assigns)}
          </h2>
          <p :if={@view == :failures} class="text-body-sm text-ink-muted">
            <span class="font-mono tabular-nums text-ink-secondary">{length(@failure_groups)}</span>
            {if length(@failure_groups) == 1, do: "causa", else: "causas"} ·
            <span class="font-mono tabular-nums text-ink-secondary">{n(@counts.needs_you)}</span>
            {if @counts.needs_you == 1, do: "tarefa", else: "tarefas"}
          </p>
          <p :if={@view != :failures} class="text-body-sm text-ink-muted">
            <span class="font-mono tabular-nums text-ink-secondary">{length(@jobs)}</span>
            {if length(@jobs) == 1, do: "tarefa exibida", else: "tarefas exibidas"}
          </p>
        </div>

        <div
          id={"jobs-ledger-#{@filter || "all"}-#{@worker || "all"}"}
          data-jobs-ledger
          role="region"
          aria-labelledby="jobs-results-title"
          tabindex="0"
          class="mt-2 min-w-0 desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-y-contain desk:pr-1"
        >
          <div class="booth-context" data-jobs-context>
            <ul
              :if={@failure_groups != []}
              id="failure-groups"
              role="list"
              class="divide-y divide-white/8 border-y border-white/8"
            >
              <.failure_group
                :for={group <- @failure_groups}
                group={group}
                tracks={@tracks}
                open?={MapSet.member?(@open_groups, group.id)}
              />
            </ul>
            <p
              :if={@view == :failures and @failure_groups == []}
              class="border-t border-white/8 py-4 text-body text-ink-muted"
            >
              Nenhuma falha precisa de você neste filtro.
            </p>
            <div
              :if={@view == :failures and @counts.cancelled_clean > 0}
              id="cancelled-clean"
              class="mt-4 flex flex-wrap items-start justify-between gap-3 border-t border-white/8 pt-3"
            >
              <div>
                <p class="text-body-lg font-semibold">
                  Canceladas sem erro
                  <span class="ml-1 font-mono tabular-nums text-ink-secondary">{n(
                    @counts.cancelled_clean
                  )}</span>
                </p>
                <p class="mt-0.5 text-body-sm text-ink-muted">
                  Paradas de propósito, sem erro registrado. Limpar tira só essas linhas do histórico.
                </p>
              </div>
              <div class="flex flex-wrap gap-2">
                <.link
                  patch={page_path(assigns, state: "cancelled", lote: nil)}
                  class="booth-feedback booth-press rounded-md border border-white/10 px-2.5 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
                >
                  Ver lista
                </.link>
                <button
                  phx-click="clear_cancelled"
                  phx-disable-with="Limpando…"
                  data-confirm={"Limpar do histórico as #{n(@counts.cancelled_clean)} tarefas canceladas sem erro? As falhas com erro continuam na lista."}
                  class="booth-feedback booth-press rounded-md border border-coral/25 bg-coral/10 px-2.5 py-1.5 text-body-sm font-medium text-coral hover:bg-coral/15"
                >
                  Limpar {n(@counts.cancelled_clean)} canceladas
                </button>
              </div>
            </div>

            <ul
              :if={@batches != []}
              id="jobs-batches"
              role="list"
              aria-label="Lotes em andamento"
              class="mb-4 divide-y divide-white/8 border-y border-white/8"
            >
              <.batch
                :for={batch <- @batches}
                batch={batch}
                queue={Enum.find(@overview, &(&1.queue == batch.queue))}
                quiet?={@quiet?}
                tracks={@tracks}
                path={page_path(assigns, worker: batch.worker)}
                open?={@worker == batch.worker}
              />
            </ul>

            <ul
              :if={@lots != []}
              id="jobs-lots"
              role="list"
              aria-label="Histórico por lote"
              class="mb-4 divide-y divide-white/8 border-y border-white/8"
            >
              <.lot
                :for={lot <- @lots}
                lot={lot}
                tracks={@tracks}
                path={lot_path(assigns, lot)}
              />
            </ul>

            <p
              :if={@jobs != [] and (@batches != [] or @lots != [])}
              class="mb-1 text-body-sm font-semibold text-ink-secondary"
            >
              Tarefas avulsas
            </p>
            <ul
              :if={@jobs != []}
              id="jobs-list"
              role="list"
              class="divide-y divide-white/8 border-y border-white/8"
            >
              <.job_row
                :for={j <- @jobs}
                job={j}
                tracks={@tracks}
                open?={MapSet.member?(@expanded, j.id)}
              />
            </ul>
            <button
              :if={length(@jobs) >= @limit}
              id="jobs-load-more"
              type="button"
              phx-click="load_more"
              phx-disable-with="Carregando…"
              class="booth-feedback booth-press mt-3 rounded-md border border-white/10 px-3 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
            >
              Carregar mais {@page}
            </button>
            <div
              :if={@view != :failures and @jobs == [] and @batches == [] and @lots == []}
              class="space-y-1 border-t border-white/8 py-4 text-body text-ink-muted"
            >
              <p>{empty_message(@view, @filter)}</p>
              <.link
                :if={@filter || @worker || @q}
                patch={~p"/jobs?state=all"}
                class="inline-block text-primary hover:underline"
              >Ver todas as tarefas</.link>
            </div>
          </div>
        </div>
      </div>
    </.app_shell>
    """
  end

  # ── Agora: one line per queue that has work ────────────────────────────────

  attr :overview, :list, required: true
  attr :idle_since, :any, required: true
  attr :quiet?, :boolean, required: true
  attr :tracks, :map, required: true

  defp now(assigns) do
    ~H"""
    <section id="jobs-now" aria-labelledby="jobs-now-title" class="mt-2">
      <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
        <h2 id="jobs-now-title" class="text-body-lg font-semibold text-ink">Agora</h2>
        <p :if={@overview == []} id="jobs-idle" class="text-body-sm text-ink-muted">
          Nada rodando.
          <span :if={@idle_since}>
            Última tarefa concluída <span class="font-mono tabular-nums text-ink-secondary">{ago(@idle_since)}</span>.
          </span>
        </p>
        <p :if={@overview != []} class="text-body-sm text-ink-muted">
          <span class="font-mono tabular-nums text-ink-secondary">{length(@overview)}</span>
          {if length(@overview) == 1, do: "fila com trabalho", else: "filas com trabalho"} ·
          <span class="font-mono tabular-nums text-ink-secondary">{n(
            Enum.sum(Enum.map(@overview, & &1.waiting))
          )}</span> esperando
        </p>
      </div>
      <ul :if={@overview != []} role="list" class="mt-1 divide-y divide-white/6">
        <li
          :for={row <- @overview}
          id={"queue-#{row.queue}"}
          class="grid grid-cols-[7rem_minmax(0,1fr)] gap-x-4 gap-y-0.5 py-1.5 lg:grid-cols-[9rem_minmax(0,1fr)_8rem_18rem] lg:items-baseline"
        >
          <p class="text-body font-semibold text-ink">{queue_label(row.queue)}</p>
          <p class="min-w-0 break-words text-body text-ink-secondary">
            <% running = List.first(row.executing) %>
            <%= if running do %>
              <% line = line(running, @tracks) %>
              <span class="font-medium text-ink">{line.title}</span>
              <span :if={line.artist} class="text-ink-muted">{line.artist}</span>
              <span :if={line.operation} class="text-ink-muted">· {line.operation}</span>
              <span class="font-mono tabular-nums text-ink-muted">· {ago(running.attempted_at)}</span>
              <span :if={length(row.executing) > 1} class="text-ink-muted">
                · mais <span class="font-mono tabular-nums">{length(row.executing) - 1}</span>
              </span>
            <% else %>
              <span class="text-ink-muted">
                {if row.paused, do: "Nada executando", else: "Aguardando a vez"}
              </span>
            <% end %>
          </p>
          <p class="text-body-sm text-ink-muted">
            <span class="font-mono tabular-nums text-ink-secondary">{n(row.waiting)}</span> esperando
          </p>
          <p class="flex flex-wrap items-baseline gap-x-2 text-body-sm text-ink-muted">
            <span class={[
              "rounded-xs px-2 py-0.5 text-caption font-semibold",
              queue_state_class(row)
            ]}>{queue_state(row, @quiet?)}</span>
            <span :if={row.limit}>{queue_limit(row.limit)}</span>
          </p>
        </li>
      </ul>
    </section>
    """
  end

  defp queue_state(%{paused: true}, true), do: "Em pausa: cabine tocando"
  defp queue_state(%{paused: true}, false), do: "Em pausa"
  defp queue_state(%{executing: [_ | _]}, _quiet?), do: "Rodando"
  defp queue_state(_row, _quiet?), do: "Na fila"

  defp queue_state_class(%{paused: true}), do: "bg-amber/15 text-amber"
  defp queue_state_class(%{executing: [_ | _]}), do: "bg-primary/15 text-primary"
  defp queue_state_class(_row), do: "bg-white/10 text-ink-muted"

  defp queue_limit(1), do: "1 por vez"
  defp queue_limit(limit), do: "até #{limit} juntas"

  @queue_labels %{
    "lyrics" => "Letras",
    "analysis" => "Análise",
    "loudness" => "Volume",
    "youtube" => "YouTube",
    "mixes" => "Sets gravados",
    "scan" => "Disco",
    "imports" => "Importação local",
    "soundcharts" => "Catálogo",
    "ai" => "IA",
    "default" => "Arquivos e backup"
  }

  defp queue_label(queue), do: Map.get(@queue_labels, queue, queue)

  # ── A running batch: progress, pace and forecast ───────────────────────────

  attr :batch, :map, required: true
  attr :queue, :map, default: nil
  attr :quiet?, :boolean, required: true
  attr :tracks, :map, required: true
  attr :path, :string, required: true
  attr :open?, :boolean, required: true

  defp batch(assigns) do
    batch = assigns.batch
    total = batch.remaining + batch.done + batch.failed

    assigns =
      assign(assigns,
        total: total,
        ended: batch.done + batch.failed,
        unit: unit(batch.worker),
        paused?: assigns.queue != nil and assigns.queue.paused
      )

    ~H"""
    <li
      id={"batch-#{@batch.worker}"}
      class="grid grid-cols-1 gap-x-4 gap-y-1.5 py-2.5 lg:grid-cols-[minmax(0,1fr)_auto] lg:items-start"
    >
      <div class="min-w-0">
        <p class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5">
          <span class="text-body-lg font-semibold text-ink">{worker_label(@batch.worker)}</span>
          <span class="text-body text-ink-secondary">
            <span class="font-mono tabular-nums">{n(@ended)}</span>
            de <span class="font-mono tabular-nums">{n(@total)}</span>
            {@unit}
          </span>
          <span :if={@batch.failed > 0} class="text-body-sm text-coral">
            <span class="font-mono tabular-nums">{n(@batch.failed)}</span>
            {if @batch.failed == 1, do: "parou", else: "pararam"}
          </span>
        </p>
        <div
          role="progressbar"
          aria-label={"#{worker_label(@batch.worker)}: #{@ended} de #{@total}"}
          aria-valuenow={@ended}
          aria-valuemin="0"
          aria-valuemax={@total}
          class="mt-1.5 h-0.5 max-w-xl bg-white/8"
        >
          <div class="h-full bg-primary" style={"width:#{round(@ended / @total * 100)}%"}></div>
        </div>
        <p data-pace class="mt-1.5 text-body-sm text-ink-muted">
          <%= cond do %>
            <% @paused? -> %>
              <span class="text-amber">
                Em pausa, sem previsão{if @quiet?, do: ": a cabine está tocando"}.
              </span>
            <% @batch.pace == :measuring -> %>
              Medindo o ritmo.
            <% @batch.pace == :stalled -> %>
              Nenhuma concluída nos últimos 10 min. Sem previsão.
            <% true -> %>
              Ritmo
              <span class="font-mono tabular-nums text-ink-secondary">{rate(@batch.pace.per_min)} {@unit}/min</span>
              {window(@batch.pace.window_min)} · faltam cerca de
              <span class="font-mono tabular-nums text-ink-secondary">{span(@batch.pace.eta_min * 60)}</span>
          <% end %>
        </p>
        <p :if={@batch.executing} class="mt-1 text-body-sm text-ink-secondary">
          <% line = line(@batch.executing, @tracks) %>
          <span class="rounded-xs bg-primary/15 px-2 py-0.5 text-caption font-semibold text-primary">
            Executando
          </span>
          <span class="ml-1 font-medium text-ink">{line.title}</span>
          <span :if={line.artist} class="text-ink-muted">{line.artist}</span>
          <span class="font-mono tabular-nums text-ink-muted">· {ago(@batch.executing.attempted_at)}</span>
        </p>
      </div>
      <div class="flex flex-wrap items-start gap-1.5 lg:justify-end">
        <.link
          :if={not @open?}
          patch={@path}
          class="booth-feedback booth-press rounded-md border border-white/10 px-2.5 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
        >
          Ver {@unit}
        </.link>
        <button
          type="button"
          phx-click="cancel_batch"
          phx-value-worker={@batch.worker}
          phx-disable-with="Cancelando…"
          data-confirm={"Cancelar as #{n(@batch.remaining)} tarefas que faltam de \"#{worker_label(@batch.worker)}\"? A que está executando pode deixar alterações parciais. Cancelar não desfaz o que já foi feito."}
          class="booth-feedback booth-press rounded-md border border-coral/25 bg-coral/10 px-2.5 py-1.5 text-body-sm text-coral hover:bg-coral/15"
        >
          Cancelar as {n(@batch.remaining)} restantes
        </button>
      </div>
    </li>
    """
  end

  defp rate(per_min),
    do: per_min |> :erlang.float_to_binary(decimals: 1) |> String.replace(".", ",")

  defp window(10), do: "nos últimos 10 min"
  defp window(minutes), do: "desde o início, há #{minutes} min"

  # ── A finished (or running) lot in the history ─────────────────────────────

  attr :lot, :map, required: true
  attr :tracks, :map, required: true
  attr :path, :string, required: true

  defp lot(assigns) do
    lot = assigns.lot
    track = lot.track_id && assigns.tracks[lot.track_id]

    assigns =
      assign(assigns,
        id: "lot-" <> (lot.track_id || "#{lot.worker}-#{String.replace(lot.minute, ":", "")}"),
        label: if(lot.worker, do: worker_label(lot.worker), else: "Preparar faixa importada"),
        track: track,
        unit: if(lot.worker, do: unit(lot.worker), else: "etapas"),
        status: lot_status(lot)
      )

    ~H"""
    <li
      id={@id}
      class="grid grid-cols-2 gap-x-4 gap-y-1 py-2 lg:grid-cols-[minmax(0,1fr)_8rem_7rem_7rem_4rem_auto] lg:items-baseline"
    >
      <p class="col-span-2 min-w-0 break-words lg:col-span-1">
        <span :if={@track} class="text-body-lg font-semibold text-ink">{@track.title}</span>
        <span :if={@track && @track.artist} class="text-body text-ink-muted">{@track.artist}</span>
        <span class={
          if @track, do: "text-body text-ink-secondary", else: "text-body-lg font-semibold text-ink"
        }>{if @track, do: "· "}{@label}</span>
        <span class="ml-1 text-body text-ink-secondary">
          <span class="font-mono tabular-nums">{n(@lot.count)}</span> {@unit}
        </span>
      </p>
      <p>
        <span class={["rounded-xs px-2 py-0.5 text-caption font-semibold", elem(@status, 1)]}>
          {elem(@status, 0)}
        </span>
      </p>
      <p class="text-body-sm text-ink-muted">
        <span :if={@lot.active == 0 and @lot.completed > 0 and @lot.finished_at}>
          levou
          <span class="font-mono tabular-nums text-ink-secondary">{span(
            DateTime.diff(@lot.finished_at, @lot.started_at)
          )}</span>
        </span>
        <span :if={@lot.active > 0}>
          <span class="font-mono tabular-nums text-ink-secondary">{n(@lot.active)}</span> faltam
        </span>
      </p>
      <p class={["text-body-sm", if(@lot.failed > 0, do: "text-coral", else: "text-ink-faint")]}>
        <span class="font-mono tabular-nums">{n(@lot.failed)}</span>
        {if @lot.failed == 1, do: "parou", else: "pararam"}
      </p>
      <p class="font-mono text-body-sm tabular-nums text-ink-secondary">
        {ago(@lot.finished_at || @lot.started_at)}
      </p>
      <p class="lg:text-right">
        <.link patch={@path} class="text-body-sm text-primary hover:underline">
          {if @lot.worker, do: "Ver #{@unit}", else: "Ver etapas"}
        </.link>
      </p>
    </li>
    """
  end

  defp lot_status(%{active: active}) when active > 0,
    do: {"Em andamento", "bg-primary/15 text-primary"}

  defp lot_status(%{failed: failed, completed: completed}) when failed > completed,
    do: {"Interrompido", "bg-amber/15 text-amber"}

  defp lot_status(_lot), do: {"Concluído", "bg-green/15 text-green"}

  defp lot_path(assigns, %{worker: nil, track_id: track_id}),
    do: page_path(assigns, state: "all", worker: nil, q: track_id)

  defp lot_path(assigns, %{worker: worker, minute: minute}),
    do: page_path(assigns, state: "all", worker: worker, lote: minute)

  # ── A failure that needs the DJ: one line per track and cause ──────────────

  attr :group, :map, required: true
  attr :tracks, :map, required: true
  attr :open?, :boolean, required: true

  defp failure_group(assigns) do
    %{jobs: [newest | _] = jobs, cause: cause} = assigns.group
    line = line(newest, assigns.tracks)

    stopped =
      jobs
      |> Enum.frequencies_by(&worker_name(&1.worker))
      |> Enum.sort_by(fn {worker, count} -> {-count, worker} end)
      |> Enum.map_join(" · ", fn
        {worker, 1} -> worker_label(worker)
        {worker, count} -> "#{worker_label(worker)} ×#{count}"
      end)

    assigns =
      assign(assigns,
        line: line,
        stopped: stopped,
        newest: newest,
        cause_text: cause_text(cause, track_status(newest, assigns.tracks)),
        action: cause_action(cause.code),
        retryable?:
          retry_offered?(cause) and
            Enum.any?(jobs, &(not Jobs.paid_worker?(worker_name(&1.worker))))
      )

    ~H"""
    <li id={"failure-#{@group.id}"} class="py-2.5">
      <div class="grid grid-cols-1 gap-x-4 gap-y-2 lg:grid-cols-[minmax(0,1fr)_auto] lg:items-start">
        <div class="min-w-0">
          <p class="min-w-0 break-words">
            <span class="text-body-lg font-semibold text-ink">{@line.title}</span>
            <span :if={@line.artist} class="text-body text-ink-muted">{@line.artist}</span>
          </p>
          <p class="mt-0.5 break-words text-body-sm text-coral">{@cause_text}</p>
          <p class="mt-0.5 break-words text-body-sm text-ink-muted">
            Parou: {@stopped} · última vez
            <span class="font-mono tabular-nums text-ink-secondary">{ago(job_time(@newest))}</span>
          </p>
        </div>
        <div class="flex flex-wrap items-start gap-1.5 lg:justify-end">
          <.link
            :if={@action}
            navigate={elem(@action, 0)}
            class="booth-feedback booth-press rounded-md border border-primary/30 bg-primary/10 px-2.5 py-1.5 text-body-sm font-semibold text-primary hover:bg-primary/15"
          >
            Abrir em {elem(@action, 1)}
          </.link>
          <button
            :if={@action == nil and @retryable?}
            type="button"
            phx-click="retry_group"
            phx-value-id={@group.id}
            phx-disable-with="Solicitando…"
            class="booth-feedback booth-press rounded-md border border-primary/30 bg-primary/10 px-2.5 py-1.5 text-body-sm font-semibold text-primary hover:bg-primary/15"
          >
            Tentar novamente
          </button>
          <button
            type="button"
            phx-click="toggle_group"
            phx-value-id={@group.id}
            aria-expanded={to_string(@open?)}
            aria-controls={"failure-details-#{@group.id}"}
            aria-label={"#{if @open?, do: "Ocultar detalhes", else: "Detalhes"} de #{@line.title}"}
            class="booth-feedback booth-press rounded-md border border-white/10 px-2.5 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
          >
            {if @open?, do: "Ocultar", else: "Detalhes"}
          </button>
        </div>
      </div>
      <div id={"failure-details-#{@group.id}"} hidden={!@open?}>
        <ul
          :if={@open?}
          role="list"
          class="booth-disclosure mt-2 divide-y divide-white/6 rounded-md bg-surface px-3"
        >
          <li
            :for={j <- @group.jobs}
            id={"job-#{j.id}"}
            class="grid grid-cols-1 gap-x-4 gap-y-1 py-2 lg:grid-cols-[minmax(0,1fr)_auto] lg:items-start"
          >
            <div class="min-w-0 space-y-1">
              <p class="text-body text-ink-secondary">
                {worker_label(j.worker)}
                <span class={[
                  "ml-1 rounded-xs px-2 py-0.5 text-caption font-semibold",
                  state_class(j.state)
                ]}>{state_label(j.state)}</span>
                <span class="ml-1 text-body-sm text-ink-muted">
                  Tentativa <span class="font-mono tabular-nums">{j.attempt}/{j.max_attempts}</span>
                </span>
              </p>
              <.technical job={j} current?={true} />
            </div>
            <button
              :if={retry_offered?(@group.cause)}
              type="button"
              phx-click="retry"
              phx-value-id={j.id}
              phx-disable-with="Solicitando…"
              aria-label={"Tentar novamente a tarefa #{j.id}"}
              class="booth-feedback booth-press justify-self-start rounded-md border border-white/10 px-2.5 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
            >
              Tentar esta
            </button>
          </li>
        </ul>
      </div>
    </li>
    """
  end

  defp track_status(job, tracks) do
    with [id | _] <- job_track_ids(job), %{status: status} <- tracks[id], do: status
  end

  # A removed track has no row to run on: a retry would only cancel again.
  defp retry_offered?(%{code: code}), do: code != :track_not_found

  defp cause_action(:file_missing), do: {~p"/resgate", "Recuperação de arquivos"}
  defp cause_action(:track_unavailable), do: {~p"/resgate", "Recuperação de arquivos"}
  defp cause_action(:video_unavailable), do: {~p"/importados", "Importações"}
  defp cause_action(_code), do: nil

  # The cause as the DJ reads it. An unknown cause says so and keeps the
  # technical error one click away; it is never hidden or guessed.
  defp cause_text(%{code: :file_missing}, :present),
    do: "Arquivo não encontrado no disco. A biblioteca ainda lista a faixa como presente."

  defp cause_text(%{code: :file_missing}, _status), do: "Arquivo não encontrado no disco."

  defp cause_text(%{code: :video_unavailable, message: message}, _status),
    do: message || "O vídeo está privado, restrito ou indisponível."

  defp cause_text(%{code: :preview_changed}, _status), do: "A faixa mudou durante a análise."

  defp cause_text(%{code: :youtube_forbidden}, _status),
    do: "YouTube recusou o áudio. Atualize o yt-dlp."

  defp cause_text(%{code: :unclassified, message: message}, _status) when is_binary(message),
    do: message

  defp cause_text(%{code: :unclassified}, _status),
    do: "Erro não classificado. O erro técnico está em Detalhes."

  # The same words Manutenção counts by, as a sentence.
  defp cause_text(%{code: code}, _status) do
    <<first::utf8, rest::binary>> = Jobs.Failure.label(code)
    String.upcase(<<first::utf8>>) <> rest <> "."
  end

  # ── One job ────────────────────────────────────────────────────────────────

  attr :job, :map, required: true
  attr :tracks, :map, required: true
  attr :open?, :boolean, required: true

  defp job_row(assigns) do
    job = assigns.job
    current_failure? = Jobs.failed_state?(job.state) or job.state == "retryable"

    assigns =
      assign(assigns,
        line: line(job, assigns.tracks),
        current_failure?: current_failure?,
        error:
          if(current_failure? and job.errors != [],
            do: cause_text(Jobs.Failure.cause(job), track_status(job, assigns.tracks))
          ),
        details_label: if(current_failure?, do: "Detalhes", else: "Erros anteriores")
      )

    ~H"""
    <li id={"job-#{@job.id}"} class="py-2">
      <div class="grid grid-cols-1 gap-x-4 gap-y-1 sm:grid-cols-[minmax(0,1fr)_minmax(9rem,auto)] lg:grid-cols-[minmax(0,1fr)_16rem_15rem_15rem] lg:items-baseline">
        <div class="min-w-0">
          <p class="min-w-0 break-words">
            <span class="text-body-lg font-semibold text-ink">{@line.title}</span>
            <span :if={@line.artist} class="text-body text-ink-muted">{@line.artist}</span>
          </p>
          <p :if={@error} class="mt-0.5 break-words text-body-sm text-coral">{@error}</p>
        </div>

        <p class="min-w-0 break-words text-body text-ink-secondary">{@line.operation}</p>

        <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
          <span class={[
            "rounded-xs px-2 py-0.5 text-caption font-semibold",
            state_class(@job.state)
          ]}>
            {state_label(@job.state)}
          </span>
          <span class="font-mono text-body-sm text-ink-secondary tabular-nums">{ago(job_time(@job))}</span>
          <span :if={@job.attempt > 1 or @current_failure?} class="text-body-sm text-ink-muted">
            Tentativa <span class="font-mono tabular-nums">{@job.attempt}/{@job.max_attempts}</span>
          </span>
        </div>

        <div class="flex flex-wrap items-start gap-1.5 sm:col-span-2 lg:col-span-1 lg:justify-end desk:min-[120rem]:justify-start">
          <button
            :if={@job.errors != []}
            type="button"
            phx-click="toggle_details"
            phx-value-id={@job.id}
            aria-expanded={to_string(@open?)}
            aria-controls={"job-details-#{@job.id}"}
            aria-label={
              if @open?,
                do: "Ocultar detalhes da tarefa #{@job.id}",
                else: "#{@details_label} da tarefa #{@job.id}"
            }
            class="booth-feedback booth-press rounded-md border border-white/10 px-2.5 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
          >
            {if @open?, do: "Ocultar", else: @details_label}
          </button>
          <button
            :if={Jobs.retryable_state?(@job.state) and retry_offered?(Jobs.Failure.cause(@job))}
            phx-click="retry"
            phx-disable-with="Solicitando…"
            phx-value-id={@job.id}
            class="booth-feedback booth-press rounded-md border border-primary/30 bg-primary/10 px-2.5 py-1.5 text-body-sm font-semibold text-primary hover:bg-primary/15"
          >
            Tentar novamente
          </button>
          <button
            :if={Jobs.active_state?(@job.state)}
            phx-click="cancel"
            phx-disable-with="Cancelando…"
            phx-value-id={@job.id}
            data-confirm="Cancelar esta tarefa? Se já estiver executando, pode haver alterações parciais. Cancelar não desfaz o que já foi realizado."
            class="booth-feedback booth-press rounded-md border border-coral/25 bg-coral/10 px-2.5 py-1.5 text-body-sm text-coral hover:bg-coral/15"
          >
            Cancelar
          </button>
        </div>
      </div>

      <div :if={@job.errors != []} id={"job-details-#{@job.id}"} hidden={!@open?}>
        <div :if={@open?} class="booth-disclosure mt-2 rounded-md bg-surface px-3 py-2">
          <.technical job={@job} current?={@current_failure?} />
        </div>
      </div>
    </li>
    """
  end

  # Where the implementation names live: module, queue, job id and Oban's text.
  attr :job, :map, required: true
  attr :current?, :boolean, required: true

  defp technical(assigns) do
    ~H"""
    <div class="space-y-1">
      <p class="break-words font-mono text-body-sm text-ink-muted">
        {worker_name(@job.worker)} · fila {@job.queue} · tarefa {@job.id}
      </p>
      <p :if={full_url(@job) != ""} class="break-all font-mono text-body-sm text-ink-muted">
        {full_url(@job)}
      </p>
      <p
        :for={line <- all_errors(@job)}
        phx-no-format
        class={[
          "break-words whitespace-pre-wrap font-mono text-body-sm",
          if(@current?, do: "text-coral", else: "text-ink-secondary")
        ]}
      >{line}</p>
      <p :if={@job.errors == []} class="text-body-sm text-ink-muted">
        Nenhum erro registrado nesta tarefa.
      </p>
    </div>
    """
  end

  defp results_heading(%{view: :search} = assigns) do
    case assigns.search.track_ids do
      [id] when is_map_key(assigns.tracks, id) ->
        "#{assigns.tracks[id].title} · tudo o que rodou nesta faixa"

      _ ->
        "Busca: #{assigns.q}"
    end
  end

  defp results_heading(%{view: :lot, worker: worker}), do: "#{worker_label(worker)} · um lote"
  defp results_heading(%{view: :failures}), do: "Precisa de você"
  defp results_heading(%{view: :history}), do: "Histórico"
  defp results_heading(%{filter: "active"}), do: "Tarefas em andamento"
  defp results_heading(%{filter: "completed"}), do: "Tarefas concluídas"
  defp results_heading(%{filter: "available"}), do: "Tarefas na fila"
  defp results_heading(%{filter: "scheduled"}), do: "Tarefas agendadas"
  defp results_heading(%{filter: "executing"}), do: "Tarefas em execução"
  defp results_heading(%{filter: "retryable"}), do: "Tarefas aguardando nova tentativa"
  defp results_heading(%{filter: "suspended"}), do: "Tarefas pausadas"
  defp results_heading(%{filter: "discarded"}), do: "Tarefas descartadas"
  defp results_heading(%{filter: "cancelled"}), do: "Tarefas canceladas"

  defp empty_message(:search, _filter), do: "Nenhuma tarefa para esta busca no histórico."
  defp empty_message(_view, "active"), do: "Nenhuma tarefa em andamento neste filtro."
  defp empty_message(_view, _filter), do: "Nenhuma tarefa neste filtro."

  # ── Worker name + label ────────────────────────────────────────────────────

  defp worker_name(worker), do: worker |> String.split(".") |> List.last()

  # Internal links always name the state, so only a bare `/jobs` picks a default.
  defp page_path(assigns, overrides) do
    current = [state: assigns.filter || "all", worker: assigns.worker, q: assigns.q]
    # A lot belongs to its worker: choosing another type leaves the lot.
    lot = if Keyword.has_key?(overrides, :worker), do: [], else: [lote: assigns.minute]

    params =
      (current ++ lot)
      |> Keyword.merge(overrides)
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    ~p"/jobs?#{params}"
  end

  # Friendly PT-BR action labels per worker; falls back to the bare module segment
  # so a newly-added worker still renders something readable.
  # `test/beatgrid_web/live/jobs_live_test.exs` fails when a worker has no label.
  @worker_labels %{
    "AnalyzeWorker" => "Analisar áudio",
    "DbBackupWorker" => "Salvar backup da biblioteca",
    "IntegrityCheckWorker" => "Verificar arquivo de áudio",
    "MixCutWorker" => "Recortar faixa de set gravado",
    "MoveBatchWorker" => "Mover faixas selecionadas",
    "DownloadWorker" => "Baixar do YouTube",
    "ExpandWorker" => "Expandir playlist",
    "ImportWorker" => "Importar arquivos",
    "EnrichWorker" => "Enriquecer metadados",
    "ResolveSongWorker" => "Resolver no Soundcharts",
    "ReResolveWorker" => "Re-resolver match",
    "ReevaluateWorker" => "Re-avaliar com IA",
    "ClassifyWorker" => "Classificar gênero com IA",
    "RecommendWorker" => "Sugerir repertório",
    "DedupWorker" => "Procurar duplicatas",
    "ScanWorker" => "Escanear biblioteca",
    "RestoreBackupsWorker" => "Restaurar faixas do backup",
    "ReviewApplyWorker" => "Aplicar revisão no disco",
    "UndoBatchWorker" => "Desfazer lote",
    "GainApplyWorker" => "Aplicar ganho",
    "LoudnessWorker" => "Medir loudness",
    "MarkerAnalyzeWorker" => "Detectar marcadores",
    "MixAnalyzeWorker" => "Analisar set online",
    "MixDjAudioWorker" => "Reconhecer por áudio (set online)",
    "MixDjVisionWorker" => "Ler telão do set online",
    "MixDownloadWorker" => "Baixar set online",
    "MixRecognizeWorker" => "Reconhecer faixas do set online",
    "VocalReviewWorker" => "Transcrever letra"
  }

  @doc false
  def worker_labels, do: @worker_labels

  # Only the types that have jobs, largest first; a deep-linked type stays listed.
  defp worker_options(worker_counts, selected) do
    if selected && not List.keymember?(worker_counts, selected, 0),
      do: worker_counts ++ [{selected, 0}],
      else: worker_counts
  end

  defp worker_label(worker) do
    name = worker_name(worker)
    Map.get(@worker_labels, name, name)
  end

  defp unit(worker), do: if(is_map_key(@track_id_arg, worker), do: "faixas", else: "tarefas")

  # ── What a job is about: the track first, then the operation ───────────────

  # The preparation chain's order (`Beatgrid.Library.Preparation`); gain is
  # skipped for a file already within tolerance.
  @prepare_steps ~w(IntegrityCheckWorker LoudnessWorker GainApplyWorker AnalyzeWorker VocalReviewWorker MarkerAnalyzeWorker)

  # `title` is what the row leads with: the track or download when the job has
  # one, otherwise the operation itself with its scope as the secondary text.
  defp line(%Oban.Job{worker: worker, args: args} = job, tracks) do
    name = worker_name(worker)
    operation = operation(name, args)

    case subject(name, job, tracks) do
      %{title: title, artist: artist} -> %{title: title, artist: artist, operation: operation}
      nil -> %{title: operation, artist: nil, operation: summarize(name, args)}
    end
  end

  defp operation(name, %{"prepare" => true}) do
    case Enum.find_index(@prepare_steps, &(&1 == name)) do
      nil ->
        worker_label(name)

      index ->
        "Preparar faixa importada · etapa #{index + 1} de #{length(@prepare_steps)}: #{worker_label(name)}"
    end
  end

  defp operation(name, _args), do: worker_label(name)

  defp subject("DownloadWorker", %Oban.Job{args: args}, _tracks) do
    case args["title"] || args["url"] do
      nil -> nil
      title -> %{title: title, artist: nil}
    end
  end

  defp subject(_name, job, tracks) do
    case job_track_ids(job) do
      [id | _] ->
        Map.get(tracks, id, %{title: "faixa ##{String.slice(to_string(id), 0, 8)}", artist: nil})

      [] ->
        nil
    end
  end

  # ── Scope of a job that is not about one track (never a dump of arg keys) ──

  defp summarize("ExpandWorker", args), do: args["url"] || args["playlist_url"] || "playlist"
  defp summarize("EnrichWorker", args), do: enrich_summary(args)
  defp summarize("ReResolveWorker", args), do: "sugestão ##{args["suggestion_id"]}"
  defp summarize("ReevaluateWorker", args), do: reeval_summary(args)
  defp summarize("ClassifyWorker", %{"folder" => nil}), do: "faixas sem gênero"
  defp summarize("ClassifyWorker", %{"folder" => key}), do: "pasta #{folder_label(key)}"
  defp summarize("RecommendWorker", args), do: recommend_summary(args)
  defp summarize("ImportWorker", args), do: import_summary(args)
  defp summarize("DedupWorker", _args), do: "biblioteca inteira"
  defp summarize("ScanWorker", _args), do: "varredura da biblioteca"

  defp summarize("ReviewApplyWorker", %{"ids" => ids}),
    do: "#{length(ids)} sugestões selecionadas"

  defp summarize("UndoBatchWorker", %{"batch_id" => bid}),
    do: "lote ##{String.slice(to_string(bid), 0, 8)}"

  defp summarize(_worker, args), do: generic_summary(args)

  defp enrich_summary(%{"scope" => "pending"}), do: "todas as pendentes · Soundcharts"
  defp enrich_summary(%{"scope" => "rare"}), do: "faixas raras · IA e análise local"
  defp enrich_summary(_), do: "Soundcharts"

  defp reeval_summary(%{"scope" => "folder", "folder" => key}), do: "pasta: #{folder_label(key)}"
  defp reeval_summary(%{"scope" => "one", "id" => id}), do: "sugestão ##{id}"
  defp reeval_summary(%{"scope" => scope}), do: "escopo: #{reeval_scope(scope)}"
  defp reeval_summary(_), do: nil

  defp reeval_scope("unevaluated"), do: "ainda não avaliadas"
  defp reeval_scope("pending"), do: "pendentes"
  defp reeval_scope("rejected"), do: "rejeitadas"
  defp reeval_scope(other), do: to_string(other)

  defp recommend_summary(%{"scope" => "folder", "folder" => key}),
    do: "pasta: #{folder_label(key)}"

  defp recommend_summary(_), do: "repertório"

  defp import_summary(%{"items" => items}) when is_list(items), do: "#{length(items)} arquivo(s)"
  defp import_summary(_), do: "arquivos"

  defp generic_summary(args) do
    case args |> Map.drop(["batch_id"]) |> Map.values() |> Enum.filter(&is_binary/1) do
      [] -> nil
      vals -> Enum.join(vals, " · ")
    end
  end

  # ── Numbers and timing ─────────────────────────────────────────────────────

  # 5787 → "5.787"
  defp n(count) do
    count
    |> Integer.to_string()
    |> String.replace(~r/\B(?=(\d{3})+$)/, ".")
  end

  defp job_time(%Oban.Job{state: state, scheduled_at: at})
       when state in ["scheduled", "retryable"], do: at

  defp job_time(%Oban.Job{} = j) do
    j.completed_at || j.cancelled_at || j.discarded_at || j.attempted_at || j.scheduled_at ||
      j.inserted_at
  end

  defp ago(nil), do: "—"

  defp ago(%NaiveDateTime{} = ndt), do: ago(DateTime.from_naive!(ndt, "Etc/UTC"))

  defp ago(%DateTime{} = dt) do
    case DateTime.diff(DateTime.utc_now(), dt, :second) do
      s when abs(s) < 5 -> "agora"
      s when s < 0 -> "daqui a #{relative_duration(-s)}"
      s -> "há #{relative_duration(s)}"
    end
  end

  defp relative_duration(s) when s < 60, do: "#{s}s"
  defp relative_duration(s) when s < 3_600, do: "#{div(s, 60)}min"
  defp relative_duration(s) when s < 86_400, do: "#{div(s, 3_600)}h"
  defp relative_duration(s), do: "#{div(s, 86_400)}d"

  # A length of time: "48 min", "1h02".
  defp span(seconds) when seconds < 60, do: "#{max(seconds, 0)}s"
  defp span(seconds) when seconds < 3_600, do: "#{div(seconds, 60)} min"

  defp span(seconds) do
    minutes = seconds |> div(60) |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{div(seconds, 3_600)}h#{minutes}"
  end

  # ── Errors / extra detail ──────────────────────────────────────────────────

  defp full_url(%Oban.Job{args: args}), do: args["url"] || ""

  defp all_errors(%Oban.Job{errors: errors}) do
    Enum.map(errors, fn e ->
      attempt = e["attempt"] || "?"
      msg = e["error"] || inspect(e)
      "tentativa #{attempt}: #{msg}"
    end)
  end

  # ── State labels / colors ──────────────────────────────────────────────────

  defp state_label("available"), do: "Na fila"
  defp state_label("scheduled"), do: "Agendada"
  defp state_label("executing"), do: "Executando"
  defp state_label("retryable"), do: "Nova tentativa"
  defp state_label("suspended"), do: "Pausada"
  defp state_label("completed"), do: "Concluída"
  defp state_label("discarded"), do: "Descartada"
  defp state_label("cancelled"), do: "Cancelada"
  defp state_label(s), do: s

  defp state_class("completed"), do: "bg-green/15 text-green"
  defp state_class("executing"), do: "bg-primary/15 text-primary"
  defp state_class(s) when s in ["discarded", "cancelled"], do: "bg-coral/15 text-coral"
  defp state_class(s) when s in ["retryable", "suspended"], do: "bg-amber/15 text-amber"
  defp state_class(_), do: "bg-white/10 text-ink-muted"

  defp chip_class(true), do: "border-primary/60 bg-primary/15 text-ink"
  defp chip_class(false), do: "border-white/8 bg-input text-ink-muted hover:border-white/20"
end
