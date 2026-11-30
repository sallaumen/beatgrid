defmodule BeatgridWeb.AjustesLive do
  @moduledoc """
  Ajustes — the runtime tunables (`Beatgrid.Settings`) behind a screen. Renders
  every knob `Settings.Registry` declares with its effective value, the default,
  and a one-click restore; changes take effect immediately (the Settings cache
  invalidates on every write). Values are validated server-side against the
  registry's type + range — the client key is looked up, never atomized.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias Beatgrid.Settings
  alias Beatgrid.Settings.Registry

  @sections [
    {:sets, "Sets e discotecagem", [:breather_gap_s, :breather_every, :instrumental_min]},
    {:audio, "Áudio e backup", [:target_lufs, :gain_tolerance_db, :backup_keep]},
    {:curation, "Curadoria", [:gold_view_threshold, :auto_file_confidence]}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Ajustes",
       drafts: %{},
       feedback: %{},
       active_group: :sets,
       motion_group: nil
     )
     |> load()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    return_to = maintenance_origin(params["origem"])
    active_group = if return_to, do: return_to.group, else: socket.assigns.active_group
    motion_group = if return_to, do: active_group, else: socket.assigns.motion_group

    {:noreply,
     assign(socket, return_to: return_to, active_group: active_group, motion_group: motion_group)}
  end

  defp maintenance_origin("volume"),
    do: %{
      key: :target_lufs,
      group: :audio,
      path: ~p"/manutencao" <> "#maintenance-gain",
      label: "Voltar à aplicação de ganho"
    }

  defp maintenance_origin("backup"),
    do: %{
      key: :backup_keep,
      group: :audio,
      path: ~p"/manutencao" <> "#maintenance-backup",
      label: "Voltar ao backup da curadoria"
    }

  defp maintenance_origin(_), do: nil

  defp load(socket) do
    entries =
      for entry <- Registry.all() do
        Map.merge(entry, %{current: entry.effective.(), override?: Registry.override?(entry.key)})
      end

    entries_by_key = Map.new(entries, &{&1.key, &1})

    groups =
      Enum.map(@sections, fn {id, title, keys} ->
        {id, title, Enum.flat_map(keys, &List.wrap(entries_by_key[&1]))}
      end)

    grouped_keys = Enum.flat_map(@sections, &elem(&1, 2))
    other_entries = Enum.reject(entries, &(&1.key in grouped_keys))

    groups =
      if other_entries == [],
        do: groups,
        else: groups ++ [{:other, "Outros ajustes", other_entries}]

    assign(socket,
      groups: groups,
      entries_by_param: Map.new(entries, &{Atom.to_string(&1.key), &1})
    )
  end

  @impl true
  def handle_event("show_group", %{"group" => group}, socket) do
    case Enum.find(socket.assigns.groups, fn {id, _title, entries} ->
           entries != [] and Atom.to_string(id) == group
         end) do
      {id, _, _} when id != socket.assigns.active_group ->
        {:noreply, assign(socket, active_group: id, motion_group: id)}

      _ ->
        {:noreply, socket}
    end
  end

  # `phx-change` (including LiveView form recovery) records the user's text,
  # never an effective preference. Only the explicit Save/Restore commands
  # below mutate Settings.
  def handle_event("draft", %{"key" => key, "value" => value}, socket)
      when is_binary(key) and is_binary(value) do
    case socket.assigns.entries_by_param[key] do
      nil ->
        {:noreply, socket}

      entry ->
        {socket, _parsed} = remember_draft(socket, entry, value)
        {:noreply, clear_feedback(socket, entry.key)}
    end
  end

  def handle_event("save", %{"key" => key, "value" => value}, socket)
      when is_binary(key) and is_binary(value) do
    case socket.assigns.entries_by_param[key] do
      nil ->
        {:noreply, socket}

      entry ->
        {socket, parsed} = remember_draft(socket, entry, value)

        if Map.has_key?(socket.assigns.drafts, entry.key),
          do: {:noreply, save_setting(socket, entry.key, parsed)},
          else: {:noreply, load(socket)}
    end
  end

  def handle_event("reset", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil ->
        {:noreply, socket}

      entry ->
        case Settings.delete(entry.key) do
          :ok ->
            {:noreply, saved(socket, entry.key, "Valor padrão restaurado.")}

          {:error, _reason} ->
            {:noreply,
             put_feedback(
               socket,
               entry.key,
               :error,
               "Não foi possível restaurar o padrão. Tente novamente."
             )}
        end
    end
  end

  def handle_event("discard_draft", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil -> {:noreply, socket}
      entry -> {:noreply, socket |> clear_draft(entry.key) |> clear_feedback(entry.key)}
    end
  end

  def handle_event("dismiss_toast", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil -> {:noreply, socket}
      entry -> {:noreply, clear_feedback(socket, entry.key)}
    end
  end

  def handle_event(event, _params, socket)
      when event in ["draft", "save", "reset", "discard_draft", "dismiss_toast"],
      do: {:noreply, socket}

  defp remember_draft(socket, entry, raw) do
    parsed = Registry.parse(entry.key, raw)

    # Compare against the value the DJ saw. An untouched form may be submitted
    # after another window has already changed the effective preference.
    socket =
      if parsed == {:ok, entry.current},
        do: clear_draft(socket, entry.key),
        else: update(socket, :drafts, &Map.put(&1, entry.key, raw))

    {socket, parsed}
  end

  defp save_setting(socket, key, {:ok, parsed}) do
    case Settings.put(key, parsed) do
      {:ok, _} ->
        saved(socket, key, "Valor salvo.")

      {:error, _} ->
        put_feedback(socket, key, :error, "Não foi possível salvar. Tente novamente.")
    end
  end

  defp save_setting(socket, key, :error),
    do: put_feedback(socket, key, :invalid, "Valor inválido. Confira a faixa permitida.")

  defp saved(socket, key, message) do
    socket
    |> clear_draft(key)
    |> put_feedback(key, :ok, message)
    |> load()
  end

  defp clear_draft(socket, key), do: update(socket, :drafts, &Map.delete(&1, key))
  defp clear_feedback(socket, key), do: update(socket, :feedback, &Map.delete(&1, key))

  defp put_feedback(socket, key, kind, message),
    do: update(socket, :feedback, &Map.put(&1, key, {kind, message}))

  defp pending_count(entries, drafts), do: Enum.count(entries, &Map.has_key?(drafts, &1.key))

  defp description_ids(key, draft?, feedback) do
    ids = "ajuste-range-#{key} ajuste-description-#{key}"
    ids = if draft?, do: ids <> " ajuste-pending-#{key}", else: ids

    case feedback do
      {kind, _} when kind != :ok -> ids <> " ajuste-feedback-#{key}"
      _ -> ids
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:ajustes} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto flex max-w-[1100px] desk:min-[120rem]:max-w-[112rem] flex-wrap items-center justify-between gap-3 px-3 py-3 sm:px-6">
          <div>
            <h1 class="text-title font-semibold">Ajustes</h1>
            <p class="text-body-sm text-ink-muted">As alterações entram em vigor ao salvar.</p>
          </div>
          <.link
            :if={is_nil(@return_to)}
            id="ajustes-maintenance"
            navigate={~p"/manutencao"}
            class="booth-feedback booth-press inline-flex items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
          >
            Manutenção da biblioteca <.icon name="hero-arrow-right-mini" class="size-4" />
          </.link>
          <.link
            :if={@return_to && @active_group != @return_to.group}
            id="ajustes-context-return"
            navigate={@return_to.path}
            class="booth-feedback booth-press hidden items-center gap-2 rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink desk:inline-flex"
          >
            <.icon name="hero-arrow-left-mini" class="size-4" /> {@return_to.label}
          </.link>
        </div>
      </header>

      <div class="mx-auto w-full max-w-[1100px] desk:min-[120rem]:max-w-[112rem] px-3 py-5 sm:px-6 desk:grid desk:min-h-0 desk:flex-1 desk:grid-cols-[12rem_minmax(0,1fr)] desk:min-[120rem]:grid-cols-1 desk:grid-rows-[minmax(0,1fr)] desk:gap-4 desk:py-4">
        <nav
          aria-label="Grupos de ajustes"
          class="hidden desk:flex desk:min-[120rem]:hidden desk:min-h-0 desk:flex-col desk:gap-2 desk:overflow-y-auto desk:p-1"
        >
          <button
            :for={{id, title, entries} <- @groups}
            :if={entries != []}
            id={"ajustes-select-#{id}"}
            type="button"
            phx-click="show_group"
            phx-value-group={id}
            aria-pressed={to_string(@active_group == id)}
            aria-controls={"ajustes-group-#{id}"}
            class={[
              "booth-feedback booth-press rounded-md border px-3 py-2 text-left",
              if(@active_group == id,
                do: "border-primary/35 bg-primary/10 text-ink",
                else: "border-white/10 text-ink-secondary hover:text-ink"
              )
            ]}
          >
            <span class="block text-body font-semibold">{title}</span>
            <span class="mt-1 block text-body-sm text-ink-muted">
              <span class="font-mono tabular-nums">{length(entries)}</span>
              ajustes ·
              Personalizados:
              <span class="font-mono tabular-nums">{Enum.count(entries, & &1.override?)}</span>
            </span>
            <% pending = pending_count(entries, @drafts) %>
            <span
              :if={pending > 0}
              id={"ajustes-drafts-#{id}"}
              class="mt-0.5 block text-body-sm font-semibold text-amber"
            >
              <span class="font-mono tabular-nums">{pending}</span> {if pending == 1,
                do: "não salvo",
                else: "não salvos"}
            </span>
          </button>
        </nav>

        <div
          id="ajustes-workspace"
          role="region"
          aria-label="Preferências"
          tabindex="0"
          class="min-w-0 desk:min-h-0 desk:overflow-y-auto desk:overscroll-y-contain desk:p-1"
        >
          <div class="space-y-5 desk:space-y-0 desk:min-[120rem]:grid desk:min-[120rem]:grid-cols-3 desk:min-[120rem]:items-start desk:min-[120rem]:gap-5">
            <section
              :for={{id, title, entries} <- @groups}
              :if={entries != []}
              id={"ajustes-group-#{id}"}
              aria-labelledby={"ajustes-group-#{id}-title"}
              class={[@active_group != id && "desk:hidden desk:min-[120rem]:block"]}
            >
              <h2 id={"ajustes-group-#{id}-title"} class="mb-2 text-heading font-semibold">
                {title}
              </h2>
              <div
                data-settings-body
                class={[
                  "divide-y divide-white/8 rounded-xl border border-white/8 bg-surface px-3 sm:px-4",
                  @motion_group == id && "booth-context"
                ]}
              >
                <section
                  :for={e <- entries}
                  id={"ajuste-card-#{e.key}"}
                  class="grid gap-3 py-3 xl:grid-cols-[minmax(0,1fr)_23rem] xl:items-start xl:gap-4 desk:min-[120rem]:grid-cols-1 desk:min-[120rem]:gap-2"
                >
                  <% draft? = Map.has_key?(@drafts, e.key) %>
                  <% feedback = Map.get(@feedback, e.key) %>
                  <div class="min-w-0">
                    <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
                      <label for={"ajuste-value-#{e.key}"} class="text-body-lg font-semibold">{e.label}</label>
                      <span :if={e.override?} class="text-caption font-semibold text-amber">personalizado</span>
                      <span
                        id={"ajuste-pending-#{e.key}"}
                        role="status"
                        class={
                          if draft?, do: "text-caption font-semibold text-amber", else: "sr-only"
                        }
                      >
                        {if draft?, do: "Não salvo"}
                      </span>
                    </div>
                    <p
                      id={"ajuste-description-#{e.key}"}
                      class="mt-1 max-w-prose text-body text-ink-muted"
                    >
                      {e.description}
                    </p>
                  </div>

                  <div class="min-w-0 space-y-1.5">
                    <form
                      id={"ajuste-#{e.key}"}
                      phx-change="draft"
                      phx-submit="save"
                      phx-auto-recover="draft"
                      class="flex flex-wrap items-center gap-x-2 gap-y-1.5"
                    >
                      <input type="hidden" name="key" value={e.key} />
                      <div class="flex min-w-0 max-w-full items-center gap-2">
                        <div class="flex w-40 min-w-0 items-center gap-1.5">
                          <input
                            id={"ajuste-value-#{e.key}"}
                            type="number"
                            name="value"
                            value={Map.get(@drafts, e.key, e.current)}
                            aria-describedby={description_ids(e.key, draft?, feedback)}
                            aria-invalid={to_string(match?({:invalid, _}, feedback))}
                            phx-mounted={if @return_to && @return_to.key == e.key, do: JS.focus()}
                            required
                            step={if e.type == :integer, do: "1", else: "any"}
                            min={e.min}
                            max={e.max}
                            class="w-28 min-w-0 scroll-mt-20 rounded-md border border-white/10 bg-input px-3 py-2 font-mono text-body tabular-nums focus:border-primary/50 desk:scroll-mt-1"
                          />
                          <span :if={e.unit} class="text-body-sm text-ink-muted">{e.unit}</span>
                        </div>
                        <button
                          type="submit"
                          phx-disable-with="Salvando…"
                          aria-label={"Salvar #{e.label}"}
                          aria-disabled={to_string(!draft?)}
                          tabindex={if !draft?, do: "-1"}
                          class={[
                            "shrink-0 rounded-md border px-3 py-2 text-body-sm font-semibold disabled:opacity-40",
                            if(draft?,
                              do:
                                "booth-feedback booth-press border-primary/30 bg-primary/10 text-primary hover:bg-primary/15",
                              else: "cursor-default border-white/8 text-ink-muted"
                            )
                          ]}
                        >
                          Salvar
                        </button>
                      </div>
                      <button
                        :if={e.override?}
                        type="button"
                        phx-click="reset"
                        phx-value-key={e.key}
                        phx-disable-with="Restaurando…"
                        aria-label={"Restaurar padrão de #{e.label}"}
                        class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-2.5 py-2 text-body-sm text-ink-secondary hover:text-ink disabled:opacity-40"
                      >
                        Restaurar padrão
                      </button>
                    </form>

                    <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
                      <p id={"ajuste-range-#{e.key}"} class="min-w-0 grow text-body-sm text-ink-muted">
                        Valor padrão <span class="font-mono tabular-nums">{e.default}</span>{if e.unit,
                          do: " #{e.unit}"}
                        <span aria-hidden="true"> · </span>
                        Faixa <span class="font-mono tabular-nums">{e.min}</span>
                        {if e.max, do: " a ", else: " ou mais"}<span
                          :if={e.max}
                          class="font-mono tabular-nums"
                        >{e.max}</span>
                      </p>
                      <button
                        :if={draft?}
                        id={"ajuste-discard-#{e.key}"}
                        type="button"
                        phx-click={JS.focus() |> JS.push("discard_draft", value: %{key: e.key})}
                        phx-remove={
                          JS.focus(
                            to:
                              "#ajuste-card-#{e.key}:has(#ajuste-discard-#{e.key}:focus) #ajuste-value-#{e.key}"
                          )
                        }
                        aria-label={"Descartar edição de #{e.label}"}
                        class="booth-feedback shrink-0 rounded-sm px-2 py-1 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink min-h-9 desk:min-h-6"
                      >
                        Descartar
                      </button>
                    </div>
                    <div
                      :if={feedback}
                      class="booth-disclosure flex items-center gap-2"
                    >
                      <p
                        id={"ajuste-feedback-#{e.key}"}
                        role={if elem(feedback, 0) == :ok, do: "status", else: "alert"}
                        class={[
                          "min-w-0 break-words text-body-sm",
                          if(elem(feedback, 0) == :ok, do: "text-green", else: "text-coral")
                        ]}
                      >
                        {elem(feedback, 1)}
                      </p>
                      <button
                        type="button"
                        phx-click="dismiss_toast"
                        phx-value-key={e.key}
                        aria-label={"Fechar aviso de #{e.label}"}
                        class="flex size-8 shrink-0 items-center justify-center rounded-md text-ink-muted hover:bg-white/5 hover:text-ink"
                      ><.icon name="hero-x-mark-mini" class="size-4" /></button>
                    </div>
                    <.link
                      :if={@return_to && @return_to.key == e.key}
                      id={"ajuste-return-#{e.key}"}
                      navigate={@return_to.path}
                      class="inline-flex items-center gap-1 text-body-sm text-primary hover:underline"
                    >
                      <.icon name="hero-arrow-left-mini" class="size-4" /> {@return_to.label}
                    </.link>
                  </div>
                </section>
              </div>
            </section>
          </div>

          <p class="text-ink-faint mt-6 text-caption desk:mt-4">
            Pasta da biblioteca <span class="ml-1 break-all font-mono">{Library.library_root()}</span>
          </p>
        </div>
      </div>
    </.app_shell>
    """
  end
end
