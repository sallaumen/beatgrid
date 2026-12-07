defmodule BeatgridWeb.AjustesLive do
  @moduledoc """
  Ajustes — the runtime tunables (`Beatgrid.Settings`) behind a screen. Renders
  every knob `Settings.Registry` declares on one screen: its value in the DJ's
  notation, what that value catches in the library (recomputed for a typed
  draft before it is saved) and the default as a one-click restore. A save
  whose effect leaves the screen asks for confirmation in the row first.
  Values are validated server-side against the registry's display + range —
  the client key is looked up, never atomized.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias Beatgrid.Loudness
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
       # A valid draft's reading of the library, shown before it is saved.
       previews: %{},
       # Saves waiting for the DJ's yes: %{key => %{value: number | :default, text: sentence}}.
       confirming: %{}
     )
     |> load()}
  end

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, assign(socket, return_to: maintenance_origin(params["origem"]))}

  defp maintenance_origin("volume"),
    do: %{
      key: :target_lufs,
      path: ~p"/manutencao" <> "#maintenance-gain",
      label: "Voltar à aplicação de ganho"
    }

  defp maintenance_origin("backup"),
    do: %{
      key: :backup_keep,
      path: ~p"/manutencao" <> "#maintenance-backup",
      label: "Voltar ao backup da curadoria"
    }

  defp maintenance_origin(_), do: nil

  defp load(socket) do
    entries =
      for entry <- Registry.all() do
        current = entry.effective.()

        Map.merge(entry, %{
          current: current,
          shown: Registry.display(entry, current),
          default_shown: Registry.display(entry, entry.default),
          impact: Registry.impact(entry.key, current)
        })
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
      reach: Loudness.target_reach(),
      entries_by_param: Map.new(entries, &{Atom.to_string(&1.key), &1})
    )
  end

  # `phx-change` (including LiveView form recovery) records the user's text,
  # never an effective preference. Only the explicit Save/Restore commands
  # below mutate Settings.
  @impl true
  def handle_event("draft", %{"key" => key, "value" => value}, socket)
      when is_binary(key) and is_binary(value) do
    case socket.assigns.entries_by_param[key] do
      nil ->
        {:noreply, socket}

      entry ->
        {socket, _parsed} = remember_draft(socket, entry, value)
        {:noreply, socket |> clear(:feedback, entry.key) |> clear(:confirming, entry.key)}
    end
  end

  def handle_event("save", %{"key" => key, "value" => value}, socket)
      when is_binary(key) and is_binary(value) do
    case socket.assigns.entries_by_param[key] do
      nil ->
        {:noreply, socket}

      entry ->
        {socket, parsed} = remember_draft(socket, entry, value)

        cond do
          not Map.has_key?(socket.assigns.drafts, entry.key) -> {:noreply, load(socket)}
          match?({:ok, _}, parsed) -> {:noreply, request(socket, entry, elem(parsed, 1))}
          true -> {:noreply, invalid(socket, entry)}
        end
    end
  end

  def handle_event("reset", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil -> {:noreply, socket}
      entry -> {:noreply, request(socket, entry, :default)}
    end
  end

  def handle_event("confirm", %{"key" => key}, socket) when is_binary(key) do
    with %{} = entry <- socket.assigns.entries_by_param[key],
         %{value: value} <- socket.assigns.confirming[entry.key] do
      {:noreply, socket |> clear(:confirming, entry.key) |> commit(entry.key, value)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("cancel_confirm", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil -> {:noreply, socket}
      entry -> {:noreply, clear(socket, :confirming, entry.key)}
    end
  end

  def handle_event("discard_draft", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil ->
        {:noreply, socket}

      entry ->
        {:noreply,
         socket
         |> clear_draft(entry.key)
         |> clear(:feedback, entry.key)
         |> clear(:confirming, entry.key)}
    end
  end

  def handle_event("dismiss_toast", %{"key" => key}, socket) when is_binary(key) do
    case socket.assigns.entries_by_param[key] do
      nil -> {:noreply, socket}
      entry -> {:noreply, clear(socket, :feedback, entry.key)}
    end
  end

  def handle_event(event, _params, socket)
      when event in ~w(draft save reset confirm cancel_confirm discard_draft dismiss_toast),
      do: {:noreply, socket}

  defp remember_draft(socket, entry, raw) do
    parsed = Registry.parse(entry.key, raw)

    # Compare against the value the DJ saw. An untouched form may be submitted
    # after another window has already changed the effective preference.
    socket =
      if parsed == {:ok, entry.current} do
        clear_draft(socket, entry.key)
      else
        socket
        |> update(:drafts, &Map.put(&1, entry.key, raw))
        |> update(:previews, &put_preview(&1, entry.key, parsed))
      end

    {socket, parsed}
  end

  defp put_preview(previews, :target_lufs, {:ok, target}),
    do:
      Map.put(previews, :target_lufs, Loudness.target_reach(target, Loudness.gain_tolerance_db()))

  defp put_preview(previews, key, {:ok, value}) do
    case Registry.impact(key, value) do
      nil -> Map.delete(previews, key)
      impact -> Map.put(previews, key, impact)
    end
  end

  defp put_preview(previews, key, :error), do: Map.delete(previews, key)

  # A save whose effect leaves the screen (sets, files, the next gain run)
  # waits for an explicit yes in the row; everything else writes at once.
  defp request(socket, entry, value) do
    new = if value == :default, do: entry.default, else: value

    case Registry.consequence(entry.key, entry.current, new) do
      nil ->
        commit(socket, entry.key, value)

      text ->
        socket
        |> clear(:feedback, entry.key)
        |> update(:confirming, &Map.put(&1, entry.key, %{value: value, text: text}))
    end
  end

  defp commit(socket, key, :default) do
    case Settings.delete(key) do
      :ok ->
        saved(socket, key, "Valor padrão restaurado.")

      {:error, _reason} ->
        put_feedback(socket, key, :error, "Não foi possível restaurar o padrão. Tente novamente.")
    end
  end

  defp commit(socket, key, value) do
    case Settings.put(key, value) do
      {:ok, _} ->
        saved(socket, key, "Valor salvo.")

      {:error, _} ->
        put_feedback(socket, key, :error, "Não foi possível salvar. Tente novamente.")
    end
  end

  defp invalid(socket, entry) do
    socket
    |> clear(:confirming, entry.key)
    |> put_feedback(entry.key, :invalid, "Valor inválido. Use #{Registry.range(entry)}.")
  end

  defp saved(socket, key, message) do
    socket
    |> clear_draft(key)
    |> put_feedback(key, :ok, message)
    |> load()
  end

  defp clear_draft(socket, key), do: socket |> clear(:drafts, key) |> clear(:previews, key)
  defp clear(socket, assign, key), do: update(socket, assign, &Map.delete(&1, key))

  defp put_feedback(socket, key, kind, message),
    do: update(socket, :feedback, &Map.put(&1, key, {kind, message}))

  # The effect line: the draft's reading when one is typed, compared with the
  # value in effect; otherwise the reading of the value in effect.
  defp effect(%{impact: nil}, _previews), do: nil

  defp effect(%{key: key, impact: {current, text}}, previews) do
    case previews[key] do
      {n, draft_text} when is_integer(n) and is_integer(current) and n != current ->
        %{text: draft_text, delta: signed(n - current), was: current}

      {_n, draft_text} ->
        %{text: draft_text, delta: nil, was: nil}

      nil ->
        %{text: text, delta: nil, was: nil}
    end
  end

  defp signed(n) when n > 0, do: "+#{n}"
  defp signed(n), do: "−#{abs(n)}"

  defp described_by(key, parts) do
    ["ajuste-description-#{key}" | for({true, id} <- parts, do: "ajuste-#{id}-#{key}")]
    |> Enum.join(" ")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:ajustes} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto flex max-w-[1100px] flex-wrap items-center justify-between gap-3 px-3 py-3 sm:px-6">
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
        </div>
      </header>

      <%!-- relative: sr-only text is absolute and must scroll with this pane, or it stretches the page. --%>
      <div
        id="ajustes-workspace"
        role="region"
        aria-label="Preferências"
        tabindex="0"
        class="relative min-w-0 desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-y-contain"
      >
        <div class="mx-auto w-full max-w-[1100px] space-y-4 px-3 py-4 sm:px-6">
          <section
            :for={{id, title, entries} <- @groups}
            :if={entries != []}
            id={"ajustes-group-#{id}"}
            aria-labelledby={"ajustes-group-#{id}-title"}
          >
            <h2 id={"ajustes-group-#{id}-title"} class="mb-1.5 text-heading font-semibold">
              {title}
            </h2>
            <div class="divide-y divide-white/8 rounded-xl border border-white/8 bg-surface px-3 sm:px-4">
              <section
                :for={e <- entries}
                id={"ajuste-card-#{e.key}"}
                class="grid gap-x-4 gap-y-2 py-2.5 lg:grid-cols-[minmax(0,1fr)_23rem] lg:items-start"
              >
                <% draft? = Map.has_key?(@drafts, e.key) %>
                <% feedback = Map.get(@feedback, e.key) %>
                <% confirm = Map.get(@confirming, e.key) %>
                <% effect = effect(e, @previews) %>
                <div class="min-w-0">
                  <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
                    <label for={"ajuste-value-#{e.key}"} class="text-body-lg font-semibold">{e.label}</label>
                    <span
                      id={"ajuste-pending-#{e.key}"}
                      role="status"
                      class={if draft?, do: "text-caption font-semibold text-amber", else: "sr-only"}
                    >
                      {if draft?, do: "Não salvo"}
                    </span>
                  </div>
                  <p
                    id={"ajuste-description-#{e.key}"}
                    class="mt-0.5 max-w-prose text-body text-ink-muted"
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
                    <input
                      id={"ajuste-value-#{e.key}"}
                      type="text"
                      inputmode={
                        cond do
                          # Phone numeric pads have no minus key.
                          e.min < 0 -> nil
                          e.type == :integer -> "numeric"
                          true -> "decimal"
                        end
                      }
                      autocomplete="off"
                      name="value"
                      value={Map.get(@drafts, e.key, e.shown)}
                      aria-describedby={
                        described_by(e.key, [
                          {draft?, "pending"},
                          {effect != nil, "effect"},
                          {e.key == :target_lufs, "reach"},
                          {confirm != nil, "confirm"},
                          {match?({kind, _} when kind != :ok, feedback), "feedback"}
                        ])
                      }
                      aria-invalid={to_string(match?({:invalid, _}, feedback))}
                      phx-debounce="300"
                      phx-mounted={if @return_to && @return_to.key == e.key, do: JS.focus()}
                      required
                      class="w-28 min-w-0 scroll-mt-20 rounded-md border border-white/10 bg-input px-3 py-1.5 font-mono text-body tabular-nums focus:border-primary/50 desk:scroll-mt-4"
                    />
                    <span :if={e.unit} class="text-body-sm text-ink-muted">{e.unit}</span>
                    <button
                      :if={draft? and is_nil(confirm)}
                      id={"ajuste-save-#{e.key}"}
                      type="submit"
                      phx-disable-with="Salvando…"
                      phx-remove={
                        JS.focus(
                          to:
                            "#ajuste-card-#{e.key}:has(#ajuste-save-#{e.key}:focus) #ajuste-value-#{e.key}"
                        )
                      }
                      aria-label={"Salvar #{e.label}"}
                      class="booth-feedback booth-press shrink-0 rounded-md border border-primary/30 bg-primary/10 px-3 py-1.5 text-body-sm font-semibold text-primary hover:bg-primary/15 disabled:opacity-40"
                    >
                      Salvar
                    </button>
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
                    <button
                      :if={!draft? and is_nil(confirm) and e.current != e.default}
                      id={"ajuste-default-#{e.key}"}
                      type="button"
                      phx-click="reset"
                      phx-value-key={e.key}
                      phx-disable-with="Restaurando…"
                      aria-label={"Restaurar o padrão de #{e.label}: #{e.default_shown}#{if e.unit, do: " #{e.unit}"}"}
                      class="booth-feedback shrink-0 rounded-sm px-1 py-1 font-mono text-body-sm tabular-nums text-ink-faint underline decoration-dotted underline-offset-4 hover:text-ink min-h-9 desk:min-h-6"
                    >
                      padrão {e.default_shown}
                    </button>
                  </form>

                  <p
                    :if={effect}
                    id={"ajuste-effect-#{e.key}"}
                    aria-live="polite"
                    class="font-mono text-body-sm tabular-nums text-ink-secondary"
                  >
                    {effect.text}
                    <span :if={effect.delta} class="text-ink">{effect.delta}</span>
                    <span :if={effect.was} class="text-ink-faint">· em vigor {effect.was}</span>
                  </p>

                  <.reach
                    :if={e.key == :target_lufs}
                    reach={Map.get(@previews, :target_lufs, @reach)}
                    saved?={!draft? and not Map.has_key?(@drafts, :gain_tolerance_db)}
                  />

                  <div :if={feedback} class="booth-disclosure flex items-center gap-2">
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

                <div
                  :if={confirm}
                  id={"ajuste-confirm-#{e.key}"}
                  role="group"
                  aria-label={"Confirmar #{e.label}"}
                  phx-remove={
                    JS.focus(
                      to:
                        "#ajuste-card-#{e.key}:has(#ajuste-confirm-#{e.key} :focus) #ajuste-value-#{e.key}"
                    )
                  }
                  class="booth-disclosure flex flex-wrap items-center gap-x-3 gap-y-2 rounded-md border border-coral/35 bg-coral/5 px-3 py-2 lg:col-span-2"
                >
                  <p role="alert" class="min-w-0 flex-1 basis-64 text-body text-ink-secondary">
                    {confirm.text}
                  </p>
                  <button
                    type="button"
                    phx-click="confirm"
                    phx-value-key={e.key}
                    phx-disable-with="Salvando…"
                    class="booth-feedback booth-press shrink-0 rounded-md border border-coral/35 bg-coral/10 px-3 py-1.5 text-body-sm font-semibold text-coral hover:bg-coral/20 disabled:opacity-40"
                  >
                    Confirmar
                  </button>
                  <button
                    type="button"
                    phx-click="cancel_confirm"
                    phx-value-key={e.key}
                    class="booth-feedback booth-press shrink-0 rounded-md border border-white/10 px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink"
                  >
                    Cancelar
                  </button>
                </div>
              </section>
            </div>
          </section>

          <p class="text-caption text-ink-faint">
            Pasta da biblioteca <span class="ml-1 break-all font-mono">{Library.library_root()}</span>
          </p>
        </div>
      </div>
    </.app_shell>
    """
  end

  attr :reach, :map, required: true
  # False while a draft target or tolerance is typed: the Library link filters
  # by the saved values, so it only appears when the numbers are the saved ones.
  attr :saved?, :boolean, required: true

  defp reach(assigns) do
    ~H"""
    <div id="ajuste-reach-target_lufs" aria-live="polite" class="space-y-1">
      <dl class="grid auto-cols-fr grid-flow-col divide-x divide-white/8 overflow-hidden rounded-md border border-white/8 bg-input">
        <.reach_cell label="no alvo" value={@reach.on_target} />
        <.reach_cell :if={@reach.above > 0} label="acima do alvo" value={@reach.above} />
        <.reach_cell
          label="abaixo, com folga"
          value={@reach.below_with_headroom}
          class={@reach.below_with_headroom > 0 && "text-amber"}
        />
        <.reach_cell label="no teto de pico" value={@reach.at_ceiling} />
      </dl>
      <p :if={@reach.below_with_headroom > 0} class="text-body-sm text-ink-muted">
        <.link
          :if={@saved?}
          id="ajuste-reach-library"
          navigate={~p"/?gain=below_target"}
          class="text-primary hover:underline"
        >
          Ver na Biblioteca
        </.link>
        <span :if={@saved?} aria-hidden="true">·</span>
        Das abaixo com folga:
        <span class="font-mono tabular-nums">
          {@reach.below_with_headroom - @reach.below_unapplied}
        </span>
        já receberam ganho, <span class="font-mono tabular-nums">{@reach.below_unapplied}</span>
        ainda não.
      </p>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :integer, required: true
  attr :class, :any, default: nil

  defp reach_cell(assigns) do
    ~H"""
    <div class="flex flex-col-reverse px-2.5 py-1.5">
      <dt class="text-caption text-ink-muted">{@label}</dt>
      <dd class={["font-mono text-heading font-semibold leading-tight tabular-nums", @class]}>
        {@value}
      </dd>
    </div>
    """
  end
end
