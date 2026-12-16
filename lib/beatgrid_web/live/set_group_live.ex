defmodule BeatgridWeb.SetGroupLive do
  @moduledoc "Linked planning and explicit handoff to an isolated performance."
  use BeatgridWeb, :live_view
  import BeatgridWeb.UI
  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias BeatgridWeb.SetChoices

  @impl true
  def mount(_, _, socket) do
    if connected?(socket) do
      Sets.subscribe_names()
      SetGroups.subscribe()
    end

    {:ok,
     assign(socket, page_title: "Grupos de sets", subscribed_sets: MapSet.new(), notice: nil)}
  end

  @impl true
  def handle_params(params, _, socket),
    do: {:noreply, load(assign(socket, :review, false), params["id"], params["bloco"])}

  defp load(socket, id, block_id) do
    socket =
      assign(socket,
        groups: SetGroups.list(),
        plan: nil,
        selected: nil,
        sessions: [],
        notice: nil
      )

    case id && SetGroups.plan(id) do
      nil when is_nil(id) ->
        socket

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
  def handle_event("review", _, socket), do: {:noreply, update(socket, :review, &(!&1))}

  def handle_event("new", %{"name" => name}, socket) do
    case SetGroups.create(name, :planner) do
      {:ok, group} -> {:noreply, push_patch(socket, to: ~p"/grupos/#{group.id}")}
      _ -> invalid(socket)
    end
  end

  def handle_event(
        "link",
        %{"group" => id, "source" => source, "minutes" => minutes},
        %{assigns: %{plan: %{group: %{id: id}}}} = socket
      ) do
    case SetGroups.link(id, source, minutes(minutes), :planner) do
      {:ok, group} ->
        {:noreply, push_patch(socket, to: block_path(id, List.last(group.blocks)["id"]))}

      _ ->
        invalid(socket)
    end
  end

  def handle_event("start", %{"group" => id}, %{assigns: %{plan: %{group: %{id: id}}}} = socket) do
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

  def handle_event(
        event,
        %{"group" => id} = params,
        %{assigns: %{plan: %{group: %{id: id}}}} = socket
      ) do
    case edit(event, id, params) do
      {:ok, _} when event == "unlink" ->
        {:noreply, push_patch(socket, to: ~p"/grupos/#{id}", replace: true)}

      {:ok, _} ->
        {:noreply, socket |> refresh() |> assign(:notice, feedback(event))}

      _ ->
        invalid(socket)
    end
  end

  def handle_event(_, _, socket), do: invalid(socket)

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

  defp clock(ms) do
    secs = div(ms, 1000)
    "#{div(secs, 3600)}:#{pad_block(rem(div(secs, 60), 60))}:#{pad_block(rem(secs, 60))}"
  end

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
    <.app_shell flash={@flash} active={:sets} socket={@socket} viewport>
      <div class="night mx-auto flex w-full max-w-[1600px] flex-col gap-4 p-4 text-body desk:min-h-0 desk:flex-1">
        <header class="flex shrink-0 flex-wrap items-center gap-3">
          <.link navigate={~p"/set"} class="night-action">← Montagem de sets</.link>
          <.link :if={@plan} patch={~p"/grupos"} class="text-primary-soft hover:underline">Grupos de sets</.link>
          <h1 class="min-w-0 break-words text-title font-semibold">
            {if @plan, do: @plan.group.name, else: "Grupos de sets"}
          </h1>
          <details :if={@plan}>
            <summary class="cursor-pointer py-2 text-ink-muted">Renomear</summary>
            <form phx-submit="rename" class="flex flex-wrap gap-1">
              <input type="hidden" name="group" value={@plan.group.id} />
              <input
                name="name"
                aria-label="Nome do grupo"
                value={@plan.group.name}
                maxlength="120"
                required
              />
              <button class="night-action">Salvar</button>
            </form>
          </details>
          <output class="text-green">{@notice}</output>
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
          <h2 class="text-heading font-semibold">Programe a noite com os sets que você já montou</h2>
          <p class="mt-1 text-body-lg text-ink-muted">
            Os originais ficam vinculados. Cada sessão na cabine guarda sua própria fila.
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
            <button class="night-primary">Criar grupo</button>
          </form>
          <.link
            :for={group <- @groups}
            patch={~p"/grupos/#{group.id}"}
            class="flex items-center gap-4 border-t border-white/10 py-4 hover:bg-surface"
          >
            <span class="min-w-0 flex-1 break-words text-body-lg font-semibold">{group.name}</span>
            <span class="font-mono text-ink-secondary">{length(group.blocks)} blocos</span>
            <span class="font-mono text-ink-muted">{Calendar.strftime(group.updated_at, "%d/%m/%Y")} · {String.slice(
              group.id,
              -4,
              4
            )}</span>
            <.icon name="hero-chevron-right" class="size-4 text-primary-soft" />
          </.link>
        </section>
        <%= if @plan do %>
          <.summary plan={@plan} selected={@selected} review={@review} />
          <div class="grid min-w-0 gap-4 desk:min-h-0 desk:flex-1 desk:grid-cols-[minmax(0,1.15fr)_minmax(0,1fr)]">
            <section class="flex min-w-0 flex-col desk:min-h-0">
              <h2 class="text-heading font-semibold">Ordem dos sets</h2>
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
                <button class="night-action" disabled={@sets == []}>Vincular</button>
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
              <div
                :if={@sessions != []}
                class="mt-3 max-h-32 shrink-0 overflow-y-auto border-t border-white/10 pt-2"
              >
                <h3 class="font-semibold">Retomar fila salva</h3>
                <.link
                  :for={session <- @sessions}
                  navigate={~p"/discotecagem?set=#{session.id}"}
                  class="flex items-center gap-2 py-1.5 text-primary-soft hover:underline"
                >
                  <span class="min-w-0 flex-1 truncate">{session.name}</span>
                  <span class="font-mono">{session.count} faixas · {Calendar.strftime(
                    session.created,
                    "%d/%m %H:%M"
                  )} UTC · {String.slice(session.id, -4, 4)}</span>
                </.link>
              </div>
            </section>
            <.track_detail :if={@selected} block={@selected} plan={@plan} review={@review} />
          </div>
        <% end %>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".BlockOrder">
        export default {
          mounted() {
            const list = this.el
            let origin, target
            const clear = () => {
              if (target) delete target.dataset.drop
              target = null
            }
            list.ondragstart = e => {
              if (!e.target.closest("[data-grip]")) return e.preventDefault()
              origin = e.target.closest("[data-ref]")
              e.dataTransfer.setData("text/plain",origin.dataset.ref)
              e.dataTransfer.effectAllowed = "move"
            }
            list.ondragover = e => {
              const row = e.target.closest("[data-ref]")
              clear()
              if (!origin || !row || row === origin) return
              e.preventDefault()
              target = row
              target.dataset.drop = Number(origin.dataset.pos) < Number(row.dataset.pos) ? "after" : "before"
            }
            list.ondrop = e => {
              e.preventDefault()
              if (origin?.isConnected && target?.isConnected) {
                this.pushEvent("move",{group:list.dataset.group,block:origin.dataset.ref,to:target.dataset.pos})
              }
              clear()
              origin = null
            }
            list.ondragend = () => { clear(); origin = null }
          }
        }
      </script>
    </.app_shell>
    """
  end

  defp summary(assigns) do
    ~H"""
    <section id="group-summary" class="shrink-0 border-y border-white/10 py-3">
      <div class="flex flex-wrap items-baseline gap-x-4 gap-y-1">
        <span class="font-mono text-title font-semibold">{clock(@plan.duration_ms)}</span>
        <span class="text-ink-secondary">de áudio · {@plan.count} faixas · {length(@plan.blocks)} blocos</span>
        <span :if={@plan.target_ms > 0} class="text-ink-secondary">Metas somadas
        <strong class="font-mono">{clock(@plan.target_ms)}</strong></span>
        <span :if={@plan.repeats > 0} class="text-amber">{@plan.repeats} repetições mantidas</span>
        <span :if={@plan.pending > 0} class="text-amber">{@plan.pending} sem duração</span>
        <span :if={@plan.missing > 0} class="text-coral-soft">{@plan.missing} indisponíveis</span>
        <span class="ml-auto text-body-sm text-ink-muted">Sem pausas nem sobreposições · metas não cortam músicas</span>
      </div>
      <div
        :if={@plan.duration_ms > 0}
        class="my-3 flex gap-0.5"
        aria-label="Participação no tempo de áudio"
      >
        <.link
          :for={{block, n} <- Enum.with_index(@plan.blocks, 1)}
          :if={block.duration_ms > 0}
          patch={block_path(@plan.group.id, block.id)}
          title={"#{block.name} · #{clock(block.duration_ms)} · #{share(block.duration_ms,@plan.duration_ms)}"}
          aria-label={"Bloco #{n}, #{block.name}, #{clock(block.duration_ms)}"}
          aria-current={block.id == @selected.id && "true"}
          style={"#{block_color(block.color)}; flex: #{block.duration_ms} 1 0%"}
          class="night-segment booth-feedback flex min-w-0 items-center gap-1 overflow-hidden"
        >
          <span class="pl-2 font-mono">{pad_block(n)}</span>
          <span class="hidden truncate pr-2 sm:inline">{block.name}</span>
        </.link>
      </div>
      <div
        id="group-styles"
        class="flex max-h-20 flex-wrap items-baseline gap-x-5 gap-y-1 overflow-auto"
      >
        <span :if={@plan.styles != []} class="font-semibold text-ink-muted">Por estilo</span>
        <button
          :if={@plan.unclassified != [] || @review}
          id="unknown-styles"
          type="button"
          phx-click="review"
          aria-pressed={to_string(@review)}
          class="text-primary-soft font-semibold hover:underline"
        >{if @review,
          do: "Voltar ao bloco",
          else: "Classificar #{length(@plan.unclassified)} sem estilo"}</button>
        <span :for={style <- @plan.styles} class="min-w-0 break-words">
          {style_name(style.name)}
          <span class="font-mono text-ink-muted">{style.count} · {clock(style.duration_ms)} · {share(
            style.duration_ms,
            @plan.duration_ms
          )}</span>
        </span>
      </div>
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
        patch={block_path(@plan.group.id, @block.id)}
        class="flex min-w-32 flex-1 items-baseline gap-2 py-1"
      >
        <span class="font-mono font-semibold" style="color:var(--block-color)">{pad_block(@n)}</span>
        <span class="min-w-0 flex-1">
          <strong class="block break-words text-body-lg">{@block.name}</strong>
          <span
            :if={@block.available && @block.count > 0}
            class="font-mono text-body-sm text-ink-secondary"
          >
            {clock(@block.duration_ms)} · {share(@block.duration_ms, @plan.duration_ms)} · {@block.count} faixas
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
        <h2 class="min-w-0 flex-1 break-words text-heading font-semibold">
          {if @review, do: "Sem estilo · grupo inteiro", else: @block.name}
        </h2>
        <button :if={@review} type="button" phx-click="review" class="night-action">Voltar ao bloco</button>
        <.link
          :if={@block.available && !@review}
          id="group-source"
          navigate={~p"/set/#{@block.set_id}?#{%{grupo: @plan.group.id, bloco: @block.id}}"}
          class="night-action"
        >Editar original</.link>
        <p class="w-full text-body-sm text-ink-muted">
          O estilo vale neste grupo. Apague e salve para voltar ao estilo da biblioteca.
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
