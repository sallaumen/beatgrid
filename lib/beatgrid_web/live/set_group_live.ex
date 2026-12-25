defmodule BeatgridWeb.SetGroupLive do
  @moduledoc "Linked planning and explicit handoff to an isolated performance."
  use BeatgridWeb, :live_view
  import BeatgridWeb.UI
  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias Beatgrid.SetGroups.Plan
  alias BeatgridWeb.{GroupPicker, SetChoices}

  @impl true
  def mount(_, _, socket) do
    if connected?(socket) do
      Sets.subscribe_names()
      SetGroups.subscribe()
      GroupSessions.subscribe()
    end

    {:ok,
     assign(socket, page_title: "Grupos de sets", subscribed_sets: MapSet.new(), notice: nil)}
  end

  @impl true
  def handle_params(params, _, socket) do
    source = if !params["id"], do: source_set(params["set"])
    socket = assign(socket, panel: :tracks, saved: false, source: source)
    {:noreply, load(socket, params["id"], params["bloco"])}
  end

  defp source_set(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Sets.get(uuid)
      :error -> nil
    end
  end

  defp source_set(_), do: nil

  defp load(socket, id, block_id) do
    socket =
      assign(socket,
        groups: [],
        plan: nil,
        selected: nil,
        sessions: [],
        comparison: nil,
        notice: nil
      )

    case id && SetGroups.plan(id) do
      nil when is_nil(id) ->
        groups = SetGroups.choices()

        socket
        |> assign(:groups, groups)
        |> SetChoices.subscribe(groups |> Enum.flat_map(& &1.sources) |> Enum.uniq())

      nil ->
        socket
        |> put_flash(:error, "Grupo não encontrado.")
        |> push_patch(to: ~p"/grupos", replace: true)

      plan ->
        selected = Enum.find(plan.blocks, &(&1.id == block_id)) || List.first(plan.blocks)

        socket
        |> assign(
          plan: plan,
          selected: selected,
          sets: Sets.list(),
          sessions: GroupSessions.list(id)
        )
        |> SetChoices.refresh()
        |> SetChoices.subscribe(Enum.map(plan.blocks, & &1.set_id))
    end
  end

  defp refresh(%{assigns: a} = socket),
    do: load(socket, a.plan && a.plan.group.id, a.selected && a.selected.id)

  @impl true
  def handle_info(
        {:group_sessions_changed, id},
        %{assigns: %{plan: %{group: %{id: id}}}} = socket
      ) do
    {:noreply, assign(socket, sessions: GroupSessions.list(id), comparison: nil)}
  end

  def handle_info({:group_sessions_changed, _}, socket), do: {:noreply, socket}

  def handle_info({event, id}, %{assigns: %{source: %{id: id}}} = socket)
      when event in [:set_renamed, :set_list_changed] do
    {:noreply, socket |> assign(:source, source_set(id)) |> refresh()}
  end

  def handle_info({event, _}, socket)
      when event in [
             :group_changed,
             :set_changed,
             :set_renamed,
             :set_list_changed,
             :set_style_changed
           ],
      do: {:noreply, refresh(socket)}

  @impl true
  def handle_event("view_queues", _, socket),
    do: {:noreply, assign(socket, saved: !socket.assigns.saved, comparison: nil)}

  def handle_event("compare_queue", %{"id" => id}, %{assigns: %{comparison: %{id: id}}} = socket),
    do: {:noreply, assign(socket, :comparison, nil)}

  def handle_event("compare_queue", %{"id" => id}, %{assigns: %{saved: true} = a} = socket) do
    with true <- Enum.any?(a.sessions, &(&1.id == id)),
         socket = SetChoices.subscribe(socket, [id]),
         %{group_id: group_id} = session when group_id == a.plan.group.id <- GroupSessions.get(id) do
      saved = GroupSessions.entries(session) |> Enum.map(& &1.track)
      comparison = %{id: id, difference: Plan.first_difference(a.plan.blocks, saved)}
      {:noreply, socket |> assign(:comparison, comparison) |> push_event("group:compared", %{})}
    else
      _ -> {:noreply, refresh(socket)}
    end
  end

  def handle_event("compare_queue", _, socket), do: {:noreply, socket}

  def handle_event("repeats", _, socket) do
    open? = socket.assigns.panel != :repeats
    panel = if open?, do: :repeats, else: :tracks

    {:noreply,
     socket |> assign(panel: panel, notice: nil) |> push_event("group:repeats", %{open: open?})}
  end

  def handle_event(event, _, socket) when event in ["review", "styles"] do
    panel = if event == "review", do: :review, else: :styles
    panel = if socket.assigns.panel == panel, do: :tracks, else: panel
    {:noreply, socket |> assign(panel: panel, notice: nil) |> push_event("group:detail", %{})}
  end

  def handle_event("new", %{"name" => name}, socket) do
    result =
      case socket.assigns.source do
        nil -> SetGroups.create(name, :planner)
        source -> SetGroups.create_with_set(name, source.id, :planner)
      end

    case result do
      {:ok, group} -> {:noreply, push_patch(socket, to: ~p"/grupos/#{group.id}")}
      _ -> invalid(socket)
    end
  end

  def handle_event(
        "add_source",
        %{"source" => source, "group" => group},
        %{assigns: %{source: %{id: source}, groups: groups}} = socket
      ) do
    with true <- Enum.any?(groups, &(&1.id == group)),
         {:ok, linked} <- SetGroups.link(group, source, nil, :planner) do
      {:noreply, push_patch(socket, to: block_path(group, List.last(linked.blocks)["id"]))}
    else
      _ -> invalid(socket)
    end
  end

  def handle_event("open_group", %{"group" => id}, socket) do
    if Enum.any?(socket.assigns.groups, &(&1.id == id)),
      do: start_group(socket, id),
      else: invalid(socket)
  end

  def handle_event(
        "link",
        %{"group" => id, "source" => source, "minutes" => minutes},
        %{assigns: %{plan: %{group: %{id: id}}}} = socket
      ) do
    case SetGroups.link(id, source, minutes(minutes), :planner) do
      {:ok, group} ->
        socket = push_event(socket, "group:linked", %{})
        {:noreply, push_patch(socket, to: block_path(id, List.last(group.blocks)["id"]))}

      _ ->
        invalid(socket)
    end
  end

  def handle_event("start", %{"group" => id}, %{assigns: %{plan: %{group: %{id: id}}}} = socket) do
    start_group(socket, id)
  end

  def handle_event(
        event,
        %{"group" => id} = params,
        %{assigns: %{plan: %{group: %{id: id}}}} = socket
      ) do
    case edit(event, id, params) do
      {:ok, group} when event == "unlink" ->
        next = after_unlink(socket.assigns, group)
        to = if next, do: block_path(id, next["id"]), else: ~p"/grupos/#{id}"
        {:noreply, push_patch(socket, to: to, replace: true)}

      {:ok, _} when event == "style" and socket.assigns.panel == :review ->
        index = Enum.find_index(socket.assigns.plan.unclassified, &(&1.id == params["track"]))

        {:noreply,
         socket
         |> refresh()
         |> assign(:notice, feedback(event))
         |> push_event("group:next-style", %{index: index})}

      {:ok, _} when event == "rename" ->
        {:noreply, socket |> refresh() |> push_event("group:renamed", %{})}

      {:ok, _} ->
        {:noreply, socket |> refresh() |> assign(:notice, feedback(event))}

      _ ->
        invalid(socket)
    end
  end

  def handle_event(_, _, socket), do: invalid(socket)

  defp start_group(socket, id) do
    case GroupSessions.start(id, :planner) do
      {:ok, session} ->
        {:noreply, push_navigate(socket, to: ~p"/discotecagem?set=#{session.id}")}

      _ ->
        {:noreply,
         socket
         |> refresh()
         |> put_flash(:error, "Confira os blocos vazios ou indisponíveis e tente de novo.")}
    end
  end

  defp after_unlink(%{selected: selected, plan: plan}, group) do
    index = Enum.find_index(plan.blocks, &(&1.id == selected.id))

    Enum.find(group.blocks, &(&1["id"] == selected.id)) ||
      Enum.at(group.blocks, index, List.last(group.blocks))
  end

  defp edit("move", id, p), do: SetGroups.move(id, p["block"], minutes(p["to"]), :planner)

  defp edit("target", id, p),
    do: SetGroups.target(id, p["block"], minutes(p["minutes"]), :planner)

  defp edit("unlink", id, p), do: SetGroups.unlink(id, p["block"], :planner)

  defp edit("style", id, %{"track" => track, "style" => name}),
    do: SetGroups.style(id, track, name, :planner)

  defp edit("rename", id, %{"name" => name}), do: SetGroups.rename(id, name, :planner)
  defp edit(_, _, _), do: :error

  defp feedback("move"), do: "Ordem salva"
  defp feedback("style"), do: "Estilo salvo no grupo"
  defp feedback(_), do: "Grupo atualizado"

  defp invalid(socket),
    do:
      {:noreply, put_flash(socket, :error, "Confira o nome, o set e a duração e tente de novo.")}

  defp minutes(""), do: nil
  defp minutes(value) when is_integer(value), do: value

  defp minutes(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> :invalid
    end
  end

  defp minutes(_), do: :invalid
  defp block_path(group, block), do: ~p"/grupos/#{group}?bloco=#{block}"

  defp delta(_, nil), do: "Sem meta"

  defp delta(ms, minutes) do
    case ms - minutes * 60_000 do
      0 -> "Na meta"
      diff when diff < 0 -> "Faltam " <> format_ms(-diff)
      diff -> "+" <> format_ms(diff)
    end
  end

  defp share(_, 0), do: "—"
  defp share(ms, total), do: "#{round(100 * ms / total)}%"
  defp style_name(nil), do: "Sem estilo"
  defp style_name(name), do: name

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:groups} socket={@socket} viewport>
      <div
        id="night-planner"
        phx-hook=".Planner"
        class="night mx-auto flex w-full max-w-[1600px] flex-col gap-3 p-4 text-body desk:min-h-0 desk:flex-1"
      >
        <header class="flex shrink-0 flex-wrap items-center gap-3 desk:flex-nowrap">
          <GroupPicker.source_nav
            active={:groups}
            source={@source || (@selected && @selected.available && %{id: @selected.set_id})}
          />
          <h1
            class="min-w-0 break-words text-title font-semibold desk:flex-1 desk:truncate"
            title={@plan && @plan.group.name}
          >
            {if @plan, do: @plan.group.name, else: "Grupos de sets"}
          </h1>
          <details :if={@plan} id="group-rename" class="relative">
            <summary class="cursor-pointer py-2 text-ink-muted">Renomear</summary>
            <form phx-submit="rename" class="flex gap-2 py-2">
              <input type="hidden" name="group" value={@plan.group.id} />
              <input
                name="name"
                aria-label="Nome do grupo"
                class="min-w-0 flex-1"
                value={@plan.group.name}
                maxlength="120"
                required
              />
              <button class="night-action">Salvar</button>
            </form>
          </details>
          <.link
            :if={@plan && @plan.count > 0}
            id="group-portrait"
            navigate={~p"/grupos/#{@plan.group.id}/retrato"}
            title="Ver a noite inteira desenhada e salvar o pôster com as músicas"
            class="group-action shrink-0 text-primary-soft"
          >
            <.icon name="hero-photo" class="size-4" />Retrato
          </.link>
          <button
            :if={@plan}
            type="button"
            id="prepare-session"
            class="night-primary ml-auto"
            phx-click="start"
            phx-value-group={@plan.group.id}
            phx-disable-with="Preparando…"
            disabled={!@plan.ready || @plan.missing > 0}
          >
            Abrir nova sessão na cabine
          </button>
        </header>
        <section :if={!@plan} class="mx-auto w-full max-w-[900px] overflow-auto py-4">
          <h2 :if={@source} class="break-words text-heading font-semibold">
            Escolha um grupo para “{@source.name}”
          </h2>
          <h2 :if={!@source} class="text-heading font-semibold">
            Programe a noite com os sets que você já montou
          </h2>
          <p class="mt-1 text-body-lg text-ink-muted">
            {if @source,
              do:
                "Vincular inclui o set no fim do grupo. Abrir na cabine cria uma fila com os blocos já vinculados.",
              else: "Os originais ficam vinculados. Cada sessão na cabine guarda sua própria fila."}
          </p>
          <form id="new-group" phx-submit="new" class="my-5 flex flex-wrap gap-2">
            <input
              class="min-w-0 flex-1"
              name="name"
              aria-label="Nome do novo grupo"
              placeholder="Nome do baile ou evento"
              required
              maxlength="120"
            />
            <button class="night-primary" phx-disable-with="Criando…">{if @source,
              do: "Criar e vincular",
              else: "Criar grupo"}</button>
          </form>
          <GroupPicker.rows groups={@groups} source={@source} />
        </section>
        <%= if @plan do %>
          <.summary plan={@plan} selected={@selected} panel={@panel} />
          <div class="grid min-w-0 gap-4 desk:min-h-0 desk:flex-1 desk:grid-cols-[minmax(0,1.15fr)_minmax(0,1fr)]">
            <section class="flex min-w-0 flex-col desk:min-h-0">
              <div class="flex shrink-0 flex-wrap items-center gap-x-3 gap-y-1">
                <h2 :if={@sessions == []} class="text-heading font-semibold">Ordem dos sets</h2>
                <div
                  :if={@sessions != []}
                  class="inline-flex gap-1 rounded-lg border border-white/10 p-0.5"
                  role="group"
                  aria-label="Planejar ou retomar"
                >
                  <button
                    :for={
                      {id, label, active} <- [
                        {"group-order", "Ordem dos sets", !@saved},
                        {"group-saved", "Filas salvas · #{length(@sessions)}", @saved}
                      ]
                    }
                    id={id}
                    class="min-h-8 rounded-md px-2 font-semibold text-ink-secondary hover:text-ink aria-pressed:bg-input aria-pressed:text-ink"
                    phx-click={!active && "view_queues"}
                    type="button"
                    aria-pressed={to_string(active)}
                  >{label}</button>
                </div>
                <output class="ml-auto text-body-sm text-green" aria-live="polite">{@notice}</output>
              </div>
              <%= if @saved do %>
                <.saved_queues sessions={@sessions} comparison={@comparison} />
              <% else %>
                <form
                  id="link-set"
                  class="my-2 flex shrink-0 flex-wrap items-end gap-2"
                  phx-submit="link"
                >
                  <input type="hidden" name="group" value={@plan.group.id} />
                  <label class="flex min-w-0 flex-1 flex-col gap-1 text-ink-muted">
                    Set original
                    <select name="source" required class="w-full" aria-label="Set original">
                      <option value="">Escolha um set…</option>
                      <option :for={s <- @sets} value={s.id}>
                        {SetChoices.label(s, @set_details)}
                      </option>
                    </select>
                  </label>
                  <label class="flex flex-col gap-1 text-ink-muted">
                    Meta (min)
                    <input
                      type="number"
                      name="minutes"
                      min="1"
                      max="1440"
                      placeholder="Livre"
                      class="w-20"
                    />
                  </label>
                  <button class="night-action" disabled={@sets == []} phx-disable-with="Vinculando…">Vincular</button>
                </form>
                <p :if={@plan.blocks == []} class="my-3 text-body-lg text-ink-muted">
                  {if @sets == [],
                    do: "Crie um set na montagem para começar.",
                    else: "Vincule o primeiro set. Você pode usar o mesmo set mais de uma vez."}
                </p>
                <ol
                  id="group-blocks"
                  phx-hook=".BlockOrder"
                  data-group={@plan.group.id}
                  class="min-h-0 flex-1 desk:overflow-y-auto"
                >
                  <.block_row
                    :for={{block, n} <- Enum.with_index(@plan.blocks, 1)}
                    block={block}
                    n={n}
                    plan={@plan}
                    selected={@selected}
                  />
                </ol>
              <% end %>
            </section>
            <.style_breakdown :if={@panel == :styles} plan={@plan} />
            <.repeat_breakdown :if={@panel == :repeats} plan={@plan} />
            <.track_detail
              :if={@selected && @panel in [:tracks, :review]}
              block={@selected}
              plan={@plan}
              review={@panel == :review}
            />
          </div>
        <% end %>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Planner">
        export default {
          mounted() {
            const root = this.el
            const compact = () => !matchMedia("(min-width: 64rem) and (min-height: 36rem)").matches
            const detail = () => {
              if (!compact()) return
              const title = root.querySelector("#group-detail-title")
              title?.focus({preventScroll: true})
              title?.scrollIntoView({block: "start"})
            }
            this.handleEvent("group:detail", detail)
            this.handleEvent("group:repeats", ({open}) => {
              const target = root.querySelector(open ? "#group-detail-title" : "#group-repeats") || root.querySelector("#group-order")
              target?.focus({preventScroll: true})
              target?.scrollIntoView({block: compact() && open ? "start" : "nearest"})
            })
            this.handleEvent("group:compared", () => {
              root.querySelector("#queue-comparison")?.scrollIntoView({block: "nearest"})
            })
            this.handleEvent("group:linked", () => {
              const form = root.querySelector("#link-set")
              form?.reset()
              form?.querySelector("select")?.focus({preventScroll: true})
              if (!compact()) root.querySelector(".night-block[aria-current]")?.scrollIntoView({block: "nearest"})
            })
            this.handleEvent("group:next-style", ({index}) => {
              const fields = root.querySelectorAll("input[name=style]")
              const next = fields[Math.min(index, fields.length - 1)] || root.querySelector("#review-back")
              requestAnimationFrame(() => next?.focus())
            })
            const closeRename = () => {
              const rename = root.querySelector("#group-rename")
              if (rename?.open) {
                rename.open = false
                rename.querySelector("summary").focus()
              }
            }
            this.handleEvent("group:renamed", closeRename)
            root.onkeydown = event => {
              if (event.key === "Escape" && event.target.matches("[phx-click=compare_queue][aria-expanded=true]")) {
                event.preventDefault()
                event.target.click()
              }
              if (event.key === "Escape" && event.target.closest("#group-rename")) closeRename()
              if (event.key === "Escape" && event.target.closest("#repeat-breakdown")) {
                event.preventDefault()
                root.querySelector("#repeats-back")?.click()
              }
            }
            root.onclick = event => {
              if (event.target.closest("[data-open-block]") && !event.metaKey && !event.ctrlKey) {
                this.pendingDetail = true
              }
              if (event.target.closest("#group-back")) {
                const row = root.querySelector(".night-block[aria-current] a") || root.querySelector("#group-order")
                row?.focus()
                row?.scrollIntoView({block: "center"})
              }
            }
            this.pageReady = () => {
              if (this.pendingDetail) detail()
              this.pendingDetail = false
            }
            window.addEventListener("phx:page-loading-stop", this.pageReady)
          },
          destroyed() { window.removeEventListener("phx:page-loading-stop", this.pageReady) }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".LocalTime">
        const local = new Intl.DateTimeFormat("pt-BR", {day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit"})
        export default {
          mounted() { this.el.textContent = local.format(new Date(this.el.dateTime)) },
          updated() { this.mounted() }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".BlockOrder">
        import {mountOrderDrag} from "@/js/order_drag.js"
        export default {
          mounted() {
            this.events = new AbortController()
            const list = this.el
            mountOrderDrag(list, {
              signal: this.events.signal,
              begin: grip => {
                if (!grip.matches("[data-grip]")) return
                const row = grip.closest("[data-ref]")
                return {row, block: true, position: row.dataset.pos, ref: row.dataset.ref, group: list.dataset.group}
              },
              locate: (event, drag) => {
                const row = event.target.closest("[data-ref]")
                if (!row || row === drag.row || drag.group !== list.dataset.group ||
                    drag.ref !== drag.row.dataset.ref || drag.row.parentElement !== list) return
                return {row, after: Number(drag.row.dataset.pos) < Number(row.dataset.pos)}
              },
              commit: ({row}, {group, ref}) => this.pushEvent("move", {group, block: ref, to: row.dataset.pos})
            })
          },
          destroyed() { this.events.abort() }
        }
      </script>
    </.app_shell>
    """
  end

  defp saved_queues(assigns) do
    ~H"""
    <section id="saved-queues" class="mt-3 min-h-0 flex-1 desk:overflow-y-auto">
      <h3 class="font-semibold">Retomar fila salva</h3>
      <p class="mb-2 text-body-sm text-ink-muted">
        Cada fila tem sua própria ordem. Abrir a fila não inicia a reprodução.
      </p>
      <div :for={session <- @sessions} class="border-t border-white/10">
        <% open? = match?(%{id: id} when id == session.id, @comparison) %>
        <div class="flex items-center gap-3">
          <.link
            navigate={~p"/discotecagem?set=#{session.id}"}
            class="flex min-w-0 flex-1 items-center gap-2 py-3 hover:bg-input"
          >
            <span class="min-w-0 flex-1">
              <strong class="block break-words">{session.name}</strong>
              <span class="font-mono text-body-sm text-ink-secondary">
                <time
                  id={"created-#{session.id}"}
                  datetime={DateTime.to_iso8601(session.created)}
                  phx-hook=".LocalTime"
                >{Calendar.strftime(session.created, "%d/%m/%Y %H:%M")} UTC</time>
                · {String.slice(session.id, -4, 4)}
              </span>
            </span>
            <span class="font-mono text-body-sm text-ink-secondary">{session.count} faixas</span>
            <.icon name="hero-chevron-right" class="size-4 text-primary-soft" />
          </.link>
          <button
            id={"compare-#{session.id}"}
            type="button"
            aria-expanded={to_string(open?)}
            aria-label={"#{if open?, do: "Fechar comparação de", else: "Comparar"} #{session.name}, fila #{String.slice(session.id, -4, 4)}"}
            phx-click="compare_queue"
            phx-value-id={session.id}
            class="booth-feedback booth-press min-h-9 min-w-18 shrink-0 rounded-sm px-1.5 text-body-sm font-semibold text-primary-soft hover:bg-input aria-expanded:bg-input"
          >{if open?, do: "Fechar", else: "Comparar"}</button>
        </div>
        <div :if={open?} id="queue-comparison" role="status" class="booth-context pb-3 text-body">
          <%= if diff = @comparison.difference do %>
            <p class="font-semibold">Primeira diferença na faixa {diff.position}</p>
            <dl class="mt-1 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1">
              <dt class="text-ink-muted">Fila salva</dt>
              <dd data-saved class="[overflow-wrap:anywhere]">
                {if diff.saved,
                  do:
                    recording_label(
                      diff.saved.tag_title || diff.saved.filename,
                      diff.saved.tag_artist
                    ),
                  else: "Fim da fila"}
              </dd>
              <dt class="text-ink-muted">Ordem atual</dt>
              <dd data-planned class="[overflow-wrap:anywhere]">
                {if diff.planned,
                  do: recording_label(diff.planned.title, diff.planned.artist),
                  else: "Fim dos sets"}
              </dd>
            </dl>
            <p :if={same_credits?(diff)} class="mt-1 text-body-sm text-ink-secondary">
              São arquivos diferentes na Biblioteca.
            </p>
          <% else %>
            <p>Mesmas faixas na mesma ordem.</p>
          <% end %>
        </div>
      </div>
    </section>
    """
  end

  defp recording_label(title, artist) when artist in [nil, ""], do: title
  defp recording_label(title, artist), do: "#{title} · #{artist}"

  defp same_credits?(%{planned: %{} = planned, saved: %{} = saved}) do
    recording_label(planned.title, planned.artist) ==
      recording_label(saved.tag_title || saved.filename, saved.tag_artist)
  end

  defp same_credits?(_), do: false

  defp summary(assigns) do
    ~H"""
    <section id="group-summary" class="shrink-0 border-y border-white/10 py-2">
      <div class="flex flex-wrap items-baseline gap-x-4 gap-y-1">
        <span class="font-mono text-title font-semibold">{GroupPicker.duration(@plan.duration_ms)}</span>
        <span class="text-ink-secondary">de áudio · {@plan.count} faixas · {length(@plan.blocks)} blocos</span>
        <span :if={@plan.target_ms > 0} class="text-ink-secondary">Metas somadas
        <strong class="font-mono">{GroupPicker.duration(@plan.target_ms)}</strong></span>
        <button
          :if={@plan.repeats > 0}
          id="group-repeats"
          type="button"
          phx-click="repeats"
          aria-expanded={to_string(@panel == :repeats)}
          class="booth-feedback booth-press min-h-7 text-amber hover:underline"
        >
          {if @plan.repeats == 1,
            do: "1 repetição mantida",
            else: "#{@plan.repeats} repetições mantidas"}
          <span class="ml-1 underline">{if @panel == :repeats,
            do: "Voltar ao bloco",
            else: "Onde repete?"}</span>
        </button>
        <span :if={@plan.pending > 0} class="text-amber">{@plan.pending} sem duração</span>
        <span :if={@plan.missing > 0} class="text-coral-soft">{@plan.missing} indisponíveis</span>
        <span class="ml-auto text-body-sm text-ink-muted">Sem pausas nem sobreposições · metas não cortam músicas</span>
      </div>
      <div
        :if={@plan.duration_ms > 0}
        class="my-2 flex gap-0.5"
        aria-label="Participação no tempo de áudio"
      >
        <.link
          :for={{block, n} <- Enum.with_index(@plan.blocks, 1)}
          :if={block.duration_ms > 0}
          data-open-block
          patch={block_path(@plan.group.id, block.id)}
          title={"#{block.name} · #{GroupPicker.duration(block.duration_ms)} · #{share(block.duration_ms,@plan.duration_ms)}"}
          aria-label={"Bloco #{n}, #{block.name}, #{GroupPicker.duration(block.duration_ms)}"}
          aria-current={block.id == @selected.id && "true"}
          style={"#{block_color(block.color)}; flex: #{block.duration_ms} 1 0%"}
          class="night-segment booth-feedback flex min-w-0 items-center gap-1 overflow-hidden"
        >
          <span class="pl-2 font-mono">{pad_block(n)}</span>
          <span class="hidden truncate pr-2 sm:inline">{block.name}</span>
        </.link>
      </div>
      <div
        :if={@plan.styles != [] || @panel != :tracks}
        id="group-styles"
        class="flex flex-wrap items-center gap-x-4 gap-y-1"
      >
        <button
          id="show-styles"
          type="button"
          phx-click="styles"
          aria-pressed={to_string(@panel == :styles)}
          class="night-action"
        >
          <.icon name="hero-chart-bar" class="size-4" />
          {if @panel == :styles, do: "Voltar ao bloco", else: "Ver por estilo"}
        </button>
        <button
          :if={@plan.unclassified != [] || @panel == :review}
          id="unknown-styles"
          type="button"
          phx-click="review"
          aria-pressed={to_string(@panel == :review)}
          class="text-primary-soft font-semibold hover:underline"
        >{if @panel == :review,
          do: "Voltar ao bloco",
          else: "Classificar #{length(@plan.unclassified)} sem estilo"}</button>
        <div class="hidden min-w-0 flex-1 items-baseline gap-4 overflow-hidden desk:flex">
          <span
            :for={style <- Enum.take(@plan.styles, 3)}
            class="min-w-0 truncate"
            title={style_name(style.name)}
          >
            {style_name(style.name)}
            <span class="font-mono text-ink-secondary">{share(style.duration_ms, @plan.duration_ms)}</span>
          </span>
        </div>
      </div>
    </section>
    """
  end

  defp repeat_breakdown(assigns) do
    assigns = assign(assigns, :returns, Plan.repetitions(assigns.plan.blocks))

    ~H"""
    <section
      id="repeat-breakdown"
      class="flex min-w-0 flex-col rounded-lg border border-white/8 bg-surface desk:min-h-0"
    >
      <header class="shrink-0 border-b border-white/8 p-3">
        <div class="flex items-center gap-2">
          <h2
            id="group-detail-title"
            tabindex="-1"
            class="booth-context flex-1 scroll-mt-20 text-heading font-semibold"
          >
            Onde repete?
          </h2>
          <button id="repeats-back" type="button" phx-click="repeats" class="night-action">
            Voltar ao bloco
          </button>
        </div>
        <p class="mt-1 text-body-sm text-ink-muted">
          Na ordem atual dos sets, o intervalo soma só o áudio entre duas aparições da mesma faixa da Biblioteca.
        </p>
      </header>
      <p :if={@returns == []} role="status" class="p-3 text-body text-ink-secondary">
        Nenhuma faixa repetida na ordem atual.
      </p>
      <ol
        class="min-h-0 flex-1 divide-y divide-white/8 overflow-y-auto px-3"
        aria-label="Repetições por proximidade"
      >
        <li :for={gap <- @returns} class="py-3">
          <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
            <p class="min-w-0 [overflow-wrap:anywhere]">
              <strong class="text-body-lg">{gap.track.title}</strong>
              <span :if={gap.track.artist} class="text-body text-ink-muted"> · {gap.track.artist}</span>
            </p>
            <span :if={gap.between == 0} class="text-body font-semibold text-amber">Em seguida</span>
            <span :if={gap.between > 0} class="text-body-sm text-ink-secondary">
              {if gap.between == 1, do: "1 faixa entre elas", else: "#{gap.between} faixas entre elas"} ·
              <span class="font-mono">{if gap.duration_ms,
                do: GroupPicker.duration(gap.duration_ms),
                else: "tempo incompleto"}</span>
            </span>
          </div>
          <div class="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1">
            <div :for={point <- [gap.from, gap.to]} class="flex min-w-0 items-center gap-2">
              <span :if={point == gap.to} aria-hidden="true" class="text-ink-muted">→</span>
              <.link
                navigate={
                  ~p"/set/#{point.set_id}?#{%{grupo: @plan.group.id, bloco: point.block_id, faixa: gap.track.id}}"
                }
                aria-label={"Abrir #{gap.track.title} no bloco #{point.number}, #{point.name}, faixa #{point.position}"}
                class="booth-feedback inline-flex min-h-7 min-w-0 items-center gap-1.5 text-body text-primary-soft hover:underline"
              >
                <span class="font-mono">{point.number}</span>
                <span class="[overflow-wrap:anywhere]">{point.name}</span>
                <span class="whitespace-nowrap font-mono text-body-sm">· faixa {point.position}</span>
              </.link>
            </div>
          </div>
          <p
            :if={gap.from.set_id == gap.to.set_id && gap.from.block_id != gap.to.block_id}
            class="mt-1 text-body-sm text-ink-muted"
          >
            Mesmo set nos dois blocos. Editar o original altera os dois.
          </p>
        </li>
      </ol>
    </section>
    """
  end

  defp style_breakdown(assigns) do
    ~H"""
    <section
      id="style-breakdown"
      class="flex min-w-0 flex-col rounded-lg border border-white/8 bg-surface desk:min-h-0"
    >
      <header class="flex shrink-0 items-center gap-2 border-b border-white/8 p-3">
        <h2
          id="group-detail-title"
          tabindex="-1"
          class="flex-1 scroll-mt-20 text-heading font-semibold"
        >
          Tempo por estilo
        </h2>
        <button id="styles-back" type="button" phx-click="styles" class="night-action">Voltar ao bloco</button>
      </header>
      <ol
        class="min-h-0 flex-1 overflow-y-auto px-3"
        tabindex="0"
        aria-label="Estilos por tempo de áudio"
      >
        <li :for={style <- @plan.styles} class="border-b border-white/6 py-3">
          <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
            <strong class="min-w-0 flex-1 break-words text-body-lg">{style_name(style.name)}</strong>
            <span class="font-mono text-body-sm text-ink-secondary">{style.count} {if style.count == 1,
              do: "faixa",
              else: "faixas"}</span>
            <span class="font-mono">{GroupPicker.duration(style.duration_ms)}</span>
            <span class="w-10 text-right font-mono text-primary-soft">{share(
              style.duration_ms,
              @plan.duration_ms
            )}</span>
          </div>
          <div
            :if={@plan.duration_ms > 0}
            class="mt-2 h-1 overflow-hidden rounded-xs bg-input"
            aria-hidden="true"
          >
            <div
              class={["h-full", if(style.name, do: "bg-primary-soft", else: "bg-amber")]}
              style={"width: #{100 * style.duration_ms / @plan.duration_ms}%"}
            />
          </div>
          <p :if={style.pending > 0} class="mt-1 text-body-sm text-amber">
            {style.pending} sem duração
          </p>
        </li>
      </ol>
    </section>
    """
  end

  defp block_row(assigns) do
    ~H"""
    <li
      id={"block-#{@block.id}"}
      data-ref={@block.id}
      data-pos={@n}
      style={block_color(@block.color)}
      aria-current={@selected.id == @block.id && "true"}
      class="night-block booth-feedback flex flex-wrap items-center gap-1 border-t border-white/8 py-2 pr-1"
    >
      <span
        draggable="true"
        data-grip
        title="Arraste para reordenar"
        class="grid h-10 w-7 cursor-grab place-items-center text-ink-muted active:cursor-grabbing"
      >
        <.icon name="hero-bars-3" class="pointer-events-none size-4" />
      </span>
      <.link
        data-open-block
        draggable="false"
        patch={block_path(@plan.group.id, @block.id)}
        class="flex min-w-32 flex-1 items-baseline gap-2 py-1"
      >
        <span class="font-mono font-semibold" style="color:var(--block-color)">{pad_block(@n)}</span>
        <span class="min-w-0 flex-1">
          <strong data-drag-title class="block break-words text-body-lg">{@block.name}</strong>
          <span
            :if={@block.available && @block.count > 0}
            data-drag-detail
            class="font-mono text-body-sm text-ink-secondary"
          >
            {GroupPicker.duration(@block.duration_ms)} · {share(@block.duration_ms, @plan.duration_ms)} · {@block.count} faixas
          </span>
          <span :if={@block.count == 0} class="text-amber">{if @block.available,
            do: "Set vazio",
            else: "Set excluído · desvincule este bloco"}</span>
          <span :if={@block.missing > 0} class="text-coral-soft"> · {@block.missing} indisponíveis</span>
        </span>
      </.link>
      <form
        id={"target-#{@block.id}"}
        phx-submit="target"
        phx-change="target"
        class="flex flex-col items-end gap-0.5"
      >
        <input type="hidden" name="block" value={@block.id} />
        <input type="hidden" name="group" value={@plan.group.id} />
        <label class="flex items-center gap-1 text-body-sm text-ink-muted">
          <input
            type="number"
            min="1"
            max="1440"
            name="minutes"
            value={@block.minutes}
            phx-debounce="blur"
            class="w-16 font-mono"
            placeholder="Livre"
            aria-label={"Meta em minutos do bloco #{@n}"}
          /> min
        </label>
        <span class="font-mono text-caption text-ink-muted">{if @block.pending > 0,
          do: "Parcial",
          else: delta(@block.duration_ms, @block.minutes)}</span>
      </form>
      <div class="ml-auto flex items-center">
        <button
          :for={
            {to, label, icon} <- [
              {@n - 1, "Subir", "hero-chevron-up"},
              {@n + 1, "Descer", "hero-chevron-down"}
            ]
          }
          type="button"
          class="night-icon"
          disabled={to < 1 || to > length(@plan.blocks)}
          phx-click="move"
          aria-label={"#{label} bloco #{@n} · #{@block.name}"}
          title={label}
          phx-value-group={@plan.group.id}
          phx-value-block={@block.id}
          phx-value-to={to}
        >
          <.icon name={icon} class="size-4" />
        </button>
        <button
          type="button"
          class="night-icon hover:text-coral-soft"
          phx-click="unlink"
          phx-value-group={@plan.group.id}
          phx-value-block={@block.id}
          data-confirm={"Desvincular o bloco #{@n} · #{@block.name}? O set original e as sessões salvas serão mantidos."}
          aria-label={"Desvincular bloco #{@n}"}
          title="Desvincular do grupo"
        ><.icon name="hero-x-mark" class="size-4" /></button>
      </div>
    </li>
    """
  end

  defp track_detail(assigns) do
    ~H"""
    <section
      id={"detail-#{@block.id}"}
      class="flex min-w-0 flex-col rounded-lg border border-white/8 bg-surface desk:min-h-0"
      style={block_color(@block.color)}
    >
      <header class="flex shrink-0 flex-wrap items-center gap-2 border-b border-white/8 p-3">
        <button id="group-back" type="button" class="night-action">↑ Ordem</button>
        <h2
          id="group-detail-title"
          tabindex="-1"
          title={if !@review, do: @block.name}
          class="min-w-0 flex-1 scroll-mt-20 break-words text-heading font-semibold desk:truncate"
        >
          {if @review, do: "Sem estilo · grupo inteiro", else: @block.name}
        </h2>
        <button :if={@review} id="review-back" type="button" phx-click="review" class="night-action">Voltar ao bloco</button>
        <.link
          :if={@block.available && !@review}
          id="group-source"
          navigate={~p"/set/#{@block.set_id}?#{%{grupo: @plan.group.id, bloco: @block.id}}"}
          class="night-action"
        >Editar original</.link>
        <p class="w-full text-body-sm text-ink-muted">
          Estilo só neste grupo. Apague e salve para usar o da biblioteca.
        </p>
      </header>
      <datalist id="group-style-options">
        <option
          :for={
            name <-
              Enum.uniq(
                Enum.map(@plan.styles, & &1.name) ++
                  ["MPB", "Nova MPB", "Forró Universitário", "Forró Roots", "Forró Psicodélico"]
              )
          }
          :if={name}
          value={name}
        />
      </datalist>
      <p :if={@review && @plan.unclassified == []} class="p-3 text-green">
        Todas as faixas têm estilo.
      </p>
      <ol class="booth-context min-h-0 flex-1 desk:overflow-y-auto">
        <li
          :for={
            {track, n} <- Enum.with_index(if(@review, do: @plan.unclassified, else: @block.tracks), 1)
          }
          id={"group-track-#{track.id}"}
          class="flex flex-wrap items-center gap-2 border-b border-white/6 px-3 py-2"
        >
          <span class="font-mono text-body-sm text-ink-muted">{pad_block(n)}</span>
          <div class="min-w-32 flex-1 break-words">
            <strong class="block text-body-lg">{track.title}</strong>
            <span class="text-body-sm text-ink-muted">{track.artist || "Artista desconhecido"}</span>
            <span :if={track.status != :present} class="text-coral-soft"> · Indisponível</span>
          </div>
          <span class="font-mono text-ink-secondary">{if track.duration_ms,
            do: format_ms(track.duration_ms),
            else: "—"}</span>
          <form phx-submit="style" id={"style-#{track.id}"} class="ml-auto flex items-center gap-1">
            <input type="hidden" name="group" value={@plan.group.id} />
            <input type="hidden" name="track" value={track.id} />
            <input
              name="style"
              value={track.custom}
              placeholder={style_name(track.style)}
              aria-label={"Estilo de #{track.title} no grupo"}
              class="w-32"
              maxlength="80"
              list="group-style-options"
            />
            <button
              type="submit"
              aria-label={"Salvar estilo de #{track.title}"}
              title="Salvar estilo"
              class="night-icon text-primary-soft"
            ><.icon name="hero-check" class="size-4" /></button>
          </form>
        </li>
      </ol>
    </section>
    """
  end
end
