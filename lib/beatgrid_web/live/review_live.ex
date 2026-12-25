defmodule BeatgridWeb.ReviewLive do
  @moduledoc "Revisão de sugestões — approve/edit/reject suggestions, then apply to disk."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Library.GenreFolders
  alias Beatgrid.{Operations, Playback, Review}
  alias Beatgrid.Workers.{ReevaluateWorker, ReResolveWorker, ReviewApplyWorker, UndoBatchWorker}
  alias BeatgridWeb.TrackNavigation

  @queue_order [:renames, :classifications, :auditoria]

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

  def handle_event("select_all", _params, socket) do
    ids = socket.assigns |> tab_items() |> Enum.map(& &1.id)
    {:noreply, update(socket, :selected, &MapSet.union(&1, MapSet.new(ids)))}
  end

  def handle_event("select_high", _params, socket) do
    ids = socket.assigns |> tab_items() |> Enum.filter(&high_confidence?/1) |> Enum.map(& &1.id)
    {:noreply, update(socket, :selected, &MapSet.union(&1, MapSet.new(ids)))}
  end

  # Adds (unions) the medium-confidence cards — composable with "alta", so both
  # clicks together select medium-and-up while lows stay for eyeball review.
  def handle_event("select_medium", _params, socket) do
    ids = socket.assigns |> tab_items() |> Enum.filter(&medium_confidence?/1) |> Enum.map(& &1.id)
    {:noreply, update(socket, :selected, &MapSet.union(&1, MapSet.new(ids)))}
  end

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

  # What the "Marcar…" buttons may select. A rejected card renders no checkbox,
  # so including it here would put an invisible, undeselectable item in the
  # count — and the domain refuses to apply it anyway.
  defp tab_items(assigns) do
    assigns.tab
    |> current_items(assigns.renames, assigns.classifications)
    |> from_origin(assigns)
    |> Enum.filter(&actionable?/1)
  end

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

  # high-confidence = rename match :high, or classification score >= 0.8
  defp high_confidence?(%{confidence: :high}), do: true
  defp high_confidence?(%{confidence: c}) when is_float(c), do: c >= 0.8
  defp high_confidence?(_), do: false

  # medium-confidence = rename match :medium, or classification score in [0.5, 0.8)
  # (the same band `move_level/1` labels medium).
  defp medium_confidence?(%{confidence: :medium}), do: true
  defp medium_confidence?(%{confidence: c}) when is_float(c), do: c >= 0.5 and c < 0.8
  defp medium_confidence?(_), do: false

  defp audit_flag(reason) when is_binary(reason) do
    case Regex.run(~r/^\[audit:([^\]]+)\]/, reason) do
      [_, tag] -> tag
      _ -> nil
    end
  end

  defp audit_flag(_reason), do: nil

  defp move_level(c) when is_float(c) and c >= 0.8, do: :high
  defp move_level(c) when is_float(c) and c >= 0.5, do: :medium
  defp move_level(_c), do: :low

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
    selected_here = Enum.count(eligible, &MapSet.member?(assigns.selected, &1.id))

    assigns =
      assign(assigns,
        items: items,
        first_rejected: Enum.find(items, &(&1.status == :rejected)),
        eligible: eligible,
        selected_here: selected_here,
        selected_elsewhere: MapSet.size(assigns.selected) - selected_here,
        high_count: Enum.count(eligible, &high_confidence?/1),
        medium_count: Enum.count(eligible, &medium_confidence?/1)
      )

    ~H"""
    <.app_shell flash={@flash} active={:revisao} socket={@socket} viewport>
      <div class="flex min-w-0 flex-col desk:min-h-0 desk:flex-1">
        <header class="border-b border-white/6 bg-rail desk:shrink-0">
          <div class="mx-auto curation-workspace max-w-[1600px] px-3 pt-4 sm:px-6 desk:flex desk:flex-wrap desk:items-end desk:justify-between desk:gap-3 review-nav desk:px-4 desk:pt-2">
            <h1 class="text-[22px] font-semibold desk:pb-2">Revisão de sugestões</h1>

            <nav
              aria-label="Tipos de revisão"
              class="mt-3 grid grid-cols-3 gap-1 sm:flex sm:flex-wrap desk:mt-0"
            >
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
          </div>
        </header>

        <div class="mx-auto w-full curation-workspace max-w-[1600px] px-3 py-4 sm:px-6 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:gap-2 desk:px-4 desk:py-3">
          <.toast :if={@toast} toast={@toast} />

          <div class="mb-4 flex flex-wrap items-start gap-2 desk:mb-0 desk:shrink-0">
            <.applied_batches :if={@recent_batches != []} batches={@recent_batches} />

            <.link
              :if={@tab == :classifications}
              id="review-genre-criteria-link"
              navigate={~p"/generos"}
              class="booth-context booth-press inline-flex items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body text-primary hover:underline"
            >
              Editar critérios de gênero <.icon name="hero-arrow-right-mini" class="size-4" />
            </.link>

            <.link
              :if={@tab == :classifications and @origin}
              id="review-origin-filter"
              patch={~p"/revisao?aba=classifications"}
              class="booth-context booth-press inline-flex items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink"
            >
              Só as que saem de {folder_label(@origin)}
              <span class="text-primary">Ver todas</span>
            </.link>

            <.link
              :if={@tab == :auditoria}
              id="review-recovery-link"
              navigate={~p"/resgate" <> "#quarentena"}
              class="booth-context booth-press inline-flex items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body text-primary hover:underline"
            >
              Recuperar arquivos da quarentena <.icon name="hero-arrow-right-mini" class="size-4" />
            </.link>

            <details
              :if={@tab == :renames}
              id="review-reevaluation-tools"
              class="max-w-full rounded-md border border-white/10 bg-input px-3 py-2"
            >
              <summary class="booth-context cursor-pointer text-body font-medium text-ink-secondary">
                Reavaliar renomeações com IA
              </summary>
              <div class="booth-panel mt-2 flex flex-wrap items-center gap-1.5">
                <button phx-click="reevaluate" phx-value-scope="unevaluated" class={reeval_btn()}>
                  Não-avaliados
                </button>
                <button phx-click="reevaluate" phx-value-scope="pending" class={reeval_btn()}>
                  Pendentes
                </button>
                <button phx-click="reevaluate" phx-value-scope="rejected" class={reeval_btn()}>
                  Rejeitados
                </button>
                <form
                  id="reeval-folder-form"
                  phx-change="reevaluate_folder"
                  class="min-w-0 max-w-full"
                >
                  <select
                    name="folder"
                    aria-label="Reavaliar com IA por pasta"
                    class="h-8 max-w-full rounded-md border border-white/8 bg-input px-2 py-1.5 text-body"
                  >
                    <option value="">Por pasta…</option>
                    <option :for={f <- @folders} value={f.key}>{f.display_name}</option>
                  </select>
                </form>
              </div>
            </details>
          </div>

          <div
            :if={@eligible != [] or MapSet.size(@selected) > 0}
            class="mb-4 rounded-xl border border-white/8 bg-surface px-3 py-3 desk:mb-0 desk:shrink-0 desk:py-2"
          >
            <div class="flex flex-wrap items-center justify-between gap-3 review-batch">
              <div
                :if={@eligible != []}
                role="group"
                aria-label="Marcar sugestões por confiança"
                class="flex flex-wrap items-center gap-1.5"
              >
                <span class="mr-1 text-body-sm text-ink-muted">Marcar:</span>
                <button
                  phx-click="select_high"
                  disabled={@high_count == 0}
                  aria-label={"Marcar alta confiança (#{@high_count})"}
                  class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink disabled:cursor-not-allowed disabled:opacity-50"
                >
                  Alta <span class="font-mono text-ink-muted">({@high_count})</span>
                </button>
                <button
                  phx-click="select_medium"
                  disabled={@medium_count == 0}
                  aria-label={"Marcar média confiança (#{@medium_count})"}
                  title="Soma à seleção atual — clique também em alta pra pegar as duas faixas de confiança"
                  class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink disabled:cursor-not-allowed disabled:opacity-50"
                >
                  Média <span class="font-mono text-ink-muted">({@medium_count})</span>
                </button>
                <button
                  phx-click="select_all"
                  aria-label={"Marcar todas (#{length(@eligible)})"}
                  class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body text-ink-secondary hover:text-ink"
                >
                  Todas <span class="font-mono text-ink-muted">({length(@eligible)})</span>
                </button>
              </div>

              <p id="review-selection" role="status" class="text-body text-ink-secondary">
                <%= if @tab == :auditoria do %>
                  Seleção nas filas de sugestões: <b class="font-mono">{MapSet.size(@selected)}</b>
                <% else %>
                  <b class="font-mono">{@selected_here}</b>
                  {if @selected_here == 1, do: "selecionada", else: "selecionadas"} nesta fila
                  <span :if={@selected_elsewhere > 0} class="text-amber">
                    · <b class="font-mono">{@selected_elsewhere}</b>
                    em {if @selected_elsewhere == 1, do: "outra fila", else: "outras filas"}
                  </span>
                <% end %>
              </p>

              <div class="ml-auto flex flex-wrap items-center justify-end gap-2 review-apply">
                <button
                  :if={MapSet.size(@selected) > 0}
                  phx-click="clear_selection"
                  class="rounded-md px-3 py-2 text-body text-ink-secondary hover:text-ink"
                >
                  Limpar seleção
                </button>
                <button
                  phx-click="apply"
                  disabled={
                    @applying? or MapSet.size(@pending_undos) > 0 or MapSet.size(@selected) == 0
                  }
                  class="booth-feedback booth-press rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white disabled:cursor-not-allowed disabled:opacity-40"
                >
                  {cond do
                    @applying? -> "Aplicando…"
                    MapSet.size(@pending_undos) > 0 -> "Desfazendo…"
                    true -> "Aplicar #{MapSet.size(@selected)} no disco"
                  end}
                </button>
              </div>
            </div>

            <.batch_preview
              :if={MapSet.size(@selected) > 0}
              selected={@selected}
              renames={@renames}
              classifications={@classifications}
              folders={@folders}
            />
          </div>

          <div
            :if={@reeval}
            role="status"
            class="mb-3 rounded-lg border border-white/8 bg-surface px-3 py-2 desk:mb-0 desk:shrink-0"
          >
            <p class="text-body-sm text-ink-secondary">{reeval_label(@reeval)}</p>
            <div class="mt-1.5 h-1.5 w-full rounded-full bg-white/5">
              <div
                class="h-full rounded-full bg-primary motion-safe:transition-[width] motion-safe:duration-150 motion-safe:ease-out"
                style={"width:#{reeval_pct(@reeval)}%"}
              />
            </div>
          </div>

          <section
            id="review-decisions"
            phx-hook=".ReviewQueueFocus"
            data-tab={@tab}
            role="region"
            aria-label="Sugestões para revisar"
            tabindex="0"
            class="desk:min-h-0 desk:flex-1 desk:overflow-y-auto"
          >
            <div
              :if={@items != []}
              class="@container review-rows divide-y divide-white/8"
            >
              <%= for s <- @items do %>
                <h2
                  :if={@tab != :auditoria and s == @first_rejected}
                  class="col-span-full px-2 py-3 text-body-lg font-semibold text-ink-secondary @2xl:px-3"
                >
                  Sugestões rejeitadas
                </h2>
                <.suggestion_card
                  :if={@tab == :classifications}
                  id={s.id}
                  type={:classification}
                  status={s.status}
                  selected={MapSet.member?(@selected, s.id)}
                  editing={@editing == s.id}
                  return_focus={@return_focus == s.id}
                  artist={artist_of(s.track)}
                  title={card_title(s.track)}
                  from_folder={s.track && s.track.genre_folder}
                  to={s.to_genre_folder}
                  confidence_level={move_level(s.confidence)}
                  rationale={s.reason}
                  apply_error={if s.status == :pending, do: s.error}
                  folders={@folders}
                  audio_src={~p"/audio/#{s.track_id}"}
                  track_id={s.track_id}
                  track_path={TrackNavigation.from_review(s.track_id, @tab)}
                  playing?={s.track_id == @playing_track_id}
                  cover_src={cover_src(s.track)}
                />
                <.suggestion_card
                  :if={@tab == :renames}
                  id={s.id}
                  type={:rename}
                  status={s.status}
                  selected={MapSet.member?(@selected, s.id)}
                  editing={@editing == s.id}
                  return_focus={@return_focus == s.id}
                  artist={artist_of(s.track)}
                  title={card_title(s.track)}
                  from={s.from_filename}
                  to={s.to_filename}
                  confidence_level={s.confidence}
                  audit={audit_flag(s.reason)}
                  audio_src={~p"/audio/#{s.track_id}"}
                  track_id={s.track_id}
                  track_path={TrackNavigation.from_review(s.track_id, @tab)}
                  playing?={s.track_id == @playing_track_id}
                  cover_src={cover_src(s.track)}
                  rationale={s.rationale}
                  apply_error={if s.status == :pending, do: s.error}
                >
                  <:action :if={s.status == :pending}>
                    <button
                      phx-click="reevaluate_one"
                      phx-value-id={s.id}
                      aria-label={"Reavaliar com IA: #{card_title(s.track)}"}
                      title="Reavaliar com IA"
                      class="booth-feedback booth-press rounded-md px-3 py-2 text-body text-ink-secondary hover:bg-input hover:text-ink"
                    >
                      Reavaliar
                    </button>
                  </:action>
                </.suggestion_card>
                <.suggestion_card
                  :if={@tab == :auditoria}
                  id={s.id}
                  type={:rename}
                  status={s.status}
                  selectable={false}
                  editing={@editing == s.id}
                  return_focus={@return_focus == s.id}
                  artist={artist_of(s.track)}
                  title={card_title(s.track)}
                  from={s.from_filename}
                  to={s.to_filename}
                  confidence_level={s.confidence}
                  audit={audit_flag(s.reason)}
                  audio_src={~p"/audio/#{s.track_id}"}
                  track_id={s.track_id}
                  track_path={TrackNavigation.from_review(s.track_id, @tab)}
                  playing?={s.track_id == @playing_track_id}
                  cover_src={cover_src(s.track)}
                >
                  <:extra>
                    <button
                      phx-click="re_resolve"
                      phx-value-id={s.id}
                      aria-label={"Consultar Soundcharts: #{card_title(s.track)}"}
                      data-confirm="Re-resolver gasta chamadas da cota Soundcharts. Continuar?"
                      disabled={not Beatgrid.Integrations.configured?(:soundcharts)}
                      class="rounded-md bg-input px-2.5 py-1 text-[11px] text-ink-muted hover:text-ink disabled:opacity-40 disabled:cursor-not-allowed"
                    >
                      Consultar Soundcharts
                    </button>
                    <.integration_gate key={:soundcharts} />
                    <button
                      phx-click="dismiss_audit"
                      phx-value-id={s.id}
                      aria-label={"Ignorar alerta: #{card_title(s.track)}"}
                      class="rounded-md bg-input px-2.5 py-1 text-[11px] text-ink-muted hover:text-ink"
                    >
                      Ignorar alerta
                    </button>
                    <button
                      phx-click="quarantine"
                      phx-value-id={s.id}
                      aria-label={"Mover para a quarentena: #{card_title(s.track)}"}
                      data-confirm="Mover esta faixa para _Quarantine no disco?"
                      class="rounded-md bg-coral/10 px-2.5 py-1 text-[11px] text-coral hover:bg-coral/20"
                    >
                      Mover para a quarentena
                    </button>
                  </:extra>
                </.suggestion_card>
              <% end %>
            </div>

            <.empty_queue :if={@items == []} tab={@tab} counts={@counts} />
          </section>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".ReviewQueueFocus">
            export default {
              mounted() {
                this.handleEvent("review-batch-item-removed", () => {
                  if (document.activeElement !== document.body) return
                  const target = document.getElementById("review-batch-summary") || this.el
                  target.focus({preventScroll: true})
                })
              },
              updated() {
                if (this.el.dataset.enterQueue !== this.el.dataset.tab) return
                this.js().removeAttribute(this.el, "data-enter-queue")
                const active = document.activeElement
                if (active === document.body || this.el.contains(active)) this.el.focus()
              }
            }
          </script>
        </div>
      </div>
    </.app_shell>
    """
  end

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
    <details
      id="review-batch-preview"
      phx-mounted={JS.ignore_attributes("open")}
      class="mt-2 border-t border-white/8 pt-2"
    >
      <summary
        id="review-batch-summary"
        class="w-fit cursor-pointer rounded-sm text-body font-semibold text-primary-soft"
      >
        Conferir lote
      </summary>
      <ul
        aria-label="Alterações selecionadas para aplicar no disco"
        class="mt-2 max-h-40 divide-y divide-white/8 overflow-y-auto overscroll-contain"
      >
        <li
          :for={{s, path, action, destination} <- @changes}
          id={"batch-item-#{s.id}"}
          class="grid items-center gap-x-4 gap-y-1 py-2 sm:grid-cols-[minmax(0,1fr)_minmax(0,1fr)_auto]"
        >
          <div class="min-w-0">
            <p class="text-body font-semibold text-ink [overflow-wrap:anywhere]">
              {card_title(s.track)}
            </p>
            <p class="font-mono text-body-sm text-ink-muted [overflow-wrap:anywhere]">{path}</p>
          </div>
          <p class="min-w-0 text-body text-ink-secondary">
            <span class="block text-caption text-ink-muted">{action}</span>
            <span class="font-mono [overflow-wrap:anywhere]">{destination}</span>
          </p>
          <button
            type="button"
            phx-click="remove_from_batch"
            phx-value-id={s.id}
            aria-label={"Retirar do lote: #{path} · #{action} #{destination}"}
            class="booth-feedback w-fit rounded-md px-2 py-1.5 text-body font-medium text-ink-secondary hover:bg-input hover:text-ink"
          >
            Retirar do lote
          </button>
        </li>
      </ul>
    </details>
    """
  end

  attr :tab, :atom, required: true
  attr :counts, :map, required: true

  defp empty_queue(assigns) do
    next = Enum.find(@queue_order, &(assigns.counts[&1] > 0))
    assigns = assign(assigns, :next, next)

    ~H"""
    <div id="review-empty" class="rounded-xl border border-white/8 bg-surface px-4 py-4">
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
        "booth-feedback booth-press flex min-w-0 flex-col items-center justify-center gap-1 border-b-2 px-2 py-2 text-body-sm font-medium sm:flex-row sm:gap-2 sm:px-3",
        @active && "border-primary bg-surface text-primary",
        !@active && "border-transparent text-ink-muted hover:text-ink"
      ]}
    >
      {@label}
      <span class={[
        "rounded-full px-1.5 py-px font-mono text-[10px]",
        @active && "bg-primary/20 text-primary-soft",
        !@active && "bg-white/8 text-ink-muted"
      ]}>
        {@count}
      </span>
    </.link>
    """
  end

  attr :batches, :list, required: true

  # The undo used to live and die inside a toast: reload the page, navigate away
  # or dismiss it, and the only way back from 200 moved files was gone. The last
  # batches stay listed here so the reversal outlives the message.
  defp applied_batches(assigns) do
    ~H"""
    <details class="max-w-full rounded-md border border-white/10 bg-input px-3 py-2">
      <summary class="cursor-pointer text-body font-medium text-ink-secondary">
        Últimos lotes aplicados
      </summary>
      <ul
        aria-label="Lotes aplicados recentemente"
        class="booth-panel mt-2 divide-y divide-white/5 desk:max-h-28 desk:overflow-y-auto"
      >
        <li :for={b <- @batches} class="flex items-center justify-between gap-3 py-1.5">
          <p class="text-body-sm text-ink-secondary">
            {b.count} {if b.count == 1, do: "alteração", else: "alterações"} · {format_batch_at(b.at)}
          </p>
          <button
            :if={b.undoable?}
            phx-click="undo"
            phx-value-batch={b.batch_id}
            class="text-body-sm font-semibold text-primary hover:underline"
          >
            Desfazer
          </button>
          <span :if={not b.undoable?} class="text-caption text-ink-faint">desfeito</span>
        </li>
      </ul>
    </details>
    """
  end

  attr :toast, :any, required: true

  defp toast(assigns) do
    ~H"""
    <div
      id="review-toast"
      role="status"
      class={[
        "mb-4 flex flex-wrap items-center justify-between gap-3 rounded-lg border px-4 py-3 desk:mb-0 desk:shrink-0",
        toast_frame(@toast)
      ]}
    >
      <p class="text-body-sm text-ink">{toast_message(@toast)}</p>
      <%!-- Desfazer sits well clear of ✕: they used to be 12px apart, and missing
            the target dismissed the only reversal the screen offered. --%>
      <div class="flex items-center gap-6">
        <button
          :if={match?({:applied, _}, @toast)}
          phx-click="undo"
          phx-value-batch={elem(@toast, 1).batch_id}
          class={["text-body-sm font-semibold hover:underline", toast_accent(@toast)]}
        >
          Desfazer
        </button>
        <button
          phx-click="dismiss_toast"
          aria-label="Fechar aviso"
          class="text-ink-muted hover:text-ink text-body-sm"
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

  defp reeval_btn,
    do:
      "booth-feedback booth-press rounded-md border border-white/10 bg-input px-2.5 py-1.5 text-[12px] text-ink-secondary hover:text-ink"

  defp reeval_label(%{status: :error}), do: "Falha ao enfileirar a re-avaliação."
  defp reeval_label(%{status: :queued}), do: "Re-avaliando com IA — na fila…"

  defp reeval_label(%{status: :running, done: d, total: t}),
    do: "Re-avaliando com IA — #{d}/#{t}…"

  defp reeval_label(%{status: :done, updated: u}),
    do: "Re-avaliação concluída — #{u} atualizada(s)."

  defp reeval_label(_), do: "Re-avaliando com IA…"

  defp reeval_pct(%{done: d, total: t}) when is_integer(t) and t > 0, do: round(d / t * 100)
  defp reeval_pct(_), do: 0
end
