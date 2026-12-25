defmodule BeatgridWeb.GenresLive do
  @moduledoc """
  The DJ's filing desk: how many tracks sit in each genre folder, what is still
  unfiled, what looks misfiled, and the action for each. A folder's rubric (the
  description the AI classifies by) is edited in its detail pane; the AI drafts
  a separate rubric for review.

  The AI only proposes from this screen. Classifying the unfiled tracks and
  checking a folder both run `Beatgrid.Workers.ClassifyWorker`, which leaves
  every verdict as a pending suggestion for the Revisão. Moving the checked
  tracks by hand is the DJ's own confirmation, and it is undoable.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias Beatgrid.Library.{GenreFolders, Tracks}
  alias Beatgrid.Operations
  alias Beatgrid.Organization
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Repertoire
  alias Beatgrid.Repertoire.RecommendationAI
  alias Beatgrid.Workers.{ClassifyWorker, MoveBatchWorker, UndoBatchWorker}

  alias BeatgridWeb.TrackNavigation

  @inbox "_inbox"
  @no_health %{tracks: 0, truncated: 0, low_bitrate: 0, tag_mismatch: 0}
  @leaving_preview 8

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Organization.subscribe_classify()
      Library.subscribe_import()
      Operations.subscribe()
    end

    {:ok,
     assign(socket,
       page_title: "Gêneros",
       toast: nil,
       editing: %{},
       creating: nil,
       return_focus: nil,
       suggesting: nil,
       pasta: nil,
       classify: %{},
       picked: MapSet.new(),
       move_toast: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, socket |> assign(pasta: params["pasta"]) |> assign_folders()}

  # A genre may still be referenced when it has no present tracks.
  defp assign_folders(socket) do
    folders = GenreFolders.list()
    health = Repertoire.folder_health()
    selected = selected(socket.assigns.pasta, folders, health)

    socket
    |> assign(
      folders: folders,
      in_use: GenreFolders.in_use_keys(),
      health: health,
      flow: Organization.pending_flow(:claude),
      selected: selected
    )
    |> assign_detail(selected)
  end

  # Unfiled tracks are the work waiting, so they open first when there are any.
  defp selected(pasta, folders, health) do
    cond do
      pasta == @inbox -> :inbox
      Enum.any?(folders, &(&1.key == pasta)) -> pasta
      folders == [] or Map.has_key?(health, nil) -> :inbox
      true -> hd(folders).key
    end
  end

  defp assign_detail(socket, :inbox) do
    tracks = Tracks.library(%{unclassified: true})

    suggestions =
      [status: :pending, source: :claude, from_genre_folder: nil]
      |> Organization.list_by()
      |> Map.new(&{&1.track_id, &1})

    assign(socket,
      inbox_tracks: tracks,
      inbox_suggestions: suggestions,
      leaving: [],
      picked: MapSet.intersection(socket.assigns.picked, MapSet.new(tracks, & &1.id))
    )
  end

  defp assign_detail(socket, key) do
    leaving =
      Organization.list_by(
        status: :pending,
        source: :claude,
        from_genre_folder: key,
        preload: [:track]
      )

    assign(socket,
      inbox_tracks: [],
      inbox_suggestions: %{},
      leaving: leaving,
      picked: MapSet.new()
    )
  end

  @impl true
  def handle_event("refresh_folders", _params, socket), do: {:noreply, assign_folders(socket)}

  def handle_event("edit_description", %{"key" => key}, socket) do
    case Enum.find(socket.assigns.folders, &(&1.key == key)) do
      nil ->
        {:noreply, socket}

      folder ->
        editor = %{
          description: folder.description || "",
          suggestion: nil,
          error: nil,
          request: nil
        }

        {:noreply,
         socket
         |> update(:editing, &Map.put_new(&1, key, editor))
         |> assign(toast: nil, return_focus: nil)}
    end
  end

  def handle_event("change_description", %{"key" => key, "description" => description}, socket) do
    {:noreply, update_editor(socket, key, &%{&1 | description: description})}
  end

  def handle_event("cancel_edit", %{"key" => key}, socket) do
    {:noreply, close_editor(socket, key) |> assign(toast: nil)}
  end

  def handle_event("save_description", %{"key" => key, "description" => description}, socket) do
    result =
      case GenreFolders.get_by_key(key) do
        nil -> {:error, :unknown_folder}
        folder -> GenreFolders.update(folder, %{description: description})
      end

    case result do
      {:ok, _} ->
        {:noreply,
         socket
         |> close_editor(key)
         |> assign_folders()
         |> assign(toast: {:saved, key})}

      {:error, _} ->
        {:noreply,
         update_editor(
           socket,
           key,
           &%{&1 | description: description, error: "Falha ao salvar. Tente novamente."}
         )}
    end
  end

  def handle_event("open_create", _params, socket) do
    {:noreply,
     assign(socket,
       creating: socket.assigns.creating || %{name: "", color: "#9498a6", error: nil},
       return_focus: nil,
       toast: nil
     )}
  end

  def handle_event("change_create", %{"display_name" => name, "color" => color}, socket) do
    {:noreply,
     update(socket, :creating, fn
       nil -> nil
       draft -> %{draft | name: name, color: color}
     end)}
  end

  def handle_event("cancel_create", _params, socket) do
    {:noreply, assign(socket, creating: nil, return_focus: :new, toast: nil)}
  end

  def handle_event("create_genre", %{"display_name" => name, "color" => color}, socket) do
    case GenreFolders.create_from_name(name, color) do
      {:ok, folder} ->
        {:noreply,
         socket
         |> assign_folders()
         |> assign(creating: nil, return_focus: :new, toast: {:created, folder.key})
         |> push_patch(to: ~p"/generos?#{[pasta: folder.key]}")}

      {:error, reason} ->
        message =
          case reason do
            :invalid_name -> "Informe um nome válido."
            :unsafe_name -> "O nome vira pasta: sem barras e sem começar com ponto ou sublinhado."
            _changeset -> "Já existe um gênero com esse nome."
          end

        {:noreply, assign(socket, creating: %{name: name, color: color, error: message})}
    end
  end

  def handle_event("delete_genre", %{"key" => key}, socket) do
    toast =
      case GenreFolders.get_by_key(key) do
        nil ->
          {:error, :unknown_folder}

        folder ->
          case GenreFolders.delete(folder) do
            {:ok, _} -> {:deleted, key}
            {:error, :in_use} -> {:in_use, key}
          end
      end

    {:noreply, socket |> assign_folders() |> assign(toast: toast)}
  end

  def handle_event("suggest_description", _params, %{assigns: %{suggesting: key}} = socket)
      when not is_nil(key), do: {:noreply, socket}

  def handle_event("suggest_description", %{"key" => key}, socket) do
    if Map.has_key?(socket.assigns.editing, key) do
      # The preview is transient and only belongs to this editing session.
      request = make_ref()

      {:noreply,
       socket
       |> update_editor(key, &%{&1 | request: request, error: nil})
       |> assign(suggesting: {key, request}, toast: nil)
       |> start_async({:suggest, key, request}, fn ->
         RecommendationAI.suggest_description(key)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("apply_suggestion", %{"key" => key}, socket) do
    {:noreply,
     update_editor(socket, key, fn
       %{suggestion: %RecommendationAI.Description{description: description}} = editor ->
         %{editor | description: description}

       editor ->
         editor
     end)}
  end

  # --- AI classification: explicit click only, and it only proposes ---

  def handle_event("classify", params, socket) do
    folder = params["key"]

    if is_nil(folder) or Enum.any?(socket.assigns.folders, &(&1.key == folder)) do
      {:ok, _job} = ClassifyWorker.enqueue(folder)
      queued = %{status: :queued, quiet: QuietMode.active?()}

      {:noreply,
       socket
       |> update(:classify, fn runs ->
         Map.update(runs, folder, queued, fn
           %{status: :done} -> queued
           in_flight -> in_flight
         end)
       end)
       |> assign(toast: nil)}
    else
      {:noreply, socket}
    end
  end

  # --- triage of the unfiled tracks: pick, then move as one undoable batch ---

  def handle_event("toggle_pick", %{"id" => id}, socket) do
    picked = socket.assigns.picked

    picked =
      cond do
        MapSet.member?(picked, id) -> MapSet.delete(picked, id)
        Enum.any?(socket.assigns.inbox_tracks, &(&1.id == id)) -> MapSet.put(picked, id)
        true -> picked
      end

    {:noreply, assign(socket, picked: picked)}
  end

  def handle_event("pick_all", _params, socket) do
    all = MapSet.new(socket.assigns.inbox_tracks, & &1.id)
    picked = if MapSet.equal?(all, socket.assigns.picked), do: MapSet.new(), else: all
    {:noreply, assign(socket, picked: picked)}
  end

  def handle_event("clear_picks", _params, socket),
    do: {:noreply, socket |> assign(picked: MapSet.new()) |> push_event("genres:cleared", %{})}

  # Same durable worker as the Biblioteca's batch move; {:tracks_moved, _}
  # brings the result with the batch to undo.
  def handle_event("move_picked", %{"folder" => folder}, socket) do
    ids = MapSet.to_list(socket.assigns.picked)

    if ids != [] and Enum.any?(socket.assigns.folders, &(&1.key == folder)) do
      {:ok, job} = MoveBatchWorker.enqueue(ids, folder)
      {:noreply, assign(socket, move_toast: {:moving, length(ids), job.id}, picked: MapSet.new())}
    else
      {:noreply, socket}
    end
  end

  def handle_event("undo_move", %{"batch" => batch_id}, socket) do
    case socket.assigns.move_toast do
      {:moved, moved, _failed, ^batch_id} when moved > 0 ->
        {:ok, _job} = UndoBatchWorker.enqueue(batch_id)
        {:noreply, assign(socket, move_toast: {:undoing, batch_id})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("undo_move", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_move_toast", _params, socket),
    do: {:noreply, assign(socket, move_toast: nil)}

  @impl true
  def handle_info({:classify_progress, %{folder: folder} = progress}, socket) do
    socket = update(socket, :classify, &Map.put(&1, folder, progress))
    {:noreply, if(progress.status == :done, do: assign_folders(socket), else: socket)}
  end

  # A batch moved from another screen refreshes the counts without claiming a
  # toast this screen did not ask for.
  def handle_info(
        {:tracks_moved, %{moved: moved, failed: failed, batch_id: batch_id} = result},
        socket
      ) do
    job_id = result[:job_id]

    toast =
      case socket.assigns.move_toast do
        {:moving, _count, ^job_id} when is_integer(job_id) -> {:moved, moved, failed, batch_id}
        other -> other
      end

    {:noreply, socket |> assign(move_toast: toast) |> assign_folders()}
  end

  def handle_info(
        {:batch_undone, %{batch_id: batch_id, failed: failed}},
        %{assigns: %{move_toast: {:undoing, batch_id}}} = socket
      )
      when failed > 0,
      do: {:noreply, incomplete_undo(socket)}

  def handle_info({:batch_undone, %{batch_id: batch_id}}, socket) do
    toast =
      case socket.assigns.move_toast do
        {:undoing, ^batch_id} -> nil
        {:moved, _, _, ^batch_id} -> nil
        other -> other
      end

    {:noreply, socket |> assign(move_toast: toast) |> assign_folders()}
  end

  def handle_info(
        {:batch_undo_failed, %{batch_id: batch_id}},
        %{assigns: %{move_toast: {:undoing, batch_id}}} = socket
      ),
      do: {:noreply, incomplete_undo(socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp close_editor(socket, key) do
    socket
    |> update(:editing, &Map.delete(&1, key))
    |> assign(return_focus: key)
  end

  defp update_editor(socket, key, fun) do
    if Map.has_key?(socket.assigns.editing, key),
      do: update(socket, :editing, &Map.update!(&1, key, fun)),
      else: socket
  end

  @impl true
  def handle_async(
        {:suggest, key, request},
        result,
        %{assigns: %{suggesting: {key, request}}} = socket
      ) do
    # A canceled or saved editor cannot be changed by an old response, even
    # when the user reopens the same genre before the original request finishes.
    socket =
      case socket.assigns.editing[key] do
        %{request: ^request} -> update_editor(socket, key, &suggestion_result(&1, result))
        _ -> socket
      end

    {:noreply, assign(socket, suggesting: nil)}
  end

  def handle_async({:suggest, _key, _request}, _result, socket), do: {:noreply, socket}

  defp suggestion_result(editor, {:ok, {:ok, %RecommendationAI.Description{} = suggestion}}),
    do: %{editor | suggestion: suggestion, request: nil}

  defp suggestion_result(editor, _result),
    do: %{editor | error: "Falha ao gerar a sugestão. Tente novamente.", request: nil}

  @impl true
  def render(assigns) do
    inbox = health(assigns.health, nil)
    filed = assigns.health |> Map.delete(nil) |> Enum.sum_by(fn {_key, h} -> h.tracks end)

    assigns =
      assign(assigns,
        inbox: inbox,
        filed: filed,
        most: assigns.health |> Enum.map(fn {_key, h} -> h.tracks end) |> Enum.max(fn -> 0 end),
        review_count: assigns.flow.leaving |> Map.values() |> Enum.sum(),
        folder: Enum.find(assigns.folders, &(&1.key == assigns.selected))
      )

    ~H"""
    <.app_shell flash={@flash} active={:generos} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto flex max-w-[1600px] min-[2000px]:max-w-[2120px] flex-wrap items-center justify-between gap-3 px-3 py-3 sm:px-6">
          <h1 class="text-title font-semibold">Gêneros</h1>
          <div class="flex flex-wrap items-center gap-3">
            <.link
              navigate={~p"/revisao?aba=classifications"}
              class="inline-flex items-center gap-1.5 text-body text-primary hover:underline"
            >
              Revisar classificações
              <span :if={@review_count > 0} class="font-mono tabular-nums">{@review_count}</span>
              <.icon name="hero-arrow-right-mini" class="size-3.5" />
            </.link>
            <button
              :if={is_nil(@creating)}
              id="open-new-genre"
              type="button"
              phx-click="open_create"
              phx-mounted={if @return_focus == :new, do: JS.focus()}
              class="booth-feedback booth-press inline-flex items-center gap-1.5 rounded-md border border-white/10 bg-input px-3 py-2 text-body font-medium text-ink-secondary hover:text-ink"
            >
              <.icon name="hero-plus" class="size-4" /> Novo gênero
            </button>
          </div>
        </div>
      </header>

      <div
        id="genres-workspace"
        phx-hook=".GenreFolderRefresh"
        class="mx-auto w-full max-w-[1600px] min-[2000px]:max-w-[2120px] px-3 py-5 sm:px-6 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:px-4 desk:py-3"
      >
        <.toast
          toast={@toast}
          checkable={match?({:saved, _}, @toast) && checkable(@health, @flow, elem(@toast, 1))}
        />
        <.move_toast :if={@move_toast} toast={@move_toast} />

        <form
          :if={@creating}
          id="new-genre"
          phx-change="change_create"
          phx-submit="create_genre"
          class="booth-context mb-3 grid gap-3 rounded-xl border border-white/8 bg-surface p-4 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-end desk:shrink-0 desk:p-3"
        >
          <div class="min-w-0">
            <label
              for="new-genre-name"
              class="mb-1 block text-body-sm font-semibold text-ink-secondary"
            >
              Novo gênero
            </label>
            <input
              id="new-genre-name"
              name="display_name"
              required
              value={@creating.name}
              phx-mounted={JS.focus()}
              aria-label="Nome do novo gênero"
              aria-describedby={if @creating.error, do: "new-genre-error"}
              aria-invalid={to_string(not is_nil(@creating.error))}
              placeholder="Ex.: Forró Pé de Serra"
              class="w-full rounded-md border border-white/10 bg-input px-3 py-2.5 text-body sm:py-2"
            />
          </div>
          <div class="flex flex-wrap items-center gap-3">
            <label class="flex items-center gap-2 text-body-sm text-ink-secondary">
              Cor
              <input
                type="color"
                name="color"
                value={@creating.color}
                aria-label="Cor do novo gênero"
                class="size-10 shrink-0 cursor-pointer rounded-md border border-white/10 bg-input sm:size-9"
              />
            </label>
            <button
              type="button"
              phx-click="cancel_create"
              class="rounded-md px-3 py-2 text-body text-ink-secondary hover:bg-input"
            >Cancelar</button>
            <button class="rounded-md bg-primary-deep px-3 py-2.5 text-body font-semibold text-white hover:bg-primary-deep/90 sm:py-2">
              Criar gênero
            </button>
          </div>
          <p
            :if={@creating.error}
            id="new-genre-error"
            role="alert"
            class="text-body-sm text-coral sm:col-span-2"
          >
            {@creating.error}
          </p>
        </form>

        <div class={[
          "grid gap-3 desk:min-h-0 desk:flex-1",
          if(@selected == :inbox,
            do: "desk:grid-cols-[minmax(0,5fr)_minmax(0,6fr)]",
            else: "desk:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]"
          )
        ]}>
          <section
            aria-label="Pastas de gênero"
            class="min-w-0 rounded-xl border border-white/8 bg-surface desk:min-h-0 desk:overflow-y-auto"
          >
            <table class="w-full border-collapse text-body">
              <caption class="sr-only">
                Faixas, sugestões pendentes e problemas de arquivo em cada pasta
              </caption>
              <thead>
                <tr class="border-b border-white/8 text-caption uppercase tracking-wider text-ink-faint">
                  <th scope="col" class="px-3 py-2 text-left font-semibold">Pasta</th>
                  <th scope="col" class="px-2 py-2 text-right font-semibold">Faixas</th>
                  <th scope="col" class="px-2 py-2 text-right font-semibold">Entrando</th>
                  <th scope="col" class="px-2 py-2 text-right font-semibold">Saindo</th>
                  <th scope="col" class={[extra_col(@selected), "px-2 py-2 text-right font-semibold"]}>
                    {health_label(:truncated)}
                  </th>
                  <th scope="col" class={[extra_col(@selected), "px-2 py-2 text-right font-semibold"]}>
                    Bitrate baixo
                  </th>
                  <th
                    scope="col"
                    class={[extra_col(@selected), "py-2 pl-2 pr-3 text-right font-semibold"]}
                  >
                    ID3 ≠ pasta
                  </th>
                </tr>
              </thead>
              <tbody id="genre-rows" phx-hook=".FolderRows" class="divide-y divide-white/6">
                <.folder_row
                  id="genre-row-inbox"
                  name="Sem gênero"
                  color="var(--color-amber)"
                  patch={~p"/generos?pasta=_inbox"}
                  current={@selected == :inbox}
                  library={[unclassified: true]}
                  leaving_path={~p"/revisao?aba=classifications"}
                  health={@inbox}
                  entering={0}
                  leaving={Map.get(@flow.leaving, nil, 0)}
                  most={@most}
                  extra_col={extra_col(@selected)}
                  attention
                />
                <.folder_row
                  :for={f <- @folders}
                  id={"genre-row-#{f.key}"}
                  key={f.key}
                  name={f.display_name}
                  color={folder_color(f.key)}
                  patch={~p"/generos?#{[pasta: f.key]}"}
                  current={@selected == f.key}
                  library={[genre_folder: f.key]}
                  leaving_path={~p"/revisao?#{[aba: "classifications", pasta: f.key]}"}
                  health={health(@health, f.key)}
                  entering={Map.get(@flow.entering, f.key, 0)}
                  leaving={Map.get(@flow.leaving, f.key, 0)}
                  most={@most}
                  extra_col={extra_col(@selected)}
                />
              </tbody>
            </table>
            <p class="border-t border-white/8 px-3 py-2 font-mono text-body-sm tabular-nums text-ink-muted">
              {@filed} arquivadas · {@inbox.tracks} sem gênero · {track_count(@filed + @inbox.tracks)}
            </p>
            <p :if={@folders == []} class="px-3 pb-3 text-body text-ink-secondary">
              Nenhum gênero cadastrado.
            </p>
          </section>

          <.triage
            :if={@selected == :inbox}
            inbox={@inbox}
            filed={@filed}
            tracks={@inbox_tracks}
            suggestions={@inbox_suggestions}
            picked={@picked}
            folders={@folders}
            run={@classify[nil]}
          />
          <.folder_detail
            :if={@folder}
            folder={@folder}
            editor={@editing[@folder.key]}
            suggesting={@suggesting}
            return_focus={@return_focus}
            tracks={health(@health, @folder.key).tracks}
            in_use={@folder.key in @in_use}
            leaving={@leaving}
            checkable={checkable(@health, @flow, @folder.key)}
            run={@classify[@folder.key]}
          />
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".GenreFolderRefresh">
        export default {
          mounted() {
            let wasAway = document.hidden
            this.listeners = new AbortController()
            const options = {signal: this.listeners.signal}
            const refreshOnReturn = (event) => {
              const isAway = document.hidden || event.type === "blur"
              if (wasAway && !isAway) this.pushEvent("refresh_folders", {})
              wasAway = isAway
            }
            window.addEventListener("blur", refreshOnReturn, options)
            window.addEventListener("focus", refreshOnReturn, options)
            document.addEventListener("visibilitychange", refreshOnReturn, options)
          },
          destroyed() {
            this.listeners.abort()
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TriageKeys">
        export default {
          mounted() {
            const boxes = () => Array.from(this.el.querySelectorAll("tbody input[type=checkbox]"))
            const lastBox = () => boxes().find(el => el.dataset.id === this.last) || boxes()[0]
            this.onFocus = event => {
              if (event.target.matches("tbody input[type=checkbox]")) this.last = event.target.dataset.id
            }
            this.onKey = event => {
              if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey || event.defaultPrevented || event.isComposing) return
              const el = event.target
              let target
              if (event.key === "Escape" && el.closest("#move-picked")) {
                target = lastBox()
              } else if (el.matches("tbody input[type=checkbox]")) {
                if (event.key === "Enter") {
                  event.preventDefault()
                  if (!event.repeat) this.el.querySelector("#move-picked select")?.focus()
                  return
                }
                if (!["ArrowUp", "ArrowDown", "Home", "End"].includes(event.key)) return
                const rows = boxes()
                const index = rows.indexOf(el)
                if (event.key === "Home") target = rows[0]
                else if (event.key === "End") target = rows.at(-1)
                else target = rows[index + (event.key === "ArrowUp" ? -1 : 1)] || el
              }
              if (target) {
                event.preventDefault()
                target.focus()
              }
            }
            this.el.addEventListener("focusin", this.onFocus)
            this.el.addEventListener("keydown", this.onKey)
            this.handleEvent("genres:cleared", () => lastBox()?.focus())
            const current = new URLSearchParams(location.search).get("faixa")
            if (current) {
              const row = boxes().find(box => box.dataset.id === current)
              row?.focus({preventScroll: true})
              row?.closest("tr").scrollIntoView({block: "center"})
            }
          },
          destroyed() {
            this.el.removeEventListener("focusin", this.onFocus)
            this.el.removeEventListener("keydown", this.onKey)
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".FolderRows">
        // Arrow keys walk the folder rows; Enter opens the row's criterion for editing.
        export default {
          mounted() {
            this.el.addEventListener("keydown", (event) => {
              const row = event.target.closest("a[data-folder-row]")
              if (!row) return
              const rows = [...this.el.querySelectorAll("a[data-folder-row]")]
              const step = {ArrowDown: 1, ArrowUp: -1}[event.key]
              if (step) {
                const next = rows[rows.indexOf(row) + step]
                if (!next) return
                event.preventDefault()
                next.focus()
                next.click()
              } else if (event.key === "Enter" && row.dataset.folderRow) {
                event.preventDefault()
                if (row.getAttribute("aria-current") !== "true") row.click()
                this.pushEvent("edit_description", {key: row.dataset.folderRow})
              }
            })
          }
        }
      </script>
    </.app_shell>
    """
  end

  # The file-health columns are the expendable ones: they leave first on a
  # phone, and while the triage needs the width for track titles.
  defp extra_col(:inbox), do: "hidden wide:table-cell"
  defp extra_col(_folder), do: "hidden sm:table-cell"

  defp health(health, key), do: Map.get(health, key, @no_health)

  # Tracks a folder check can still say something about: the ones in the folder
  # with no pending AI suggestion.
  defp checkable(health, flow, key),
    do: max(health(health, key).tracks - Map.get(flow.leaving, key, 0), 0)

  attr :id, :string, required: true
  attr :key, :string, default: nil
  attr :name, :string, required: true
  attr :color, :string, required: true
  attr :patch, :string, required: true
  attr :current, :boolean, required: true
  attr :library, :list, required: true
  attr :leaving_path, :string, required: true
  attr :health, :map, required: true
  attr :entering, :integer, required: true
  attr :leaving, :integer, required: true
  attr :most, :integer, required: true
  attr :extra_col, :string, required: true
  attr :attention, :boolean, default: false

  defp folder_row(assigns) do
    ~H"""
    <tr id={@id} class={["booth-feedback", @current && "bg-input"]}>
      <th scope="row" class="min-w-36 px-3 py-1 text-left font-medium">
        <.link
          id={"#{@id}-link"}
          patch={@patch}
          data-folder-row={@key || ""}
          aria-current={to_string(@current)}
          class={[
            "flex min-h-9 items-center gap-2 rounded-sm",
            if(@current, do: "text-ink", else: "text-ink-secondary hover:text-ink")
          ]}
        >
          <span
            class="size-2.5 shrink-0 rounded-full"
            style={"background:#{@color}"}
            aria-hidden="true"
          />
          <span class="min-w-0 break-words">{@name}</span>
        </.link>
      </th>
      <td class="w-20 px-2 py-1 text-right">
        <.cell
          n={@health.tracks}
          href={~p"/?#{@library}"}
          tone={if @attention, do: "text-amber", else: "text-ink"}
        />
        <span class="mt-0.5 block h-[3px] rounded-full bg-white/6" aria-hidden="true">
          <span
            class="block h-full rounded-full"
            style={"width:#{bar_width(@health.tracks, @most)}%;background:#{@color}"}
          />
        </span>
      </td>
      <td class="px-2 py-1 text-right">
        <.cell n={@entering} href={~p"/revisao?aba=classifications"} tone="text-primary-soft" />
      </td>
      <td class="px-2 py-1 text-right">
        <.cell n={@leaving} href={@leaving_path} tone="text-primary-soft" />
      </td>
      <td class={[@extra_col, "px-2 py-1 text-right"]}>
        <.cell
          n={@health.truncated}
          href={~p"/?#{@library ++ [problema: "truncated"]}"}
          tone="text-coral"
        />
      </td>
      <td class={[@extra_col, "px-2 py-1 text-right"]}>
        <.cell
          n={@health.low_bitrate}
          href={~p"/?#{@library ++ [quality_issue: "low_bitrate"]}"}
          tone="text-amber"
        />
      </td>
      <td class={[@extra_col, "py-1 pl-2 pr-3 text-right"]}>
        <.cell n={@health.tag_mismatch} tone="text-amber" />
      </td>
    </tr>
    """
  end

  defp bar_width(_count, 0), do: 0
  defp bar_width(count, most), do: Float.round(count / most * 100, 1)

  attr :n, :integer, required: true
  attr :href, :string, default: nil
  attr :tone, :string, required: true

  # One count in the folder table: a dash for zero, a link when a screen
  # already lists exactly those tracks.
  defp cell(assigns) do
    ~H"""
    <span :if={@n == 0} class="font-mono text-ink-faint">
      <span aria-hidden="true">—</span><span class="sr-only">0</span>
    </span>
    <.link
      :if={@n > 0 and @href}
      navigate={@href}
      class={["inline-block min-w-6 rounded-sm py-1 font-mono tabular-nums hover:underline", @tone]}
    >
      {@n}
    </.link>
    <span :if={@n > 0 and is_nil(@href)} class={["font-mono tabular-nums", @tone]}>{@n}</span>
    """
  end

  attr :inbox, :map, required: true
  attr :filed, :integer, required: true
  attr :tracks, :list, required: true
  attr :suggestions, :map, required: true
  attr :picked, :any, required: true
  attr :folders, :list, required: true
  attr :run, :map, default: nil

  defp triage(assigns) do
    suggested = map_size(assigns.suggestions)

    assigns =
      assign(assigns,
        suggested: suggested,
        fresh: max(assigns.inbox.tracks - suggested, 0),
        picked_count: MapSet.size(assigns.picked),
        busy: busy?(assigns.run)
      )

    ~H"""
    <section
      id="triage"
      phx-hook=".TriageKeys"
      aria-labelledby="triage-title"
      class="booth-context flex min-w-0 flex-col rounded-xl border border-white/8 bg-surface desk:min-h-0"
    >
      <header class="space-y-2 border-b border-white/8 p-3 desk:shrink-0">
        <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
          <h2 id="triage-title" class="text-body-lg font-semibold text-ink">Sem gênero</h2>
          <p class="font-mono text-body-sm tabular-nums text-ink-muted">
            {@inbox.tracks} sem pasta · {@suggested} com sugestão · {@fresh} nunca classificadas
          </p>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <button
            id="classify-inbox"
            type="button"
            phx-click="classify"
            disabled={@fresh == 0 or @busy}
            class="booth-feedback booth-press rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white hover:bg-primary-deep/90 disabled:opacity-40"
          >
            Classificar {@fresh} com IA
          </button>
          <.link
            :if={@suggested > 0}
            navigate={~p"/revisao?aba=classifications"}
            class="rounded-md border border-white/10 bg-input px-3 py-2 text-body font-medium text-ink-secondary hover:text-ink"
          >
            Revisar {@suggested} {if @suggested == 1, do: "sugestão", else: "sugestões"}
          </.link>
        </div>
        <p class="max-w-prose text-body-sm text-ink-muted">
          A IA só propõe: cada faixa ganha uma sugestão de pasta na Revisão. Nada muda no disco sem a sua aprovação.
        </p>
        <p :if={@tracks != []} id="triage-keys" class="hidden text-body-sm text-ink-muted desk:block">
          ↑ ↓ Percorrer · Espaço Selecionar · Enter Ir à pasta de destino · Esc Voltar à faixa
        </p>
        <p :if={@run} id="classify-status-inbox" role="status" class="text-body-sm text-ink-secondary">
          {run_status(@run, :inbox)}
        </p>
      </header>

      <%!-- Keep the table mounted and its checkbox focused when the first or last pick changes. --%>
      <div id="triage-actions" class="desk:shrink-0">
        <form
          :if={@picked_count > 0}
          id="move-picked"
          phx-submit="move_picked"
          class="flex flex-wrap items-center gap-2 border-b border-primary/30 bg-primary/10 px-3 py-2"
        >
          <span class="text-body-sm text-ink">
            <span class="font-mono tabular-nums">{@picked_count}</span>
            {if @picked_count == 1, do: "selecionada", else: "selecionadas"}
          </span>
          <label class="flex items-center gap-2 text-body-sm text-ink-secondary">
            Mover para
            <select
              name="folder"
              required
              class="rounded-md border border-white/10 bg-input px-2 py-1.5 text-body text-ink"
            >
              <option value="">Escolha a pasta</option>
              <option :for={f <- @folders} value={f.key}>{f.display_name}</option>
            </select>
          </label>
          <button class="booth-feedback booth-press rounded-md border border-primary/40 bg-primary/15 px-3 py-1.5 text-body font-semibold text-primary hover:bg-primary/25">
            Mover {track_count(@picked_count)}
          </button>
          <button
            type="button"
            phx-click="clear_picks"
            class="ml-auto rounded-md px-2 py-1.5 text-body-sm text-ink-muted hover:text-ink"
          >
            Limpar seleção
          </button>
        </form>
      </div>

      <p :if={@tracks == [] and @filed > 0} class="p-3 text-body text-ink-secondary">
        Nenhuma faixa sem gênero. Tudo o que está na biblioteca tem pasta.
      </p>
      <p :if={@tracks == [] and @filed == 0} class="p-3 text-body text-ink-secondary">
        A biblioteca ainda não tem faixas.
        <.link
          id="genres-import"
          navigate={~p"/importados"}
          class="font-semibold text-primary hover:underline"
        >
          Importar músicas
        </.link>
      </p>

      <div
        :if={@tracks != []}
        id="triage-scroll"
        class="min-w-0 desk:min-h-0 desk:flex-1 desk:overflow-y-auto"
      >
        <table class="w-full border-collapse text-body">
          <caption class="sr-only">Faixas sem gênero</caption>
          <thead>
            <tr class="border-b border-white/8 text-caption uppercase tracking-wider text-ink-faint">
              <th scope="col" class="w-9 py-2 pl-3 text-left">
                <input
                  id="pick-all"
                  type="checkbox"
                  phx-click="pick_all"
                  checked={@picked_count == length(@tracks)}
                  aria-label="Selecionar todas as faixas sem gênero"
                  class="size-4 rounded-sm border border-white/10 bg-input accent-primary-deep"
                />
              </th>
              <th scope="col" class="px-2 py-2 text-left font-semibold">Faixa</th>
              <th scope="col" class="px-2 py-2 text-right font-semibold">BPM</th>
              <th scope="col" class="px-2 py-2 text-left font-semibold">Tom</th>
              <th scope="col" class="px-2 py-2 text-left font-semibold">Sugestão da IA</th>
              <th scope="col" class="hidden py-2 pl-2 pr-3 text-right font-semibold wide:table-cell">
                Entrou
              </th>
            </tr>
          </thead>
          <tbody class="divide-y divide-white/6">
            <tr :for={t <- @tracks} id={"triage-#{t.id}"} class="focus-within:bg-white/5">
              <td class="py-1.5 pl-3">
                <input
                  type="checkbox"
                  phx-click="toggle_pick"
                  id={"pick-#{t.id}"}
                  data-id={t.id}
                  aria-describedby="triage-keys"
                  phx-value-id={t.id}
                  checked={MapSet.member?(@picked, t.id)}
                  aria-label={"Selecionar #{track_title(t)}"}
                  class="size-4 rounded-sm border border-white/10 bg-input accent-primary-deep"
                />
              </td>
              <td class="min-w-40 px-2 py-1.5">
                <.link
                  navigate={TrackNavigation.from_genres(t.id)}
                  class="block rounded-sm hover:underline"
                >
                  <span class="block break-words font-medium text-ink">{track_title(t)}</span>
                  <span :if={t.tag_artist} class="block break-words text-body-sm text-ink-muted">
                    {t.tag_artist}
                  </span>
                </.link>
              </td>
              <td class="px-2 py-1.5 text-right font-mono tabular-nums text-ink-secondary">
                {effective_bpm(t)}
              </td>
              <td class="px-2 py-1.5"><.camelot_seal value={effective_camelot(t)} /></td>
              <td class="whitespace-nowrap px-2 py-1.5">
                <%= if suggestion = @suggestions[t.id] do %>
                  <span class="inline-flex items-center gap-1.5">
                    <.folder_badge folder={suggestion.to_genre_folder} />
                    <span class="font-mono text-body-sm tabular-nums text-ink-secondary">
                      {confidence(suggestion.confidence)}
                    </span>
                  </span>
                <% else %>
                  <span class="text-ink-faint" aria-hidden="true">—</span>
                  <span class="sr-only">sem sugestão</span>
                <% end %>
              </td>
              <td class="hidden py-1.5 pl-2 pr-3 text-right font-mono text-body-sm tabular-nums text-ink-muted wide:table-cell">
                {local_time(t.inserted_at, "%d/%m/%y")}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  attr :folder, :map, required: true
  attr :editor, :map, default: nil
  attr :suggesting, :any, default: nil
  attr :return_focus, :any, default: nil
  attr :tracks, :integer, required: true
  attr :in_use, :boolean, required: true
  attr :leaving, :list, required: true
  attr :checkable, :integer, required: true
  attr :run, :map, default: nil

  defp folder_detail(assigns) do
    assigns =
      assign(assigns,
        leaving_count: length(assigns.leaving),
        preview: Enum.take(assigns.leaving, @leaving_preview),
        review_path: ~p"/revisao?#{[aba: "classifications", pasta: assigns.folder.key]}",
        busy: busy?(assigns.run)
      )

    ~H"""
    <article
      id={"genre-#{@folder.key}"}
      aria-labelledby={"genre-title-#{@folder.key}"}
      class="booth-context min-w-0 rounded-xl border border-white/8 bg-surface p-3 desk:min-h-0 desk:overflow-y-auto"
    >
      <header class="flex items-baseline gap-2">
        <span
          class="size-3 shrink-0 translate-y-px rounded-full"
          style={"background:#{folder_color(@folder.key)}"}
          aria-hidden="true"
        />
        <h2
          id={"genre-title-#{@folder.key}"}
          class="min-w-0 flex-1 break-words text-body-lg font-semibold text-ink"
        >
          {@folder.display_name}
        </h2>
        <.link
          :if={@tracks > 0}
          navigate={~p"/?#{[genre_folder: @folder.key]}"}
          aria-label={"Abrir #{@folder.display_name} na Biblioteca, #{track_count(@tracks)}"}
          class="booth-feedback inline-flex min-h-7 shrink-0 items-center gap-1 rounded-sm px-1 text-body-sm text-primary-soft hover:underline"
        >
          <span class="font-mono tabular-nums">{track_count(@tracks)}</span>
          <.icon name="hero-arrow-right-mini" class="size-3.5" />
        </.link>
        <span
          :if={@tracks == 0 && @in_use}
          class="shrink-0 text-body-sm text-ink-muted"
          title="Há faixas ou sugestões pendentes vinculadas a este gênero."
        >
          Em uso
        </span>
      </header>

      <%= if @editor do %>
        <form
          id={"folder-#{@folder.key}"}
          phx-change="change_description"
          phx-submit="save_description"
          class="mt-3 space-y-3"
        >
          <input type="hidden" name="key" value={@folder.key} />
          <div class="booth-context space-y-1">
            <label
              for={"description-#{@folder.key}"}
              class="block text-body-sm font-medium text-ink-secondary"
            >
              Critério de classificação
            </label>
            <textarea
              id={"description-#{@folder.key}"}
              name="description"
              phx-no-format
              rows="8"
              phx-mounted={JS.focus()}
              aria-label={"Critério de #{@folder.display_name}"}
              aria-describedby={if @editor.error, do: "description-error-#{@folder.key}"}
              class="block w-full resize-y rounded-md border border-white/10 bg-input px-3 py-2 text-body leading-relaxed"
              placeholder="Descreva o que define esta pasta (estilo, época, instrumentação)…"
            >{@editor.description}</textarea>
            <p
              :if={@editor.error}
              id={"description-error-#{@folder.key}"}
              role="alert"
              class="text-body-sm text-coral"
            >
              {@editor.error}
            </p>
          </div>
          <p role="status" class="sr-only">
            {cond do
              @editor.request -> "Gerando rascunho com IA."
              @editor.suggestion -> "Rascunho da IA pronto para conferir."
              true -> ""
            end}
          </p>
          <div
            :if={@editor.suggestion}
            id={"suggestion-#{@folder.key}"}
            class="booth-disclosure space-y-2 border-t border-white/8 pt-3"
          >
            <h4 class="text-body font-semibold text-primary">Rascunho da IA</h4>
            <p
              phx-no-format
              class="whitespace-pre-wrap break-words text-body text-ink-secondary"
            >{@editor.suggestion.description}</p>
            <p class="text-body-sm text-ink-muted">{@editor.suggestion.rationale}</p>
            <button
              type="button"
              id={"apply-suggestion-#{@folder.key}"}
              phx-click={JS.focus() |> JS.push("apply_suggestion", value: %{key: @folder.key})}
              class="rounded-md border border-white/10 bg-input px-3 py-2 text-body font-medium text-ink-secondary hover:text-ink"
            >Substituir texto em edição</button>
          </div>
          <div class="flex flex-wrap items-center justify-end gap-2 ">
            <button
              type="button"
              phx-click="suggest_description"
              phx-value-key={@folder.key}
              disabled={not is_nil(@suggesting)}
              class="booth-feedback booth-press mr-auto rounded-md border border-primary/35 bg-primary/10 px-3 py-2 text-body font-medium text-primary hover:bg-primary/15 disabled:opacity-50"
            >
              {cond do
                @editor.request -> "Gerando rascunho…"
                @suggesting -> "IA ocupada…"
                true -> "Gerar rascunho com IA"
              end}
            </button>
            <button
              type="button"
              phx-click="cancel_edit"
              phx-value-key={@folder.key}
              class="rounded-md px-3 py-2 text-body text-ink-secondary hover:bg-input disabled:opacity-50"
            >
              Cancelar
            </button>
            <button class="booth-feedback booth-press rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white hover:bg-primary-deep/90 disabled:opacity-50">
              Salvar critério
            </button>
          </div>
        </form>
      <% else %>
        <h3 class="mt-4 text-caption font-semibold uppercase tracking-wider text-ink-faint">
          Critério para a IA
        </h3>
        <p
          phx-no-format
          class={[
            "mt-1 max-w-prose whitespace-pre-wrap break-words text-body leading-relaxed",
            if(@folder.description in [nil, ""], do: "text-ink-muted", else: "text-ink-secondary")
          ]}
        >{if @folder.description in [nil, ""], do: "Nenhum critério definido.", else: @folder.description}</p>
        <div class="mt-3 flex flex-wrap items-center gap-2">
          <button
            type="button"
            id={"edit-description-#{@folder.key}"}
            phx-click="edit_description"
            phx-value-key={@folder.key}
            aria-label={"Editar critério de #{@folder.display_name}"}
            phx-mounted={if @return_focus == @folder.key, do: JS.focus()}
            class="booth-feedback booth-press inline-flex items-center gap-1.5 rounded-md border border-white/10 bg-input px-3 py-2 text-body font-medium text-ink-secondary hover:text-ink"
          >
            <.icon name="hero-pencil-square" class="size-4" /> Editar critério
          </button>
          <button
            :if={not @in_use}
            type="button"
            phx-click="delete_genre"
            phx-value-key={@folder.key}
            data-confirm={"Excluir o gênero “#{@folder.display_name}”? Esta ação não pode ser desfeita."}
            class="ml-auto rounded-md px-3 py-2 text-body text-coral hover:bg-coral/10"
          >
            Excluir
          </button>
        </div>
      <% end %>

      <section
        :if={@tracks > 0 or @leaving_count > 0}
        id={"misfiled-#{@folder.key}"}
        class="mt-4 border-t border-white/8 pt-3"
      >
        <h3 class="text-caption font-semibold uppercase tracking-wider text-ink-faint">
          Na pasta errada?
        </h3>
        <div class="mt-2 flex flex-wrap items-center gap-2">
          <.link
            :if={@leaving_count > 0}
            navigate={@review_path}
            class="text-body text-primary-soft hover:underline"
          >
            <span class="font-mono tabular-nums">{@leaving_count}</span>
            {if @leaving_count == 1,
              do: "sugestão de saída pendente",
              else: "sugestões de saída pendentes"}
          </.link>
          <span :if={@leaving_count == 0} class="text-body text-ink-muted">
            Nenhuma sugestão de saída pendente.
          </span>
          <button
            id={"check-folder-#{@folder.key}"}
            type="button"
            phx-click="classify"
            phx-value-key={@folder.key}
            disabled={@checkable == 0 or @busy}
            class="booth-feedback booth-press ml-auto rounded-md border border-white/10 bg-input px-3 py-2 text-body font-medium text-ink-secondary hover:text-ink disabled:opacity-40"
          >
            Conferir {track_count(@checkable)} com IA
          </button>
        </div>
        <p class="mt-2 max-w-prose text-body-sm text-ink-muted">
          A conferência só cria sugestões. Nenhuma faixa sai desta pasta sem a sua aprovação na Revisão.
        </p>
        <p
          :if={@run}
          id={"classify-status-#{@folder.key}"}
          role="status"
          class="mt-2 font-mono text-body-sm tabular-nums text-ink-secondary"
        >
          {run_status(@run, :folder)}
        </p>

        <ul :if={@preview != []} class="mt-3 divide-y divide-white/6 border-y border-white/6">
          <li :for={s <- @preview} class="flex items-center gap-2 py-1.5">
            <span class="min-w-0 flex-1">
              <span class="block break-words text-body font-medium text-ink">
                {track_title(s.track)}
              </span>
              <span :if={s.track.tag_artist} class="block break-words text-body-sm text-ink-muted">
                {s.track.tag_artist}
              </span>
            </span>
            <.icon name="hero-arrow-right-mini" class="size-3.5 shrink-0 text-ink-faint" />
            <span class="sr-only">sugerida para</span>
            <.folder_badge folder={s.to_genre_folder} />
            <span class="w-9 shrink-0 text-right font-mono text-body-sm tabular-nums text-ink-secondary">
              {confidence(s.confidence)}
            </span>
          </li>
        </ul>
        <div :if={@preview != []} class="mt-2 flex flex-wrap items-center gap-2">
          <span :if={@leaving_count > length(@preview)} class="text-body-sm text-ink-muted">
            e mais <span class="font-mono tabular-nums">{@leaving_count - length(@preview)}</span>
          </span>
          <.link
            navigate={@review_path}
            class="ml-auto rounded-md border border-white/10 bg-input px-3 py-2 text-body font-medium text-ink-secondary hover:text-ink"
          >
            Revisar e aplicar
          </.link>
        </div>
      </section>
    </article>
    """
  end

  defp busy?(%{status: status}) when status in [:queued, :running], do: true
  defp busy?(_run), do: false

  # The :ai queue is held while a set plays; say so instead of showing a still count.
  defp run_status(%{status: :queued, quiet: true}, _scope),
    do: "Na fila da IA. Começa quando o set terminar."

  defp run_status(%{status: :queued}, _scope), do: "Na fila da IA."

  defp run_status(%{status: :running, done: done, total: total}, _scope),
    do: "IA trabalhando · #{done} de #{total}"

  defp run_status(%{status: :done} = run, :inbox),
    do:
      "#{run.classified} classificadas · #{run.suggested} sugestões na Revisão" <> unanswered(run)

  defp run_status(%{status: :done} = run, :folder),
    do:
      "#{run.classified} conferidas · #{run.agreed} de acordo · " <>
        "#{run.suggested} sugestões de saída" <> unanswered(run)

  defp unanswered(%{errors: 0}), do: ""
  defp unanswered(%{errors: errors}), do: " · #{errors} sem resposta da IA, tente de novo"

  defp track_title(%{tag_title: title}) when is_binary(title) and title != "", do: title
  defp track_title(%{filename: filename}), do: filename

  defp confidence(value) when is_number(value),
    do: value |> Kernel./(1) |> :erlang.float_to_binary(decimals: 2) |> String.replace(".", ",")

  defp confidence(_none), do: ""

  attr :toast, :any, default: nil
  attr :checkable, :any, default: false

  defp toast(assigns) do
    ~H"""
    <div :if={@toast} role="status" class="mb-3">
      <div :if={match?({:saved, _}, @toast)} class="flex flex-wrap items-center gap-3">
        <p class="text-green text-body">Critério salvo.</p>
        <p
          :if={@checkable not in [false, 0]}
          class="flex flex-wrap items-center gap-2 text-body text-ink-secondary"
        >
          Conferir {track_count(@checkable)} com o texto novo?
          <button
            id="check-after-save"
            type="button"
            phx-click="classify"
            phx-value-key={elem(@toast, 1)}
            class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-1.5 text-body font-medium text-ink-secondary hover:text-ink"
          >
            Conferir com IA
          </button>
        </p>
      </div>
      <p :if={match?({:created, _}, @toast)} class="text-green text-body">
        Gênero criado.
      </p>
      <p :if={match?({:deleted, _}, @toast)} class="text-green text-body">
        Gênero excluído.
      </p>
      <p :if={match?({:in_use, _}, @toast)} class="text-coral text-body">
        Gênero em uso. Confira as faixas e as sugestões pendentes antes de excluir.
      </p>
      <p :if={match?({:error, _}, @toast)} class="text-coral text-body">
        Falha ao salvar. Tente novamente.
      </p>
    </div>
    """
  end

  attr :toast, :any, required: true

  defp incomplete_undo(socket) do
    socket
    |> assign(move_toast: nil)
    |> put_flash(:error, "Não consegui desfazer a movimentação inteira. Confira as pastas.")
    |> assign_folders()
  end

  # Same three states as the Biblioteca's batch move: asked, done (undoable), undoing.
  defp move_toast(assigns) do
    {label, batch} =
      case assigns.toast do
        {:moving, n, _job} -> {"Movimentação solicitada · #{track_count(n)}", nil}
        {:undoing, _batch_id} -> {"Desfazendo o lote…", nil}
        {:moved, n, failed, batch_id} -> {moved_label(n, failed), if(n > 0, do: batch_id)}
      end

    assigns = assign(assigns, label: label, batch: batch)

    ~H"""
    <div
      id="move-toast"
      role="status"
      class="mb-3 flex items-center justify-between gap-3 rounded-md border border-primary/30 bg-primary/10 px-3 py-2"
    >
      <p class="text-body-sm text-ink">{@label}</p>
      <div class="flex items-center gap-3">
        <button
          :if={@batch}
          type="button"
          phx-click="undo_move"
          phx-value-batch={@batch}
          class="rounded-md border border-primary/40 bg-primary/15 px-2.5 py-1 text-body-sm font-semibold text-primary hover:bg-primary/25"
        >
          Desfazer
        </button>
        <button
          type="button"
          phx-click="dismiss_move_toast"
          aria-label="Fechar aviso"
          class="text-body-sm text-ink-muted hover:text-ink"
        >
          <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
        </button>
      </div>
    </div>
    """
  end
end
