defmodule BeatgridWeb.ReviewLive do
  @moduledoc "Revisão de sugestões — approve/edit/reject suggestions, then apply to disk."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Library.GenreFolders
  alias Beatgrid.{Operations, Playback, Review}
  alias Beatgrid.Organization.MoveSuggestion
  alias Beatgrid.Workers.{ReevaluateWorker, ReResolveWorker, ReviewApplyWorker, UndoBatchWorker}
  alias BeatgridWeb.TrackNavigation

  @queue_order [:renames, :classifications, :auditoria]

  # The match audit of 2026-06 wrote its flags as `verdict/cause`.
  @audit_verdicts %{
    "wrong_match" => "Provável música errada",
    "wrong_song" => "Provável música errada",
    "wrong" => "Provável música errada",
    "do_not_rename" => "Melhor não renomear",
    "verify" => "Vale conferir"
  }
  @audit_causes %{
    "wrong_artist" => "o intérprete é outro",
    "title_mismatch" => "o título não bate",
    "title" => "o título não bate",
    "truncated_file" => "o arquivo parece cortado",
    "medley" => "o nome junta duas músicas",
    "generic_or_short_title" => "o título é comum demais"
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Review.subscribe()
      Operations.subscribe()
      Playback.subscribe()
    end

    np = Playback.now_playing()

    {:ok,
     socket
     |> assign(
       page_title: "Revisão de sugestões",
       toast: nil,
       applying?: false,
       pending_undos: MapSet.new(),
       selected: MapSet.new(),
       explain_high?: false,
       folders: GenreFolders.list(),
       reeval: nil,
       origin: nil,
       playing_track_id: np.track_id
     )
     |> load()}
  end

  defp load(socket) do
    renames = Review.queue_renames()
    classifications = Review.queue_classifications()

    assign(socket,
      renames: renames,
      classifications: classifications,
      selected:
        MapSet.intersection(socket.assigns.selected, selectable_ids(renames, classifications)),
      counts: %{
        renames: Enum.count(renames, &actionable?/1),
        classifications: Enum.count(classifications, &actionable?/1),
        auditoria: Enum.count(renames, &audit_flag(&1.reason))
      },
      recent_batches: Operations.recent_batches(limit: 5)
    )
  end

  # --- navigation ---

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     assign(socket,
       tab: review_tab(params["aba"], socket.assigns),
       origin: origin_folder(params["pasta"]),
       editing: nil,
       return_focus: nil
     )}
  end

  # --- selection (ephemeral; no DB writes, so the list never reorders) ---

  @impl true
  def handle_event("toggle_select", %{"id" => id}, socket) do
    if Enum.any?(tab_items(socket.assigns), &(&1.id == id)),
      do: {:noreply, update(socket, :selected, &toggle(&1, id))},
      else: {:noreply, socket}
  end

  def handle_event("select_all", _params, socket),
    do: {:noreply, toggle_group(socket, tab_items(socket.assigns))}

  # The groups add up, so high and medium together leave only the lows for eyeball review.
  def handle_event("select_high", _params, socket),
    do: {:noreply, toggle_group(socket, tab_items(socket.assigns, :high))}

  def handle_event("select_medium", _params, socket),
    do: {:noreply, toggle_group(socket, tab_items(socket.assigns, :medium))}

  def handle_event("toggle_explanations", _params, socket),
    do: {:noreply, update(socket, :explain_high?, &(not &1))}

  def handle_event("remove_from_batch", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> update(:selected, &MapSet.delete(&1, id))
     |> push_event("review-batch-item-removed", %{})}
  end

  def handle_event("clear_selection", _params, socket),
    do: {:noreply, assign(socket, selected: MapSet.new())}

  # --- per-card decisions ---

  def handle_event("reject", %{"id" => id, "type" => type}, socket) do
    s = find(socket, id, type)
    if s.status == :rejected, do: Review.reset(s), else: Review.reject(s)
    {:noreply, socket |> update(:selected, &MapSet.delete(&1, id)) |> load()}
  end

  def handle_event("edit_start", %{"id" => id}, socket),
    do: {:noreply, assign(socket, editing: id, return_focus: nil)}

  def handle_event("edit_cancel", _params, socket), do: {:noreply, close_editor(socket)}

  def handle_event("edit_save", %{"sid" => id, "type" => type, "value" => value}, socket) do
    with %{} = suggestion <- find(socket, id, type),
         {:ok, _updated} <- Review.edit(suggestion, value) do
      {:noreply, socket |> close_editor() |> update(:selected, &MapSet.put(&1, id)) |> load()}
    else
      nil ->
        {:noreply,
         socket
         |> update(:selected, &MapSet.delete(&1, id))
         |> put_flash(:error, "A proposta saiu da fila antes de salvar.")}

      {:error, _changeset} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Não foi possível salvar a proposta. Confira o valor informado."
         )}
    end
  end

  # --- audit-tab actions ---

  def handle_event("dismiss_audit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.renames, &(&1.id == id)) do
      nil ->
        {:noreply, stale_card(socket)}

      suggestion ->
        Review.dismiss_audit(suggestion)
        {:noreply, load(socket)}
    end
  end

  def handle_event("quarantine", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.renames, &(&1.id == id)) do
      nil ->
        {:noreply, stale_card(socket)}

      suggestion ->
        toast =
          case Review.quarantine_track(suggestion) do
            {:ok, _} -> {:quarantined, %{}}
            _ -> {:error, :quarantine}
          end

        {:noreply, socket |> assign(toast: toast) |> load()}
    end
  end

  def handle_event("re_resolve", %{"id" => id}, socket) do
    if Beatgrid.Integrations.configured?(:soundcharts) do
      toast =
        case ReResolveWorker.enqueue(id) do
          {:ok, _job} -> {:resolving, %{}}
          _ -> {:error, :re_resolve}
        end

      {:noreply, assign(socket, toast: toast)}
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         "Configure SOUNDCHARTS_APP_ID + SOUNDCHARTS_API_KEY no .env."
       )}
    end
  end

  # --- apply to disk + undo (durable Oban jobs; the result arrives via PubSub) ---

  def handle_event("apply", _params, socket) do
    {:ok, _job} = ReviewApplyWorker.enqueue(MapSet.to_list(socket.assigns.selected))
    {:noreply, assign(socket, applying?: true, toast: nil)}
  end

  def handle_event("undo", %{"batch" => batch}, socket) do
    {:ok, _job} = UndoBatchWorker.enqueue(batch)
    {:noreply, update(socket, :pending_undos, &MapSet.put(&1, batch))}
  end

  def handle_event("dismiss_toast", _params, socket), do: {:noreply, assign(socket, toast: nil)}

  def handle_event("reevaluate", %{"scope" => scope} = params, socket) do
    {:noreply, queue_reeval(socket, %{"scope" => scope} |> maybe_folder(params))}
  end

  def handle_event("reevaluate_folder", %{"folder" => ""}, socket), do: {:noreply, socket}

  def handle_event("reevaluate_folder", %{"folder" => key}, socket) do
    {:noreply, queue_reeval(socket, %{"scope" => "folder", "folder" => key})}
  end

  def handle_event("reevaluate_one", %{"id" => id}, socket) do
    {:noreply, queue_reeval(socket, %{"scope" => "one", "id" => id})}
  end

  defp maybe_folder(args, %{"folder" => f}) when f not in [nil, ""],
    do: Map.put(args, "folder", f)

  defp maybe_folder(args, _params), do: args

  defp queue_reeval(socket, args) do
    case ReevaluateWorker.enqueue(args) do
      {:ok, _job} -> assign(socket, reeval: %{status: :queued})
      _ -> assign(socket, reeval: %{status: :error})
    end
  end

  @impl true
  def handle_info({:review_applied, result}, socket) do
    {:noreply,
     socket
     |> assign(applying?: false, selected: MapSet.new(), toast: {:applied, result})
     |> load()}
  end

  # The job gave up partway: some of the disk may have changed, so the lists are
  # reloaded and the selection stays for another try.
  def handle_info({:review_apply_failed, _failure}, socket) do
    {:noreply, socket |> assign(applying?: false, toast: {:apply_failed, %{}}) |> load()}
  end

  def handle_info({event, %{batch_id: batch_id} = result}, socket)
      when event in [:batch_undone, :batch_undo_failed] do
    pending = socket.assigns.pending_undos

    socket =
      cond do
        MapSet.member?(pending, batch_id) ->
          toast = if event == :batch_undone, do: {:undone, result}, else: {:undo_failed, %{}}
          assign(socket, pending_undos: MapSet.delete(pending, batch_id), toast: toast)

        event == :batch_undone and
            match?({:applied, %{batch_id: ^batch_id}}, socket.assigns.toast) ->
          assign(socket, toast: nil)

        true ->
          socket
      end

    {:noreply, load(socket)}
  end

  def handle_info({:reevaluate_progress, %{status: :done} = p}, socket) do
    {:noreply, socket |> assign(reeval: p) |> load()}
  end

  def handle_info({:reevaluate_progress, p}, socket) do
    {:noreply, assign(socket, reeval: p)}
  end

  def handle_info({:re_resolve_done, %{outcome: outcome}}, socket) do
    {:noreply, socket |> assign(toast: re_resolve_toast(outcome)) |> load()}
  end

  def handle_info({:now_playing, np}, socket) do
    {:noreply, assign(socket, playing_track_id: np.track_id)}
  end

  # --- helpers ---

  defp close_editor(socket),
    do: assign(socket, editing: nil, return_focus: socket.assigns.editing)

  defp find(socket, id, "classification"),
    do: Enum.find(socket.assigns.classifications, &(&1.id == id))

  defp find(socket, id, _rename), do: Enum.find(socket.assigns.renames, &(&1.id == id))

  defp review_tab("classifications", _assigns), do: :classifications
  defp review_tab("auditoria", _assigns), do: :auditoria
  defp review_tab("renames", _assigns), do: :renames

  defp review_tab(_default, assigns) do
    fallback =
      if assigns.renames == [] and assigns.classifications != [],
        do: :classifications,
        else: :renames

    Enum.find(@queue_order, fallback, &(assigns.counts[&1] > 0))
  end

  defp origin_folder(key) when is_binary(key) and key != "", do: key
  defp origin_folder(_none), do: nil

  # `?pasta=` narrows the classification queue to the tracks sitting in one
  # folder today: the exits Gêneros asks about after a folder check.
  defp from_origin(items, %{tab: :classifications, origin: origin}) when is_binary(origin),
    do: Enum.filter(items, &(&1.track.genre_folder == origin))

  defp from_origin(items, _assigns), do: items

  defp actionable?(suggestion), do: suggestion.status != :rejected

  defp rename_items(:auditoria, renames), do: Enum.filter(renames, &audit_flag(&1.reason))
  defp rename_items(_tab, renames), do: renames

  defp current_items(:classifications, _renames, classifications), do: classifications
  defp current_items(tab, renames, _classifications), do: rename_items(tab, renames)

  # What the group checkboxes may select. A rejected card renders no checkbox,
  # so including it here would put an invisible, undeselectable item in the
  # count — and the domain refuses to apply it anyway.
  defp tab_items(assigns) do
    assigns.tab
    |> current_items(assigns.renames, assigns.classifications)
    |> from_origin(assigns)
    |> Enum.filter(&actionable?/1)
  end

  defp tab_items(assigns, level), do: assigns |> tab_items() |> Enum.filter(&(level(&1) == level))

  defp selectable_ids(renames, classifications) do
    for queue <- [renames, classifications],
        item <- queue,
        actionable?(item),
        into: MapSet.new(),
        do: item.id
  end

  defp toggle(set, id) do
    if MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id)
  end

  # A full group is let go by the same click that would have filled it.
  defp toggle_group(socket, items) do
    ids = MapSet.new(items, & &1.id)

    update(socket, :selected, fn selected ->
      if MapSet.subset?(ids, selected),
        do: MapSet.difference(selected, ids),
        else: MapSet.union(selected, ids)
    end)
  end

  defp marked(items, selected) do
    case Enum.count(items, &MapSet.member?(selected, &1.id)) do
      0 -> false
      count when count == length(items) -> true
      _some -> :mixed
    end
  end

  # A rename carries its match confidence, nil without a match; a classification, a score.
  defp level(%MoveSuggestion{confidence: c}) when is_float(c) and c >= 0.8, do: :high
  defp level(%MoveSuggestion{confidence: c}) when is_float(c) and c >= 0.5, do: :medium
  defp level(%MoveSuggestion{}), do: :low
  defp level(%{confidence: level}), do: level

  # The list reads from the surest group down. Within a group the queue keeps its order.
  defp groups([], _tab), do: []
  defp groups(items, :auditoria), do: [{:audit, items}]

  defp groups(items, _tab) do
    {rejected, open} = Enum.split_with(items, &(&1.status == :rejected))
    by_level = Enum.group_by(open, &level/1)

    for(level <- [:high, :medium, :low, nil], items = by_level[level], do: {level, items}) ++
      if(rejected == [], do: [], else: [{:rejected, rejected}])
  end

  defp audit_flag(reason) when is_binary(reason) do
    case Regex.run(~r/^\[audit:([^\]]+)\]/, reason) do
      [_, tag] -> tag
      _ -> nil
    end
  end

  defp audit_flag(_reason), do: nil

  defp audit_alert(reason) do
    with flag when is_binary(flag) <- audit_flag(reason) do
      [verdict | cause] = String.split(flag, "/", parts: 2)

      # A flag nobody translated yet still shows, as it was written.
      [Map.get(@audit_verdicts, verdict, verdict) | Enum.map(cause, &audit_cause/1)]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")
    end
  end

  defp audit_cause("other"), do: nil
  defp audit_cause(cause), do: Map.get(@audit_causes, cause, cause)

  defp card_title(%{tag_title: t}) when is_binary(t) and t != "", do: t
  defp card_title(%{filename: f}), do: f
  defp card_title(_track), do: "—"

  defp artist_of(%{tag_artist: a}), do: a
  defp artist_of(_track), do: nil

  @impl true
  def render(assigns) do
    items =
      assigns.tab
      |> current_items(assigns.renames, assigns.classifications)
      |> from_origin(assigns)

    eligible = if assigns.tab == :auditoria, do: [], else: tab_items(assigns)
    total = MapSet.size(assigns.selected)
    selected_here = Enum.count(eligible, &MapSet.member?(assigns.selected, &1.id))

    assigns =
      assign(assigns,
        items: items,
        groups: groups(items, assigns.tab),
        eligible: eligible,
        total: total,
        selected_here: selected_here,
        selected_elsewhere: total - selected_here,
        undoing?: MapSet.size(assigns.pending_undos) > 0
      )

    ~H"""
    <.app_shell flash={@flash} active={:revisao} socket={@socket} viewport>
      <div class="flex min-w-0 flex-col desk:min-h-0 desk:flex-1">
        <header class="relative z-30 border-b border-white/6 bg-rail desk:shrink-0">
          <div class="relative mx-auto curation-workspace flex max-w-[1600px] flex-wrap items-center gap-x-5 px-4 desk:min-h-13">
            <h1 class="py-2 text-title font-semibold whitespace-nowrap">Revisão de sugestões</h1>

            <nav aria-label="Tipos de revisão" class="flex flex-wrap self-stretch">
              <.tab
                path={~p"/revisao?aba=renames"}
                label="Renomeações"
                count={@counts.renames}
                active={@tab == :renames}
              />
              <.tab
                path={~p"/revisao?aba=classifications"}
                label="Classificação"
                count={@counts.classifications}
                active={@tab == :classifications}
              />
              <.tab
                path={~p"/revisao?aba=auditoria"}
                label="Auditoria"
                count={@counts.auditoria}
                active={@tab == :auditoria}
              />
            </nav>

            <div :if={@recent_batches != []} class="ml-auto">
              <.applied_batches batches={@recent_batches} />
            </div>
          </div>
        </header>

        <div id="review-bar" class="relative z-20 border-b border-white/8 bg-base desk:shrink-0">
          <div class="relative mx-auto curation-workspace flex min-h-12 max-w-[1600px] flex-wrap items-center gap-x-3 gap-y-1 px-4 py-2">
            <div :if={@eligible != []} class="-mr-1 grid w-9 shrink-0 place-items-center">
              <.mark_box
                checked={marked(@eligible, @selected)}
                label={"Marcar todas (#{length(@eligible)})"}
                phx-click="select_all"
              />
            </div>
            <span
              :if={@eligible != [] and @total == 0}
              class="text-body text-ink-secondary"
              aria-hidden="true"
            >
              Marcar todas
            </span>
            <p
              id="review-selection"
              role="status"
              class={["text-body text-ink-secondary", @total == 0 && "sr-only"]}
            >
              <span :if={@selected_here > 0}>
                {@selected_here} {if @selected_here == 1, do: "marcada", else: "marcadas"}
              </span>
              <span :if={@selected_elsewhere > 0} class={@selected_here > 0 && "text-amber"}>
                {if @selected_here > 0, do: "mais"} {@selected_elsewhere}
                {if @selected_here == 0,
                  do: if(@selected_elsewhere == 1, do: "marcada", else: "marcadas")} em outra fila
              </span>
            </p>
            <button :if={@total > 0} phx-click="clear_selection" class={quiet_button()}>
              Limpar seleção
            </button>
            <p :if={@tab == :auditoria and @items != []} class="text-body text-ink-secondary">
              O nome proposto pode estar errado. Decida uma a uma.
            </p>

            <div class="ml-auto flex flex-wrap items-center justify-end gap-x-2 gap-y-1">
              <p :if={@reeval} role="status" class="px-1 text-body text-ink-secondary">
                {reeval_label(@reeval)}
              </p>
              <.reevaluation_menu :if={@tab == :renames} folders={@folders} />
              <.link
                :if={@tab == :classifications and @origin}
                id="review-origin-filter"
                patch={~p"/revisao?aba=classifications"}
                class={soft_button()}
              >
                Só as que saem de {folder_label(@origin)}
                <span class="text-primary-soft">Ver todas</span>
              </.link>
              <.link
                :if={@tab == :classifications}
                id="review-genre-criteria-link"
                navigate={~p"/generos"}
                class={quiet_button()}
              >
                Editar critérios de gênero <.icon name="hero-arrow-right-mini" class="size-4" />
              </.link>
              <.link
                :if={@tab == :auditoria}
                id="review-recovery-link"
                navigate={~p"/resgate" <> "#quarentena"}
                class={quiet_button()}
              >
                Recuperar arquivos da quarentena <.icon name="hero-arrow-right-mini" class="size-4" />
              </.link>
              <span :if={@undoing? and @total == 0} class="px-1 text-body text-ink-secondary">
                Desfazendo…
              </span>
              <.toast :if={@toast} toast={@toast} />
              <.batch_preview
                :if={@total > 0}
                selected={@selected}
                renames={@renames}
                classifications={@classifications}
                folders={@folders}
              />
              <%!-- One strong action at a time: while a name is being edited, that is Salvar. --%>
              <button
                :if={@total > 0}
                phx-click="apply"
                disabled={@applying? or @undoing?}
                class={
                  if @editing,
                    do: [soft_button(), "disabled:cursor-not-allowed disabled:opacity-40"],
                    else: strong_button()
                }
              >
                {cond do
                  @applying? -> "Aplicando…"
                  @undoing? -> "Desfazendo…"
                  true -> "Aplicar #{@total} no disco"
                end}
              </button>
            </div>
          </div>
          <div
            :if={@reeval && @reeval.status == :running}
            aria-hidden="true"
            class="absolute -bottom-px left-0 h-0.5 bg-primary motion-safe:transition-[width] motion-safe:duration-150 motion-safe:ease-out"
            style={"width:#{reeval_pct(@reeval)}%"}
          />
        </div>

        <section
          id="review-decisions"
          phx-hook=".ReviewQueueFocus"
          data-tab={@tab}
          role="region"
          aria-label="Sugestões para revisar"
          tabindex="0"
          class="focus-visible:-outline-offset-2 desk:min-h-0 desk:flex-1 desk:overflow-y-auto"
        >
          <div class="mx-auto curation-workspace max-w-[1600px]">
            <div :for={{level, items} <- @groups} class="@container">
              <.group_header
                :if={level != :audit}
                level={level}
                items={items}
                selected={@selected}
                explain_high?={@explain_high?}
              />
              <div class="review-rows">
                <.suggestion
                  :for={s <- items}
                  s={s}
                  tab={@tab}
                  selected?={MapSet.member?(@selected, s.id)}
                  editing={@editing}
                  return_focus={@return_focus}
                  explain?={level != :audit and (level != :high or @explain_high?)}
                  folders={@folders}
                  playing_track_id={@playing_track_id}
                />
              </div>
            </div>

            <.empty_queue :if={@items == []} tab={@tab} counts={@counts} />
          </div>
        </section>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".ReviewQueueFocus">
          export default {
            mounted() {
              this.handleEvent("review-batch-item-removed", () => {
                if (document.activeElement !== document.body) return
                const target = document.getElementById("review-batch-summary") || this.el
                target.focus({preventScroll: true})
              })
              // The panels over the list close on Escape, and hand the focus back to their button.
              this.closePanel = event => {
                const panel = event.key === "Escape" && document.querySelector("details[name=review-panel][open]")
                if (!panel) return
                panel.open = false
                if (panel.contains(document.activeElement)) panel.querySelector("summary").focus()
              }
              window.addEventListener("keydown", this.closePanel)
            },
            destroyed() { window.removeEventListener("keydown", this.closePanel) },
            updated() {
              if (this.el.dataset.enterQueue !== this.el.dataset.tab) return
              this.js().removeAttribute(this.el, "data-enter-queue")
              const active = document.activeElement
              if (active === document.body || this.el.contains(active)) this.el.focus()
            }
          }
        </script>
      </div>
    </.app_shell>
    """
  end

  attr :title, :string, required: true
  attr :id, :string, required: true
  attr :summary_id, :string, default: nil
  attr :class, :string, required: true
  attr :width, :string, required: true
  slot :inner_block, required: true

  # Opens over the list, never pushing it. The browser keeps one of them open at a time.
  defp panel(assigns) do
    ~H"""
    <details
      id={@id}
      name="review-panel"
      phx-mounted={JS.ignore_attributes("open")}
      phx-click-away={JS.remove_attribute("open")}
    >
      <summary id={@summary_id} class={["cursor-pointer list-none", @class]}>
        {@title} <.icon name="hero-chevron-down-mini" class="size-4" />
      </summary>
      <div class={["review-panel booth-panel", @width]}>{render_slot(@inner_block)}</div>
    </details>
    """
  end

  attr :folders, :list, required: true

  defp reevaluation_menu(assigns) do
    ~H"""
    <.panel
      id="review-reevaluation-tools"
      title="Reavaliar com IA"
      class={quiet_button()}
      width="w-60"
    >
      <button
        :for={
          {scope, label} <- [
            {"unevaluated", "Só as que ela ainda não viu"},
            {"pending", "Todas as pendentes"},
            {"rejected", "As rejeitadas"}
          ]
        }
        phx-click={
          JS.push("reevaluate") |> JS.remove_attribute("open", to: "#review-reevaluation-tools")
        }
        phx-value-scope={scope}
        class={["w-full", quiet_button()]}
      >
        {label}
      </button>
      <form
        id="reeval-folder-form"
        phx-change="reevaluate_folder"
        class="mt-1 border-t border-white/8 px-2 py-2"
      >
        <label for="reeval-folder" class="mb-1 block text-body-sm text-ink-muted">Uma pasta</label>
        <select
          id="reeval-folder"
          name="folder"
          aria-label="Reavaliar com IA por pasta"
          class="h-8 w-full rounded-md border border-white/8 bg-input px-2 text-body"
        >
          <option value="">Escolher</option>
          <option :for={f <- @folders} value={f.key}>{f.display_name}</option>
        </select>
      </form>
    </.panel>
    """
  end

  attr :level, :atom, required: true
  attr :items, :list, required: true
  attr :selected, :any, required: true
  attr :explain_high?, :boolean, required: true

  defp group_header(assigns) do
    ~H"""
    <header class="sticky top-0 z-10 flex h-9 items-center gap-3 border-b border-white/8 bg-surface px-4">
      <div class="grid w-9 shrink-0 place-items-center">
        <.mark_box
          :if={@level in [:high, :medium]}
          checked={marked(@items, @selected)}
          label={"Marcar #{if @level == :high, do: "alta", else: "média"} confiança (#{length(@items)})"}
          phx-click={"select_#{@level}"}
        />
      </div>
      <h2 class="flex min-w-0 items-center gap-2 text-body font-medium text-ink-secondary">
        <%= if @level == :rejected do %>
          Rejeitadas
        <% else %>
          Confiança <.confidence_chip level={@level} />
        <% end %>
        <span class="font-mono font-normal text-ink-muted">{length(@items)}</span>
        <span :if={@level in [:low, nil]} class="font-normal text-ink-muted">confira uma a uma</span>
      </h2>
      <button
        :if={@level == :high and Enum.any?(@items, &explanation/1)}
        type="button"
        phx-click="toggle_explanations"
        aria-pressed={to_string(@explain_high?)}
        class={["ml-auto", quiet_button()]}
      >
        {if @explain_high?, do: "Esconder o que a IA disse", else: "Ver o que a IA disse"}
      </button>
    </header>
    """
  end

  attr :s, :map, required: true
  attr :tab, :atom, required: true
  attr :selected?, :boolean, required: true
  attr :editing, :string, default: nil
  attr :return_focus, :string, default: nil
  attr :explain?, :boolean, required: true
  attr :folders, :list, required: true
  attr :playing_track_id, :string, default: nil

  defp suggestion(assigns) do
    ~H"""
    <.suggestion_card
      id={@s.id}
      type={if @tab == :classifications, do: :classification, else: :rename}
      status={@s.status}
      selected={@selected?}
      auditing={@tab == :auditoria}
      editing={@editing == @s.id}
      return_focus={@return_focus == @s.id}
      artist={artist_of(@s.track)}
      title={card_title(@s.track)}
      from={if @tab != :classifications, do: @s.from_filename}
      to={if @tab == :classifications, do: @s.to_genre_folder, else: @s.to_filename}
      from_folder={@s.track && @s.track.genre_folder}
      rationale={if @explain?, do: explanation(@s)}
      alert={if @tab != :classifications, do: audit_alert(@s.reason)}
      apply_error={if @tab != :auditoria and @s.status == :pending, do: @s.error}
      folders={@folders}
      audio_src={~p"/audio/#{@s.track_id}"}
      track_id={@s.track_id}
      track_path={TrackNavigation.from_review(@s.track_id, @tab)}
      playing?={@s.track_id == @playing_track_id}
      cover_src={cover_src(@s.track)}
    >
      <:action :if={@tab == :renames and @s.status == :pending}>
        <button
          phx-click="reevaluate_one"
          phx-value-id={@s.id}
          aria-label={"Reavaliar com IA: #{card_title(@s.track)}"}
          title="Reavaliar com IA"
          class={quiet_button()}
        >
          Reavaliar
        </button>
      </:action>
      <:action :if={@tab == :auditoria}>
        <button
          phx-click="re_resolve"
          phx-value-id={@s.id}
          aria-label={"Consultar Soundcharts: #{card_title(@s.track)}"}
          data-confirm="Re-resolver gasta chamadas da cota Soundcharts. Continuar?"
          disabled={not Beatgrid.Integrations.configured?(:soundcharts)}
          class={quiet_button()}
        >
          Consultar Soundcharts
        </button>
        <.integration_gate key={:soundcharts} />
      </:action>
      <:decision :if={@tab == :auditoria}>
        <button
          phx-click="dismiss_audit"
          phx-value-id={@s.id}
          aria-label={"Ignorar alerta: #{card_title(@s.track)}"}
          class={soft_button()}
        >
          Ignorar alerta
        </button>
      </:decision>
      <:removal :if={@tab == :auditoria}>
        <button
          phx-click="quarantine"
          phx-value-id={@s.id}
          aria-label={"Mover para a quarentena: #{card_title(@s.track)}"}
          data-confirm="Mover esta faixa para _Quarantine no disco?"
          class={quiet_button("hover:bg-coral/10 hover:text-coral-soft")}
        >
          Mover para a quarentena
        </button>
      </:removal>
    </.suggestion_card>
    """
  end

  # A classification keeps the AI's phrase in `reason`; a rename, in `rationale`.
  defp explanation(%MoveSuggestion{reason: reason}), do: reason
  defp explanation(%{rationale: rationale}), do: rationale

  attr :selected, :any, required: true
  attr :renames, :list, required: true
  attr :classifications, :list, required: true
  attr :folders, :list, required: true

  defp batch_preview(assigns) do
    folders = Map.new(assigns.folders, &{&1.key, &1.display_name})

    renames =
      for s <- assigns.renames,
          MapSet.member?(assigns.selected, s.id),
          do: {s, s.track.rel_path, "Renomear para", s.to_filename}

    moves =
      for s <- assigns.classifications,
          MapSet.member?(assigns.selected, s.id),
          do:
            {s, s.from_rel_path, "Mover para a pasta",
             Map.get(folders, s.to_genre_folder, s.to_genre_folder)}

    assigns = assign(assigns, changes: renames ++ moves)

    ~H"""
    <.panel
      id="review-batch-preview"
      summary_id="review-batch-summary"
      title="Conferir lote"
      class={soft_button()}
      width="w-[42.5rem]"
    >
      <ul
        aria-label="Alterações selecionadas para aplicar no disco"
        class="divide-y divide-white/8"
      >
        <li
          :for={{s, path, action, destination} <- @changes}
          id={"batch-item-#{s.id}"}
          class="flex items-center gap-3 py-2"
        >
          <div class="min-w-0 flex-1 font-mono text-body leading-[18px] [overflow-wrap:anywhere]">
            <p class="text-ink-muted">{path}</p>
            <p class="text-ink">
              <span class="font-sans text-body-sm text-ink-muted">{action}</span> {destination}
            </p>
          </div>
          <button
            type="button"
            phx-click="remove_from_batch"
            phx-value-id={s.id}
            aria-label={"Retirar do lote: #{path} · #{action} #{destination}"}
            class={quiet_button()}
          >
            Retirar
          </button>
        </li>
      </ul>
    </.panel>
    """
  end

  attr :tab, :atom, required: true
  attr :counts, :map, required: true

  defp empty_queue(assigns) do
    next = Enum.find(@queue_order, &(assigns.counts[&1] > 0))
    assigns = assign(assigns, :next, next)

    ~H"""
    <div id="review-empty" class="px-4 py-5">
      <h2 class="text-body-lg font-semibold text-ink">
        {case @tab do
          :renames -> "Nenhuma renomeação pendente"
          :classifications -> "Nenhuma classificação pendente"
          :auditoria -> "Nenhum alerta de auditoria"
        end}
      </h2>
      <.link
        :if={@next}
        patch={~p"/revisao?aba=#{@next}"}
        phx-click={JS.set_attribute({"data-enter-queue", to_string(@next)}, to: "#review-decisions")}
        class="booth-context mt-1 inline-flex items-center gap-1.5 py-1 text-body font-medium text-primary-soft hover:underline"
      >
        {review_queue_action(@next, @counts[@next])}
        <.icon name="hero-arrow-right-mini" class="size-4" />
      </.link>
      <.link
        :if={!@next}
        navigate={~p"/"}
        class="booth-context mt-1 inline-flex items-center gap-1.5 py-1 text-body font-medium text-primary-soft hover:underline"
      >
        Voltar à biblioteca <.icon name="hero-arrow-right-mini" class="size-4" />
      </.link>
    </div>
    """
  end

  defp review_queue_action(:renames, 1), do: "Revisar 1 renomeação"
  defp review_queue_action(:renames, count), do: "Revisar #{count} renomeações"
  defp review_queue_action(:classifications, 1), do: "Revisar 1 classificação"
  defp review_queue_action(:classifications, count), do: "Revisar #{count} classificações"
  defp review_queue_action(:auditoria, 1), do: "Revisar 1 alerta de auditoria"
  defp review_queue_action(:auditoria, count), do: "Revisar #{count} alertas de auditoria"

  attr :path, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :active, :boolean, required: true

  defp tab(assigns) do
    ~H"""
    <.link
      patch={@path}
      aria-current={@active && "page"}
      class={[
        "booth-feedback booth-press flex items-center gap-1.5 border-b-2 px-3 py-2 text-body font-medium whitespace-nowrap",
        @active && "border-primary text-primary-soft",
        !@active && "border-transparent text-ink-muted hover:text-ink"
      ]}
    >
      {@label} <span class="font-mono">{@count}</span>
    </.link>
    """
  end

  attr :batches, :list, required: true

  # The undo used to live and die inside a toast: reload the page, navigate away
  # or dismiss it, and the only way back from 200 moved files was gone. The last
  # batches stay listed here so the reversal outlives the message.
  defp applied_batches(assigns) do
    ~H"""
    <.panel id="review-batches" title="Lotes aplicados" class={quiet_button()} width="w-[28rem]">
      <ul aria-label="Lotes aplicados recentemente" class="divide-y divide-white/8">
        <li :for={b <- @batches} class="flex items-center justify-between gap-3 py-2">
          <div class="min-w-0">
            <p class="text-body-lg leading-[18px] font-semibold text-ink">{batch_changes(b.kinds)}</p>
            <p class="text-body-sm leading-4 text-ink-muted">
              {if b.by_ai?, do: "A IA guardou sozinha", else: "Você aplicou"} {format_batch_at(b.at)}
            </p>
          </div>
          <button
            :if={b.undoable?}
            phx-click="undo"
            phx-value-batch={b.batch_id}
            class={soft_button()}
          >
            Desfazer {b.left} {if b.left == 1, do: "alteração", else: "alterações"}
          </button>
          <span :if={not b.undoable?} class="text-body-sm text-ink-faint">desfeito</span>
        </li>
      </ul>
    </.panel>
    """
  end

  defp batch_changes(kinds) do
    changes =
      for {kind, what} <- [
            rename: "de nome",
            move: "de pasta",
            tag: "de tag",
            quarantine: "para a quarentena"
          ],
          count = kinds[kind],
          do: {count, what}

    [{count, what} | rest] = changes
    first = "#{count} #{if count == 1, do: "mudança", else: "mudanças"} #{what}"

    case Enum.map(rest, fn {count, what} -> "#{count} #{what}" end) do
      [] -> first
      others -> Enum.join([first | Enum.drop(others, -1)], ", ") <> " e " <> List.last(others)
    end
  end

  attr :toast, :any, required: true

  defp toast(assigns) do
    ~H"""
    <div
      id="review-toast"
      role="status"
      class={[
        "flex min-h-8 items-center gap-3 rounded-md border py-0.5 pr-1 pl-3",
        toast_frame(@toast)
      ]}
    >
      <p class="text-body text-ink">{toast_message(@toast)}</p>
      <%!-- Desfazer sits well clear of ✕: they used to be 12px apart, and missing
            the target dismissed the only reversal the screen offered. --%>
      <div class="flex items-center gap-4">
        <button
          :if={match?({:applied, _}, @toast)}
          phx-click="undo"
          phx-value-batch={elem(@toast, 1).batch_id}
          class={[
            "rounded-sm px-2 py-1 text-body font-semibold hover:underline",
            toast_accent(@toast)
          ]}
        >
          Desfazer
        </button>
        <button
          phx-click="dismiss_toast"
          aria-label="Fechar aviso"
          class="grid size-7 place-items-center rounded-sm text-ink-muted hover:text-ink"
        ><.icon name="hero-x-mark" class="size-4" /></button>
      </div>
    </div>
    """
  end

  @doc false
  # The frame carries the outcome before the sentence is read. A partial apply is
  # not a success: some of the disk moved and some did not, which is the state a
  # DJ most needs to notice.
  def toast_tone({:applied, %{failed: f}}) when f > 0, do: :warn
  def toast_tone({:error, _reason}), do: :error
  def toast_tone({:apply_failed, _}), do: :error
  def toast_tone({:undo_failed, _}), do: :error
  def toast_tone({:budget_exhausted, _}), do: :warn
  def toast_tone({:no_match, _}), do: :neutral
  def toast_tone({:resolving, _}), do: :neutral
  def toast_tone(_outcome), do: :ok

  defp toast_frame(outcome) do
    case toast_tone(outcome) do
      :ok -> "border-green/30 bg-green/10"
      :warn -> "border-amber/35 bg-amber/10"
      :error -> "border-coral/35 bg-coral/10"
      :neutral -> "border-white/10 bg-white/5"
    end
  end

  defp toast_accent(outcome) do
    case toast_tone(outcome) do
      :warn -> "text-amber"
      :error -> "text-coral"
      _ -> "text-green"
    end
  end

  defp format_batch_at(%DateTime{} = at) do
    case DateTime.diff(DateTime.utc_now(), at, :minute) do
      m when m < 1 -> "agora há pouco"
      m when m < 60 -> "há #{m} min"
      m when m < 1440 -> "há #{div(m, 60)}h"
      m -> "há #{div(m, 1440)}d"
    end
  end

  defp toast_message({:applied, %{applied: n, failed: 0}}),
    do: "#{n} alterações aplicadas no disco."

  defp toast_message({:applied, %{applied: n, failed: f}}),
    do: "#{n} aplicadas no disco, #{f} falharam."

  defp toast_message({:undone, %{undone: n, failed: 0}}), do: "#{n} alterações desfeitas."

  defp toast_message({:undone, %{undone: n, failed: f}}),
    do: "#{n} alterações desfeitas, #{f} não voltaram."

  defp toast_message({:apply_failed, _}),
    do: "A aplicação parou antes de terminar. Confira o que mudou e aplique de novo o que ficou."

  defp toast_message({:undo_failed, _}),
    do: "Não consegui desfazer o lote inteiro. Confira o que voltou e tente de novo."

  defp toast_message({:quarantined, _}), do: "Faixa movida para _Quarantine."
  defp toast_message({:resolving, _}), do: "Re-resolvendo no Soundcharts…"
  defp toast_message({:resolved, _}), do: "Re-resolvido — confira a nova sugestão em Renomeações."
  defp toast_message({:no_match, _}), do: "Sem novo match no Soundcharts."
  defp toast_message({:budget_exhausted, _}), do: "Cota Soundcharts esgotada. Tentará mais tarde."
  defp toast_message({:error, _reason}), do: "Falha na operação. Nada foi alterado."

  # The card was resolved elsewhere (another tab, a finished job) before this click.
  defp stale_card(socket) do
    socket |> put_flash(:error, "A sugestão saiu da fila. A lista foi atualizada.") |> load()
  end

  defp re_resolve_toast(:resolved), do: {:resolved, %{}}
  defp re_resolve_toast(:no_match), do: {:no_match, %{}}
  defp re_resolve_toast(:budget_exhausted), do: {:budget_exhausted, %{}}
  defp re_resolve_toast(_other), do: {:error, :re_resolve}

  defp reeval_label(%{status: :error}), do: "A reavaliação não entrou na fila. Tente de novo."
  defp reeval_label(%{status: :queued}), do: "IA reavaliando, na fila…"

  defp reeval_label(%{status: :running, done: d, total: t}),
    do: "IA reavaliando, #{d} de #{t}"

  defp reeval_label(%{status: :done, updated: u}),
    do: "Reavaliação concluída: #{u} #{if u == 1, do: "atualizada", else: "atualizadas"}."

  defp reeval_label(_), do: "IA reavaliando…"

  defp reeval_pct(%{done: d, total: t}) when is_integer(t) and t > 0, do: round(d / t * 100)
  defp reeval_pct(_), do: 0
end
