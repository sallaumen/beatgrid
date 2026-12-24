defmodule BeatgridWeb.SetPassages do
  @moduledoc "Passage navigation and inline transition controls for the set planner."
  use BeatgridWeb, :html
  alias BeatgridWeb.RecordOpening

  import BeatgridWeb.UI, only: [format_ms: 1, health_color: 1, transition_label: 1]

  alias Beatgrid.Library.Health
  alias Beatgrid.Sets
  alias BeatgridWeb.UI.Format

  attr :entries, :list, required: true
  attr :trio_starts, :map, required: true
  attr :passages_by_track, :map, required: true
  attr :readiness, :map, default: %{}
  attr :filter, :any, default: nil

  def map(assigns) do
    [opening | incoming] = assigns.entries
    names = Enum.frequencies_by(assigns.entries, &track_identity(&1.track))

    {order, _state} =
      Enum.map_reduce(assigns.entries, {0, nil, nil}, fn entry, {elapsed, previous, trio} ->
        trio = Map.get(assigns.trio_starts, entry.position, trio)
        duration = entry.track.duration_ms

        next =
          if is_integer(elapsed) && is_integer(duration) && duration > 0, do: elapsed + duration

        {%{
           entry: entry,
           previous: previous,
           trio: trio.number,
           elapsed: elapsed,
           breather?: Sets.breather?(entry),
           duplicate?: names[track_identity(entry.track)] > 1
         }, {next, entry, trio}}
      end)

    landmarks =
      [
        {"Abertura", opening},
        {"Meio", Enum.at(assigns.entries, div(length(order), 2))},
        {"Encerramento", List.last(assigns.entries)}
      ]
      |> Enum.reject(fn {label, _} -> label == "Meio" and length(order) < 3 end)

    bars = Enum.zip(order, Sets.arc_series(assigns.entries))

    assigns =
      assign(assigns,
        bars: bars,
        trio_groups: Enum.chunk_by(order, & &1.trio),
        order: order,
        landmarks: landmarks,
        total: length(incoming),
        automatic: Enum.count(incoming, &transition_on?/1),
        risky: Enum.count(incoming, &risky?(assigns.passages_by_track[&1.track.id]))
      )

    ~H"""
    <form
      id="set-passage-map"
      aria-labelledby="set-passage-map-title"
      phx-hook=".LocatePassage"
      class="relative grid min-w-0 shrink-0 items-center gap-x-4 gap-y-2 border-y border-white/8 bg-rail px-3 py-2 @min-[28rem]:grid-cols-[minmax(7rem,0.65fr)_minmax(12rem,1.35fr)] @min-[56rem]:grid-cols-[minmax(14rem,1fr)_minmax(18rem,26rem)] desk:px-4"
    >
      <div class="grid min-w-0 gap-1.5">
        <div class="flex flex-wrap items-baseline gap-x-2">
          <span
            id="set-passage-map-title"
            class="set-route-heading text-body-sm font-semibold text-ink-secondary"
          >
            <span class="set-route-compact-label">Passagens</span><span class="set-route-wide">Roteiro do set</span>
          </span>
          <span class="text-caption text-ink-muted">
            <span class="font-mono tabular-nums">{@automatic}</span>
            de <span class="font-mono tabular-nums">{@total}</span>
            {if @total == 1, do: "automática", else: "automáticas"}
          </span>
          <button
            :if={@risky > 0}
            type="button"
            id="set-risky-passages"
            phx-click="filter_list"
            phx-value-by="passages"
            aria-pressed={to_string(@filter == :passages)}
            title="Mostrar só as faixas das passagens que pedem escuta: salto de volume ou de andamento, vozes que se cruzam ou saída sem marcador"
            class="booth-feedback rounded-sm px-1 text-caption font-semibold text-amber hover:bg-white/5 aria-pressed:bg-amber/15"
          >
            <span class="font-mono tabular-nums">{@risky}</span> de atenção
          </button>
        </div>
        <%!-- The set at a glance: height is the track's energy, the cap is how it is entered.
             The picker and the running order below are the keyboard's way to the same tracks. --%>
        <div
          id="set-passage-strip"
          aria-hidden="true"
          class={["set-arc flex items-end", @total <= 64 && "gap-px"]}
        >
          <span
            :for={{%{entry: entry, breather?: breather?}, %{energy: energy}} <- @bars}
            id={"set-index-tick-#{entry.track.id}"}
            data-track={entry.track.id}
            title={"#{entry.position} · #{title(entry.track)} · energia #{round(energy * 100)}%"}
            class="set-arc-bar min-w-0 flex-1 cursor-pointer"
            style={"--energy:#{Float.round(energy * 1.0, 3)};--c:" <>
              cond do
                entry.position == 1 -> "var(--color-ink-muted)"
                risky?(@passages_by_track[entry.track.id]) -> "var(--color-amber)"
                breather? -> "var(--color-green)"
                transition_on?(entry) -> "var(--color-primary)"
                true -> "var(--color-ink-disabled)"
              end}
          />
        </div>
        <div
          id="set-readiness-strip"
          aria-hidden="true"
          class={["flex h-0.5", @total <= 64 && "gap-px"]}
        >
          <span
            :for={%{entry: entry} <- @order}
            class="min-w-0 flex-1"
            style={
              if problem = List.first(@readiness[entry.track.id] || []),
                do: "background:#{health_color(Health.severity(problem))}"
            }
          />
        </div>
      </div>
      <nav aria-label="Pontos do roteiro" class="set-route-wide set-route-landmarks">
        <button
          :for={{label, entry} <- @landmarks}
          type="button"
          data-landmark={entry.track.id}
          title={"#{label} · #{entry.position} · #{title(entry.track)}"}
          class="booth-feedback group grid min-w-0 gap-1 rounded-sm px-1.5 py-1.5 text-left hover:bg-surface-2"
        >
          <span class="text-caption font-semibold text-ink-muted">{label}</span>
          <span class="flex min-w-0 items-baseline gap-1.5 text-body-sm text-ink-secondary group-hover:text-primary-soft">
            <span class="shrink-0 font-mono text-caption tabular-nums">{entry.position}</span>
            <RecordOpening.source track={entry.track} />
            <span class="truncate font-semibold">{title(entry.track)}</span>
          </span>
        </button>
      </nav>
      <div class="set-route-picker flex min-w-0 items-center gap-1.5">
        <label for="set-passage-choice" class="sr-only">Escolher passagem</label>
        <select
          id="set-passage-choice"
          name="track"
          class="h-8 min-w-0 flex-1 truncate rounded-sm border border-white/10 bg-input px-2 text-body-sm text-ink-secondary"
        >
          <optgroup :for={[first | _] = group <- @trio_groups} label={"Trio #{first.trio}"}>
            <option :for={%{entry: entry, previous: previous} <- group} value={entry.track.id}>
              <%= if previous do %>
                {previous.position} → {entry.position} · {title(previous.track)} → {title(entry.track)}
              <% else %>
                {entry.position} · {title(entry.track)}
              <% end %>
            </option>
          </optgroup>
        </select>
        <button
          type="submit"
          aria-label="Ir à passagem escolhida"
          aria-controls="set-track-scroll"
          title="Ir à passagem escolhida"
          class="booth-feedback inline-flex h-8 shrink-0 items-center gap-1 rounded-sm px-2 text-body-sm font-semibold text-primary-soft hover:bg-white/5"
        >
          Localizar <span class="hero-arrow-turn-down-right size-4" aria-hidden="true" />
        </button>
      </div>
      <div class="set-route-wide set-route-search">
        <label class="sr-only" for="set-running-search">Buscar no roteiro</label>
        <div class="flex min-w-0 items-center gap-2 rounded-md border border-white/10 bg-input px-2.5 focus-within:border-primary">
          <span aria-hidden="true" class="hero-magnifying-glass size-4 shrink-0 text-ink-muted" />
          <input
            id="set-running-search"
            type="search"
            autocomplete="off"
            placeholder="Título, artista ou trio (ex. Trio 12)"
            aria-controls="set-running-order"
            class="h-8 min-w-0 flex-1 bg-transparent text-body text-ink focus:outline-none"
          />
          <button
            id="set-route-clear"
            type="button"
            hidden
            class="text-body-sm font-semibold text-primary-soft"
          >
            Limpar
          </button>
        </div>
        <p id="set-search-result" role="status" class="mt-1 empty:hidden text-caption text-ink-muted">
        </p>
      </div>
      <div class="set-route-wide set-route-index">
        <div class="flex items-baseline justify-between gap-3 border-b border-white/8 pb-1.5 text-caption text-ink-muted">
          <span>Faixa e entrada</span>
          <span title="Soma das durações de arquivo anteriores. Sobreposições e pausas da execução alteram o horário na pista.">
            Áudio acumulado
          </span>
        </div>
        <ol
          id="set-running-order"
          aria-label="Roteiro musical em ordem de execução"
          class="min-h-0 overflow-y-auto"
        >
          <li
            :for={[%{trio: number, entry: first} | _] = group <- @trio_groups}
            data-route-group={number}
          >
            <.trio_reading trio={@trio_starts[first.position]} />
            <ol aria-label={"Faixas do trio #{number}"}>
              <li
                :for={
                  %{
                    entry: entry,
                    elapsed: elapsed,
                    breather?: breather?,
                    duplicate?: duplicate?
                  } <-
                    group
                }
                id={"set-index-row-#{entry.track.id}"}
              >
                <button
                  id={"set-index-track-#{entry.track.id}"}
                  type="button"
                  data-route-track={entry.track.id}
                  data-route-trio={number}
                  tabindex={if entry.position == 1, do: "0", else: "-1"}
                  aria-controls="set-track-scroll"
                  title={"#{entry.position} · #{title(entry.track)} · #{entry.track.tag_artist} · #{entry.track.rel_path}"}
                  class="set-route-track booth-feedback grid w-full min-w-0 items-center gap-x-2.5 rounded-sm px-1.5 py-1.5 text-left hover:bg-input"
                >
                  <span class="row-span-2 self-start pt-px font-mono text-body-sm tabular-nums text-ink-muted">{entry.position}</span>
                  <span class="line-clamp-2 break-words text-body font-semibold text-ink">{title(
                    entry.track
                  )}</span>
                  <span
                    data-route-time
                    class="text-right font-mono text-body-sm tabular-nums text-ink-secondary"
                  >
                    {if is_integer(elapsed), do: format_ms(elapsed), else: "—"}
                  </span>
                  <span class="truncate text-caption text-ink-muted">
                    {entry.track.tag_artist || entry.track.filename}<span :if={duplicate?}> · {entry.track.rel_path}</span>
                  </span>
                  <span class="flex items-center justify-end gap-1 whitespace-nowrap text-caption text-ink-muted">
                    <%= cond do %>
                      <% entry.position == 1 -> %>
                        Início
                      <% transition_on?(entry) -> %>
                        <span class="text-primary-soft">{transition_label(
                          @passages_by_track[entry.track.id].timing[:effective_type] ||
                            entry.transition["type"] || "cut"
                        )}</span>
                        <span :if={breather?} class="text-green">· Respiro</span>
                      <% true -> %>
                        Em sequência
                    <% end %>
                  </span>
                </button>
              </li>
            </ol>
          </li>
        </ol>
      </div>
    </form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".LocatePassage">
      import runningOrder from "@/js/set_running_order.js"
      export default runningOrder
    </script>
    """
  end

  attr :trio, :map, required: true

  defp trio_reading(assigns) do
    ~H"""
    <div
      data-trio-heading
      class="grid grid-cols-[auto_minmax(0,1fr)] items-baseline gap-x-3 px-1.5 pb-1.5 pt-2"
    >
      <span class="text-body-sm font-semibold text-ink-secondary">Trio {@trio.number}</span>
      <div class="min-w-0 text-caption text-ink-muted">
        <p :if={@trio.intent}>Intenção · {@trio.intent}</p>
        <p :if={length(@trio.positions) == 3}>
          <span :if={@trio.intent}>Nas faixas · </span>{@trio.contour}
        </p>
        <p :if={length(@trio.positions) < 3}>{length(@trio.positions)} de 3 faixas</p>
      </div>
    </div>
    """
  end

  attr :trio, :map, required: true
  attr :duration_ms, :integer, default: nil

  def trio(assigns) do
    ~H"""
    <div
      id={"set-trio-#{@trio.number}"}
      class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5 border-t border-white/10 px-2.5 pb-1 pt-2"
    >
      <h3 class="text-body font-semibold text-ink">Trio {@trio.number}</h3>
      <span :if={@trio.intent} class="text-body-sm text-ink-secondary">
        Intenção · {@trio.intent}
      </span>
      <span class="text-body-sm text-ink-muted">
        <span :if={@trio.intent}>Nas faixas · </span>{@trio.contour}
      </span>
      <span
        :if={@duration_ms}
        class="ml-auto font-mono text-body-sm tabular-nums text-ink-muted"
        title="Soma das durações de arquivo do trio"
      >
        {format_ms(@duration_ms)}
      </span>
      <button
        type="button"
        phx-click="select_trio"
        phx-value-number={@trio.number}
        class={[
          "booth-feedback rounded-sm px-1 text-body-sm text-ink-muted hover:text-primary-soft",
          is_nil(@duration_ms) && "ml-auto"
        ]}
      >
        Selecionar trio
      </button>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :next_trio, :map, default: nil
  attr :previous, :map, required: true
  attr :timing, :map, default: nil
  attr :clash, :map, default: nil
  attr :reading, :map, required: true
  attr :open?, :boolean, default: false
  attr :set_id, :string, required: true

  @doc """
  One boundary as a line to read: how it leaves and enters, and what changes
  in tempo, key and loudness. A calm passage stays faint; one that deserves a
  listen is lit with its reason in amber. The transition picker, Respiro and
  Desconectar render only for the passage the DJ opened.
  """
  def controls(assigns) do
    assigns =
      assign(assigns,
        automatic?: transition_on?(assigns.entry),
        risks: assigns.reading.risks,
        breather?: Sets.breather?(assigns.entry)
      )

    ~H"""
    <div
      data-passage-controls={@entry.track.id}
      data-risk={@risks != [] && "true"}
      class={[
        "flex min-h-6 flex-wrap items-center gap-x-2 gap-y-1 pl-3 pr-2 text-body-sm",
        if(@risks != [] or @open?, do: "text-ink-secondary", else: "text-ink-faint")
      ]}
    >
      <span :if={@next_trio} class="font-semibold text-ink-secondary">
        Saída do trio {@next_trio.number - 1}
      </span>
      <span class="hero-arrow-turn-down-right size-3.5 shrink-0" aria-hidden="true" />
      <span class="whitespace-nowrap font-mono tabular-nums">{@entry.position - 1} → {@entry.position}</span>
      <%= if @automatic? do %>
        <button
          type="button"
          id={"set-passage-#{@entry.track.id}"}
          data-passage-target={!@open?}
          phx-click="open_passage"
          phx-value-track={@entry.track.id}
          aria-expanded={to_string(@open?)}
          aria-label={"Passagem #{@entry.position - 1} → #{@entry.position}: #{transition_name(@entry.transition["type"] || "cut")}. #{if @open?, do: "Fechar", else: "Abrir"} controles"}
          title={
            if @open?, do: "Fechar os controles", else: "Trocar a transição, o respiro ou desconectar"
          }
          class="booth-feedback inline-flex min-h-6 items-center gap-1 rounded-sm px-1 font-semibold hover:bg-white/5 hover:text-ink aria-expanded:text-primary-soft"
        >
          {transition_name(@entry.transition["type"] || "cut")}
          <span
            class={[
              "size-3.5",
              if(@open?, do: "hero-chevron-up-mini", else: "hero-chevron-down-mini")
            ]}
            aria-hidden="true"
          />
        </button>
        <span
          :if={
            @timing && @timing[:effective_type] && @timing.effective_type != @entry.transition["type"]
          }
          class="text-body-sm text-ink-secondary"
        >
          Na cabine · {transition_name(@timing.effective_type)}
        </span>
        <.vocal_cues
          :if={@timing && @timing.source == :vocal}
          timing={@timing}
          set_id={@set_id}
          outgoing={@previous}
          incoming={@entry.track}
        />
        <span
          :if={@timing && @timing.source != :vocal}
          class={["font-mono tabular-nums", :fallback_exit in @risks && "text-amber"]}
          title="Saída da faixa anterior e entrada desta faixa."
        >
          {pair_summary(@timing)}
        </span>
        <span :if={@breather? and not @open?} class="text-green">Respiro</span>
        <div :if={@open?} class="flex flex-wrap items-center gap-x-2 gap-y-1">
          <.transition_picker
            previous_id={@previous.id}
            set_id={@set_id}
            track={@entry.track}
            type={@entry.transition["type"] || "cut"}
          />
          <button
            type="button"
            phx-click="toggle_breather"
            phx-value-track={@entry.track.id}
            class={[
              "booth-feedback inline-flex min-h-6 shrink-0 items-center gap-1 rounded-sm px-1",
              if(@breather?, do: "bg-green/15 text-green", else: "text-ink-muted hover:text-ink"),
              is_boolean(breather_override(@entry)) && "ring-1 ring-green/50"
            ]}
            title={breather_title(@entry)}
            aria-label={breather_title(@entry)}
            aria-pressed={to_string(@breather?)}
          >
            <span class="hero-pause size-3.5" aria-hidden="true" />
            <span>Respiro</span>
          </button>
          <button
            type="button"
            phx-click="disconnect_pair"
            phx-value-set_id={@set_id}
            phx-value-previous={@previous.id}
            phx-value-track={@entry.track.id}
            class="booth-feedback inline-flex min-h-6 min-w-6 items-center justify-center gap-1 rounded-sm px-1 text-ink-muted hover:text-ink"
            title="Desconectar (volta a tocar em sequência)"
            aria-label={
              if @next_trio, do: "Tocar até o fim em sequência", else: "Desconectar transição"
            }
          >
            <span class="hero-link-slash size-3.5" aria-hidden="true" />
            <span>{if @next_trio, do: "Tocar até o fim", else: "Desconectar"}</span>
          </button>
        </div>
        <.voice_clash :if={@clash} clash={@clash} id={"set-voices-#{@entry.track.id}"} />
      <% else %>
        <span>
          Em sequência<span :if={@next_trio}> · a próxima entra após o fim</span>
        </span>
        <button
          type="button"
          id={"set-connect-#{@entry.track.id}"}
          data-passage-target
          phx-click="connect_pair"
          phx-value-set_id={@set_id}
          phx-value-previous={@previous.id}
          phx-value-track={@entry.track.id}
          class="booth-feedback inline-flex min-h-6 items-center gap-1 rounded-sm px-1.5 font-medium text-ink-secondary hover:bg-white/5 hover:text-primary-soft"
          title="Conectar à faixa anterior com a transição sugerida"
        >
          <span class="hero-link size-3.5" aria-hidden="true" /> Conectar
        </button>
      <% end %>
      <span class="ml-auto flex items-center gap-3 whitespace-nowrap font-mono tabular-nums">
        <span
          :if={@reading.bpm_delta}
          class={:tempo_jump in @risks && "text-amber"}
          title="Diferença de andamento para a faixa que entra"
        >
          {@reading.bpm_delta |> signed() |> String.trim_trailing(".0")} BPM
        </span>
        <span
          :if={@reading.harmony}
          class={["font-sans", @reading.harmony != :far && "text-green"]}
          title="Relação de tom entre as duas faixas (Camelot)"
        >
          {harmony_label(@reading.harmony)}
        </span>
        <span
          :if={@reading.loudness_delta}
          class={:loudness_jump in @risks && "text-amber"}
          title="Diferença de volume medido para a faixa que entra"
        >
          {loudness_jump_label(@reading.loudness_delta, :loudness_jump in @risks)}
        </span>
      </span>
      <.seam
        :if={(@open? and @automatic? and @timing) && known_length?(@previous, @entry.track)}
        outgoing={@previous}
        incoming={@entry.track}
        exit_ms={@timing.from_ms || @previous.duration_ms}
        entry_ms={@timing.to_ms}
      />
    </div>
    """
  end

  # Half a minute each side of the moment one record gives way to the other.
  @seam_ms 30_000

  attr :outgoing, :map, required: true
  attr :incoming, :map, required: true
  attr :exit_ms, :integer, required: true
  attr :entry_ms, :integer, required: true

  # The two recordings meeting: what is heard is lit, what the passage skips is dim.
  defp seam(assigns) do
    ~H"""
    <div id={"set-seam-#{@incoming.id}"} class="booth-context basis-full py-1.5">
      <div class="relative space-y-px" aria-hidden="true">
        <div
          :for={
            {side, track, at, skipped} <- [
              {"out", @outgoing, @exit_ms, "left-1/2 right-0"},
              {"in", @incoming, @entry_ms, "left-0 right-1/2"}
            ]
          }
          class="relative h-8 overflow-hidden rounded-xs bg-input"
        >
          <canvas
            id={"seam-#{side}-#{track.id}-#{at}"}
            phx-hook=".SeamWave"
            phx-update="ignore"
            data-src={~p"/audio/#{track.id}/waveform?v=#{DateTime.to_unix(track.updated_at)}"}
            data-from={(at - seam_ms()) / track.duration_ms}
            data-to={(at + seam_ms()) / track.duration_ms}
            class="absolute inset-x-0 inset-y-0.5 h-7 w-full text-ink-secondary"
          />
          <span class={["absolute inset-y-0 bg-input/80", skipped]}></span>
        </div>
        <span class="absolute inset-y-0 left-1/2 w-0.5 -translate-x-1/2 bg-amber"></span>
      </div>
      <div class="mt-1 grid grid-cols-2 gap-4">
        <button
          :for={
            {side, label, track, at, from} <- [
              {"out", "Ouvir a saída", @outgoing, @exit_ms, max(@exit_ms - 8_000, 0)},
              {"in", "Ouvir a entrada", @incoming, @entry_ms, @entry_ms}
            ]
          }
          type="button"
          data-seam-play={side}
          phx-click={
            JS.dispatch("beatgrid:play",
              to: "#player-audio",
              detail: %{src: ~p"/audio/#{track.id}", id: track.id, at_ms: from, preview: false}
            )
          }
          aria-label={"#{label} de #{title(track)}, #{format_ms(at)}"}
          class={[
            "booth-feedback inline-flex min-h-6 items-center gap-1 rounded-sm px-1 font-semibold text-primary-soft hover:bg-white/5",
            if(side == "out", do: "justify-self-end", else: "justify-self-start")
          ]}
        >
          <span class="hero-play-mini size-3" aria-hidden="true" />
          {label}
          <span class="font-mono font-normal tabular-nums text-ink-muted">{format_ms(at)}</span>
        </button>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SeamWave">
        import {mountTrackWave} from "@/js/track_wave.js"
        export default {
          mounted() {
            const {src, from, to} = this.el.dataset;
            this.wave = mountTrackWave(this.el, {from: Number(from), to: Number(to)});
            this.wave.show(src);
          },
          destroyed() { this.wave.destroy(); },
        };
      </script>
    </div>
    """
  end

  defp seam_ms, do: @seam_ms

  defp known_length?(outgoing, incoming),
    do: (outgoing.duration_ms || 0) > 0 and (incoming.duration_ms || 0) > 0

  attr :clash, :map, required: true
  attr :id, :string, required: true

  attr :expanded, :boolean,
    default: false,
    doc: "lines always shown, inside a surface already opened"

  @doc """
  Where the stored lyrics of a pair sing over each other in its transition.
  Renders nothing for a pair that is clear or never plays together.
  """
  def voice_clash(%{clash: %{status: :clash}, expanded: true} = assigns) do
    ~H"""
    <div id={@id} data-voice-clash="clash" class="text-body-sm">
      <p class="font-mono tabular-nums text-amber">vozes se cruzam {format_ms(@clash.ms)}</p>
      <.clash_lines spans={@clash.spans} />
    </div>
    """
  end

  def voice_clash(%{clash: %{status: :clash}} = assigns) do
    ~H"""
    <details id={@id} data-voice-clash="clash" class="min-w-0 open:basis-full">
      <summary
        class="booth-feedback w-fit cursor-pointer rounded-sm font-mono tabular-nums text-amber"
        title="As duas letras cantam ao mesmo tempo nesta transição. Abra para ver os versos."
      >
        vozes se cruzam {format_ms(@clash.ms)}
      </summary>
      <.clash_lines spans={@clash.spans} />
    </details>
    """
  end

  def voice_clash(%{clash: %{status: :unknown}} = assigns) do
    ~H"""
    <span
      id={@id}
      data-voice-clash="unknown"
      class="whitespace-nowrap text-ink-muted"
      title="Falta a letra de uma das faixas ou o ponto da transição. Não dá para saber se as vozes se cruzam."
    >
      vozes sem letra
    </span>
    """
  end

  def voice_clash(assigns), do: ~H""

  defp clash_lines(assigns) do
    ~H"""
    <ul class="mt-1 space-y-0.5 pb-1 text-ink-secondary">
      <li :for={span <- @spans} class="[overflow-wrap:anywhere]">
        <span class="font-mono tabular-nums text-ink-muted">{format_ms(span.out_ms)}</span>
        «{span.out_label}» <span class="text-ink-muted">sobre</span>
        <span class="font-mono tabular-nums text-ink-muted">{format_ms(span.in_ms)}</span>
        «{span.in_label}»
      </li>
    </ul>
    """
  end

  defp vocal_cues(assigns) do
    ~H"""
    <div
      data-vocal-pair
      data-set-id={@set_id}
      data-previous={@outgoing.id}
      data-track={@incoming.id}
      class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1"
    >
      <span class="break-words text-ink-secondary">Corte em «{@timing.phrase}»</span>
      <button
        :for={
          {side, label, track, ms} <- [
            {"out", "Saída", @outgoing, @timing.from_ms},
            {"in", "Entrada", @incoming, @timing.to_ms}
          ]
        }
        type="button"
        data-audition="context"
        data-side={side}
        aria-label={"Ouvir #{label} #{Format.timecode(ms)} · #{title(track)}"}
        title="Ouvir a partir de até 1 s antes do CUE"
        class="booth-feedback inline-flex min-h-7 items-center gap-1 rounded-sm px-1 text-primary-soft hover:bg-white/5"
      >
        <span class="hero-play-mini size-3" aria-hidden="true" />
        {label} <span class="font-mono tabular-nums">{Format.timecode(ms)}</span>
      </button>
      <div
        id={"vocal-transport-#{@set_id}-#{@outgoing.id}-#{@incoming.id}"}
        phx-update="ignore"
        data-vocal-panel
        hidden
        class="order-last basis-full"
      >
        <div class="flex flex-wrap items-center gap-2">
          <button
            :for={
              {action, text} <- [
                {"cue", "Ouvir do CUE"},
                {"repeat", "Repetir trecho"},
                {"stop", "Parar prévia"}
              ]
            }
            type="button"
            data-audition={action}
            class="booth-feedback inline-flex min-h-7 items-center rounded-sm px-1 text-primary-soft hover:bg-white/5"
          >{text}</button>
          <span role="status" class="text-body-sm text-ink-muted"></span>
        </div>
      </div>
    </div>
    """
  end

  defp track_identity(track), do: {title(track), track.tag_artist}

  defp title(track), do: track.tag_title || track.filename

  defp transition_on?(%{transition: %{"enabled" => true}}), do: true
  defp transition_on?(_entry), do: false

  defp pair_summary(timing) do
    "#{exit_label(timing)} · #{entry_label(timing[:entry_source])} #{format_ms(timing.to_ms)}"
  end

  defp exit_label(%{source: :record_end}), do: "toca até o fim"
  defp exit_label(%{source: :breather}), do: "fim com respiro"
  defp exit_label(%{source: :fallback}), do: "sai perto do fim"
  defp exit_label(%{source: :learned, from_ms: ms}), do: "sai #{format_ms(ms)} (ponto aprendido)"
  defp exit_label(%{from_ms: nil}), do: "sai no fim"
  defp exit_label(%{from_ms: ms}), do: "sai #{format_ms(ms)}"

  defp entry_label(:chorus), do: "entra no refrão"
  defp entry_label(:recurring), do: "entra no trecho cantado que se repete"
  defp entry_label(:vocal), do: "entra na frase marcada"
  defp entry_label(_source), do: "entra"

  defp loudness_jump_label(delta, jump?),
    do: "#{if jump?, do: "salto · "}#{signed(delta)} LU"

  defp signed(delta), do: "#{if delta >= 0, do: "+"}#{delta}"

  defp harmony_label(:same), do: "mesmo tom"
  defp harmony_label(:neighbor), do: "tom vizinho"
  defp harmony_label(:far), do: "tom fora"

  defp risky?(%{reading: %{risks: [_ | _]}}), do: true
  defp risky?(_passage), do: false

  defp breather_override(%{transition: %{"breather" => value}}) when is_boolean(value), do: value
  defp breather_override(_entry), do: nil

  defp breather_title(entry) do
    gap = Sets.breather_gap_s()

    case {Sets.breather?(entry), breather_override(entry)} do
      {true, nil} ->
        "Respiro da cadência (a cada #{Sets.breather_every()} — /ajustes): fim real + eco na voz + #{gap}s de silêncio. Clique para DESLIGAR só esta fronteira."

      {true, true} ->
        "Respiro FIXADO À MÃO nesta fronteira (fica aqui mesmo reordenando): fim real + eco na voz + #{gap}s de silêncio. Clique para desligar."

      {false, false} ->
        "Respiro DESLIGADO À MÃO nesta fronteira (a cadência pulará ela). Clique para ligar."

      {false, _} ->
        "Ligar respiro nesta fronteira: fim real + eco na voz + #{gap}s de silêncio pro abraço."
    end
  end

  attr :previous_id, :string, required: true
  attr :set_id, :string, required: true
  attr :track, :map, required: true
  attr :type, :string, required: true

  defp transition_picker(assigns) do
    ~H"""
    <form
      id={"set-transition-#{@track.id}"}
      phx-change="set_transition_type"
      phx-auto-recover="ignore"
      class="inline-flex items-center gap-1.5"
    >
      <input type="hidden" name="set_id" value={@set_id} />
      <input type="hidden" name="previous" value={@previous_id} />
      <input type="hidden" name="previous_type" value={@type} />
      <input type="hidden" name="track" value={@track.id} />
      <label
        for={"set-transition-type-#{@track.id}"}
        class="sr-only"
      >
        Transição
      </label>
      <select
        id={"set-transition-type-#{@track.id}"}
        name="type"
        data-passage-target
        phx-mounted={JS.focus()}
        aria-label={"Transição para #{title(@track)}"}
        title={transition_title(@type)}
        class="booth-feedback h-7 rounded-sm border border-white/10 bg-rail px-1.5 text-body-sm font-semibold text-ink-secondary hover:border-primary/40 hover:text-ink"
      >
        <option
          :for={t <- Sets.transition_types()}
          value={t}
          selected={@type == t}
          title={transition_title(t)}
        >
          {transition_name(t)}
        </option>
      </select>
    </form>
    """
  end

  defp transition_name("crossfade"), do: "Crossfade"
  defp transition_name("bass_swap"), do: "Troca de graves"
  defp transition_name("transform"), do: "Transform"
  defp transition_name("scribble"), do: "Riscada"
  defp transition_name(type), do: String.capitalize(transition_label(type))

  defp transition_title("cut"), do: "Corte seco no marcador"
  defp transition_title("fade"), do: "Fade (sai A / entra B, sem casar BPM)"
  defp transition_title("echo"), do: "Echo-out (cauda de delay em A enquanto B entra)"
  defp transition_title("filter"), do: "Filtro (varredura high-pass tira o corpo de A)"

  defp transition_title("bass_swap"),
    do: "Troca de grave (B entra sem corpo e os graves trocam de mão)"

  defp transition_title("brake"), do: "Freio de vinil (o prato de A para e B entra no impacto)"

  defp transition_title("lowpass"),
    do: "Afunda (low-pass leva A para debaixo d'água enquanto B sobe)"

  defp transition_title("crossfade"), do: "Crossfade beat-aware (casa BPM no overlap)"
  defp transition_title("scratch_cut"), do: "Rasgo no tempo antes de entrar a próxima faixa"
  defp transition_title("spinback"), do: "Rebobina o prato antes do drop"
  defp transition_title("chirp"), do: "Chirp nas viradas com cauda de eco"
  defp transition_title("transform"), do: "Transforma o scratch com cortes em colcheias e eco"
  defp transition_title("scribble"), do: "Riscada que cresce até o drop"

  defp transition_title(_), do: nil
end
