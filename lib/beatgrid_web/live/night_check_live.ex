defmodule BeatgridWeb.NightCheckLive do
  @moduledoc """
  Vistoria: the check before the party. One click runs `Beatgrid.NightCheck` over
  the chosen set and answers in one sentence whether the night is safe.

  Each check is its own task keyed by the run that asked for it, so a crash costs
  one answer and a late result never lands on another set. The verdict lives only
  in this page: a reload, another set or an edit to the set takes it back.
  """
  use BeatgridWeb, :live_view
  on_mount BeatgridWeb.SetNames

  import BeatgridWeb.UI

  alias Beatgrid.{Backup, BoothQueue, Dashboard, GroupSessions, NightCheck, Playback, Sets}
  alias Beatgrid.GroupSessions.Session
  alias BeatgridWeb.{SetChoices, TrackNavigation}

  @severity [:blocking, :warning, :unknown, :ok]
  # Records shown before the rest folds away.
  @shown 5

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Backup.subscribe()
      GroupSessions.subscribe()
    end

    {:ok,
     socket
     |> assign(
       page_title: "Vistoria",
       sets: Sets.list(),
       queues: queues(),
       set: nil,
       subscribed_sets: MapSet.new()
     )
     |> SetChoices.refresh()
     |> clear()}
  end

  defp queues, do: GroupSessions.latest() |> Map.values() |> Enum.sort_by(& &1.name)

  @impl true
  def handle_params(%{"set" => id}, _uri, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id), %{} = set <- BoothQueue.get(id) do
      {:noreply, choose(socket, set)}
    else
      _ -> {:noreply, lost(socket)}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, choose(socket, Sets.last_changed())}

  defp choose(%{assigns: %{set: %{id: id}}} = socket, %{id: id}), do: socket

  defp choose(socket, set) do
    socket = if set, do: SetChoices.subscribe(socket, [set.id]), else: socket
    socket |> clear() |> assign(set: set)
  end

  defp lost(socket) do
    socket
    |> put_flash(:error, "Set não encontrado. Ele pode ter sido apagado.")
    |> push_patch(to: ~p"/vistoria")
  end

  # Nothing of a finished or abandoned run survives, the DJ's answer included.
  defp clear(socket, notice \\ nil) do
    socket =
      for id <- pending(socket.assigns[:run]), reduce: socket do
        socket -> cancel_async(socket, {:check, socket.assigns.run.ref, id})
      end

    assign(socket,
      run: nil,
      checks: %{},
      checked_at: nil,
      notice: notice,
      announce: notice || "",
      backup_note: nil,
      heard: nil,
      asking?: false,
      sound_note: nil,
      device: nil
    )
  end

  defp pending(nil), do: []
  defp pending(%{pending: ids}), do: ids

  # ── the run ─────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("choose", %{"set" => id}, socket),
    do: {:noreply, push_patch(socket, to: ~p"/vistoria?#{%{set: id}}")}

  def handle_event("run", _params, %{assigns: %{run: nil, set: %{id: id}}} = socket) do
    case BoothQueue.get(id) do
      nil -> {:noreply, lost(socket)}
      set -> {:noreply, start(socket, BoothQueue.entries(set))}
    end
  end

  def handle_event("run", _params, socket), do: {:noreply, socket}

  def handle_event("backup", _params, socket) do
    {:ok, %{backup_note: note}} = Dashboard.run(:db_backup)
    {:noreply, assign(socket, backup_note: note)}
  end

  # ── the sound ───────────────────────────────────────────────────────────────

  def handle_event("sound_probe", _params, socket),
    do: {:reply, %{playing: Playback.quiet_mode_active?()}, socket}

  # A tone that ends after the DJ moved to another set answers nothing here.
  def handle_event("sound_" <> _, _params, %{assigns: %{checks: checks}} = socket)
      when checks == %{},
      do: {:noreply, socket}

  def handle_event("sound_played", params, socket) do
    device = if is_binary(params["device"]), do: String.slice(params["device"], 0, 80)

    {:noreply,
     socket
     |> answer(nil)
     |> assign(asking?: true, device: device, announce: "Ouviu dos dois lados?")}
  end

  def handle_event("sound_refused", %{"reason" => reason}, socket),
    do: {:noreply, socket |> answer(nil) |> assign(sound_note: refusal(reason))}

  def handle_event("sound_devices_changed", _params, socket) do
    note = "Um aparelho de som foi ligado ou desligado. Teste de novo."
    {:noreply, socket |> answer(nil) |> assign(sound_note: note)}
  end

  def handle_event("sound_answer", %{"heard" => heard}, %{assigns: %{asking?: true}} = socket)
      when heard in ~w(sim nao),
      do: {:noreply, answer(socket, heard == "sim")}

  def handle_event("sound_answer", _params, socket), do: {:noreply, socket}

  defp refusal("playing"),
    do:
      "Tem música tocando no Beatgrid. O teste não toca por cima dela: pare a música e teste de novo."

  defp refusal(_blocked), do: "O navegador não liberou o áudio. Clique em Tocar teste de novo."

  defp answer(socket, heard) do
    socket
    |> assign(heard: heard, asking?: false, sound_note: nil, announce: "")
    |> put_check(NightCheck.sound(heard))
    |> announce_verdict()
  end

  defp start(socket, entries) do
    view = self()
    ref = make_ref()
    ids = NightCheck.ids() -- [:sound]
    progress = &send(view, {:files_progress, ref, &1, &2})

    socket =
      socket
      |> clear()
      |> assign(
        run: %{ref: ref, pending: ids, done: 0, total: nil},
        announce: "Vistoria começou."
      )
      |> put_check(NightCheck.sound(nil))

    for id <- ids, reduce: socket do
      socket ->
        start_async(socket, {:check, ref, id}, fn -> NightCheck.run(id, entries, progress) end)
    end
  end

  @impl true
  def handle_async({:check, ref, id}, result, %{assigns: %{run: %{ref: ref} = run}} = socket) do
    check =
      case result do
        {:ok, check} -> check
        {:exit, reason} -> NightCheck.crashed(id, reason)
      end

    socket = put_check(socket, check)

    case List.delete(run.pending, id) do
      [] ->
        {:noreply,
         socket |> assign(run: nil, checked_at: DateTime.utc_now()) |> announce_verdict()}

      pending ->
        {:noreply, assign(socket, run: %{run | pending: pending})}
    end
  end

  def handle_async({:check, _abandoned, _id}, _result, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:files_progress, ref, done, total},
        %{assigns: %{run: %{ref: ref} = run}} = socket
      ) do
    socket = assign(socket, run: %{run | done: done, total: total})
    # Said aloud at each quarter: a set of forty would otherwise talk over the DJ.
    quarter? = div(done * 4, total) > div((done - 1) * 4, total) and done < total

    {:noreply,
     if(quarter?, do: assign(socket, announce: "#{done} de #{total} arquivos."), else: socket)}
  end

  def handle_info({:set_changed, id}, %{assigns: %{set: %{id: id}}} = socket),
    do: {:noreply, edited(socket)}

  def handle_info({:group_sessions_changed, group_id}, socket) do
    socket = assign(socket, queues: queues())

    case socket.assigns.set do
      %Session{group_id: ^group_id} -> {:noreply, edited(socket)}
      _other -> {:noreply, socket}
    end
  end

  def handle_info({:backup_tick}, %{assigns: %{checks: %{backup: _}}} = socket) do
    {:noreply,
     socket
     |> assign(backup_note: nil)
     |> put_check(NightCheck.run(:backup, []))
     |> announce_verdict()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # What was checked is not what will be played any more.
  defp edited(%{assigns: %{set: %{id: id}, checks: checks}} = socket) do
    cond do
      is_nil(BoothQueue.get(id)) -> lost(assign(socket, set: nil))
      checks == %{} -> socket
      true -> clear(socket, "O set mudou depois da vistoria. Vistorie de novo.")
    end
  end

  defp put_check(socket, check),
    do: assign(socket, checks: Map.put(socket.assigns.checks, check.id, check))

  defp announce_verdict(%{assigns: %{checked_at: nil}} = socket), do: socket

  defp announce_verdict(%{assigns: %{checks: checks}} = socket),
    do: assign(socket, announce: NightCheck.verdict(Map.values(checks)).message)

  # ── the page ────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        verdict: assigns.checked_at && NightCheck.verdict(Map.values(assigns.checks)),
        rows: rows(assigns)
      )

    ~H"""
    <.app_shell flash={@flash} active={:vistoria} socket={@socket} viewport>
      <header class="border-b border-white/6 bg-rail desk:shrink-0">
        <div class="mx-auto flex max-w-[1100px] flex-wrap items-end justify-between gap-x-6 gap-y-3 px-3 py-3 sm:px-6">
          <div>
            <h1 class="text-title font-semibold">Vistoria</h1>
            <p class="text-body-sm text-ink-muted">Rode antes da festa, já no lugar de tocar</p>
          </div>
          <div :if={@set} class="flex w-full min-w-0 flex-wrap items-end gap-2 sm:w-auto">
            <form id="night-set-form" phx-change="choose" class="min-w-0 flex-1 sm:w-72 sm:flex-none">
              <label for="night-set" class="mb-1 block text-caption font-semibold text-ink-muted">
                Set desta noite
              </label>
              <select
                id="night-set"
                name="set"
                class="min-h-11 w-full truncate rounded-md border border-white/8 bg-input px-2 text-body text-ink"
              >
                <optgroup label="Sets">
                  <option :for={set <- @sets} value={set.id} selected={set.id == @set.id}>
                    {SetChoices.label(set, @set_details)}
                  </option>
                </optgroup>
                <optgroup :if={queue_options(@queues, @set) != []} label="Filas de grupos">
                  <option
                    :for={queue <- queue_options(@queues, @set)}
                    value={queue.id}
                    selected={queue.id == @set.id}
                  >
                    {queue.name}
                  </option>
                </optgroup>
              </select>
            </form>
            <button
              id="night-run"
              type="button"
              phx-click="run"
              aria-disabled={to_string(@run != nil)}
              class="booth-feedback booth-press min-h-11 shrink-0 rounded-md bg-primary-deep px-4 text-body font-semibold text-white aria-disabled:cursor-default aria-disabled:opacity-40"
            >
              {cond do
                @run -> "Vistoriando"
                @checks == %{} -> "Vistoriar"
                true -> "Vistoriar de novo"
              end}
            </button>
          </div>
        </div>
      </header>

      <%!-- relative: sr-only text is absolute and must scroll with this pane, or it stretches the page. --%>
      <div
        id="night-workspace"
        role="region"
        aria-label="Resultado da vistoria"
        tabindex="0"
        class="relative min-w-0 desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-y-contain"
      >
        <div class="mx-auto w-full max-w-[1100px] space-y-5 px-3 py-5 sm:px-6">
          <p id="night-announcer" role="status" class="sr-only">{@announce}</p>

          <div :if={!@set} id="night-no-sets" class="py-10">
            <h2 class="text-heading font-semibold">Ainda não há set para vistoriar</h2>
            <p class="mt-1 max-w-prose text-body text-ink-secondary">
              A vistoria confere as faixas que vão tocar. Monte o set da noite e volte aqui.
            </p>
            <.link
              navigate={~p"/set"}
              class="mt-4 inline-flex min-h-11 items-center rounded-md bg-primary-deep px-4 text-body font-semibold text-white"
            >
              Montar um set
            </.link>
          </div>

          <p :if={@notice} id="night-notice" class="text-body text-amber">{@notice}</p>

          <p
            :if={@set && @checks == %{} && !@notice}
            id="night-idle"
            class="max-w-prose text-body text-ink-secondary"
          >
            Abre cada arquivo do set do começo ao fim, confere o disco, os pedidos da pista e o backup e
            toca um teste de som. A primeira vez leva cerca de um minuto.
          </p>

          <div :if={@run} id="night-progress">
            <p class="text-body-lg text-ink">
              <%= if @run.total do %>
                <span class="font-mono tabular-nums">{@run.done} de {@run.total}</span> arquivos
              <% else %>
                Conferindo
              <% end %>
            </p>
            <div class="mt-2 h-1 rounded-full bg-white/8" aria-hidden="true">
              <div
                class="h-1 rounded-full bg-primary"
                style={"width: #{if @run.total, do: round(@run.done / @run.total * 100), else: 0}%"}
              >
              </div>
            </div>
          </div>

          <section :if={@verdict} id="night-verdict" data-state={@verdict.state}>
            <h2 class="flex items-start gap-2.5 text-heading font-semibold leading-snug">
              <.icon
                name={verdict_icon(@verdict.state)}
                class={["mt-0.5 size-5 shrink-0", verdict_tone(@verdict.state)]}
              />
              <span class="max-w-prose">{@verdict.message}</span>
            </h2>
            <p class="mt-1 pl-[30px] text-body-sm text-ink-muted">
              Conferido às <time
                datetime={DateTime.to_iso8601(@checked_at)}
                class="font-mono tabular-nums text-ink-secondary"
              >{local_time(@checked_at, "%H:%M")}</time>.
              <span id="night-limits">
                A vistoria não testa a internet, a controladora nem o fone.
              </span>
            </p>
          </section>

          <ol
            :if={@checks != %{}}
            id="night-checks"
            aria-label="Conferências"
            class="divide-y divide-white/8 rounded-xl border border-white/8 bg-surface"
          >
            <li
              :for={row <- @rows}
              :key={row.id}
              id={"check-#{row.id}"}
              data-state={row.state}
              class={["px-3 sm:px-4", if(row.state in [:ok, :pending], do: "py-2.5", else: "py-4")]}
            >
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                <.state_chip state={row.state} />
                <h3 class="text-body-lg font-semibold">{row.title}</h3>
                <p
                  :if={row.state == :ok}
                  class="min-w-0 basis-full text-body-sm text-ink-muted sm:flex-1 sm:basis-0"
                >
                  {row.message}{if row.id == :sound && @device, do: " Saída: #{@device}."}
                </p>
              </div>
              <div :if={row.state not in [:ok, :pending]} class="mt-1.5 space-y-3">
                <p class="max-w-prose text-body text-ink-secondary">{row.message}</p>
                <.records :if={row.tracks != []} check={row} set={@set} />
                <.fix :if={row.action != :sound} check={row} set={@set} running?={@run != nil} />
                <p
                  :if={row.id == :backup && @backup_note}
                  role="status"
                  class="text-body-sm text-ink-muted"
                >
                  {@backup_note}
                </p>
              </div>
              <.sound_test
                :if={row.id == :sound}
                state={row.state}
                asking?={@asking?}
                note={@sound_note}
                device={@device}
              />
            </li>
          </ol>
        </div>
      </div>
    </.app_shell>
    """
  end

  # While it runs the rows keep their places; the verdict sorts them, gravest first.
  defp rows(%{run: nil, checks: checks}) do
    for state <- @severity,
        id <- NightCheck.ids(),
        %{state: ^state} = check <- [checks[id]],
        do: check
  end

  defp rows(%{checks: checks}) do
    for id <- NightCheck.ids(),
        do: checks[id] || %{id: id, state: :pending, title: NightCheck.title(id)}
  end

  # An older queue of a group can still arrive by its address.
  defp queue_options(queues, %Session{id: id, name: name}) do
    if Enum.any?(queues, &(&1.id == id)), do: queues, else: [%{id: id, name: name} | queues]
  end

  defp queue_options(queues, _set), do: queues

  defp verdict_icon(:safe), do: "hero-check-circle"
  defp verdict_icon(:playable), do: "hero-exclamation-triangle"
  defp verdict_icon(:stop), do: "hero-x-circle"

  defp verdict_tone(:safe), do: "text-green"
  defp verdict_tone(:playable), do: "text-amber"
  defp verdict_tone(:stop), do: "text-coral"

  attr :state, :atom, required: true

  defp state_chip(assigns) do
    {label, color} =
      case assigns.state do
        :blocking -> {"Impede", "var(--color-coral)"}
        :warning -> {"Olhar", "var(--color-amber)"}
        :unknown -> {"Sem conferir", "var(--color-ink-secondary)"}
        :ok -> {"Certo", "var(--color-green)"}
        :pending -> {"Conferindo", "var(--color-ink-muted)"}
      end

    assigns = assign(assigns, label: label, color: color)

    ~H"""
    <span
      class="bg-token-chip inline-flex w-[88px] shrink-0 items-center justify-center rounded-xs px-1.5 py-0.5 text-caption font-bold uppercase tracking-wide"
      style={"--c:#{@color}"}
    >
      {@label}
    </span>
    """
  end

  attr :check, :map, required: true
  attr :set, :map, required: true

  defp records(assigns) do
    {shown, folded} = Enum.split(assigns.check.tracks, @shown)
    assigns = assign(assigns, shown: shown, folded: folded)

    ~H"""
    <div>
      <ul class="max-w-[44rem]">
        <.record :for={concern <- @shown} concern={concern} check={@check.id} set={@set} />
      </ul>
      <details :if={@folded != []} phx-mounted={JS.ignore_attributes("open")}>
        <summary class="inline-flex min-h-11 cursor-pointer items-center rounded-sm text-body-sm font-semibold text-primary-soft">
          Ver mais {track_count(length(@folded))}
        </summary>
        <ul class="max-w-[44rem]">
          <.record :for={concern <- @folded} concern={concern} check={@check.id} set={@set} />
        </ul>
      </details>
    </div>
    """
  end

  attr :concern, :map, required: true
  attr :check, :atom, required: true
  attr :set, :map, required: true

  defp record(assigns) do
    ~H"""
    <li class="flex min-w-0 items-center gap-2 border-t border-white/6 first:border-t-0">
      <span class="w-6 shrink-0 text-right font-mono text-body-sm tabular-nums text-ink-muted">
        {@concern.position}
      </span>
      <.link
        navigate={record_path(@concern, @set)}
        class="flex min-h-11 min-w-0 flex-1 items-center text-body text-ink underline-offset-2 hover:underline sm:min-h-9"
      >
        <span class="truncate" title={@concern.title}>{@concern.title}</span>
      </.link>
      <span :if={:unchecked in @concern.problems} class="shrink-0 text-body-sm text-ink-muted">
        não conferida
      </span>
      <.health_chips problems={@concern.problems} />
    </li>
    """
  end

  # The place that settles the gravest problem of the record.
  defp record_path(%{id: id, title: title, problems: [problem | _]}, set) do
    case problem do
      problem when problem in [:missing_file, :corrupt] ->
        TrackNavigation.rescue_path("", "all", title) <> "#arquivos-danificados"

      :not_in_library ->
        TrackNavigation.rescue_path(title, "all") <> "#quarentena"

      _on_its_page ->
        track_path(id, set) <> "#" <> section(problem)
    end
  end

  defp track_path(id, %Session{}), do: ~p"/track/#{id}"
  defp track_path(id, set), do: ~p"/track/#{id}?#{%{set_id: set.id}}"

  defp section(problem) when problem in [:no_exit, :no_lyrics], do: "track-markers"
  defp section(:no_bpm), do: "track-edit"
  defp section(:gain_pending), do: "track-loudness"
  defp section(:truncated), do: "track-versions"
  defp section(:defective), do: "track-curation"
  defp section(:unchecked), do: "track-file"

  attr :check, :map, required: true
  attr :set, :map, required: true
  attr :running?, :boolean, required: true

  defp fix(%{check: %{action: action}} = assigns) when action in [:rerun, :backup] do
    ~H"""
    <button
      type="button"
      phx-click={if @check.action == :backup, do: "backup", else: "run"}
      aria-disabled={to_string(@check.action == :rerun and @running?)}
      class={[quiet_button(), "aria-disabled:opacity-40"]}
    >
      {if @check.action == :backup, do: "Fazer backup agora", else: "Vistoriar de novo"}
    </button>
    """
  end

  defp fix(assigns) do
    {label, path} = destination(assigns.check.action, assigns.set)
    assigns = assign(assigns, label: label, path: path)

    ~H"""
    <.link navigate={@path} class={quiet_button()}>
      {@label} <.icon name="hero-arrow-right-mini" class="size-4" />
    </.link>
    """
  end

  defp destination(:rescue, _set),
    do: {"Abrir Recuperação de arquivos", ~p"/resgate" <> "#arquivos-danificados"}

  defp destination(:loudness, _set),
    do: {"Medir o volume em Manutenção", ~p"/manutencao" <> "#maintenance-loudness"}

  defp destination(:jobs, _set), do: {"Ver fila de tarefas", ~p"/jobs"}

  defp destination(:set, %Session{id: id}),
    do: {"Abrir na cabine", ~p"/discotecagem?#{%{set: id}}"}

  defp destination(:set, set), do: {"Abrir o set", ~p"/set/#{set.id}"}

  defp quiet_button,
    do:
      "booth-feedback booth-press inline-flex min-h-11 items-center gap-1.5 rounded-md border border-white/10 bg-input px-3 text-body font-semibold text-ink-secondary hover:text-ink sm:min-h-9"

  attr :state, :atom, required: true
  attr :asking?, :boolean, required: true
  attr :note, :string, required: true
  attr :device, :string, required: true

  # Always mounted while the check is listed: the hook watches for a device change
  # even after the DJ said yes.
  defp sound_test(assigns) do
    ~H"""
    <div
      id="sound-test"
      phx-hook=".SoundTest"
      class="mt-2 flex flex-wrap items-center gap-x-3 gap-y-2"
    >
      <button type="button" data-sound-play class={quiet_button()}>
        {if @state == :unknown and not @asking?, do: "Tocar teste", else: "Tocar de novo"}
      </button>
      <fieldset :if={@asking?} class="flex flex-wrap items-center gap-2">
        <legend class="float-left mr-1 text-body font-semibold text-ink">
          Ouviu dos dois lados?
        </legend>
        <button
          :for={{value, label} <- [{"sim", "Sim"}, {"nao", "Não"}]}
          id={"sound-#{value}"}
          type="button"
          phx-click="sound_answer"
          phx-value-heard={value}
          class={quiet_button()}
        >
          {label}
        </button>
      </fieldset>
      <p :if={@asking?} class="basis-full text-body-sm text-ink-muted">
        {if @device,
          do: "Saída: #{@device}.",
          else: "O navegador não disse o nome da saída."}
      </p>
      <p :if={@note} role="status" class="basis-full text-body-sm text-amber">{@note}</p>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SoundTest">
        import SoundTest from "@/js/sound_test.js"
        export default SoundTest
      </script>
    </div>
    """
  end
end
