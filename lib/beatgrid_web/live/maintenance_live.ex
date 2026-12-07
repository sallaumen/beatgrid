defmodule BeatgridWeb.MaintenanceLive do
  @moduledoc "Library-wide audio preparation, metadata enrichment and database backups."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Backup, Dashboard, Integrations}
  alias Beatgrid.Dashboard.Preview
  alias BeatgridWeb.{MaintenanceNavigation, TrackNavigation}

  # A longer list is narrowed by the search field instead of being rendered whole.
  @preview_rows 200

  @commands %{
    "analyze_library" => :analyze_library,
    "analyze_loudness" => :analyze_loudness,
    "apply_gain" => :apply_gain,
    "map_markers" => :map_markers,
    "remap_markers" => :remap_markers,
    "transcribe_lyrics" => :transcribe_lyrics,
    "db_backup" => :db_backup,
    "enrich_youtube" => :enrich_youtube,
    "enrich_rare" => :enrich_rare
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Dashboard.subscribe_maintenance()

    {:ok, assign(socket, Dashboard.maintenance_snapshot())}
  end

  @impl true
  def handle_event("preview", %{"action" => action} = params, socket) do
    {:noreply,
     assign(socket, preview: Dashboard.preview(action, params["key"]), preview_query: "")}
  end

  def handle_event("close_preview", _params, socket),
    do: {:noreply, assign(socket, preview: nil)}

  def handle_event("search_preview", %{"q" => query}, socket),
    do: {:noreply, assign(socket, preview_query: query)}

  # The batch comes from the panel the DJ is reading, never from the click.
  def handle_event(
        "restore_gain_backup",
        _params,
        %{assigns: %{preview: %{action: "gain_batch", key: batch_id, commit: %{}}}} = socket
      ) do
    {:noreply,
     socket
     |> assign(preview: nil)
     |> apply_result(Dashboard.run({:restore_gain_backup, batch_id}))}
  end

  def handle_event("restore_gain_backup", _params, socket), do: {:noreply, socket}

  def handle_event("restore_gain_track", %{"op" => operation_id}, socket) do
    %{action: action, key: key} = socket.assigns.preview

    {:noreply,
     socket
     |> apply_result(Dashboard.run({:restore_gain_operation, operation_id}))
     |> assign(preview: Dashboard.preview(action, key))}
  end

  def handle_event("cancel_waiting", %{"run" => run}, socket),
    do: {:noreply, apply_result(socket, Dashboard.run({:cancel_waiting, run}))}

  def handle_event(event, _params, socket) when is_map_key(@commands, event) do
    {:noreply,
     socket
     |> assign(preview: nil)
     |> apply_result(Dashboard.run(Map.fetch!(@commands, event)))}
  end

  @impl true
  def handle_info({tick}, socket)
      when tick in [:analysis_tick, :loudness_tick, :markers_tick, :backup_tick, :youtube_tick] do
    {:noreply, apply_result(socket, Dashboard.refresh(tick))}
  end

  def handle_info(
        {event, %{batch_id: batch_id}} = outcome,
        %{assigns: %{pending_gain_undo: batch_id}} = socket
      )
      when event in [:batch_undone, :batch_undo_failed] do
    {:noreply,
     socket |> assign(pending_gain_undo: nil) |> apply_result(Dashboard.refresh(outcome))}
  end

  # An undo asked from another screen still changes the batches listed here.
  def handle_info({event, _other}, socket) when event in [:batch_undone, :batch_undo_failed],
    do: {:noreply, apply_result(socket, Dashboard.refresh(:loudness_tick))}

  def handle_info({:lyrics_changed, _track_id} = event, socket) do
    {:noreply, apply_result(socket, Dashboard.refresh(event))}
  end

  def handle_info({:enrich_progress, _payload} = event, socket) do
    {:noreply, apply_result(socket, Dashboard.refresh(event))}
  end

  defp apply_result(socket, {:ok, assigns}), do: assign(socket, assigns)
  defp apply_result(socket, :ignore), do: socket
  defp apply_result(socket, {:flash, level, message}), do: put_flash(socket, level, message)

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:manutencao} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto flex max-w-[1100px] desk:min-[120rem]:max-w-[112rem] flex-wrap items-center justify-between gap-3 px-3 py-3 sm:px-6">
          <div>
            <h1 class="text-title font-semibold">Manutenção</h1>
            <p class="text-body-sm text-ink-muted">Ações em toda a biblioteca</p>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.link
              id="maintenance-ajustes"
              navigate={~p"/ajustes"}
              class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >
              Ajustes
            </.link>
            <.link
              navigate={~p"/jobs"}
              class="booth-feedback booth-press inline-flex items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >
              Ver fila de tarefas <.icon name="hero-arrow-right-mini" class="size-4" />
            </.link>
          </div>
        </div>
      </header>

      <div
        id="maintenance-workspace"
        phx-hook=".MaintenanceAnchorFocus"
        class="mx-auto w-full max-w-[1100px] desk:min-[120rem]:max-w-[112rem] space-y-5 px-3 py-5 sm:px-6 desk:grid desk:min-h-0 desk:flex-1 desk:grid-cols-[12rem_minmax(0,1fr)] desk:min-[120rem]:grid-cols-1 desk:grid-rows-[minmax(0,1fr)] desk:gap-4 desk:space-y-0 desk:py-4"
      >
        <nav
          aria-label="Seções de manutenção"
          class="flex flex-wrap items-center gap-2 text-body-sm desk:min-h-0 desk:flex-col desk:flex-nowrap desk:min-[120rem]:hidden desk:items-stretch desk:overflow-y-auto desk:p-1"
        >
          <.section_link id="maintenance-audio" title="Preparação de áudio">
            Análise <span class="font-mono tabular-nums">{@analysis.analyzed}/{@analysis.total}</span>
            · Marcadores
            <span class="font-mono tabular-nums">{@markers.mapped}/{@markers.total}</span>
            · Letras <span class="font-mono tabular-nums">{@lyrics.transcribed}/{@lyrics.total}</span>
          </.section_link>
          <.section_link id="maintenance-volume" title="Volume">
            <span class="font-mono tabular-nums">{@gain_pending}</span> faixas elegíveis para ganho
          </.section_link>
          <.section_link id="maintenance-enrichment" title="Metadados">
            <span class="font-mono tabular-nums">{@youtube_pending}</span>
            importações · <span class="font-mono tabular-nums">{@rare_pending}</span>
            raras
          </.section_link>
          <.section_link id="maintenance-backup" title="Backup">
            {backup_label(@backup)}
          </.section_link>
        </nav>

        <div
          id="maintenance-sections"
          role="region"
          aria-label="Operações de manutenção"
          tabindex="0"
          class="min-w-0 space-y-5 desk:min-h-0 desk:overflow-y-auto desk:overscroll-y-contain desk:space-y-0 desk:p-1 desk:min-[120rem]:grid desk:min-[120rem]:grid-cols-2 desk:min-[120rem]:content-start desk:min-[120rem]:items-start desk:min-[120rem]:gap-4"
        >
          <.unplayable_notice :if={@unplayable != []} tracks={@unplayable} />
          <.group id="maintenance-audio" title="Preparação de áudio">
            <.operation
              title="Análise de áudio local (BPM, tom e batidas)"
              id="maintenance-analysis"
            >
              <.coverage_progress
                value={@analysis.analyzed}
                total={@analysis.total}
                label="com batidas"
              />
              <p class="text-body-sm text-ink-muted">
                BPM exato e as batidas de cada faixa, para os efeitos caírem no tempo da banda. Faixas analisadas antes
                disso voltam a contar como faltantes.
              </p>
              <.run_status run={@run_analysis} key="run_analysis" section="maintenance-analysis" />
              <p :if={@analysis_note} role="status" class="text-body-sm text-ink-muted">
                {@analysis_note}
              </p>
              <:actions>
                <.action
                  preview="analyze_library"
                  open={@preview}
                  disabled={@analysis.analyzed >= @analysis.total}
                >
                  Analisar faltantes ({max(@analysis.total - @analysis.analyzed, 0)})
                </.action>
              </:actions>
              <:detail>
                <.preview_panel
                  :if={preview_in?(@preview, "maintenance-analysis")}
                  preview={@preview}
                  query={@preview_query}
                />
              </:detail>
            </.operation>

            <.operation title="Marcadores de entrada, saída e seção" id="maintenance-markers">
              <.coverage_progress
                value={@markers.mapped}
                total={@markers.total}
                label="com marcadores"
                complete_label={false}
              />
              <dl
                id="marker-coverage"
                class="flex flex-wrap gap-x-4 gap-y-1 text-body-sm text-ink-muted"
              >
                <div
                  :for={
                    {label, count} <- [
                      {"Entrada", @marker_coverage.intro},
                      {"Seção", @marker_coverage.section},
                      {"Saída", @marker_coverage.outro},
                      {"Com manual", @marker_coverage.manual}
                    ]
                  }
                  class="flex items-baseline gap-1.5"
                >
                  <dt>{label}</dt>
                  <dd class="font-mono tabular-nums text-ink-secondary">{count}</dd>
                </div>
              </dl>
              <.run_status run={@run_markers} key="run_markers" section="maintenance-markers" />
              <p :if={@markers_note} role="status" class="text-body-sm text-ink-muted">
                {@markers_note}
              </p>
              <:actions>
                <.action preview="map_markers" open={@preview} disabled={@markers_unmapped == 0}>
                  Mapear faltantes ({@markers_unmapped})
                </.action>
                <.action preview="remap_markers" open={@preview} disabled={@markers_queue > 0}>
                  {if @markers_queue > 0, do: "Mapeamento em andamento…", else: "Remapear tudo"}
                </.action>
              </:actions>
              <:detail>
                <.preview_panel
                  :if={preview_in?(@preview, "maintenance-markers")}
                  preview={@preview}
                  query={@preview_query}
                />
              </:detail>
            </.operation>

            <.operation title="Letras (transcrição local)" id="maintenance-lyrics">
              <.coverage_progress
                value={@lyrics.transcribed}
                total={@lyrics.total}
                label="com letra"
              />
              <p class="max-w-prose text-body-sm text-ink-muted">
                O Whisper roda no computador, uma faixa por vez, e pausa enquanto algo toca. A letra fica pronta para a cabine.
              </p>
              <.run_status run={@run_lyrics} key="run_lyrics" section="maintenance-lyrics" />
              <p :if={@lyrics_note} role="status" class="text-body-sm text-ink-muted">
                {@lyrics_note}
              </p>
              <:actions>
                <.action
                  preview="transcribe_lyrics"
                  open={@preview}
                  disabled={@lyrics.transcribed >= @lyrics.total}
                >
                  Transcrever faltantes ({max(@lyrics.total - @lyrics.transcribed, 0)})
                </.action>
              </:actions>
              <:detail>
                <.preview_panel
                  :if={preview_in?(@preview, "maintenance-lyrics")}
                  preview={@preview}
                  query={@preview_query}
                />
              </:detail>
            </.operation>
          </.group>

          <.group id="maintenance-volume" title="Normalização de volume">
            <.operation title="Loudness (LUFS)" id="maintenance-loudness">
              <.coverage_progress value={@loudness.measured} total={@loudness.total} label="medidas" />
              <.run_status run={@run_loudness} key="run_loudness" section="maintenance-loudness" />
              <p :if={@loudness_note} role="status" class="text-body-sm text-ink-muted">
                {@loudness_note}
              </p>
              <:actions>
                <.action
                  preview="analyze_loudness"
                  open={@preview}
                  disabled={@loudness.measured >= @loudness.total}
                >
                  Medir loudness ({max(@loudness.total - @loudness.measured, 0)})
                </.action>
              </:actions>
              <:detail>
                <.loudness_overview :if={@volume.measured > 0} volume={@volume} open={@preview} />
                <.preview_panel
                  :if={preview_in?(@preview, "maintenance-loudness")}
                  preview={@preview}
                  query={@preview_query}
                />
              </:detail>
            </.operation>

            <.operation title="Ajuste de ganho" id="maintenance-gain">
              <p class="text-body text-ink-secondary">
                Faixas elegíveis: <.pending_count value={@gain_pending} />
              </p>
              <p class="max-w-prose text-body-sm text-ink-muted">
                O ganho altera os arquivos de áudio; uma cópia dos originais é guardada antes da alteração.
              </p>
              <.link
                navigate={~p"/ajustes?origem=volume" <> "#ajuste-value-target_lufs"}
                class="inline-flex items-center gap-1 text-body-sm text-primary hover:underline"
              >
                Alterar alvo de loudness <.icon name="hero-arrow-right-mini" class="size-4" />
              </.link>
              <.run_status run={@run_gain} key="run_gain" section="maintenance-gain" />
              <p :if={@gain_note} role="status" class="text-body-sm text-ink-muted">
                {@gain_note}
              </p>
              <:actions>
                <.action
                  preview="apply_gain"
                  open={@preview}
                  tone={:caution}
                  disabled={@gain_pending == 0}
                >
                  Aplicar ganho ({@gain_pending})
                </.action>
              </:actions>
              <:detail>
                <.preview_panel
                  :if={preview_in?(@preview, "maintenance-gain") and @preview.action == "apply_gain"}
                  preview={@preview}
                  query={@preview_query}
                />
                <.gain_batches
                  :if={@gain_batches != []}
                  batches={@gain_batches}
                  open={@preview}
                  pending={@pending_gain_undo}
                />
                <.preview_panel
                  :if={preview_in?(@preview, "maintenance-gain") and @preview.action == "gain_batch"}
                  preview={@preview}
                  query={@preview_query}
                />
              </:detail>
            </.operation>
          </.group>

          <.group id="maintenance-enrichment" title="Enriquecimento de metadados">
            <.operation title="Importações do YouTube" id="maintenance-youtube">
              <p class="text-body text-ink-secondary">
                Pendentes de enriquecimento: <.pending_count value={@youtube_pending} />
              </p>
              <p class="text-body-sm text-ink-muted">
                O enriquecimento usa a cota do Soundcharts e envia sugestões para a Revisão.
              </p>
              <.integration_gate key={:soundcharts} />
              <.enrich_progress :if={enrich_running?(@enrich)} progress={@enrich} />
              <.link
                navigate={~p"/importados"}
                class="text-body-sm text-primary underline-offset-2 hover:underline"
              >
                Conferir links e importações
              </.link>
              <:actions>
                <.action
                  event="enrich_youtube"
                  data-confirm="Enriquecer as importações pendentes usando a cota do Soundcharts?"
                  disabled={
                    enrich_running?(@enrich) or @youtube_pending == 0 or
                      not Integrations.configured?(:soundcharts)
                  }
                >
                  {if enrich_running?(@enrich),
                    do: "Enriquecendo…",
                    else: "Enriquecer pendentes (#{@youtube_pending})"}
                </.action>
              </:actions>
            </.operation>

            <.operation title="Faixas raras" id="maintenance-rare">
              <p class="text-body text-ink-secondary">
                Soundcharts não achou <.pending_count value={@rare_pending} /> faixa(s).
              </p>
              <p class="text-body-sm text-ink-muted">
                A análise local e a IA ajudam a classificá-las.
              </p>
              <.enrich_progress :if={enrich_running?(@enrich_rare)} progress={@enrich_rare} />
              <:actions>
                <.action
                  event="enrich_rare"
                  disabled={enrich_running?(@enrich_rare) or @rare_pending == 0}
                >
                  {if enrich_running?(@enrich_rare),
                    do: "Enriquecendo raras…",
                    else: "Enriquecer raras (#{@rare_pending})"}
                </.action>
              </:actions>
            </.operation>

            <p :if={@youtube_note} role="status" class="py-3 text-body-sm text-ink-muted">
              {@youtube_note}
            </p>
          </.group>

          <.group id="maintenance-backup" title="Backup da curadoria">
            <.operation title="Banco de dados" id="maintenance-database">
              <p class={["font-mono text-body-sm tabular-nums", backup_tone(@backup)]}>
                {backup_label(@backup)}
              </p>
              <p class="text-body-sm text-ink-muted">
                O backup diário (5h) guarda sets, marcadores manuais, avaliações e decisões de curadoria.
                As últimas <span class="font-mono tabular-nums">{@backup_keep}</span>
                cópias ficam em <code class="font-mono">_Backups/DB</code>.
              </p>
              <.link
                navigate={~p"/ajustes?origem=backup" <> "#ajuste-value-backup_keep"}
                class="inline-flex items-center gap-1 text-body-sm text-primary hover:underline"
              >
                Alterar quantidade de cópias mantidas
                <.icon name="hero-arrow-right-mini" class="size-4" />
              </.link>
              <.backup_history :if={@backups != []} copies={@backups} />
              <p :if={@backup_note} role="status" class="text-body-sm text-ink-muted">
                {@backup_note}
              </p>
              <:actions>
                <.action event="db_backup">Fazer backup agora</.action>
              </:actions>
            </.operation>
          </.group>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".MaintenanceAnchorFocus">
        export default {
          mounted() {
            this.onHashChange = () => this.syncSection(true)
            window.addEventListener("hashchange", this.onHashChange)
            // A LiveView redirect uses pushState and scrolls the hash after mount.
            requestAnimationFrame(() => this.syncSection(true))
          },
          updated() {
            // A PubSub patch may replace the default data attributes, but must
            // not switch the selected operation or move focus during progress.
            this.syncSection(false)
          },
          destroyed() {
            window.removeEventListener("hashchange", this.onHashChange)
          },
          syncSection(focusTarget) {
            const target = document.getElementById(window.location.hash.slice(1))
            const group = this.el.contains(target) && target.closest("[data-maintenance-group]")
            const selected = group?.id || "maintenance-audio"
            const changed = this.selectedId !== selected
            this.selectedId = selected

            this.el.querySelectorAll("[data-maintenance-group]").forEach(section => {
              section.dataset.selected = String(section.id === selected)
            })
            this.el.querySelectorAll("[data-maintenance-link]").forEach(link => {
              const current = link.dataset.maintenanceLink === selected
              link.dataset.selected = String(current)
              if (current) link.setAttribute("aria-current", "location")
              else link.removeAttribute("aria-current")
            })

            const pane = this.el.querySelector("#maintenance-sections")
            if (getComputedStyle(pane).overflowY === "auto") {
              if (changed) {
                pane.scrollTop = 0
                // Only a deliberate new hash context earns an arrival. A live
                // status refresh never re-adds the class or animates the ledger.
                if (focusTarget && group) {
                  this.el.querySelectorAll("[data-maintenance-body].booth-context").forEach(body => {
                    body.classList.remove("booth-context")
                  })
                  group.querySelector("[data-maintenance-body]")?.classList.add("booth-context")
                }
              }
              if (focusTarget && group) target.scrollIntoView({block: "nearest"})
            }
            if (focusTarget && group && target.tabIndex === -1) {
              target.focus({preventScroll: true})
            }
          }
        }
      </script>
    </.app_shell>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp section_link(assigns) do
    ~H"""
    <a
      href={"##{@id}"}
      data-maintenance-link={@id}
      data-selected={to_string(@id == "maintenance-audio")}
      class="booth-feedback booth-press rounded-md border border-white/10 px-3 py-1.5 text-ink-secondary hover:text-ink desk:block desk:py-2 desk:data-[selected=true]:border-primary/35 desk:data-[selected=true]:bg-primary/10 desk:data-[selected=true]:text-ink"
    >
      <span class="desk:block desk:text-body desk:font-semibold">{@title}</span>
      <span class="hidden desk:mt-1 desk:block desk:text-body-sm desk:text-ink-muted">
        {render_slot(@inner_block)}
      </span>
    </a>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp group(assigns) do
    ~H"""
    <section
      id={@id}
      aria-labelledby={"#{@id}-title"}
      data-maintenance-group
      data-selected={to_string(@id == "maintenance-audio")}
      tabindex="-1"
      class="scroll-mt-20 rounded-xl border border-white/8 bg-surface px-3 pt-3 sm:px-4 desk:hidden desk:min-[120rem]:block desk:scroll-mt-1 desk:data-[selected=true]:block"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1">
        <h2 id={"#{@id}-title"} class="text-heading font-semibold">{@title}</h2>
        <.tasks_link section={@id} title={@title} />
      </div>
      <div data-maintenance-body class="divide-y divide-white/8">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true
  slot :actions, required: true
  slot :detail, doc: "full-width content under the operation: lists, batches, the preview"

  defp operation(assigns) do
    ~H"""
    <div id={@id} tabindex="-1" class="py-3 desk:scroll-mt-1">
      <div class="grid grid-cols-1 gap-3 xl:grid-cols-[minmax(0,1fr)_minmax(0,20rem)] xl:items-start xl:gap-4">
        <div class="min-w-0 space-y-1">
          <h3 class="text-body-lg font-semibold">{@title}</h3>
          {render_slot(@inner_block)}
        </div>
        <div class="flex min-w-0 flex-wrap items-start gap-2 xl:justify-end desk:min-[120rem]:justify-start">
          {render_slot(@actions)}
          <.tasks_link section={@id} title={@title} />
        </div>
      </div>
      {render_slot(@detail)}
    </div>
    """
  end

  attr :section, :string, required: true
  attr :title, :string, required: true

  defp tasks_link(assigns) do
    assigns = assign(assigns, :href, MaintenanceNavigation.jobs_path(assigns.section))

    ~H"""
    <.link
      :if={@href}
      navigate={@href}
      aria-label={"Ver tarefas: #{@title}"}
      class="inline-flex min-h-9 items-center gap-1 text-body-sm text-primary underline-offset-2 hover:underline"
    >
      Ver tarefas <.icon name="hero-arrow-right-mini" class="size-4" />
    </.link>
    """
  end

  attr :event, :string, default: "preview"
  attr :preview, :string, default: nil, doc: "the action whose conference panel this opens"
  attr :key, :string, default: nil
  attr :open, :map, default: nil, doc: "the preview on screen, if any"
  attr :pending_label, :string, default: "Enfileirando…"
  attr :disabled, :boolean, default: false
  attr :tone, :atom, default: :normal
  attr :rest, :global
  slot :inner_block, required: true

  # A button that runs something says so while the request travels; one that only
  # opens the conference panel says it is expanded.
  defp action(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={@event}
      phx-value-action={@preview}
      phx-value-key={@key}
      phx-disable-with={if @preview, do: nil, else: @pending_label}
      aria-expanded={@preview && to_string(preview_open?(@open, @preview, @key))}
      aria-controls={@preview && "maintenance-preview"}
      disabled={@disabled}
      class={[
        "booth-feedback booth-press rounded-md border px-3 py-2 text-body-sm font-semibold disabled:opacity-40",
        if(@tone == :caution,
          do: "border-amber/30 bg-amber/10 text-amber hover:bg-amber/15",
          else: "border-white/10 bg-input text-ink-secondary hover:text-ink"
        )
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp preview_in?(nil, _section), do: false
  defp preview_in?(preview, section), do: preview.section == section

  defp preview_open?(%{action: action, key: key}, action, key), do: true
  defp preview_open?(_preview, _action, _key), do: false

  attr :value, :integer, required: true

  defp pending_count(assigns) do
    ~H"""
    <span class={[
      "font-mono font-semibold tabular-nums",
      if(@value > 0, do: "text-amber", else: "text-ink-secondary")
    ]}>
      {@value}
    </span>
    """
  end

  attr :value, :integer, required: true
  attr :total, :integer, required: true
  attr :label, :string, required: true
  attr :complete_label, :boolean, default: true

  defp coverage_progress(assigns) do
    ~H"""
    <p class="flex flex-wrap items-baseline gap-x-2 text-body-sm text-ink-muted">
      <span class="font-mono tabular-nums text-ink-secondary">{@value}/{@total}</span>
      {@label}
      <span :if={@complete_label && @total > 0 && @value == @total} class="text-green">
        Completo
      </span>
      <span :if={@total == 0}> · Sem faixas</span>
    </p>
    <div
      :if={@total > 0}
      role="progressbar"
      aria-label={"Faixas #{@label}"}
      aria-valuenow={@value}
      aria-valuemin="0"
      aria-valuemax={@total}
      class="h-1.5 max-w-sm rounded-full bg-white/5"
    >
      <div
        class={[
          "h-full rounded-full",
          if(@value == @total, do: "bg-green/15", else: "bg-primary")
        ]}
        style={"width:#{round(@value / @total * 100)}%"}
      >
      </div>
    </div>
    """
  end

  attr :tracks, :list, required: true

  defp unplayable_notice(assigns) do
    assigns =
      assign(assigns,
        count: length(assigns.tracks),
        missing?: Enum.all?(assigns.tracks, &(&1.note == "arquivo ausente")),
        rescue_path:
          case assigns.tracks do
            [track] -> TrackNavigation.rescue_path("", "all", track.title)
            _many -> ~p"/resgate"
          end
      )

    ~H"""
    <section
      id="maintenance-unplayable"
      aria-labelledby="maintenance-unplayable-title"
      class="rounded-xl border border-white/8 bg-surface px-3 py-3 sm:px-4 desk:mb-4 desk:min-[120rem]:col-span-2 desk:min-[120rem]:mb-0"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
        <h2 id="maintenance-unplayable-title" class="text-body-lg font-semibold">
          <span class="font-mono tabular-nums text-amber">{@count}</span>
          {if @count == 1, do: "faixa", else: "faixas"}
          {if @missing?, do: "sem arquivo no disco", else: "com arquivo ausente ou corrompido"}
          <span class="font-normal text-ink-muted">
            · fora de análise, letra, loudness e ganho
          </span>
        </h2>
        <.link
          navigate={@rescue_path}
          class="inline-flex min-h-9 items-center gap-1 text-body-sm text-primary underline-offset-2 hover:underline"
        >
          Abrir em Recuperação <.icon name="hero-arrow-right-mini" class="size-4" />
        </.link>
      </div>
      <.unplayable_track :if={@count == 1} track={hd(@tracks)} />
      <details :if={@count > 1} phx-mounted={JS.ignore_attributes("open")} class="mt-1">
        <summary class="inline-flex min-h-8 cursor-pointer items-center rounded-sm text-body-sm font-semibold text-primary-soft">
          Ver as {@count} faixas
        </summary>
        <ul class="divide-y divide-white/8">
          <li :for={track <- @tracks} :key={track.id}><.unplayable_track track={track} /></li>
        </ul>
      </details>
    </section>
    """
  end

  attr :track, :map, required: true

  defp unplayable_track(assigns) do
    ~H"""
    <p class="flex flex-wrap items-baseline gap-x-2 py-1 text-body-sm">
      <.link navigate={~p"/track/#{@track.id}"} class="font-semibold text-ink hover:underline">
        {@track.title}
      </.link>
      <span :if={@track.artist} class="text-ink-secondary">{@track.artist}</span>
      <span class="break-all font-mono text-ink-muted">{@track.rel_path}</span>
      <span class="text-amber">{@track.note}</span>
    </p>
    """
  end

  attr :run, :map, default: nil
  attr :key, :string, required: true
  attr :section, :string, required: true

  # Read from the job table on every tick, so a reload shows the same line.
  defp run_status(%{run: nil} = assigns), do: ~H""

  defp run_status(%{run: %{active: active}} = assigns) when active > 0 do
    ~H"""
    <div
      id={"#{@key}-status"}
      class="flex flex-wrap items-center gap-x-3 gap-y-1 text-body-sm text-ink-secondary"
    >
      <span>
        <span class="font-mono tabular-nums text-ink">{@run.done}/{@run.total}</span> feitas
      </span>
      <span :if={@run.failed > 0}>
        <span class="font-mono tabular-nums text-coral-soft">{@run.failed}</span>
        {if @run.failed == 1, do: "falhou", else: "falharam"}
      </span>
      <span :if={@run.eta_ms && not @run.paused?} class="text-ink-muted">
        restam cerca de <span class="font-mono tabular-nums">{Preview.duration(@run.eta_ms)}</span>
      </span>
      <span :if={@run.paused?} class="text-amber">
        Pausada: um set está tocando. Continua quando o player parar.
      </span>
      <button
        type="button"
        phx-click="cancel_waiting"
        phx-value-run={@key}
        phx-disable-with="Cancelando…"
        class="booth-feedback booth-press min-h-8 rounded-md border border-white/10 bg-input px-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
      >
        Cancelar restantes
      </button>
    </div>
    """
  end

  defp run_status(assigns) do
    assigns =
      assign(assigns, :failed_path, MaintenanceNavigation.failed_jobs_path(assigns.section))

    ~H"""
    <p
      id={"#{@key}-status"}
      class="flex flex-wrap items-baseline gap-x-2 gap-y-1 text-body-sm text-ink-muted"
    >
      Última execução
      <span class="font-mono tabular-nums text-ink-secondary">{run_window(@run)}</span>
      <span>
        <span class="font-mono tabular-nums text-ink-secondary">{@run.done}</span>
        {if @run.done == 1, do: "concluída", else: "concluídas"}
      </span>
      <span :if={@run.failed == 0}>sem falhas</span>
      <span :if={@run.failed > 0}>
        <span class="font-mono tabular-nums text-coral-soft">{@run.failed}</span>
        {if @run.failed == 1, do: "falha", else: "falhas"} ({failure_summary(@run.reasons)})
      </span>
      <.link
        :if={@run.failed > 0 and @failed_path}
        navigate={@failed_path}
        class="text-primary underline-offset-2 hover:underline"
      >
        Ver falhas
      </.link>
    </p>
    """
  end

  defp run_window(%{started_at: nil, finished_at: nil}), do: "—"
  defp run_window(%{started_at: nil, finished_at: finished}), do: stamp(finished)
  defp run_window(%{started_at: started, finished_at: nil}), do: stamp(started)

  defp run_window(%{started_at: started, finished_at: finished}) do
    elapsed = max(DateTime.diff(finished, started, :millisecond), 0)
    "#{stamp(started)} · #{Preview.duration(elapsed)}"
  end

  defp stamp(at), do: Calendar.strftime(at, "%d/%m %H:%M UTC")

  defp failure_summary(reasons) do
    Enum.map_join(reasons, ", ", fn {reason, count} -> "#{count} #{failure_label(reason)}" end)
  end

  defp failure_label(:file_missing), do: "arquivo ausente"
  defp failure_label(:preview_changed), do: "prévia mudou"
  defp failure_label(:track_not_found), do: "faixa removida"
  defp failure_label(:track_unavailable), do: "faixa fora da biblioteca"
  defp failure_label(:cancelled), do: "cancelada antes de começar"
  defp failure_label(_other), do: "outro erro"

  attr :preview, :map, required: true
  attr :query, :string, required: true

  defp preview_panel(assigns) do
    matches = filter_rows(assigns.preview.rows, assigns.query)

    assigns =
      assign(assigns,
        shown: Enum.take(matches, @preview_rows),
        hidden: max(length(matches) - @preview_rows, 0),
        excluded: Enum.take(assigns.preview.excluded, @preview_rows),
        total: length(assigns.preview.rows)
      )

    ~H"""
    <section
      id="maintenance-preview"
      aria-labelledby="maintenance-preview-title"
      tabindex="-1"
      phx-mounted={JS.focus()}
      phx-remove={JS.focus(to: "##{@preview.section}")}
      class="booth-panel mt-3 rounded-lg border border-white/10 bg-deep p-3"
    >
      <h4 id="maintenance-preview-title" class="text-body-lg font-semibold">
        {@preview.title}
        <span :if={@preview.commit} class="font-normal text-ink-muted">· conferência</span>
      </h4>
      <dl class="mt-2 grid grid-cols-[auto_minmax(0,1fr)] gap-x-4 gap-y-1 text-body-sm">
        <%= for {label, text} <- @preview.facts do %>
          <dt class="font-semibold text-ink-muted">{label}</dt>
          <dd class="text-ink-secondary">{text}</dd>
        <% end %>
      </dl>

      <form
        :if={@total > 8}
        id="maintenance-preview-search"
        phx-change="search_preview"
        phx-submit="search_preview"
        class="mt-3"
      >
        <input
          type="search"
          name="q"
          value={@query}
          phx-debounce="200"
          autocomplete="off"
          aria-label={"Buscar entre as #{@total} faixas"}
          placeholder={"Buscar entre as #{@total} faixas"}
          class="w-full rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm text-ink placeholder:text-ink-muted"
        />
      </form>

      <div
        :if={@total > 0}
        role="region"
        aria-label="Faixas atingidas"
        tabindex="0"
        class="mt-2 max-h-72 overflow-y-auto overscroll-y-contain rounded-md border border-white/8"
      >
        <.track_table columns={@preview.columns} rows={@shown} />
      </div>
      <p :if={@total > 0 and @shown == []} class="mt-2 text-body-sm text-ink-muted">
        Nenhuma faixa com esse nome.
      </p>
      <p :if={@hidden > 0} class="mt-1 text-body-sm text-ink-muted">
        Mais <span class="font-mono tabular-nums">{@hidden}</span>
        faixas fora da lista. Use a busca para chegar nelas.
      </p>

      <div :if={@preview.excluded != []} id="maintenance-preview-excluded" class="mt-3">
        <h5 class="text-body-sm font-semibold text-ink-secondary">
          Ficam de fora
          <span class="font-mono tabular-nums text-ink-muted">{length(@preview.excluded)}</span>
        </h5>
        <div class="mt-1 max-h-40 overflow-y-auto overscroll-y-contain rounded-md border border-white/8">
          <.track_table columns={@preview.columns} rows={@excluded} />
        </div>
      </div>

      <div class="mt-3 flex flex-wrap justify-end gap-2">
        <.action event="close_preview">{if @preview.commit, do: "Cancelar", else: "Fechar"}</.action>
        <.action
          :if={@preview.commit}
          event={@preview.commit.event}
          tone={@preview.commit.tone}
          id="maintenance-preview-commit"
        >
          {@preview.commit.label}
        </.action>
      </div>
    </section>
    """
  end

  defp filter_rows(rows, ""), do: rows

  defp filter_rows(rows, query) do
    needle = String.downcase(query)

    Enum.filter(rows, fn row ->
      [row.title, row.artist, row.folder]
      |> Enum.any?(&(is_binary(&1) and String.contains?(String.downcase(&1), needle)))
    end)
  end

  attr :columns, :list, required: true
  attr :rows, :list, required: true

  # The title is the flexible column; measures keep their width (Title-Never-Yields).
  defp track_table(assigns) do
    ~H"""
    <table class="w-full text-left text-body-sm">
      <thead class="text-ink-muted">
        <tr class="border-b border-white/8">
          <th scope="col" class="px-2 py-1.5 font-medium">Faixa</th>
          <th scope="col" class="hidden px-2 py-1.5 font-medium sm:table-cell">Pasta</th>
          <th
            :for={column <- @columns}
            scope="col"
            class="whitespace-nowrap px-2 py-1.5 text-right font-medium"
          >
            {column}
          </th>
          <th scope="col" class="px-2 py-1.5"><span class="sr-only">Situação</span></th>
        </tr>
      </thead>
      <tbody class="divide-y divide-white/6">
        <tr :for={row <- @rows} :key={row.id}>
          <td class="w-full px-2 py-1.5">
            <.link navigate={~p"/track/#{row.id}"} class="font-semibold text-ink hover:underline">
              {row.title}
            </.link>
            <span :if={row.artist} class="text-ink-muted">{row.artist}</span>
          </td>
          <td class="hidden whitespace-nowrap px-2 py-1.5 text-ink-muted sm:table-cell">
            {row.folder || "—"}
          </td>
          <td
            :for={cell <- row.cells}
            class="whitespace-nowrap px-2 py-1.5 text-right font-mono tabular-nums text-ink-secondary"
          >
            {cell}
          </td>
          <td class="whitespace-nowrap px-2 py-1.5 text-right">
            <span :if={row.note} class="text-amber">{row.note}</span>
            <button
              :if={row.restore}
              type="button"
              phx-click="restore_gain_track"
              phx-value-op={row.restore}
              phx-disable-with="Restaurando…"
              aria-label={"Restaurar o original de #{row.title}"}
              class="booth-feedback ms-2 min-h-8 rounded-sm px-1 text-primary underline-offset-2 hover:underline"
            >
              Restaurar original
            </button>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  attr :batches, :list, required: true
  attr :open, :map, default: nil
  attr :pending, :string, default: nil

  defp gain_batches(assigns) do
    assigns = assign(assigns, :applied, Enum.sum_by(assigns.batches, & &1.applied))

    ~H"""
    <div id="gain-batches" class="mt-3">
      <div class="flex flex-wrap items-baseline justify-between gap-x-3">
        <h4 class="text-body-lg font-semibold">Lotes de ganho</h4>
        <p class="text-body-sm text-ink-muted">
          <span class="font-mono tabular-nums text-ink-secondary">{@applied}</span>
          {if @applied == 1, do: "ajuste em vigor", else: "ajustes em vigor"}
        </p>
      </div>
      <div
        role="region"
        aria-label="Lotes de ganho, do mais recente ao mais antigo"
        tabindex="0"
        class="mt-1 max-h-64 overflow-y-auto overscroll-y-contain rounded-md border border-white/8"
      >
        <table class="w-full text-left text-body-sm">
          <thead class="text-ink-muted">
            <tr class="border-b border-white/8">
              <th scope="col" class="px-2 py-1.5 font-medium">Quando</th>
              <th scope="col" class="px-2 py-1.5 text-right font-medium">Faixas</th>
              <th scope="col" class="px-2 py-1.5 text-right font-medium">Variação</th>
              <th scope="col" class="px-2 py-1.5"><span class="sr-only">Abrir</span></th>
            </tr>
          </thead>
          <tbody class="divide-y divide-white/6">
            <tr :for={batch <- @batches} :key={batch.key} id={"gain-batch-#{batch.key}"}>
              <td class="w-full px-2 py-1.5">
                <span class="font-mono tabular-nums text-ink-secondary">{batch_when(batch)}</span>
                <span :if={length(batch.batch_ids) > 1} class="text-ink-muted">
                  ajustes de uma faixa
                </span>
                <span :if={batch.applied == 0} class="text-ink-muted">desfeito</span>
                <span :if={@pending == batch.key} class="text-amber">restaurando…</span>
              </td>
              <td class="whitespace-nowrap px-2 py-1.5 text-right font-mono tabular-nums text-ink-secondary">
                {batch.count}
              </td>
              <td class="whitespace-nowrap px-2 py-1.5 text-right font-mono tabular-nums text-ink-secondary">
                {gain_range(batch)}
              </td>
              <td class="whitespace-nowrap px-2 py-1.5 text-right">
                <button
                  type="button"
                  phx-click="preview"
                  phx-value-action="gain_batch"
                  phx-value-key={batch.key}
                  aria-expanded={to_string(preview_open?(@open, "gain_batch", batch.key))}
                  aria-controls="maintenance-preview"
                  aria-label={"Abrir o lote de #{batch_when(batch)}"}
                  class="booth-feedback min-h-8 rounded-sm px-1 text-primary underline-offset-2 hover:underline"
                >
                  Abrir
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp batch_when(%{batch_ids: [_single], at: at}), do: stamp(at)

  defp batch_when(%{since: since, at: at}) do
    days = Enum.uniq([Calendar.strftime(since, "%d/%m"), Calendar.strftime(at, "%d/%m")])
    Enum.join(days, " a ")
  end

  defp gain_range(%{min_db: nil}), do: "—"
  defp gain_range(%{min_db: db, max_db: db}), do: format_gain(db)
  defp gain_range(%{min_db: low, max_db: high}), do: "#{format_gain(low)} a #{format_gain(high)}"

  attr :volume, :map, required: true
  attr :open, :map, default: nil

  defp loudness_overview(assigns) do
    %{target: target, tolerance: tolerance, bars: bars} = assigns.volume
    {low, _count} = hd(bars)
    span = length(bars)
    peak = bars |> Enum.map(&elem(&1, 1)) |> Enum.max()

    assigns =
      assign(assigns,
        peak: max(peak, 1),
        target_left: percent(target - low, span),
        situations: [
          {"at_limit", "Ajustadas, no limite possível", "no alvo ou no teto de pico",
           assigns.volume.at_limit},
          {"stale", "Ajustadas para outro alvo", stale_hint(assigns.volume),
           assigns.volume.stale},
          {"no_useful_gain", "Sem ganho útil",
           "menos de #{decimal(tolerance)} dB até o alvo ou o teto",
           assigns.volume.no_useful_gain}
        ]
      )

    ~H"""
    <div id="loudness-overview" class="mt-3 grid gap-x-6 gap-y-3 lg:grid-cols-[minmax(0,1fr)_14rem]">
      <div class="min-w-0">
        <p class="text-body-sm text-ink-muted">
          Alvo
          <span class="font-mono tabular-nums text-ink-secondary">
            {decimal(@volume.target)} LUFS ± {decimal(@volume.tolerance)}
          </span>
          · faixas por dB de loudness integrado; em verde, as barras que tocam a tolerância
        </p>
        <div class="relative mt-2 h-24">
          <ol class="flex h-full items-end gap-px">
            <li :for={{db, count} <- @volume.bars} class="flex h-full flex-1 items-end">
              <span class="sr-only">{db} a {db + 1} LUFS: {count} faixas</span>
              <span
                aria-hidden="true"
                class={[
                  "block w-full rounded-t-xs",
                  if(in_band?(db, @volume), do: "bg-green", else: "bg-primary")
                ]}
                style={"height:#{bar_height(count, @peak)}%"}
              ></span>
            </li>
          </ol>
          <div
            aria-hidden="true"
            class="absolute inset-y-0 w-px bg-ink"
            style={"left:#{@target_left}%"}
          >
          </div>
        </div>
        <div aria-hidden="true" class="mt-1 flex font-mono text-caption tabular-nums text-ink-muted">
          <span :for={{db, _} <- @volume.bars} class="flex-1">{db}</span>
        </div>
      </div>
      <dl class="grid grid-cols-[minmax(0,1fr)_auto] content-start gap-x-3 gap-y-1 text-body-sm">
        <dt class="text-ink-muted">No alvo (± {decimal(@volume.tolerance)} dB)</dt>
        <dd class="text-right font-mono tabular-nums text-green">{@volume.on_target}</dd>
        <dt class="text-ink-muted">Abaixo do alvo</dt>
        <dd class="text-right font-mono tabular-nums text-ink-secondary">{@volume.below}</dd>
        <dt class="text-ink-muted">Acima do alvo</dt>
        <dd class="text-right font-mono tabular-nums text-ink-secondary">{@volume.above}</dd>
        <dt class="text-ink-muted">Mais baixa</dt>
        <dd class="text-right font-mono tabular-nums text-ink-secondary">
          {decimal(@volume.lowest)}
        </dd>
        <dt class="text-ink-muted">Mais alta</dt>
        <dd class="text-right font-mono tabular-nums text-ink-secondary">
          {decimal(@volume.highest)}
        </dd>
      </dl>
      <table id="gain-situations" class="w-full text-left text-body-sm lg:col-span-2">
        <caption class="pb-1 text-left font-semibold text-ink-secondary">Situação do ganho</caption>
        <tbody class="divide-y divide-white/6 border-t border-white/8">
          <tr :for={{key, label, hint, count} <- @situations} :key={key} id={"gain-situation-#{key}"}>
            <th scope="row" class="w-full px-2 py-1.5 font-normal">
              <span class={if key == "stale" and count > 0, do: "text-amber", else: "text-ink"}>
                {label}
              </span>
              <span class="text-ink-muted">{hint}</span>
            </th>
            <td class="whitespace-nowrap px-2 py-1.5 text-right font-mono tabular-nums text-ink-secondary">
              {count}
            </td>
            <td class="whitespace-nowrap px-2 py-1.5 text-right">
              <button
                type="button"
                phx-click="preview"
                phx-value-action="gain_situation"
                phx-value-key={key}
                disabled={count == 0}
                aria-expanded={to_string(preview_open?(@open, "gain_situation", key))}
                aria-controls="maintenance-preview"
                aria-label={"Ver faixas: #{label}"}
                class="booth-feedback min-h-8 rounded-sm px-1 text-primary underline-offset-2 hover:underline disabled:text-ink-muted disabled:no-underline"
              >
                Ver faixas
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp stale_hint(%{stale: 0}), do: "nenhuma defasada pelo alvo de hoje"

  defp stale_hint(%{stale: stale, stale_up: up, tolerance: tolerance}),
    do: "hoje #{up} subiriam e #{stale - up} desceriam #{decimal(tolerance)} dB ou mais"

  defp in_band?(db, %{target: target, tolerance: tolerance}),
    do: db < target + tolerance and db + 1 > target - tolerance

  defp percent(value, span), do: (value / span * 100) |> max(0.0) |> min(100.0) |> Float.round(2)

  # A bar with a single track still shows: two percent of the tallest one.
  defp bar_height(0, _peak), do: 0
  defp bar_height(count, peak), do: max(round(count / peak * 100), 2)

  defp decimal(nil), do: "—"

  defp decimal(value), do: to_string(Float.round(value * 1.0, 1))

  attr :progress, :map, required: true

  defp enrich_progress(assigns) do
    ~H"""
    <div role="status" class="max-w-sm space-y-1 text-body-sm text-ink-secondary">
      <p>{enrich_label(@progress)}</p>
      <div aria-hidden="true" class="h-1.5 rounded-full bg-white/5">
        <div
          class="h-full rounded-full bg-primary"
          style={"width:#{enrich_pct(@progress)}%"}
        />
      </div>
    </div>
    """
  end

  attr :copies, :list, required: true

  defp backup_history(assigns) do
    ~H"""
    <details
      id="backup-history"
      phx-mounted={JS.ignore_attributes("open")}
      phx-remove={JS.focus(to: "#maintenance-database:has(#backup-history:focus-within)")}
      class="mt-2 min-w-0 border-t border-white/8 pt-2"
    >
      <summary
        id="backup-history-toggle"
        class="flex min-h-8 cursor-pointer list-none items-center gap-2 rounded-sm px-1 text-body-sm font-semibold text-primary-soft"
      >
        <.icon name="hero-clock" class="size-4 shrink-0" /> Histórico de backups
        <span class="ms-auto font-mono text-caption tabular-nums text-ink-muted">
          {length(@copies)} {if length(@copies) == 1, do: "cópia", else: "cópias"}
        </span>
      </summary>
      <ol
        aria-label="Backups da curadoria, do mais recente ao mais antigo"
        class="mt-1 divide-y divide-white/8"
      >
        <li :for={copy <- @copies} :key={copy.name}>
          <.backup_copy copy={copy} />
        </li>
      </ol>
    </details>
    """
  end

  attr :copy, :map, required: true

  defp backup_copy(assigns) do
    assigns =
      assign(assigns, :id, "backup-copy-" <> Base.url_encode64(assigns.copy.name, padding: false))

    ~H"""
    <details
      id={@id}
      name="backup-commands"
      phx-remove={JS.focus(to: "#backup-history:has(##{@id}:focus-within) > #backup-history-toggle")}
      phx-mounted={JS.ignore_attributes("open")}
      class="group"
    >
      <summary
        aria-label={"Comando para restaurar #{@copy.name}"}
        class="grid min-h-9 cursor-pointer list-none grid-cols-[minmax(0,1fr)_auto] items-center gap-x-2 rounded-sm px-1 py-1.5 hover:bg-input"
      >
        <span class="break-all font-mono text-body-sm text-ink">{@copy.name}</span>
        <.icon
          name="hero-chevron-down"
          class="row-span-2 size-3.5 text-ink-muted group-open:rotate-180 motion-safe:transition-transform"
        />
        <span class="flex flex-wrap items-baseline gap-x-2 font-mono text-caption tabular-nums text-ink-muted">
          <time datetime={DateTime.to_iso8601(@copy.at)}>{Calendar.strftime(
            @copy.at,
            "%d/%m/%Y %H:%M UTC"
          )}</time>
          <span>{backup_size(@copy.size)}</span>
        </span>
      </summary>
      <div class="booth-panel space-y-2 px-1 pb-2">
        <p class="text-body-sm text-amber">
          Pare o Beatgrid antes de restaurar. O comando substitui os objetos do banco pelos dados desta cópia.
        </p>
        <label for={"#{@id}-command"} class="block text-caption font-semibold text-ink-muted">Comando de restauração</label>
        <textarea
          id={"#{@id}-command"}
          readonly
          spellcheck="false"
          rows="3"
          class="block w-full resize-y rounded-md border border-white/8 bg-input p-2 font-mono text-body-sm text-ink-secondary [field-sizing:content]"
        >{Backup.restore_command(@copy)}</textarea>
      </div>
    </details>
    """
  end

  defp backup_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp backup_size(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KiB"
  defp backup_size(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MiB"

  defp backup_label(nil), do: "Nenhum backup criado"

  defp backup_label(%{at: at, size: size}) do
    hours = DateTime.diff(DateTime.utc_now(), at, :hour)
    age = if hours < 1, do: "agora há pouco", else: "há #{hours}h"
    "Último backup #{age} · #{backup_size(size)}"
  end

  defp backup_tone(nil), do: "text-amber"

  defp backup_tone(%{at: at}) do
    if DateTime.diff(DateTime.utc_now(), at, :hour) > 48, do: "text-amber", else: "text-ink-muted"
  end

  defp enrich_running?(%{status: status}),
    do: status in [:queued, :running, :refining, :finishing]

  defp enrich_running?(nil), do: false

  defp enrich_label(%{status: :queued}), do: "Enriquecendo · na fila"

  defp enrich_label(%{status: :refining, done: d, total: t}),
    do: "Refinando títulos com IA #{d}/#{t}"

  defp enrich_label(%{scope: "rare", status: :running, done: d, total: t}),
    do: "Classificando faixas raras #{d}/#{t}"

  defp enrich_label(%{status: :running, done: d, total: t}),
    do: "Buscando no Soundcharts #{d}/#{t}"

  defp enrich_label(%{status: :finishing}), do: "Reavaliando e classificando com IA"
  defp enrich_label(_enrich), do: "Enriquecendo…"

  defp enrich_pct(%{status: :finishing}), do: 100
  defp enrich_pct(%{done: d, total: t}) when is_integer(t) and t > 0, do: round(d / t * 100)
  defp enrich_pct(_enrich), do: 0
end
