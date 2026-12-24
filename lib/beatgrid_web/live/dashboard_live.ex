defmodule BeatgridWeb.DashboardLive do
  @moduledoc "Painel — what is waiting for the DJ, distribution charts, and AI repertoire gaps."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI
  import BeatgridWeb.RecommendationComponents, only: [rec_row: 1]

  alias Beatgrid.Dashboard
  alias Beatgrid.Library.Health
  alias BeatgridWeb.LibraryNavigation

  @charts [
    {"genres", "Gêneros"},
    {"artists", "Artistas"},
    {"tempo", "Andamento (BPM)"},
    {"decades", "Décadas"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Dashboard.subscribe()
    end

    {:ok, assign(socket, Dashboard.snapshot())}
  end

  defp assign_gaps(socket, folder) do
    assign(socket, Dashboard.gaps(folder))
  end

  @impl true
  def handle_params(params, _uri, socket) do
    floor = tempo_floor(params["andamento"])

    chart_param =
      if List.keymember?(@charts, params["distribuicao"], 0), do: params["distribuicao"]

    chart = chart_param || if(floor, do: "tempo", else: "genres")
    socket = assign(socket, tempo_floor: floor, chart: chart, chart_param: chart_param)
    key = params["genero"]
    folders = socket.assigns.folders

    folder =
      if Enum.any?(folders, &(&1.key == key)),
        do: key,
        else: folders |> List.first() |> then(&(&1 && &1.key))

    if folder == socket.assigns.gaps_folder,
      do: {:noreply, socket},
      else: {:noreply, assign_gaps(socket, folder)}
  end

  defp panel_path(folder, floor, chart) do
    params =
      Enum.reject([genero: folder, andamento: floor, distribuicao: chart], fn {_key, value} ->
        is_nil(value)
      end)

    ~p"/painel?#{params}"
  end

  defp folder_path(key, floor, chart), do: panel_path(key, floor, chart) <> "#dashboard-gaps"

  defp tempo_floor(value) when is_binary(value) do
    case Integer.parse(value) do
      {bpm, ""} when bpm > 0 and rem(bpm, 5) == 0 -> bpm
      _ -> nil
    end
  end

  defp tempo_floor(_value), do: nil

  @impl true
  def handle_event("select_chart", %{"chart" => chart}, socket) do
    if List.keymember?(@charts, chart, 0) do
      {:noreply,
       push_patch(socket,
         to: panel_path(socket.assigns.gaps_folder, socket.assigns.tempo_floor, chart),
         replace: true
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_tempo_floor", %{"andamento" => value}, socket) do
    case tempo_floor(value) do
      nil ->
        {:noreply, socket}

      bpm ->
        {:noreply,
         push_patch(socket,
           to: panel_path(socket.assigns.gaps_folder, bpm, socket.assigns.chart_param),
           replace: true
         )}
    end
  end

  def handle_event("select_folder", %{"folder" => key}, socket) do
    if Enum.any?(socket.assigns.folders, &(&1.key == key)) do
      {:noreply,
       push_patch(socket,
         to: folder_path(key, socket.assigns.tempo_floor, socket.assigns.chart_param)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("fetch_gaps", _params, %{assigns: %{gaps_folder: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("fetch_gaps", _params, socket) do
    {:noreply,
     apply_dashboard_result(socket, Dashboard.run({:fetch_gaps, socket.assigns.gaps_folder}))}
  end

  def handle_event("dismiss_rec", %{"id" => id}, socket) do
    {:noreply,
     apply_dashboard_result(
       socket,
       Dashboard.run({:dismiss_recommendation, id}, folder: socket.assigns.gaps_folder)
     )}
  end

  @impl true
  def handle_info({:analysis_tick}, socket),
    do: {:noreply, assign(socket, Dashboard.tempo())}

  def handle_info({:enrich_progress, %{status: :done, total: total}}, socket) when total > 0,
    do: {:noreply, assign(socket, Dashboard.collection_stats())}

  def handle_info({:enrich_progress, _payload}, socket), do: {:noreply, socket}

  def handle_info(
        {:recommend_progress, %{scope: "folder", key: folder, status: :running}},
        %{assigns: %{gaps_folder: folder}} = socket
      ),
      do: {:noreply, assign(socket, recommending?: true)}

  def handle_info(
        {:recommend_progress, %{scope: "folder", key: folder, status: :done}},
        %{assigns: %{gaps_folder: folder}} = socket
      ) do
    # The worker broadcasts before Oban marks the job complete.
    {:noreply, socket |> assign_gaps(folder) |> assign(recommending?: false)}
  end

  def handle_info(
        {:recommend_progress, %{scope: "folder", key: folder, status: :error}},
        %{assigns: %{gaps_folder: folder}} = socket
      ) do
    {:noreply,
     socket
     |> assign(recommending?: false)
     |> put_flash(:error, "A busca de sugestões falhou. Tente de novo.")}
  end

  # Other folders' completions update the overview counts without touching the
  # selection or the current folder's in-flight status.
  def handle_info({:recommend_progress, %{scope: "folder", status: :done}}, socket) do
    %{gap_counts: counts} = Dashboard.gaps(socket.assigns.gaps_folder)
    {:noreply, assign(socket, gap_counts: counts)}
  end

  def handle_info({:recommend_progress, _payload}, socket), do: {:noreply, socket}

  defp apply_dashboard_result(socket, {:ok, assigns}), do: assign(socket, assigns)

  defp apply_dashboard_result(socket, {:flash, level, message}),
    do: put_flash(socket, level, message)

  defp pct(0, _max), do: 0
  defp pct(_value, 0), do: 0
  defp pct(value, max), do: max(round(value / max * 100), 2)

  defp max_count(list), do: list |> Enum.map(fn {_k, v} -> v end) |> Enum.max(fn -> 0 end)

  defp decade_label(d), do: "#{d}–#{d + 9}"

  # Each line of the Painel's index: a count and the list where the DJ resolves it.
  defp attention_groups(%{health: health} = attention, overview) do
    problem = fn problem, to ->
      %{
        id: problem,
        label: health_label(problem),
        hint: health_hint(problem),
        count: health[problem],
        tone: severity_tone(Health.severity(problem)),
        to: to || ~p"/?#{[problema: problem]}"
      }
    end

    waiting = fn id, label, count, to ->
      %{id: id, label: label, hint: nil, count: count, tone: severity_tone(:curation), to: to}
    end

    [
      {"Arquivos", 1,
       [
         problem.(:missing_file, nil),
         problem.(:corrupt, nil),
         waiting.(:quarantined, "Em quarentena", attention.quarantined, ~p"/resgate#quarentena")
       ]},
      {"Preparação", 2,
       for(
         p <- ~w(truncated defective gain_pending no_lyrics no_exit no_bpm)a,
         do: problem.(p, nil)
       )},
      {"Organização", 2,
       [
         waiting.(:unfiled, "Sem pasta de gênero", attention.unfiled, ~p"/generos?pasta=_inbox"),
         problem.(:move_pending, ~p"/revisao?aba=classifications"),
         problem.(:rename_pending, ~p"/revisao?aba=renames"),
         problem.(:duplicate_suspect, ~p"/dedup"),
         waiting.(
           :low_confidence,
           "Confiança baixa",
           Map.get(overview.by_confidence, :low, 0),
           library_path(%{confidence: "low"})
         )
       ]}
    ]
  end

  # The same colours the health chips use: coral blocks, amber prepares, the rest waits.
  defp severity_tone(:blocking), do: "text-coral"
  defp severity_tone(:preparation), do: "text-amber"
  defp severity_tone(:curation), do: "text-ink-secondary"

  defp saved_label(1), do: "1 sugestão salva"
  defp saved_label(count), do: "#{count} sugestões salvas"

  # Every step from the slowest to the fastest, so a tempo nobody covers stays visible.
  defp tempo_buckets(map) when map == %{}, do: []

  defp tempo_buckets(map) do
    {first, last} = map |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.min_max()
    Enum.to_list(first..last//5)
  end

  defp without_bpm(genres, map) do
    Enum.sum_by(genres, &elem(&1, 1)) - (map |> Map.values() |> Enum.sum())
  end

  # The Library's upper bound is inclusive; the next step starts at `bucket + 5`.
  defp tempo_cell(key, bucket),
    do: %{genre_folder: key, bpm_min: bucket, bpm_max: bucket + 4.99}

  defp library_path(filters), do: LibraryNavigation.path(filters, {:artist, :asc})

  defp library_drilldown_label(scope, 1), do: "Abrir Biblioteca: #{scope}, 1 faixa"
  defp library_drilldown_label(scope, count), do: "Abrir Biblioteca: #{scope}, #{count} faixas"

  @impl true
  def render(assigns) do
    {imported, pending} = Enum.split_with(assigns.recs, &(&1.status == :imported))
    folders_by_key = Map.new(assigns.folders, &{&1.key, &1})

    assigns =
      assign(assigns,
        charts: @charts,
        pending: pending,
        imported: imported,
        folders_by_key: folders_by_key,
        tempo_buckets: tempo_buckets(assigns.tempo_map),
        without_bpm: without_bpm(assigns.genres, assigns.tempo_map),
        selected_folder: folders_by_key[assigns.gaps_folder]
      )

    ~H"""
    <.app_shell flash={@flash} active={:painel} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto flex curation-workspace max-w-[1600px] flex-wrap items-center justify-between gap-3 px-3 py-3 sm:px-6">
          <h1 class="text-[22px] font-semibold">Repertório</h1>
          <div class="flex flex-wrap items-center gap-2">
            <a
              href="#dashboard-gaps"
              class="inline-flex items-center gap-1.5 rounded-md border border-primary/35 bg-primary/10 px-3 py-2 text-body-sm font-semibold text-primary-soft"
            >
              Lacunas <.icon name="hero-arrow-down" class="size-3.5" />
            </a>
            <.link
              id="repertoire-maintenance"
              navigate={~p"/manutencao"}
              class="inline-flex items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >
              Manutenção da biblioteca <.icon name="hero-arrow-right-mini" class="size-4" />
            </.link>
          </div>
        </div>
      </header>

      <div class="mx-auto w-full curation-workspace max-w-[1600px] space-y-5 px-3 py-5 sm:px-6 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:gap-3 desk:space-y-0 desk:px-4 desk:py-3">
        <section
          id="dashboard-attention"
          aria-labelledby="dashboard-attention-title"
          class="rounded-lg border border-white/8 bg-surface px-3 py-3 sm:px-4 desk:shrink-0"
        >
          <div class="mb-2 flex flex-wrap items-baseline gap-x-3 gap-y-1">
            <h2 id="dashboard-attention-title" class="text-[18px] font-semibold">Pendências</h2>
            <p class="text-body-sm text-ink-muted">
              <span class="font-mono tabular-nums">{@overview.total}</span>
              {if @overview.total == 1, do: "faixa presente", else: "faixas presentes"}
            </p>
          </div>
          <div class="grid gap-x-4 gap-y-3 lg:grid-cols-5">
            <div
              :for={{title, span, rows} <- attention_groups(@attention, @overview)}
              class={[
                "min-w-0 lg:border-l lg:border-white/6 lg:pl-4 lg:first:border-l-0 lg:first:pl-0",
                span == 2 && "lg:col-span-2"
              ]}
            >
              <h3 class="text-body-sm font-semibold text-ink-muted">{title}</h3>
              <ul class={["grid gap-x-4", span == 2 && "sm:grid-cols-2"]}>
                <li :for={row <- rows} id={"attention-#{row.id}"}>
                  <.link
                    :if={row.count > 0}
                    navigate={row.to}
                    title={row.hint}
                    aria-label={"#{row.label}: #{track_count(row.count)}. Abrir a lista."}
                    class="booth-feedback booth-press group flex min-h-8 items-center gap-2 rounded-sm hover:bg-input/50"
                  >
                    <span class="min-w-0 flex-1 truncate text-body text-ink-secondary group-hover:text-ink">
                      {row.label}
                    </span>
                    <span class={["font-mono text-body font-semibold tabular-nums", row.tone]}>
                      {row.count}
                    </span>
                    <.icon name="hero-arrow-right-mini" class="size-4 shrink-0 text-ink-muted" />
                  </.link>
                  <%!-- A cleared line keeps its place, so the eye finds each count where it was. --%>
                  <div
                    :if={row.count == 0}
                    class="flex min-h-8 items-center gap-2 pr-6 text-ink-faint"
                  >
                    <span class="min-w-0 flex-1 truncate text-body">{row.label}</span>
                    <span class="font-mono text-body tabular-nums">0</span>
                  </div>
                </li>
              </ul>
            </div>
          </div>
        </section>

        <div class="repertoire-columns space-y-5 desk:grid desk:min-h-0 desk:flex-1 desk:grid-cols-[minmax(0,1fr)_minmax(18rem,0.8fr)] desk:gap-3 desk:space-y-0 desk:xl:grid-cols-[minmax(0,1.8fr)_minmax(20rem,1fr)]">
          <div class="min-w-0 desk:flex desk:min-h-0 desk:flex-col">
            <form
              id="dashboard-chart-picker"
              phx-change="select_chart"
              class="mb-2 hidden shrink-0 items-center gap-3 px-1 desk:max-xl:flex"
            >
              <label for="dashboard-chart" class="text-body-sm font-semibold text-ink-secondary">
                Distribuição
              </label>
              <select
                id="dashboard-chart"
                name="chart"
                class="h-9 min-w-0 flex-1 rounded-md border border-white/10 bg-input px-3 text-body"
              >
                <option
                  :for={{value, label} <- @charts}
                  value={value}
                  selected={@chart == value}
                >
                  {label}
                </option>
              </select>
            </form>
            <div
              id="dashboard-insights"
              role="region"
              aria-label="Distribuição do acervo"
              tabindex="0"
              class="grid grid-cols-1 items-start gap-4 lg:grid-cols-2 2xl:grid-cols-3 desk:min-h-0 desk:flex-1 desk:grid-cols-1 desk:content-start desk:gap-3 desk:overflow-y-auto desk:px-1 desk:xl:grid-cols-[minmax(0,1.25fr)_minmax(0,1fr)]"
            >
              <.panel
                id="dashboard-genres"
                title="Mapa do acervo"
                class={"lg:col-span-full" <> if(@chart != "genres", do: " desk:max-xl:hidden", else: "")}
              >
                <p :if={@tempo_map != %{}} class="mb-2 text-body-sm text-ink-muted">
                  Um ponto por faixa, pela pasta e pelo BPM. Espaço vazio é o que falta.
                  <span :if={@without_bpm > 0}>
                    <span class="font-mono tabular-nums">{@without_bpm}</span> sem BPM fora do mapa.
                  </span>
                </p>
                <table :if={@genres != []} class="w-full table-fixed">
                  <caption class="sr-only">Faixas por gênero e andamento</caption>
                  <thead class="text-body-sm text-ink-muted">
                    <tr>
                      <th scope="col" class="w-40 pb-1 text-left font-medium">
                        Faixas no acervo
                      </th>
                      <th scope="col" class="pb-1 font-medium">
                        <span class="sr-only">Andamento em BPM</span>
                        <span aria-hidden="true" class="crate-lane font-mono text-caption">
                          <span :for={bucket <- @tempo_buckets}>
                            {if rem(bucket, 10) == 0, do: bucket}
                          </span>
                        </span>
                      </th>
                      <th scope="col" class="w-14 pb-1 text-right font-medium">Lacunas</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-white/6">
                    <tr :for={{key, n} <- @genres}>
                      <% folder = @folders_by_key[key] %>
                      <% label = if folder, do: folder.display_name, else: key %>
                      <td class="py-0.5 desk:py-0">
                        <.link
                          navigate={library_path(%{genre_folder: key})}
                          aria-label={library_drilldown_label(label, n)}
                          class="booth-feedback booth-press group grid min-h-8 min-w-0 content-center rounded-sm hover:bg-input/50"
                        >
                          <span class="flex min-w-0 items-baseline gap-2">
                            <span
                              title={label}
                              class="min-w-0 flex-1 break-words text-body text-ink-secondary underline decoration-white/30 underline-offset-2 group-hover:text-ink"
                            >
                              {label}
                            </span>
                            <span class="shrink-0 pr-2 font-mono text-body-sm tabular-nums text-ink-muted">{n}<span class="sr-only">{if n ==
                                                                                                                                          1,
                                                                                                                                        do:
                                                                                                                                          " faixa",
                                                                                                                                        else:
                                                                                                                                          " faixas"}</span></span>
                          </span>
                        </.link>
                      </td>
                      <td class="py-1 align-bottom">
                        <div class="crate-lane" style={"--c:#{folder_color(folder || %{key: key})}"}>
                          <%= for bucket <- @tempo_buckets, count = @tempo_map[{key, bucket}] || 0 do %>
                            <.link
                              :if={count > 0}
                              navigate={library_path(tempo_cell(key, bucket))}
                              title={"#{label} · #{tempo_range_label(bucket, count)}"}
                              aria-label={
                                library_drilldown_label("#{label}, #{tempo_range(bucket)}", count)
                              }
                              class="crate-cell booth-feedback"
                            >
                              <i :for={_ <- 1..count//1} />
                            </.link>
                            <span :if={count == 0} class="crate-cell" aria-hidden="true" />
                          <% end %>
                        </div>
                      </td>
                      <td class="py-0.5 text-right desk:py-0">
                        <.link
                          :if={folder}
                          patch={folder_path(key, @tempo_floor, @chart_param)}
                          aria-label={"Lacunas de #{folder.display_name}: #{saved_label(Map.get(@gap_counts, key, 0))}"}
                          class="booth-feedback inline-flex min-h-8 min-w-10 items-center justify-end gap-1 rounded-md px-1 text-body-sm font-medium text-primary-soft hover:bg-input hover:underline"
                        >
                          <span class="font-mono tabular-nums">{Map.get(@gap_counts, key, 0)}</span>
                          <.icon name="hero-arrow-right-mini" class="size-4 shrink-0" />
                        </.link>
                      </td>
                    </tr>
                  </tbody>
                </table>
                <.empty :if={@genres == []} />
              </.panel>

              <.panel
                id="dashboard-tempo"
                title="Andamento (BPM)"
                class={@chart != "tempo" && "desk:max-xl:hidden"}
              >
                <.tempo_histogram :if={@bpm != []} buckets={@bpm} floor={@tempo_floor} />
                <.empty :if={@bpm == []} />
              </.panel>

              <.panel
                id="dashboard-artists"
                title="Artistas mais presentes"
                class={@chart != "artists" && "desk:max-xl:hidden"}
              >
                <ol :if={@artists != []} class="divide-y divide-white/6">
                  <li :for={{artist, n} <- @artists}>
                    <.link
                      navigate={library_path(%{artist: artist})}
                      aria-label={library_drilldown_label(artist, n)}
                      class="booth-feedback booth-press group grid min-h-8 min-w-0 content-center rounded-sm hover:bg-input/50"
                    >
                      <.bar_row
                        label={artist}
                        value={n}
                        max={max_count(@artists)}
                        color="var(--color-primary)"
                        wide_label
                        linked
                      />
                    </.link>
                  </li>
                </ol>
                <.empty :if={@artists == []} />
              </.panel>

              <.panel title="Décadas" class={@chart != "decades" && "desk:max-xl:hidden"}>
                <div :if={@decades != []} class="space-y-2">
                  <.bar_row
                    :for={{d, n} <- @decades}
                    label={decade_label(d)}
                    value={n}
                    max={max_count(@decades)}
                    color="var(--color-info)"
                  />
                </div>
                <.empty :if={@decades == []} />
              </.panel>
            </div>
          </div>
          <.panel
            id="dashboard-gaps"
            title="Lacunas no repertório (IA)"
            tabindex={-1}
            class="desk:flex desk:min-h-0 desk:flex-col"
          >
            <form
              :if={@folders != []}
              id="gaps-folder-picker"
              phx-change="select_folder"
              class="hidden desk:block desk:shrink-0 desk:xl:hidden"
            >
              <label
                for="gaps-folder-select"
                class="mb-1 block text-body-sm font-medium text-ink-secondary"
              >
                Gênero das sugestões
              </label>
              <select
                id="gaps-folder-select"
                name="folder"
                class="h-9 w-full rounded-md border border-white/10 bg-input px-3 text-body"
              >
                <option :for={f <- @folders} value={f.key} selected={f.key == @gaps_folder}>
                  {f.display_name} ({Map.get(@gap_counts, f.key, 0)})
                </option>
              </select>
            </form>
            <div
              :if={@folders != []}
              role="group"
              aria-label="Gênero das sugestões"
              class="flex flex-wrap items-center gap-1.5 desk:hidden desk:shrink-0 desk:xl:flex"
            >
              <button
                :for={f <- @folders}
                type="button"
                phx-click="select_folder"
                phx-value-folder={f.key}
                aria-pressed={to_string(f.key == @gaps_folder)}
                aria-label={"#{f.display_name}: #{saved_label(Map.get(@gap_counts, f.key, 0))}"}
                class={[
                  "booth-feedback booth-press inline-flex min-w-0 max-w-full items-center gap-1.5 rounded-full border px-2.5 py-1.5 text-body font-semibold",
                  f.key == @gaps_folder && "border-primary/60 bg-primary/15 text-ink",
                  f.key != @gaps_folder && "border-white/8 text-ink-muted hover:text-ink"
                ]}
              >
                <span
                  class="size-2 shrink-0 rounded-full"
                  style={"background:#{folder_color(f)}"}
                  aria-hidden="true"
                />
                <span class="min-w-0 break-words text-left">{f.display_name}</span>
                <span class={[
                  "shrink-0 rounded-full px-1.5 font-mono text-caption font-bold tabular-nums",
                  cond do
                    Map.get(@gap_counts, f.key, 0) > 0 -> "bg-primary/15 text-primary-soft"
                    f.key == @gaps_folder -> "bg-white/8 text-ink-secondary"
                    true -> "bg-white/8 text-ink-muted"
                  end
                ]}>
                  {Map.get(@gap_counts, f.key, 0)}
                </span>
              </button>
            </div>

            <div
              :if={@selected_folder}
              id="gaps-scope"
              class="mt-4 flex flex-wrap items-center justify-between gap-3 border-y border-white/8 py-3 desk:mt-3 desk:shrink-0 desk:py-2"
            >
              <div id={"gaps-selected-#{@selected_folder.key}"} class="booth-context min-w-0">
                <h3 class="flex items-start gap-2 text-body-lg font-semibold text-ink">
                  <span
                    class="mt-1 size-2.5 shrink-0 rounded-full"
                    style={"background:#{folder_color(@selected_folder)}"}
                    aria-hidden="true"
                  />
                  <span class="min-w-0 break-words">{@selected_folder.display_name}</span>
                </h3>
                <p class="mt-1 text-body text-ink-secondary">
                  <span class="font-mono tabular-nums">{length(@pending)}</span>
                  para conferir <span class="px-1 text-ink-muted">·</span>
                  <span class="font-mono tabular-nums">{length(@imported)}</span>
                  {if length(@imported) == 1, do: "importada", else: "importadas"}
                </p>
              </div>
              <button
                type="button"
                phx-click="fetch_gaps"
                disabled={@recommending? or is_nil(@gaps_folder)}
                class="booth-feedback booth-press inline-flex shrink-0 items-center gap-2 rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white disabled:opacity-50"
              >
                <span
                  :if={@recommending?}
                  class="size-2 rounded-full bg-white/90"
                  aria-hidden="true"
                ></span>
                {if @recommending?, do: "Gerando…", else: "Buscar lacunas (IA)"}
              </button>
            </div>

            <div
              role="region"
              aria-label="Sugestões de repertório"
              tabindex="0"
              class="desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:px-1"
            >
              <div
                :if={@recommending?}
                role="status"
                class="mt-3 flex items-center gap-2 rounded-lg border border-primary/25 bg-primary/8 px-3 py-3 text-body text-ink-secondary"
              >
                Gerando sugestões com a IA… isso pode levar alguns segundos.
              </div>

              <section
                :if={@pending != []}
                id="gaps-pending"
                aria-labelledby="gaps-pending-title"
                class="mt-4"
              >
                <h3 id="gaps-pending-title" class="text-body-lg font-semibold">Para conferir</h3>
                <p class="mt-1 text-body-sm text-ink-muted">
                  Confira as versões antes de importar uma faixa.
                </p>
                <div class="mt-2 grid gap-2 lg:grid-cols-2 desk:grid-cols-1">
                  <.rec_row :for={rec <- @pending} rec={rec} />
                </div>
              </section>

              <p
                :if={not is_nil(@gaps_folder) and @pending == [] and not @recommending?}
                class="mt-4 rounded-lg border border-dashed border-white/10 px-3 py-4 text-body text-ink-secondary"
              >
                {if @imported == [],
                  do: "Nenhuma sugestão salva para esta pasta.",
                  else: "Nenhuma sugestão pendente para esta pasta."}
              </p>

              <details
                :if={@imported != []}
                id="gaps-imported"
                class="mt-4 border-t border-white/8 pt-3"
              >
                <summary class="cursor-pointer rounded-md py-2 text-body-lg font-semibold text-ink-secondary hover:text-ink">
                  Já importadas
                  <span class="font-mono text-body font-normal text-ink-muted">({length(@imported)})</span>
                </summary>
                <div class="booth-panel mt-2 grid gap-2 lg:grid-cols-2 desk:grid-cols-1">
                  <.rec_row :for={rec <- @imported} rec={rec} />
                </div>
              </details>

              <p :if={is_nil(@gaps_folder)} class="mt-3 text-body text-ink-muted">
                Cadastre uma pasta em
                <.link navigate={~p"/generos"} class="text-primary underline">Gêneros</.link>
                para buscar sugestões.
              </p>
            </div>
          </.panel>
        </div>
      </div>
    </.app_shell>
    """
  end

  attr :buckets, :list, required: true
  attr :floor, :integer, default: nil

  defp tempo_histogram(assigns) do
    [{first, _} | _] = assigns.buckets
    {last, _} = List.last(assigns.buckets)
    count = max_count(assigns.buckets)
    peaks = for {bucket, n} <- assigns.buckets, n == count, do: bucket

    # The histogram intentionally excludes zero and negative BPM. The library
    # filter is inclusive, so only offer positive bucket edges as cutoffs.
    minimum = max(first, 5)
    floor = min(max(assigns.floor || hd(peaks), minimum), last)

    matches =
      for {bucket, n} <- assigns.buckets, bucket >= floor, reduce: 0, do: (total -> total + n)

    {label, quantity} =
      case peaks do
        [only] -> {tempo_range(only), track_count(count)}
        tied -> {"#{length(tied)} intervalos", "#{track_count(count)} em cada"}
      end

    assigns =
      assign(assigns,
        first: first,
        upper: last + 5,
        last: last,
        minimum: minimum,
        floor: floor,
        matches: matches,
        excluded_width:
          if(last > minimum, do: 100 * (floor - minimum) / (last - minimum), else: 0),
        peak_label: label,
        peak_quantity: quantity,
        count: count
      )

    ~H"""
    <figure>
      <figcaption class="mb-2 flex flex-wrap items-baseline gap-x-2 text-body-sm text-ink-muted">
        Pico do acervo
        <strong class="text-body-lg font-semibold tabular-nums text-ink">{@peak_label}</strong>
        <span class="tabular-nums">{@peak_quantity}</span>
      </figcaption>
      <svg
        viewBox={"#{@first} 0 #{@upper - @first} #{@count}"}
        preserveAspectRatio="none"
        class="block h-16 w-full border-b border-white/10 text-primary"
        aria-hidden="true"
      >
        <rect
          :for={{bucket, n} <- @buckets}
          x={bucket}
          y={@count - n}
          width="4.5"
          height={n}
          fill="currentColor"
          class={if bucket >= @floor, do: "text-primary-soft", else: "text-ink-faint/55"}
        >
          <title>{tempo_range_label(bucket, n)}</title>
        </rect>
      </svg>
      <div aria-hidden="true" class="mt-1 flex justify-between font-mono text-caption text-ink-muted">
        <span>{@first}</span><span>{@upper} BPM</span>
      </div>
    </figure>
    <form
      :if={@last >= @minimum}
      id="dashboard-tempo-filter"
      phx-change="set_tempo_floor"
      class="mt-3 border-t border-white/8 pt-2"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-2 gap-y-1">
        <label for="dashboard-tempo-min" class="text-body font-semibold text-ink-secondary">
          A partir de <span class="font-mono tabular-nums text-ink">{@floor} BPM</span>
        </label>
        <.link
          id="dashboard-tempo-library"
          navigate={library_path(%{bpm_min: @floor})}
          aria-label={"Abrir #{track_count(@matches)} na Biblioteca a partir de #{@floor} BPM"}
          class="booth-press inline-flex min-h-8 items-center gap-1 rounded-sm text-body font-semibold text-primary-soft hover:underline"
        >
          Abrir {track_count(@matches)} <.icon name="hero-arrow-right-mini" class="size-4" />
        </.link>
      </div>
      <div class="relative">
        <div
          aria-hidden="true"
          class="pointer-events-none absolute inset-x-1.5 top-1/2 flex h-1 -translate-y-1/2 overflow-hidden rounded-full bg-primary/65"
        >
          <span class="h-full bg-pill" style={"width:#{@excluded_width}%"}></span>
        </div>
        <input
          id="dashboard-tempo-min"
          type="range"
          name="andamento"
          min={@minimum}
          max={@last}
          step="5"
          value={@floor}
          disabled={@last == @minimum}
          aria-label="Andamento mínimo"
          aria-valuetext={"#{@floor} BPM"}
          class="relative block h-6 w-full cursor-pointer appearance-none rounded-sm bg-transparent focus-visible:outline-2 focus-visible:outline-focus-ring disabled:cursor-default [&::-webkit-slider-thumb]:size-3 [&::-webkit-slider-thumb]:appearance-none [&::-webkit-slider-thumb]:rounded-full [&::-webkit-slider-thumb]:bg-primary-soft [&::-moz-range-thumb]:size-3 [&::-moz-range-thumb]:rounded-full [&::-moz-range-thumb]:border-0 [&::-moz-range-thumb]:bg-primary-soft"
        />
      </div>
    </form>
    <details id="dashboard-tempo-counts" class="mt-2 border-t border-white/8">
      <summary class="booth-feedback cursor-pointer rounded-sm py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink">
        Ver contagens por intervalo
      </summary>
      <ol class="booth-panel divide-y divide-white/6">
        <li
          :for={{bucket, n} <- @buckets}
          aria-label={tempo_range_label(bucket, n)}
          aria-describedby={if n == @count, do: "tempo-peak-#{bucket}"}
          class="flex items-baseline gap-2 py-1 text-body-sm text-ink-secondary"
        >
          <span class="tabular-nums">{tempo_range(bucket)}</span>
          <span
            :if={n == @count}
            id={"tempo-peak-#{bucket}"}
            class="font-semibold text-primary-soft"
          >Pico</span>
          <span class="ml-auto shrink-0 font-mono tabular-nums">{track_count(n)}</span>
        </li>
      </ol>
    </details>
    """
  end

  defp tempo_range(bucket), do: "De #{bucket} a menos de #{bucket + 5} BPM"
  defp tempo_range_label(bucket, n), do: "#{tempo_range(bucket)}, #{track_count(n)}"

  attr :id, :string, default: nil
  attr :title, :string, required: true
  attr :class, :string, default: nil
  attr :tabindex, :integer, default: nil
  slot :inner_block, required: true

  defp panel(assigns) do
    ~H"""
    <section
      id={@id}
      tabindex={@tabindex}
      class={[
        "min-w-0 scroll-mt-4 rounded-lg border border-white/6 bg-surface p-3 sm:p-4 desk:p-3",
        @class
      ]}
    >
      <h2 class="mb-3 text-[18px] font-semibold desk:shrink-0">{@title}</h2>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :label, :string, required: true
  attr :value, :integer, required: true
  attr :max, :integer, required: true
  attr :color, :string, default: "var(--color-primary)"

  attr :wide_label, :boolean, default: false
  attr :linked, :boolean, default: false

  defp bar_row(assigns) do
    ~H"""
    <div class={[
      "grid min-w-0 items-center gap-2",
      if(@wide_label,
        do: "grid-cols-[minmax(0,3fr)_minmax(1rem,2fr)_auto]",
        else: "grid-cols-[minmax(0,2fr)_minmax(0,3fr)_auto]"
      )
    ]}>
      <span
        title={@label}
        class={[
          "min-w-0 break-words text-body text-ink-secondary",
          @linked && "underline decoration-white/30 underline-offset-2 group-hover:text-ink"
        ]}
      >
        {@label}
      </span>
      <div aria-hidden="true" class="h-[7px] min-w-0 rounded-full bg-white/5">
        <div class="h-full rounded-full" style={"width:#{pct(@value, @max)}%;background:#{@color}"}>
        </div>
      </div>
      <span class="min-w-7 shrink-0 text-right font-mono text-body-sm tabular-nums text-ink-muted">{@value}</span>
    </div>
    """
  end

  defp empty(assigns) do
    ~H"""
    <p class="text-body-sm text-ink-faint">Sem dados ainda.</p>
    """
  end
end
