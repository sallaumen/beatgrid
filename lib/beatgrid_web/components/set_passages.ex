defmodule BeatgridWeb.SetPassages do
  @moduledoc "Passage navigation and inline transition controls for the set planner."
  use BeatgridWeb, :html

  import BeatgridWeb.UI, only: [format_ms: 1, loudness_delta_class: 1, transition_label: 1]

  alias Beatgrid.Sets

  attr :entries, :list, required: true

  def map(assigns) do
    passages = Enum.zip(assigns.entries, Enum.drop(assigns.entries, 1))

    assigns =
      assign(assigns,
        passages: passages,
        total: length(passages),
        automatic: Enum.count(passages, fn {_outgoing, incoming} -> transition_on?(incoming) end)
      )

    ~H"""
    <form
      id="set-passage-map"
      aria-labelledby="set-passage-map-title"
      phx-hook=".LocatePassage"
      class="grid min-w-0 shrink-0 items-center gap-x-4 gap-y-2 border-y border-white/8 bg-rail px-3 py-2 @min-[28rem]:grid-cols-[minmax(7rem,0.65fr)_minmax(12rem,1.35fr)] @min-[56rem]:grid-cols-[minmax(14rem,1fr)_minmax(18rem,26rem)] desk:px-4"
    >
      <div class="grid min-w-0 gap-1.5">
        <div class="flex flex-wrap items-baseline gap-x-2">
          <span id="set-passage-map-title" class="text-body-sm font-semibold text-ink-secondary">Passagens</span>
          <span class="text-caption text-ink-muted">
            <span class="font-mono tabular-nums">{@automatic}</span>
            de <span class="font-mono tabular-nums">{@total}</span>
            {if @total == 1, do: "automática", else: "automáticas"}
          </span>
        </div>
        <div
          id="set-passage-strip"
          aria-hidden="true"
          class={["flex h-2 items-end overflow-hidden rounded-sm", @total <= 64 && "gap-px"]}
        >
          <span
            :for={{_, entry} <- @passages}
            data-track={entry.track.id}
            class={[
              "h-1 min-w-0 flex-1 data-selected:h-2 data-selected:border-t-2 data-selected:border-ink",
              if(transition_on?(entry), do: "bg-primary", else: "bg-ink-disabled")
            ]}
          />
        </div>
      </div>
      <div class="flex min-w-0 items-center gap-1.5">
        <label for="set-passage-choice" class="sr-only">Escolher passagem</label>
        <select
          id="set-passage-choice"
          name="track"
          class="h-8 min-w-0 flex-1 truncate rounded-sm border border-white/10 bg-input px-2 text-body-sm text-ink-secondary"
        >
          <option :for={{outgoing, incoming} <- @passages} value={incoming.track.id}>
            {outgoing.position} → {incoming.position} · {title(outgoing.track)} → {title(
              incoming.track
            )}
          </option>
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
    </form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".LocatePassage">
      export default {
        mounted() {
          this.markChoice = () => {
            const strip = this.el.querySelector("#set-passage-strip");
            strip.querySelector("[data-selected]")?.removeAttribute("data-selected");
            strip.children[this.el.elements.track.selectedIndex]?.setAttribute("data-selected", "");
          };
          this.sequence = document.getElementById("set-track-scroll");
          this.followFocus = event => {
            const passage = event.target.closest("[data-passage-controls]");
            if (passage) {
              this.el.elements.track.value = passage.dataset.passageControls;
              this.markChoice();
            }
          };
          this.locate = event => {
            event.preventDefault();
            const row = document.getElementById("set-track-" + this.el.elements.track.value);
            const control = row?.querySelector("[data-passage-target]");
            if (!control) return;
            control.focus({preventScroll: true});
            row.scrollIntoView({block: "nearest", inline: "nearest"});
          };
          this.el.addEventListener("change", this.markChoice);
          this.el.addEventListener("submit", this.locate);
          this.sequence.addEventListener("focusin", this.followFocus);
          this.markChoice();
        },
        updated() {
          this.markChoice();
        },
        destroyed() {
          this.el.removeEventListener("submit", this.locate);
          this.el.removeEventListener("change", this.markChoice);
          this.sequence.removeEventListener("focusin", this.followFocus);
        }
      }
    </script>
    """
  end

  attr :entry, :map, required: true
  attr :timing, :map, default: nil
  attr :loudness_jump, :float, default: nil
  attr :set_id, :string, required: true

  def controls(assigns) do
    assigns = assign(assigns, :automatic?, transition_on?(assigns.entry))

    ~H"""
    <div
      data-passage-controls={@entry.track.id}
      class="flex min-h-7 flex-wrap items-center gap-x-2 gap-y-1 pl-3 pr-2 text-body-sm"
    >
      <span class="hero-arrow-turn-down-right size-3.5 shrink-0 text-ink-muted" aria-hidden="true" />
      <span class="whitespace-nowrap font-mono tabular-nums text-ink-muted">{@entry.position - 1} → {@entry.position}</span>
      <%= if @automatic? do %>
        <.transition_picker
          set_id={@set_id}
          track={@entry.track}
          type={@entry.transition["type"] || "cut"}
        />
        <span
          :if={@timing}
          class={[
            "whitespace-nowrap font-mono tabular-nums",
            if(@timing.source == :fallback, do: "text-amber", else: "text-ink-muted")
          ]}
          title="Saída da faixa anterior e entrada desta faixa."
        >
          {pair_summary(@timing)}
        </span>
        <button
          type="button"
          phx-click="toggle_breather"
          phx-value-track={@entry.track.id}
          class={[
            "booth-feedback inline-flex min-h-6 shrink-0 items-center gap-1 rounded-sm px-1",
            if(Sets.breather?(@entry),
              do: "bg-green/15 text-green",
              else: "text-ink-muted hover:text-ink"
            ),
            is_boolean(breather_override(@entry)) && "ring-1 ring-green/50"
          ]}
          title={breather_title(@entry)}
          aria-label={breather_title(@entry)}
          aria-pressed={to_string(Sets.breather?(@entry))}
        >
          <span class="hero-pause size-3.5" aria-hidden="true" />
          <span :if={Sets.breather?(@entry)}>Respiro</span>
        </button>
        <button
          type="button"
          phx-click="disconnect_pair"
          phx-value-track={@entry.track.id}
          class="booth-feedback grid size-6 place-items-center rounded-sm text-ink-muted hover:text-coral"
          title="Desconectar (volta a tocar em sequência)"
          aria-label="Desconectar transição"
        >
          <span class="hero-link-slash size-3.5" aria-hidden="true" />
        </button>
      <% else %>
        <span class="text-ink-muted">Em sequência</span>
        <button
          type="button"
          id={"set-connect-#{@entry.track.id}"}
          data-passage-target
          phx-click="connect_pair"
          phx-value-track={@entry.track.id}
          class="booth-feedback inline-flex min-h-6 items-center gap-1 rounded-sm px-1.5 font-medium text-ink-secondary hover:bg-white/5 hover:text-primary-soft"
          title="Conectar à faixa anterior com a transição sugerida"
        >
          <span class="hero-link size-3.5" aria-hidden="true" /> Conectar
        </button>
      <% end %>
      <span
        :if={@loudness_jump}
        class={["whitespace-nowrap font-mono", loudness_delta_class(@loudness_jump)]}
      >
        {loudness_jump_label(@loudness_jump)}
      </span>
    </div>
    """
  end

  defp title(track), do: track.tag_title || track.filename

  defp transition_on?(%{transition: %{"enabled" => true}}), do: true
  defp transition_on?(_entry), do: false

  defp pair_summary(%{from_ms: from, to_ms: to} = timing) do
    exit_label =
      case timing do
        %{source: :fallback} -> "sai perto do fim"
        %{source: :learned} -> "sai #{format_ms(from)} (ponto aprendido)"
        %{from_ms: nil} -> "sai no fim"
        _ -> "sai #{format_ms(from)}"
      end

    "#{exit_label} · entra #{format_ms(to)}"
  end

  defp loudness_jump_label(delta) do
    sign = if delta >= 0, do: "+", else: ""
    prefix = if abs(delta) >= 3, do: "salto · ", else: ""
    "#{prefix}#{sign}#{delta} LU"
  end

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
