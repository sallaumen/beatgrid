defmodule BeatgridWeb.MaintenanceLive do
  @moduledoc "Library-wide audio preparation, metadata enrichment and database backups."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Backup, Dashboard, Integrations}
  alias BeatgridWeb.MaintenanceNavigation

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
  def handle_event("restore_gain_backup", _params, socket) do
    {:noreply,
     apply_result(socket, Dashboard.run({:restore_gain_backup, socket.assigns.gain_undo_batch}))}
  end

  def handle_event(event, _params, socket) when is_map_key(@commands, event) do
    {:noreply, apply_result(socket, Dashboard.run(Map.fetch!(@commands, event)))}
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

  def handle_info(
        {event, %{batch_id: batch_id}},
        %{assigns: %{gain_undo_batch: batch_id}} = socket
      )
      when event in [:batch_undone, :batch_undo_failed] do
    {:noreply, apply_result(socket, Dashboard.refresh(:loudness_tick))}
  end

  def handle_info({event, _other}, socket) when event in [:batch_undone, :batch_undo_failed],
    do: {:noreply, socket}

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
              <p :if={@analysis_note} role="status" class="text-body-sm text-ink-muted">
                {@analysis_note}
              </p>
              <:actions>
                <.action
                  event="analyze_library"
                  disabled={@analysis.analyzed >= @analysis.total}
                >
                  Analisar faltantes ({max(@analysis.total - @analysis.analyzed, 0)})
                </.action>
              </:actions>
            </.operation>

            <.operation title="Marcadores de entrada, saída e seção" id="maintenance-markers">
              <.coverage_progress
                value={@markers.mapped}
                total={@markers.total}
                label="com marcadores"
              />
              <p :if={@markers_queue > 0} class="text-body-sm text-ink-secondary">
                <span class="font-mono tabular-nums">{@markers_queue}</span> na fila
              </p>
              <p :if={@markers_note} role="status" class="text-body-sm text-ink-muted">
                {@markers_note}
              </p>
              <:actions>
                <.action event="map_markers" disabled={@markers_unmapped == 0}>
                  Mapear faltantes ({@markers_unmapped})
                </.action>
                <.action
                  event="remap_markers"
                  disabled={@markers_queue > 0}
                  data-confirm="Remapear todas as faixas? Os marcadores manuais serão preservados e os automáticos serão recalculados."
                >
                  {if @markers_queue > 0, do: "Mapeamento em andamento…", else: "Remapear tudo"}
                </.action>
              </:actions>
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
              <p :if={@lyrics_note} role="status" class="text-body-sm text-ink-muted">
                {@lyrics_note}
              </p>
              <:actions>
                <.action
                  event="transcribe_lyrics"
                  disabled={@lyrics.transcribed >= @lyrics.total}
                >
                  Transcrever faltantes ({max(@lyrics.total - @lyrics.transcribed, 0)})
                </.action>
              </:actions>
            </.operation>
          </.group>

          <.group id="maintenance-volume" title="Normalização de volume">
            <.operation title="Loudness (LUFS)" id="maintenance-loudness">
              <.coverage_progress value={@loudness.measured} total={@loudness.total} label="medidas" />
              <p :if={@loudness_note} role="status" class="text-body-sm text-ink-muted">
                {@loudness_note}
              </p>
              <:actions>
                <.action event="analyze_loudness" disabled={@loudness.measured >= @loudness.total}>
                  Medir loudness ({max(@loudness.total - @loudness.measured, 0)})
                </.action>
              </:actions>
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
              <p :if={@gain_note} role="status" class="text-body-sm text-ink-muted">
                {@gain_note}
              </p>
              <:actions>
                <.action
                  event="apply_gain"
                  tone={:caution}
                  disabled={@gain_pending == 0}
                  data-confirm={"Aplicar ganho às #{@gain_pending} faixas elegíveis? Os originais serão guardados antes da alteração."}
                >
                  Aplicar ganho ({@gain_pending})
                </.action>
                <.action
                  :if={@gain_undo_batch}
                  event="restore_gain_backup"
                  pending_label="Restaurando…"
                  data-confirm="Restaurar as faixas do último lote de ganho que ainda têm backup disponível?"
                >
                  Desfazer último ajuste de ganho
                </.action>
              </:actions>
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

  defp operation(assigns) do
    ~H"""
    <div
      id={@id}
      tabindex="-1"
      class="grid grid-cols-1 gap-3 py-3 xl:grid-cols-[minmax(0,1fr)_minmax(0,20rem)] xl:items-start xl:gap-4 desk:scroll-mt-1"
    >
      <div class="min-w-0 space-y-1">
        <h3 class="text-body-lg font-semibold">{@title}</h3>
        {render_slot(@inner_block)}
      </div>
      <div class="flex min-w-0 flex-wrap items-start gap-2 xl:justify-end desk:min-[120rem]:justify-start">
        {render_slot(@actions)}
        <.tasks_link section={@id} title={@title} />
      </div>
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

  attr :event, :string, required: true
  attr :pending_label, :string, default: "Enfileirando…"
  attr :disabled, :boolean, default: false
  attr :tone, :atom, default: :normal
  attr :rest, :global
  slot :inner_block, required: true

  defp action(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={@event}
      phx-disable-with={@pending_label}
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

  defp coverage_progress(assigns) do
    ~H"""
    <p class="flex flex-wrap items-baseline gap-x-2 text-body-sm text-ink-muted">
      <span class="font-mono tabular-nums text-ink-secondary">{@value}/{@total}</span>
      {@label}
      <span :if={@total > 0 && @value == @total} class="text-green">Completo</span>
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
