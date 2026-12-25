defmodule BeatgridWeb.LocalImportComponent do
  @moduledoc "Handles preview, confirmation, and live progress for local file imports."
  use BeatgridWeb, :live_component

  import BeatgridWeb.UI.Format, only: [counted: 3]

  alias Beatgrid.Imports.OpeningPair
  alias Beatgrid.Library
  alias Beatgrid.Library.{SourceBrowser, Tracks}
  alias Beatgrid.Workers.ImportWorker
  alias BeatgridWeb.TrackNavigation

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       local_import: %{source: "", loading: false},
       local_progress: %{},
       local_batches: %{},
       local_result: nil,
       pair_error: nil,
       stored_receipt: nil
     )}
  end

  @impl true
  def update(%{active: active, progress_event: progress, job: job} = assigns, socket) do
    progress_changed? = progress != socket.assigns[:progress_event]
    receipt_changed? = job != socket.assigns[:job] or (active and socket.assigns[:active] != true)
    socket = assign(socket, assigns)

    socket =
      if receipt_changed?,
        do: assign(socket, stored_receipt: stored_receipt(job), pair_error: nil),
        else: socket

    socket = if progress_changed?, do: track_local_progress(socket, progress), else: socket

    if active and is_nil(socket.assigns.local_import[:browse]) do
      {:ok, update(socket, :local_import, &browse(&1, SourceBrowser.start_dir()))}
    else
      {:ok, socket}
    end
  end

  @impl true
  def render(assigns) do
    result = scoped_result(assigns.local_result, assigns.batch, assigns.job)
    progress = scoped_progress(assigns.local_progress, assigns.batch, assigns.job, result)
    active_batch? = not is_nil(assigns.batch) or not is_nil(result) or progress != %{}

    assigns =
      assign(assigns,
        visible_result: result,
        visible_progress: progress,
        active_batch?: active_batch?
      )

    ~H"""
    <div
      id={@id}
      phx-hook=".ImportKeys"
      hidden={!@active}
      class={[
        "max-w-[1100px] space-y-4",
        @active &&
          "desk:grid desk:min-h-0 desk:max-w-none desk:flex-1 desk:grid-rows-[minmax(0,1fr)] desk:items-start desk:gap-3 desk:space-y-0",
        @active_batch? && "desk:grid-cols-[minmax(0,1fr)_minmax(0,1.65fr)]"
      ]}
    >
      <.local_import_activity
        :if={@active && @active_batch?}
        progress={@visible_progress}
        result={@visible_result}
        batch={@batch}
        job={@job}
        receipt={receipt(@visible_result, @stored_receipt)}
        pair_error={@pair_error}
        target={@myself}
      />
      <.local_import_panel
        :if={@active}
        import={@local_import}
        target={@myself}
        show_queue_link={!@active_batch?}
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ImportKeys">
        export default {
          mounted() {
            this.onKey = event => {
              if (event.key !== "Enter" || event.isComposing || event.defaultPrevented) return
              // A held key must not cross from editing to copying or opening the booth.
              if (event.repeat) {
                event.preventDefault()
              } else if (event.target.matches("#import-run input[type=text]")) {
                event.preventDefault()
                this.el.querySelector("#import-confirm")?.focus()
              }
            }
            this.el.addEventListener("keydown", this.onKey)
          },
          destroyed() {
            this.el.removeEventListener("keydown", this.onKey)
          }
        }
      </script>
    </div>
    """
  end

  defp scoped_result(result, nil, _job), do: result
  defp scoped_result(%{batch_id: batch} = result, batch, job) when not is_nil(job), do: result
  defp scoped_result(_, _, _), do: nil

  defp scoped_progress(progress, nil, _job, _result), do: progress

  defp scoped_progress(progress, batch, %{state: state}, nil)
       when state not in ["completed", "discarded", "cancelled"],
       do: Map.take(progress, [batch])

  defp scoped_progress(_, _, _, _), do: %{}

  @impl true
  def handle_event("edit_local_import", %{"source" => source} = params, socket)
      when is_binary(source) do
    state = local_draft(socket, source, params)

    {:noreply,
     socket
     |> cancel_async(:local_preview)
     |> assign(local_import: state)}
  end

  def handle_event("preview_import", %{"source" => source} = params, socket)
      when is_binary(source) do
    source = String.trim(source)
    socket = assign(socket, local_import: local_draft(socket, source, params))

    if source == "" do
      {:noreply,
       socket
       |> cancel_async(:local_preview)
       |> update(:local_import, &Map.put(&1, :error, "Cole um caminho."))}
    else
      {:noreply, start_local_preview(socket, source)}
    end
  end

  def handle_event("browse_to", %{"dir" => dir}, socket) when is_binary(dir),
    do: {:noreply, update(socket, :local_import, &browse(&1, dir))}

  def handle_event("browse_pick", %{"file" => file}, socket) when is_binary(file),
    do: {:noreply, start_local_preview(socket, file)}

  def handle_event("browse_import_here", _params, socket) do
    case socket.assigns.local_import[:browse] do
      %{dir: dir} -> {:noreply, start_local_preview(socket, dir)}
      nil -> {:noreply, socket}
    end
  end

  def handle_event(
        "run_import",
        params,
        %{assigns: %{active: true, local_import: %{rows: rows}}} = socket
      )
      when is_list(rows) do
    items = items_from_params(params, rows)

    case items do
      [] -> {:noreply, socket}
      _ -> {:noreply, enqueue_local_import(socket, items)}
    end
  end

  def handle_event("run_import", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_import_toast", _params, socket),
    do: {:noreply, assign(socket, local_result: nil)}

  def handle_event(
        "open_pair",
        %{"batch" => batch, "first" => a, "second" => b},
        %{assigns: %{active: true, batch: batch} = assigns} = socket
      )
      when is_binary(batch) do
    result = scoped_result(assigns.local_result, batch, assigns.job)
    pair = opening_pair(batch, result, assigns.job, receipt(result, assigns.stored_receipt))

    with [%{ids: [^a]}, %{ids: [^b]}] <- pair,
         {:ok, set} <- OpeningPair.create(pair, :local_import) do
      {:noreply, push_navigate(socket, to: ~p"/discotecagem?set=#{set.id}")}
    else
      {:error, error} -> {:noreply, assign(socket, pair_error: error.message)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("open_pair", _params, socket), do: {:noreply, socket}

  defp receipt(result, stored), do: (result && result.receipt) || stored

  defp opening_pair(batch, result, job, receipt) do
    if batch && (result || match?(%{state: "completed"}, job)), do: OpeningPair.preview(receipt)
  end

  defp local_draft(socket, source, params) do
    Map.merge(socket.assigns.local_import, %{
      source: source,
      ai: params["ai"] == "on",
      soundcharts: params["soundcharts"] == "on",
      loading: false,
      error: nil,
      rows: nil
    })
  end

  defp start_local_preview(socket, source) do
    ai? = socket.assigns.local_import[:ai] == true

    socket
    |> cancel_async(:local_preview)
    |> update(
      :local_import,
      &Map.merge(&1, %{source: source, loading: true, error: nil, rows: nil})
    )
    |> start_async(:local_preview, fn -> Library.preview_import(source, ai: ai?) end)
  end

  defp browse(state, dir) do
    listing =
      case SourceBrowser.list(dir) do
        {:ok, listing} ->
          Map.put(listing, :error, nil)

        {:error, _reason} ->
          %{
            dir: dir,
            parent: Path.dirname(dir),
            dirs: [],
            files: [],
            error: "Não deu para ler esta pasta."
          }
      end

    Map.put(state, :browse, listing)
  end

  defp enqueue_local_import(socket, items) do
    batch_id = Uniq.UUID.uuid7()
    soundcharts? = socket.assigns.local_import[:soundcharts] == true

    case ImportWorker.enqueue(items, batch_id, resolve_soundcharts: soundcharts?) do
      {:ok, _job} ->
        progress = %{batch_id: batch_id, status: :queued, done: 0, total: length(items)}

        socket
        |> update(
          :local_import,
          &Map.merge(&1, %{source: "", rows: nil, error: nil, ai: false, soundcharts: false})
        )
        |> assign(local_result: nil)
        |> update(:local_batches, &Map.put(&1, batch_id, items))
        |> track_local_progress(progress)
        |> push_patch(to: ~p"/importados?origem=local&lote=#{batch_id}")

      {:error, _reason} ->
        update(
          socket,
          :local_import,
          &Map.put(&1, :error, "Falha ao colocar as faixas na fila. Tente novamente.")
        )
    end
  end

  defp track_local_progress(socket, %{status: :done} = progress) do
    {items, batches} = Map.pop(socket.assigns.local_batches, progress.batch_id)

    socket =
      socket
      |> update(:local_progress, &Map.delete(&1, progress.batch_id))
      |> assign(local_batches: batches)

    if socket.assigns.batch in [nil, progress.batch_id] do
      items = items || job_items(socket.assigns.job)
      assign(socket, local_result: Map.put(progress, :receipt, local_receipt(items)))
    else
      socket
    end
  end

  defp track_local_progress(socket, nil), do: socket

  defp track_local_progress(socket, progress),
    do: update(socket, :local_progress, &Map.put(&1, progress.batch_id, progress))

  defp job_items(%{args: %{"items" => items}}) when is_list(items), do: items
  defp job_items(_), do: nil

  defp stored_receipt(%{state: state} = job)
       when state in ["completed", "discarded", "cancelled"],
       do: job |> job_items() |> local_receipt()

  defp stored_receipt(_), do: nil

  # The worker's counts describe outcomes, not track IDs. The receipt separately
  # identifies present files by exact reviewed content, including a concurrent skip.
  defp local_receipt(nil), do: nil

  defp local_receipt(items) do
    hashes = for %{"sha256" => sha} <- items, is_binary(sha), do: sha
    matches = Tracks.present_track_ids_by_hashes(hashes)

    for %{"source_path" => path} = item <- items, is_binary(path) do
      %{
        filename: Path.basename(path),
        sha: item["sha256"],
        ids: Map.get(matches, item["sha256"], [])
      }
    end
  end

  # Only reviewed, non-duplicate paths can reach the copying worker.
  defp items_from_params(%{"items" => edits}, rows) when is_map(edits) do
    for {row, index} <- Enum.with_index(rows),
        not row.duplicate,
        edit = edits[to_string(index)],
        is_map(edit),
        edit["source_path"] == row.source_path,
        artist = Map.get(edit, "artist", ""),
        title = Map.get(edit, "title", ""),
        is_binary(artist) and is_binary(title) do
      %{
        "source_path" => row.source_path,
        "sha256" => row.sha256,
        "artist" => String.trim(artist),
        "title" => String.trim(title)
      }
    end
  end

  defp items_from_params(_params, _rows), do: []

  @impl true
  def handle_async(
        :local_preview,
        _result,
        %{assigns: %{local_import: %{loading: false}}} = socket
      ),
      do: {:noreply, socket}

  def handle_async(:local_preview, result, socket) do
    outcome =
      case result do
        {:ok, {:ok, rows}} -> %{rows: attach_duplicate_matches(rows)}
        {:ok, {:error, :not_found}} -> %{error: "Caminho não encontrado ou não é áudio."}
        _ -> %{error: "Falha ao pré-visualizar. Tente novamente."}
      end

    {:noreply,
     update(socket, :local_import, &(&1 |> Map.merge(outcome) |> Map.put(:loading, false)))}
  end

  defp attach_duplicate_matches(rows) do
    hashes = for row <- rows, row.duplicate, is_binary(row.sha256), do: row.sha256
    matches = Tracks.present_track_ids_by_hashes(hashes)
    Enum.map(rows, &Map.put(&1, :library_ids, Map.get(matches, &1.sha256, [])))
  end

  attr :import, :map, required: true

  attr :target, :any, required: true

  attr :show_queue_link, :boolean, required: true

  defp local_import_panel(assigns) do
    assigns =
      assign(assigns, :choosing_source?, assigns.show_queue_link && is_nil(assigns.import[:rows]))

    ~H"""
    <section
      class={[
        "min-w-0 rounded-lg border border-white/8 bg-surface p-4 desk:min-h-0 desk:max-h-full desk:overflow-y-auto desk:p-3",
        if(@choosing_source?,
          do: "desk:grid desk:grid-cols-[minmax(0,2fr)_minmax(0,3fr)] desk:items-start desk:gap-x-5",
          else: "desk:flex desk:flex-col"
        ),
        @import[:rows] && "desk:h-full"
      ]}
      aria-labelledby="local-import-title"
    >
      <div class="mb-3 flex flex-wrap items-center justify-between gap-x-3 gap-y-1 desk:col-span-full desk:shrink-0">
        <h2 id="local-import-title" class="booth-context text-[18px] font-semibold">
          Importar pasta ou arquivo
        </h2>
        <.link
          :if={@show_queue_link}
          navigate={~p"/jobs?worker=ImportWorker"}
          class="inline-flex min-h-8 items-center text-body-sm text-primary-soft underline"
        >Ver fila e tentativas</.link>
      </div>

      <div class="min-w-0 desk:shrink-0">
        <details id="local-source-details" open={is_nil(@import[:rows])} class="desk:shrink-0">
          <summary
            hidden={is_nil(@import[:rows])}
            class="cursor-pointer rounded-md py-2 text-body-sm font-semibold text-primary-soft"
          >
            Alterar caminho ou opções
            <span
              class="block truncate font-mono text-caption font-normal text-ink-muted"
              title={@import[:source]}
            >
              {@import[:source]}
            </span>
          </summary>
          <form
            id="import-source"
            phx-target={@target}
            phx-change="edit_local_import"
            phx-submit="preview_import"
            class={["space-y-2 desk:shrink-0", @import[:rows] && "booth-panel mt-2"]}
          >
            <label for="local-source" class="block text-body font-semibold">Caminho da pasta ou arquivo</label>
            <input
              id="local-source"
              phx-mounted={@choosing_source? && JS.focus(to: "body:not(:has(:focus)) #local-source")}
              type="text"
              name="source"
              value={@import[:source]}
              placeholder="Cole o caminho da pasta ou do arquivo"
              class="w-full rounded-md border border-white/8 bg-input px-3 py-2 font-mono text-body"
            />
            <div class="flex flex-wrap items-center gap-x-4 gap-y-2">
              <label class="flex items-center gap-2 text-body-sm text-ink-secondary">
                <input type="checkbox" name="ai" checked={@import[:ai]} /> Refinar títulos com IA
              </label>
              <label class="flex items-center gap-2 text-body-sm text-ink-secondary">
                <input type="checkbox" name="soundcharts" checked={@import[:soundcharts]} />
                Resolver no Soundcharts depois (gasta cota)
              </label>
            </div>
            <button
              type="submit"
              disabled={@import[:loading]}
              class="booth-feedback booth-press min-h-9 rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white disabled:opacity-40"
            >
              Pré-visualizar caminho
            </button>
          </form>
        </details>

        <p :if={@import[:error]} role="alert" class="mt-3 text-body-sm text-coral-soft">
          {@import.error}
        </p>

        <p :if={@import[:loading]} role="status" class="mt-4 text-body-sm text-ink-muted">
          Pré-visualizando…
        </p>
      </div>

      <.preview_table
        :if={@import[:rows]}
        rows={@import.rows}
        soundcharts={@import[:soundcharts]}
        target={@target}
      />

      <details
        id="import-picker"
        open={@choosing_source?}
        class={[
          "mt-3 min-w-0 border-t border-white/8 desk:shrink-0",
          @choosing_source? && "desk:mt-0 desk:border-s desk:border-t-0 desk:ps-5"
        ]}
      >
        <summary class={[
          "cursor-pointer py-3 text-body font-semibold text-ink-secondary hover:text-ink",
          @choosing_source? && "desk:pt-0"
        ]}>
          Procurar no disco
        </summary>
        <.source_browser
          browse={@import.browse}
          target={@target}
          choosing_source?={@choosing_source?}
        />
      </details>
    </section>
    """
  end

  attr :progress, :map, required: true
  attr :result, :map, default: nil
  attr :batch, :string, default: nil
  attr :job, :map, default: nil
  attr :receipt, :list, default: nil
  attr :pair_error, :string, default: nil

  attr :target, :any, required: true

  defp local_import_activity(assigns) do
    pair = opening_pair(assigns.batch, assigns.result, assigns.job, assigns.receipt)
    assigns = assign(assigns, :pair, pair)

    ~H"""
    <section
      id="local-import-activity"
      class="min-w-0 border-b border-white/8 pb-4 desk:flex desk:min-h-0 desk:max-h-full desk:flex-col desk:overflow-y-auto desk:rounded-lg desk:border desk:bg-surface desk:p-3"
      aria-labelledby="local-activity-title"
      tabindex="0"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 id="local-activity-title" class="text-[18px] font-semibold">
          {if @batch, do: "Lote de arquivos", else: "Cópia de arquivos"}
        </h2>
        <.link
          navigate={~p"/jobs?worker=ImportWorker"}
          class="text-body-sm text-primary-soft underline"
        >
          Ver fila e tentativas
        </.link>
      </div>
      <.link
        :if={@batch}
        id="local-import-recent-link"
        patch={~p"/importados?origem=local"}
        class="mt-2 inline-flex min-h-7 items-center text-body-sm text-primary-soft underline"
      >
        Ver importações locais
      </.link>
      <p
        :if={@batch && !@result}
        id="local-import-batch-status"
        role="status"
        class="mt-2 text-body-sm text-ink-secondary"
      >
        {batch_status(@job)}
      </p>

      <div
        :for={{batch, progress} <- Enum.sort(@progress)}
        id={"local-import-#{batch}"}
        class="flex items-center gap-2 py-2"
      >
        <p role="status" class="font-mono text-caption text-ink-muted">{progress_label(progress)}</p>
        <div aria-hidden="true" class="h-1.5 w-32 rounded-full bg-white/5">
          <div
            class="h-full rounded-full bg-primary motion-safe:transition-[width] motion-safe:duration-150 motion-safe:ease-out"
            style={"width:#{progress_pct(progress)}%"}
          />
        </div>
      </div>

      <div :if={@result} class="flex flex-wrap items-center gap-3 border-b border-white/8 py-2">
        <p
          id={if @batch, do: "local-import-batch-status"}
          role="status"
          class="grow text-body-sm text-ink"
        >
          {import_summary(@result)}
        </p>
        <.link
          :if={library_fallback?(@result)}
          navigate={~p"/"}
          class="text-body-sm text-primary-soft underline"
        >
          Ver Biblioteca
        </.link>
        <button
          :if={!@batch}
          type="button"
          phx-target={@target}
          phx-click="dismiss_import_toast"
          class="text-body-sm text-ink-muted hover:text-ink"
        >
          Fechar aviso
        </button>
      </div>
      <section
        :if={@pair}
        id="local-pair"
        aria-labelledby="local-pair-title"
        class="mt-3 shrink-0 border-y border-white/10 py-3"
      >
        <% [%{ids: [first]}, %{ids: [second]}] = @pair %>
        <h3
          id="local-pair-title"
          tabindex="-1"
          aria-describedby="local-pair-order"
          phx-mounted={JS.focus(to: "body:not(:has(:focus)) #local-pair-title")}
          class="booth-context text-body-lg font-semibold"
        >
          Primeira passagem
        </h3>
        <ol id="local-pair-order" class="my-2 space-y-1">
          <li
            :for={{row, deck} <- Enum.zip(@pair, ~w(A B))}
            class="flex items-baseline gap-2 text-body"
          >
            <span class="font-mono font-semibold text-primary-soft">{deck}</span>
            <span class="min-w-0 [overflow-wrap:anywhere]">{row.filename}</span>
          </li>
        </ol>
        <button
          type="button"
          id="local-first-pair"
          phx-target={@target}
          phx-click="open_pair"
          phx-value-batch={@batch}
          phx-value-first={first}
          phx-value-second={second}
          phx-disable-with="Criando set…"
          aria-describedby="local-pair-help"
          class="booth-feedback booth-press min-h-9 rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white"
        >
          Criar set e abrir na cabine
        </button>
        <p id="local-pair-help" class="mt-2 text-body-sm text-ink-muted">
          Abre em silêncio. Use <kbd class="font-mono text-ink">T</kbd> para tocar A.
          Quando B estiver pronta, use <kbd class="font-mono text-ink">T</kbd> de novo para passar.
        </p>
        <p :if={@pair_error} role="alert" class="mt-2 text-body text-amber">{@pair_error}</p>
      </section>
      <div
        :if={@receipt}
        id="local-import-receipt"
        class="mt-3 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
      >
        <h3 class="text-body font-semibold text-ink-secondary">
          Faixas do lote — correspondência por conteúdo
        </h3>
        <ul
          aria-label="Faixas copiadas no lote"
          class="mt-1 max-h-64 overflow-y-auto divide-y divide-white/6 desk:min-h-0 desk:max-h-none desk:flex-1"
        >
          <li
            :for={row <- @receipt}
            class="flex flex-wrap items-center justify-between gap-2 py-1.5 text-body-sm"
          >
            <span class="min-w-0 [overflow-wrap:anywhere]">{row.filename}</span>
            <.local_library_match
              ids={row.ids}
              filename={row.filename}
              batch={@batch || (@result && @result.batch_id)}
            />
          </li>
        </ul>
      </div>
    </section>
    """
  end

  defp batch_status(nil), do: "Lote não encontrado no histórico."
  defp batch_status(%{state: "completed"}), do: "Lote concluído."
  defp batch_status(%{state: "discarded"}), do: "Lote com falha; confira os arquivos localizados."
  defp batch_status(%{state: "cancelled"}), do: "Lote cancelado."
  defp batch_status(%{state: "executing"}), do: "Em andamento."
  defp batch_status(%{state: "retryable"}), do: "Aguardando nova tentativa."
  defp batch_status(%{state: "scheduled"}), do: "Agendado."
  defp batch_status(%{state: "suspended"}), do: "Pausado."
  defp batch_status(_), do: "Na fila."

  defp library_fallback?(%{imported: imported, receipt: receipt}) do
    imported > 0 and (is_nil(receipt) or Enum.any?(receipt, &(length(&1.ids) != 1)))
  end

  attr :ids, :list, required: true
  attr :filename, :string, required: true
  attr :batch, :string, default: nil

  defp local_library_match(assigns) do
    ~H"""
    <%= case @ids do %>
      <% [id] -> %>
        <.link
          navigate={TrackNavigation.from_imports(id, :local, @batch)}
          aria-label={"Abrir faixa #{@filename}"}
          class="inline-flex min-h-7 items-center text-body-sm text-primary-soft underline"
        >Abrir faixa</.link>
      <% [] -> %>
        <span class="text-caption text-ink-muted">Faixa não localizada</span>
      <% _ -> %>
        <span class="text-caption text-ink-muted">Mais de uma faixa com este conteúdo</span>
    <% end %>
    """
  end

  defp import_summary(%{failed: failed} = result) when failed > 0 do
    files = result.failures |> Enum.take(3) |> Enum.map_join(", ", & &1.file)

    "#{counted(result.imported, "faixa importada", "faixas importadas")}, #{counted(result.skipped, "duplicada", "duplicadas")}, #{failed} com falha (#{files}). Confira os arquivos e tente novamente."
  end

  defp import_summary(%{imported: n, skipped: skipped}) when skipped > 0,
    do:
      "#{counted(n, "faixa importada", "faixas importadas")}, #{counted(skipped, "duplicada", "duplicadas")}."

  defp import_summary(%{imported: n}) when n > 0,
    do: counted(n, "faixa importada", "faixas importadas") <> "."

  defp import_summary(_result), do: "Nada novo para importar."

  # Server-side folder browser: the app is single-user and local, so it walks the
  # DJ's own disk — no upload, no typing paths by hand. Listing is extension-only
  # (cheap); the probe happens in the preview.
  attr :browse, :map, required: true

  attr :target, :any, required: true

  attr :choosing_source?, :boolean, required: true

  defp source_browser(assigns) do
    ~H"""
    <div id="import-browser" class="booth-panel">
      <div class="flex flex-wrap items-center justify-between gap-2 border-b border-white/8 pb-2">
        <div class="min-w-0">
          <p class="text-caption font-semibold uppercase tracking-wider text-ink-muted">
            Pasta atual
          </p>
          <p class="break-all font-mono text-body-sm text-ink-secondary">{@browse.dir}</p>
        </div>
        <button
          phx-target={@target}
          phx-click="browse_import_here"
          disabled={not is_nil(@browse.error)}
          class="min-h-11 shrink-0 rounded-md bg-primary/15 sm:min-h-0 px-2.5 py-1 text-body-sm font-semibold text-primary hover:bg-primary/25 disabled:opacity-40"
        >
          Pré-visualizar esta pasta
        </button>
      </div>

      <p :if={@browse.error} role="alert" class="px-3 py-2 text-body-sm text-coral-soft">
        {@browse.error}
      </p>

      <div
        role="region"
        aria-label="Arquivos e pastas disponíveis"
        tabindex="0"
        class={[
          "max-h-56 divide-y divide-white/5 overflow-y-auto",
          if(@choosing_source?, do: "desk:max-h-72", else: "desk:max-h-36")
        ]}
      >
        <button
          :if={@browse.parent}
          phx-target={@target}
          phx-click="browse_to"
          phx-value-dir={@browse.parent}
          class="block min-h-11 w-full sm:min-h-0 px-3 py-1.5 text-left text-body-sm text-ink-muted hover:bg-white/5 hover:text-ink"
        >
          <.icon name="hero-arrow-up" class="mr-1.5 size-4 align-middle" /> Pasta acima
        </button>
        <button
          :for={dir <- @browse.dirs}
          phx-target={@target}
          phx-click="browse_to"
          phx-value-dir={dir.path}
          title={dir.name}
          class="block min-h-11 w-full sm:min-h-0 truncate px-3 py-1.5 text-left text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink"
        >
          <.icon name="hero-folder" class="mr-1.5 size-4 align-middle text-ink-muted" />
          {dir.name}/
        </button>
        <button
          :for={file <- @browse.files}
          phx-target={@target}
          phx-click="browse_pick"
          phx-value-file={file.path}
          title={file.name}
          class="block min-h-11 w-full sm:min-h-0 truncate px-3 py-1.5 text-left text-body-sm text-ink hover:bg-primary/10"
        >
          <.icon name="hero-musical-note" class="mr-1.5 size-4 align-middle text-primary-soft" />
          {file.name}
        </button>
        <p
          :if={!@browse.error && @browse.dirs == [] && @browse.files == []}
          class="px-3 py-2 text-body-sm text-ink-faint"
        >
          Nada importável aqui — entre numa subpasta ou cole um caminho.
        </p>
      </div>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :soundcharts, :boolean, default: false

  attr :target, :any, required: true

  defp preview_table(assigns) do
    assigns =
      assigns
      |> assign(:new_rows, Enum.reject(assigns.rows, & &1.duplicate))
      |> assign(:dupes, Enum.count(assigns.rows, & &1.duplicate))

    ~H"""
    <div
      class="mt-5 border-t border-white/8 pt-4 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:mt-3 desk:pt-3"
      aria-labelledby="import-preview-title"
    >
      <h3
        id="import-preview-title"
        aria-describedby="import-preview-count"
        tabindex="-1"
        phx-mounted={JS.focus()}
        class="booth-context text-[18px] font-semibold"
      >
        Prévia das faixas
      </h3>
      <form
        id="import-run"
        phx-target={@target}
        phx-submit="run_import"
        class="space-y-1 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
      >
        <div class="flex flex-wrap items-center justify-between gap-2 pb-2 desk:shrink-0">
          <p id="import-preview-count" class="text-body-sm text-ink-secondary" role="status">
            {counted(length(@new_rows), "nova", "novas")}, {counted(@dupes, "duplicada", "duplicadas")}
          </p>
          <button
            :if={@new_rows != []}
            id="import-confirm"
            type="submit"
            aria-describedby="import-preview-count"
            class="booth-feedback booth-press rounded-md bg-primary-deep px-4 py-2 text-body-sm font-semibold text-white"
          >
            Importar {counted(length(@new_rows), "faixa", "faixas")}{if @soundcharts,
              do: " + Soundcharts",
              else: ""}
          </button>
        </div>
        <div
          :if={@rows != []}
          class="hidden grid-cols-[1fr_1fr_1.2fr_60px_60px] gap-2 px-2 text-caption font-semibold text-ink-muted lg:grid desk:shrink-0"
        >
          <span>Artista</span><span>Título</span><span>Arquivo</span><span class="text-right">Duração</span><span class="text-right">Formato</span>
        </div>
        <div
          role="region"
          aria-label="Faixas na prévia de importação"
          tabindex="0"
          class="space-y-1 desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:px-1"
        >
          <div
            :for={{row, i} <- Enum.with_index(@rows)}
            class={[
              "grid grid-cols-2 items-center gap-2 rounded-lg px-2 py-2 lg:grid-cols-[1fr_1fr_1.2fr_60px_60px]",
              row.duplicate && "border border-white/8",
              !row.duplicate && "bg-base"
            ]}
          >
            <%= if row.duplicate do %>
              <span class="truncate text-body-sm text-ink-muted">{row.artist || "—"}</span>
              <span class="truncate text-body-sm text-ink-muted">{row.title || "—"}</span>
            <% else %>
              <input type="hidden" name={"items[#{i}][source_path]"} value={row.source_path} />
              <input
                type="text"
                name={"items[#{i}][artist]"}
                value={row.artist}
                aria-label={"Artista de #{row.filename}"}
                placeholder="Artista"
                class="min-w-0 w-full rounded-md border border-white/8 bg-input px-2 py-1.5 text-body-sm"
              />
              <input
                type="text"
                name={"items[#{i}][title]"}
                value={row.title}
                aria-label={"Título de #{row.filename}"}
                placeholder="Título"
                class="min-w-0 w-full rounded-md border border-white/8 bg-input px-2 py-1.5 text-body-sm"
              />
            <% end %>
            <span class="col-span-2 min-w-0 text-caption text-ink-faint lg:col-span-1">
              <span class="block break-words" title={row.filename}>{row.filename}</span>
              <span
                :if={row.duplicate}
                class="inline-block rounded bg-white/8 px-1.5 py-px text-[10px] text-ink-muted"
              >
                duplicada — será pulada
              </span>
              <.local_library_match :if={row.duplicate} ids={row.library_ids} filename={row.filename} />
              <span
                :if={row.near_dup}
                class="inline-block rounded bg-amber/15 px-1.5 py-px text-[10px] font-semibold text-amber"
                title="Já existe uma faixa com o mesmo artista e título (versão diferente). Você ainda pode importar."
              >
                parecida já existe
              </span>
            </span>
            <span class="text-right font-mono text-caption text-ink-muted">{duration(row.duration_ms)}</span>
            <span class="text-right font-mono text-caption text-ink-faint">{format_label(row.format)}</span>
          </div>
        </div>

        <p :if={@rows == []} class="pt-3 text-body-sm text-ink-muted">
          Nenhum arquivo de áudio encontrado nesta pasta.
        </p>
        <p :if={@rows != [] and @new_rows == []} class="pt-3 text-body-sm text-ink-faint">
          Nada novo para importar — tudo já está na biblioteca.
        </p>
      </form>
    </div>
    """
  end

  defp progress_label(%{status: :queued}), do: "Importando — na fila…"
  defp progress_label(%{done: d, total: t}), do: "Importando #{d}/#{t}…"

  defp progress_pct(%{done: d, total: t}) when is_integer(t) and t > 0, do: round(d / t * 100)
  defp progress_pct(_progress), do: 0

  defp duration(ms) when is_integer(ms) and ms > 0 do
    secs = div(ms, 1000)
    "#{div(secs, 60)}:#{String.pad_leading(to_string(rem(secs, 60)), 2, "0")}"
  end

  defp duration(_ms), do: "—"

  defp format_label(format) when is_atom(format) and not is_nil(format),
    do: format |> to_string() |> String.upcase()

  defp format_label(_format), do: "—"
end
