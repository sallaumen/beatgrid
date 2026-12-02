defmodule BeatgridWeb.RescueLive do
  @moduledoc "Reviews library integrity and restores backups and quarantined tracks."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Library.{Normalize, Tracks}
  alias Beatgrid.Rescue
  alias BeatgridWeb.TrackNavigation

  @census_reload_ms 300

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Rescue.subscribe()

    {:ok,
     socket
     |> assign(
       page_title: "Recuperação de arquivos",
       note: nil,
       query: "",
       availability: "all",
       damaged_query: "",
       census_timer: nil
     )
     |> load()}
  end

  defp load(socket) do
    assign(socket,
      progress: Rescue.progress(),
      damaged: Rescue.damaged(),
      quarantined: Rescue.quarantined()
    )
  end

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

  def handle_info(:reload_census, socket),
    do: {:noreply, socket |> assign(census_timer: nil) |> load()}

  def handle_info({:backups_restored, %{restored: restored, failed: failed}}, socket) do
    message =
      if failed == 0,
        do: "#{restored} faixa(s) restaurada(s) do backup.",
        else: "#{restored} restaurada(s); #{failed} falharam — veja cada linha."

    {:noreply, socket |> assign(note: nil) |> put_flash(:info, message) |> load()}
  end

  @impl true
  def handle_event("check_all", _params, socket) do
    {:ok, count} = Rescue.enqueue_check_all()

    note =
      if count > 0,
        do:
          "Verificação de #{count} faixa(s) enfileirada. O diagnóstico se atualiza conforme os resultados chegam.",
        else: "Nenhuma faixa nova entrou na fila de verificação."

    {:noreply, socket |> assign(note: note) |> load()}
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
         {:ok, _restored} ->
           socket
           |> put_flash(
             :info,
             "Faixa restaurada do backup. Confira o áudio antes de reaplicar o ganho em Manutenção."
           )
           |> load()

         {:error, reason} ->
           put_flash(socket, :error, restore_error(reason))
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

  def handle_event("unquarantine", %{"track" => id}, socket) do
    {:noreply,
     with_track(socket, id, fn track ->
       case Rescue.restore_from_quarantine(track) do
         {:ok, restored} ->
           socket
           |> put_flash(:info, "De volta da quarentena: #{restored.rel_path}")
           |> load()

         {:error, _reason} ->
           socket
           |> put_flash(
             :error,
             "Não consegui restaurar. Confira se o arquivo ainda está na quarentena e se a pasta de origem está acessível."
           )
           |> load()
       end
     end)}
  end

  defp patch_damaged(socket, query) do
    path = TrackNavigation.rescue_path(socket.assigns.query, socket.assigns.availability, query)
    push_patch(socket, to: path, replace: true)
  end

  defp restore_error(:no_backup), do: "Sem backup no disco para esta faixa."
  defp restore_error(_reason), do: "A restauração falhou — o arquivo de backup está íntegro?"

  defp count(progress, status), do: Map.get(progress, status, 0)

  defp title(track), do: track.tag_title || track.filename

  defp restorable_count(damaged), do: Enum.count(damaged, &is_binary(&1.backup_rel))

  defp quarantine_status(%{file?: false}), do: "missing"
  defp quarantine_status(%{restore_rel: nil}), do: "unknown"
  defp quarantine_status(_), do: "ready"

  defp quarantine_results(quarantined, query, availability) do
    query = Normalize.normalize(query)

    Enum.filter(quarantined, fn q ->
      (availability == "all" or quarantine_status(q) == availability) and
        matches_track?(q.track, q.restore_rel, query)
    end)
  end

  defp matches_track?(_track, _path, ""), do: true

  defp matches_track?(track, path, query) do
    [title(track), track.tag_artist, track.rel_path, path]
    |> Enum.join(" ")
    |> Normalize.normalize()
    |> String.contains?(query)
  end

  attr :damaged_query, :string, required: true
  attr :copy, :map, required: true
  attr :query, :string, required: true
  attr :availability, :string, required: true

  defp quarantine_copy(assigns) do
    %{track: track, restore_rel: destination} = assigns.copy

    assigns =
      assign(assigns,
        track: track,
        destination: destination,
        basename: Path.basename(track.rel_path),
        status: quarantine_status(assigns.copy)
      )

    ~H"""
    <li
      id={"arquivo-#{@track.id}"}
      phx-remove={JS.focus(to: "#quarentena:has(#arquivo-#{@track.id} button:focus)")}
      class="relative min-w-0 px-3 py-2.5"
    >
      <div class="min-w-0 sm:pe-32">
        <.link
          navigate={TrackNavigation.from_rescue(@track.id, @query, @availability, @damaged_query)}
          class="break-words text-body-lg font-semibold text-ink hover:text-primary-soft hover:underline"
        >{title(@track)}</.link>
        <span
          :if={@track.tag_artist not in [nil, ""]}
          class="ms-2 break-words text-body text-ink-secondary"
        >{@track.tag_artist}</span>
        <div class="mt-0.5 flex flex-wrap items-baseline gap-x-3 gap-y-1">
          <span class="min-w-0 break-words font-mono text-caption text-ink-muted [overflow-wrap:anywhere]">{@basename}</span>
          <span :if={@status == "ready"} class="text-caption text-ink-muted">Disponível para restaurar</span>
          <span :if={@status == "missing"} class="text-body-sm font-medium text-amber">Arquivo ausente na quarentena</span>
          <span :if={@status == "unknown"} class="text-body-sm text-ink-secondary">Pasta de origem desconhecida</span>
        </div>
      </div>
      <details
        id={"recovery-paths-#{@track.id}"}
        name="quarantine-paths"
        phx-mounted={JS.ignore_attributes("open")}
        class="group"
      >
        <summary
          aria-label={"Conferir caminhos de #{@basename}"}
          class="inline-flex min-h-8 cursor-pointer list-none items-center gap-1.5 rounded-sm px-1 text-body-sm font-medium text-primary-soft hover:text-ink sm:absolute sm:end-3 sm:top-2"
        >
          Conferir caminhos
          <.icon
            name="hero-chevron-down"
            class="size-3.5 shrink-0 group-open:rotate-180 motion-safe:transition-transform"
          />
        </summary>
        <div class="mt-2 border-t border-white/8 pt-2.5">
          <dl class="grid gap-x-4 gap-y-2 text-body sm:grid-cols-2">
            <div class="min-w-0">
              <dt class="text-caption text-ink-muted">Caminho na quarentena</dt>
              <dd class="break-words font-mono text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
                {@track.rel_path}
              </dd>
            </div>
            <div class="min-w-0">
              <dt class="text-caption text-ink-muted">Destino original</dt>
              <dd class="break-words font-mono text-body-sm text-ink [overflow-wrap:anywhere]">
                {@destination || "Origem desconhecida"}
              </dd>
            </div>
          </dl>
          <button
            :if={@status == "ready"}
            phx-click="unquarantine"
            phx-value-track={@track.id}
            data-confirm={"Restaurar “#{title(@track)}” de #{@track.rel_path} para a origem #{@destination}? Se o caminho estiver ocupado, o arquivo restaurado receberá outro nome."}
            aria-label={"Restaurar #{title(@track)} à origem: #{@destination}"}
            class="booth-feedback booth-press mt-2 inline-flex min-h-8 items-center rounded-md border border-primary/35 bg-primary/10 px-3 py-1.5 text-body-sm font-semibold text-primary-soft hover:bg-primary/15"
          >
            Restaurar à origem
          </button>
        </div>
      </details>
    </li>
    """
  end

  @impl true
  def render(assigns) do
    damaged_term = Normalize.normalize(assigns.damaged_query)

    assigns =
      assign(assigns,
        restorable_count: restorable_count(assigns.damaged),
        visible_damaged:
          Enum.filter(assigns.damaged, &matches_track?(&1.track, &1.backup_rel, damaged_term)),
        visible_quarantined:
          quarantine_results(assigns.quarantined, assigns.query, assigns.availability)
      )

    ~H"""
    <.app_shell flash={@flash} active={:resgate} socket={@socket} viewport>
      <div class="mx-auto w-full max-w-5xl px-3 py-5 sm:px-6 desk:flex desk:min-h-0 curation-workspace rescue-workspace desk:max-w-[1600px] desk:flex-1 desk:flex-col desk:gap-3 desk:px-4 desk:py-3">
        <header class="flex flex-wrap items-center justify-between gap-3 border-b border-white/8 pb-2 desk:shrink-0">
          <h1 class="text-title font-semibold tracking-tight">Recuperação de arquivos</h1>
          <nav
            aria-label="Categorias de recuperação"
            class="flex flex-wrap items-center gap-x-4 gap-y-1"
          >
            <a
              href="#arquivos-danificados"
              class="inline-flex min-w-0 items-center gap-1 rounded-sm py-1.5 text-body-sm font-medium text-ink-muted hover:text-ink"
            >
              <span>Arquivos com problema</span>
              <.icon name="hero-arrow-down-mini" class="size-4 shrink-0" />
            </a>
            <a
              href="#quarentena"
              class="inline-flex min-w-0 items-center gap-1 rounded-sm py-1.5 text-body-sm font-medium text-ink-muted hover:text-ink"
            >
              <span>Quarentena</span>
              <.icon name="hero-arrow-down-mini" class="size-4 shrink-0" />
            </a>
          </nav>
        </header>

        <div class="desk:grid desk:min-h-0 desk:flex-1 desk:grid-cols-[minmax(0,1fr)_minmax(0,1.65fr)] desk:gap-4">
          <div class="min-w-0 desk:flex desk:min-h-0 desk:flex-col desk:gap-3">
            <section
              class="mt-4 rounded-xl border border-white/8 bg-surface px-3 py-3 sm:px-4 desk:mt-0 desk:shrink-0"
              aria-labelledby="integrity-heading"
            >
              <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
                <h2 id="integrity-heading" class="text-heading font-semibold">
                  Integridade da biblioteca
                </h2>
                <button
                  phx-click="check_all"
                  class="booth-feedback booth-press inline-flex items-center gap-2 min-h-8 rounded-md border border-white/10 bg-input px-2.5 py-1 text-body-sm font-semibold text-ink-secondary hover:text-ink"
                >
                  <.icon name="hero-magnifying-glass" class="size-4" /> Verificar biblioteca
                </button>
              </div>
              <dl class="grid grid-cols-2 gap-x-3 gap-y-2 border-t border-white/8 pt-2 tabular-nums sm:grid-cols-4 desk:grid-cols-2 desk:min-[2000px]:grid-cols-4">
                <div class="flex flex-col justify-between gap-1">
                  <dt class="text-body-sm text-ink-muted">Íntegras</dt>
                  <dd class="font-mono text-[18px] font-semibold text-green">
                    {count(@progress, :ok)}
                  </dd>
                </div>
                <div class="flex flex-col justify-between gap-1">
                  <dt class="text-body-sm text-ink-muted">Arquivos ausentes</dt>
                  <dd class={[
                    "font-mono text-heading font-semibold",
                    if(count(@progress, :missing_file) > 0, do: "text-coral", else: "text-ink-muted")
                  ]}>
                    {count(@progress, :missing_file)}
                  </dd>
                </div>
                <div class="flex flex-col justify-between gap-1">
                  <dt class="text-body-sm text-ink-muted">Arquivos corrompidos</dt>
                  <dd class={[
                    "font-mono text-heading font-semibold",
                    if(count(@progress, :corrupt) > 0, do: "text-amber", else: "text-ink-muted")
                  ]}>
                    {count(@progress, :corrupt)}
                  </dd>
                </div>
                <div class="flex flex-col justify-between gap-1">
                  <dt class="text-body-sm text-ink-muted">Sem verificação</dt>
                  <dd class="font-mono text-[18px] font-semibold text-ink-secondary">
                    {count(@progress, :unchecked)}
                  </dd>
                </div>
              </dl>
            </section>

            <p
              :if={@note}
              role="status"
              class="mt-3 text-body text-ink-secondary desk:mt-0 desk:shrink-0"
            >
              {@note}
            </p>

            <section
              id="arquivos-danificados"
              tabindex="-1"
              class="mt-6 min-w-0 desk:mt-0 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
            >
              <div class="flex flex-wrap items-center justify-between gap-3 desk:shrink-0">
                <div>
                  <h2 class="text-[18px] font-semibold">
                    Arquivos ausentes ou corrompidos
                  </h2>
                  <p
                    :if={@damaged != [] && @restorable_count == 0}
                    class="mt-1 text-body text-ink-muted"
                  >
                    Nenhum backup disponível para esses arquivos.
                  </p>
                </div>
                <button
                  :if={@restorable_count > 0 && @damaged_query == ""}
                  phx-click="restore_all"
                  data-confirm={"Restaurar #{@restorable_count} faixa(s) a partir do backup pré-ganho? Depois confira o áudio antes de reaplicar o ganho em Manutenção."}
                  class="booth-feedback booth-press rounded-md border border-primary/35 bg-primary/10 px-3 py-2 text-body font-semibold text-primary hover:bg-primary/15"
                >
                  Restaurar todas com backup ({@restorable_count})
                </button>
              </div>

              <form
                :if={@damaged != [] or @damaged_query != ""}
                id="damaged-search"
                phx-change="filter_damaged"
                phx-submit="filter_damaged"
                role="search"
                aria-label="Localizar arquivo com problema"
                class="mt-3 shrink-0"
              >
                <label for="damaged-query" class="text-body-sm font-semibold text-ink-secondary">
                  Buscar nos arquivos com problema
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

              <div
                :if={@visible_damaged != []}
                role="region"
                aria-label="Lista de arquivos com problema"
                tabindex="0"
                class="mt-3 desk:relative desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:px-1"
              >
                <ul class="divide-y divide-white/6 rounded-xl border border-white/8 bg-surface">
                  <li
                    :for={d <- @visible_damaged}
                    id={"arquivo-#{d.track.id}"}
                    class="grid min-w-0 gap-3 px-4 py-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-start desk:grid-cols-1 desk:gap-2 desk:px-3"
                  >
                    <div class="min-w-0">
                      <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
                        <.link
                          navigate={
                            TrackNavigation.from_rescue(
                              d.track.id,
                              @query,
                              @availability,
                              @damaged_query
                            )
                          }
                          class="min-w-0 break-words text-body-lg font-semibold text-ink hover:text-primary hover:underline"
                        >
                          {title(d.track)}
                        </.link>
                        <span
                          :if={d.track.integrity_status == :missing_file}
                          class="text-body-sm font-medium text-coral"
                        >
                          Arquivo ausente
                        </span>
                        <span
                          :if={d.track.integrity_status == :corrupt}
                          class="text-body-sm font-medium text-amber"
                        >
                          Áudio corrompido
                        </span>
                      </div>
                      <dl class="mt-2 text-body">
                        <dt class="text-caption text-ink-muted">Caminho do arquivo</dt>
                        <dd class="break-words font-mono text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
                          {d.track.rel_path}
                        </dd>
                      </dl>
                      <details
                        :if={d.track.integrity_error not in [nil, ""]}
                        class="mt-2 text-body text-ink-secondary"
                      >
                        <summary class="cursor-pointer text-ink-muted">Diagnóstico</summary>
                        <p class="booth-panel mt-1 whitespace-pre-wrap break-words [overflow-wrap:anywhere]">
                          {d.track.integrity_error}
                        </p>
                      </details>
                    </div>
                    <button
                      :if={d.backup_rel}
                      phx-click="restore"
                      phx-value-track={d.track.id}
                      data-confirm={"Restaurar “#{title(d.track)}” do backup pré-ganho no caminho #{d.track.rel_path}?"}
                      aria-label={"Restaurar do backup: #{title(d.track)}"}
                      class="booth-feedback booth-press justify-self-start rounded-md border border-primary/35 bg-primary/10 px-3 py-2 text-body font-semibold text-primary hover:bg-primary/15 sm:justify-self-end desk:justify-self-start"
                    >
                      Restaurar do backup
                    </button>
                    <div
                      :if={is_nil(d.backup_rel)}
                      class="flex items-center gap-1.5 text-body-sm text-ink-secondary"
                    >
                      <.icon name="hero-information-circle" class="size-4 shrink-0 text-ink-muted" />
                      Sem backup
                    </div>
                  </li>
                </ul>
              </div>
            </section>
          </div>
          <section
            id="quarentena"
            tabindex="-1"
            class="mt-6 min-w-0 desk:mt-0 desk:flex desk:min-h-0 desk:flex-col"
          >
            <div class="flex flex-wrap items-center justify-between gap-2 desk:shrink-0">
              <h2 class="text-[18px] font-semibold">
                Quarentena
                <span class="font-mono text-body-lg text-ink-muted">({length(@quarantined)})</span>
              </h2>
              <.link navigate={~p"/dedup"} class="text-body-sm text-primary hover:underline">
                Revisar duplicatas
              </.link>
            </div>

            <form
              :if={@quarantined != []}
              id="quarantine-search"
              phx-change="filter_quarantine"
              phx-submit="filter_quarantine"
              class="mt-3 grid gap-2 sm:grid-cols-[minmax(0,1fr)_minmax(13rem,auto)] desk:shrink-0"
            >
              <div class="min-w-0">
                <label
                  for="quarantine-query"
                  class="mb-1 block text-body-sm font-semibold text-ink-secondary"
                >Buscar arquivo</label>
                <input
                  id="quarantine-query"
                  type="search"
                  name="query"
                  value={@query}
                  placeholder="Título, artista ou caminho"
                  phx-debounce="250"
                  class="w-full rounded-md border border-white/10 bg-input px-3 py-2 text-body"
                />
              </div>
              <div>
                <label
                  for="quarantine-availability"
                  class="mb-1 block text-body-sm font-semibold text-ink-secondary"
                >Disponibilidade</label>
                <select
                  id="quarantine-availability"
                  name="availability"
                  class="h-9 w-full rounded-md border border-white/10 bg-input px-3 text-body"
                >
                  <option
                    :for={
                      {value, label} <- [
                        {"all", "Todas"},
                        {"ready", "Com arquivo e origem"},
                        {"missing", "Arquivo ausente"},
                        {"unknown", "Origem desconhecida"}
                      ]
                    }
                    value={value}
                    selected={@availability == value}
                  >
                    {label}
                  </option>
                </select>
              </div>
            </form>
            <div
              :if={@quarantined != [] && (@query != "" or @availability != "all")}
              id="quarantine-filter-status"
              phx-remove={
                JS.focus(to: "#quarentena:has(#clear-quarantine-filter:focus) #quarantine-query")
              }
              class="mt-2 flex flex-wrap items-center justify-between gap-2 text-body-sm text-ink-muted desk:shrink-0"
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
            <p :if={@quarantined == []} class="mt-2 text-body text-ink-muted">Quarentena vazia.</p>
            <p
              :if={@quarantined != [] && @visible_quarantined == []}
              class="mt-3 text-body text-ink-muted"
            >
              Nenhuma faixa corresponde à busca e aos filtros.
            </p>

            <div
              :if={@visible_quarantined != []}
              role="region"
              aria-label="Arquivos na quarentena"
              phx-remove={JS.focus(to: "#quarentena:has([phx-click=unquarantine]:focus)")}
              tabindex="0"
              class="mt-3 desk:relative desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:px-1"
            >
              <ul class="divide-y divide-white/6 rounded-xl border border-white/8 bg-surface">
                <.quarantine_copy
                  :for={copy <- @visible_quarantined}
                  copy={copy}
                  damaged_query={@damaged_query}
                  query={@query}
                  availability={@availability}
                />
              </ul>
            </div>
          </section>
        </div>
      </div>
    </.app_shell>
    """
  end
end
