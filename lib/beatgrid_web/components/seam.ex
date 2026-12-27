defmodule BeatgridWeb.Seam do
  @moduledoc "Two recordings on either side of a cut, in seconds or in their native beats."
  use BeatgridWeb, :html
  import BeatgridWeb.UI, only: [format_ms: 1]

  alias Beatgrid.Library.Health

  # Half a minute each side of the moment one record gives way to the other.

  attr :outgoing, :map, required: true
  attr :incoming, :map, required: true
  attr :exit_ms, :integer, required: true
  attr :entry_ms, :integer, required: true

  # The two recordings meeting: what is heard is lit, what the passage skips is dim.
  def set_seam(assigns) do
    ~H"""
    <div id={"set-seam-#{@incoming.id}"} class="booth-context basis-full py-1.5">
      <div class="relative space-y-1 bg-base" aria-hidden="true">
        <div
          :for={
            {side, track, at, skipped} <- [
              {"out", @outgoing, @exit_ms, "left-1/2 right-0"},
              {"in", @incoming, @entry_ms, "left-0 right-1/2"}
            ]
          }
          class="relative h-12 overflow-hidden"
        >
          <.wave
            side={side}
            track={track}
            at={at}
            span={30_000}
            class="absolute inset-0 size-full text-ink-secondary"
          />
          <span class={["absolute inset-y-0 bg-base/80", skipped]}></span>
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
            "booth-feedback inline-flex min-h-8 items-center gap-1.5 rounded-sm px-2 text-body font-semibold text-primary-soft hover:bg-white/5",
            if(side == "out", do: "justify-self-end", else: "justify-self-start")
          ]}
        >
          <span class="hero-play-mini size-3.5" aria-hidden="true" />
          {label}
          <span class="font-mono font-normal tabular-nums text-ink-muted">{format_ms(at)}</span>
        </button>
      </div>
    </div>
    """
  end

  attr :side, :string, required: true
  attr :track, :map, required: true
  attr :at, :integer, required: true
  attr :span, :any, required: true
  attr :class, :string, required: true

  defp wave(assigns) do
    ~H"""
    <canvas
      id={"seam-#{@side}-#{@track.id}-#{@at}"}
      phx-hook=".SeamWave"
      phx-update="ignore"
      data-src={~p"/audio/#{@track.id}/waveform?v=#{DateTime.to_unix(@track.updated_at)}"}
      data-from={(@at - @span) / @track.duration_ms}
      data-to={(@at + @span) / @track.duration_ms}
      class={@class}
    />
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
    """
  end

  attr :track, :map, required: true
  attr :reading, :any, required: true
  attr :reference, :map, required: true
  attr :open, :boolean, required: true

  def gap(assigns) do
    assigns = assign(assigns, :self, assigns.reference.id == assigns.track.id)

    ~H"""
    <div :if={@self} class="lib-gap" aria-label="Referência">
      <.silence reading={@reading} />
    </div>
    <button
      :if={!@self}
      type="button"
      class="lib-gap"
      aria-expanded={to_string(@open)}
      aria-controls={@open && "library-seam-#{@track.id}"}
      aria-label={"Emenda com #{title(@track)}. #{description(@reading)}"}
      title={description(@reading)}
      phx-click={if @open, do: "close_seam", else: "open_seam"}
      phx-value-id={@track.id}
    >
      <.silence reading={@reading} />
    </button>
    """
  end

  defp silence(assigns) do
    ~H"""
    <span :if={@reading && is_nil(@reading.to_ms)} class="sr-only">Referência</span>
    <b :if={!@reading || @reading.to_ms} class="lib-gap-value">{number(@reading)}</b>
    <span :if={@reading && is_nil(@reading.to_ms)}></span>
    <span
      class="lib-gap-side"
      data-side="out"
      data-unknown={is_nil(@reading[:out_beats])}
      aria-hidden="true"
    >
      <i style={extent(@reading[:out_beats])}></i>
    </span>
    <span
      class="lib-gap-side"
      data-side="in"
      data-unknown={@reading && @reading.to_ms && is_nil(@reading.in_beats)}
      aria-hidden="true"
    >
      <i style={extent(@reading[:in_beats])}></i>
    </span>
    """
  end

  attr :outgoing, :map, required: true
  attr :incoming, :map, required: true
  attr :reading, :any, required: true

  def comparison(assigns) do
    assigns =
      assign(assigns,
        out_ok: !Health.blocking_problem(assigns.outgoing),
        in_ok: !Health.blocking_problem(assigns.incoming)
      )

    ~H"""
    <section
      id={"library-seam-#{@incoming.id}"}
      class="lib-seam"
      aria-label={"Emenda com #{title(@incoming)}"}
      phx-hook=".Audition"
      data-out-id={@outgoing.id}
      data-in-id={@incoming.id}
      data-out-ms={@reading[:from_ms]}
      data-in-ms={@reading[:to_ms]}
      data-out-bpm={bpm(@reading[:out_beat_ms])}
      data-in-bpm={bpm(@reading[:in_beat_ms])}
    >
      <p :if={!@reading}>Sem duração medida. Verifique o arquivo.</p>
      <%= if @reading do %>
        <div class="lib-seam-ruler" aria-hidden="true">
          <span>−32</span><span>−16</span><span>troca</span><span>+16</span><span>+32</span>
        </div>
        <.lane
          side="out"
          track={@outgoing}
          at={@reading.from_ms}
          beat={@reading.out_beat_ms}
          distance={@reading.out_beats}
          playable={@out_ok}
          source={@reading.source}
        />
        <div class="lib-seam-result" role="status">
          <strong>{description(@reading)}</strong>
          <span :if={@reading.gap_ms}>{seconds(@reading.gap_ms)} s</span>
          <span :if={@reading.cuts?} class="text-amber">A saída corta a última frase</span>
        </div>
        <.lane
          side="in"
          track={@incoming}
          at={@reading.to_ms}
          beat={@reading.in_beat_ms}
          distance={@reading.in_beats}
          playable={@in_ok}
          source={nil}
        />
        <div class="lib-seam-actions">
          <button
            type="button"
            data-audition="pair"
            disabled={!@in_ok || !@out_ok}
            title="Toca o fim de uma e o começo da outra, em corte. Sem sobrepor nem igualar o BPM."
          >
            <span>Ouvir a emenda</span><kbd>P</kbd>
          </button>
          <button type="button" data-audition="out" disabled={!@out_ok}><span>Ouvir a saída</span></button>
          <button type="button" data-audition="in" disabled={!@in_ok}><span>Ouvir a entrada</span></button>
          <span>{tempo(@reading)}</span>
        </div>
      <% end %>
      <button class="lib-seam-close" phx-click="close_seam" type="button" aria-label="Fechar emenda">
        <span class="hero-x-mark size-4" aria-hidden="true" />
      </button>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Audition">
        import {mountSeamAudition} from "@/js/seam_audition.js"
        export default {
          mounted() {
            this.listen = mountSeamAudition(this.el, {canPlay: async () => {
              const reply = await this.pushEvent("seam_probe", {})
              return reply.allowed
            }})
            this.el.addEventListener("seam:cancel", () => this.listen.stop())
          },
          updated() { this.listen.update() },
          destroyed() { this.listen.destroy() }
        }
      </script>
    </section>
    """
  end

  defp lane(assigns) do
    ~H"""
    <div class="lib-seam-label" data-lane={@side}>
      <strong title={title(@track)}>{title(@track)}</strong>
      <span>{if @side == "out", do: "sai", else: "entra"} {format_ms(@at)}{origin(@source)}</span>
    </div>
    <div class="lib-seam-wave" data-lane={@side} data-absent={!@playable}>
      <%= if @playable do %>
        <.wave
          :if={@beat}
          side={@side}
          track={@track}
          at={@at}
          span={32 * @beat}
          class="lib-seam-canvas"
        />
        <span class="lib-seam-skip"></span>
        <i :if={@distance} class="lib-seam-voice" style={lane_extent(@distance)}></i>
        <span
          :if={@distance}
          class="lib-seam-mark"
          data-near={@distance < 16}
          style={voice_position(@side, @distance)}
        >
          {voice_label(@side, @distance)}
        </span>
      <% else %>
        <.link navigate={~p"/resgate"}>Recuperar arquivo</.link>
      <% end %>
    </div>
    """
  end

  defp voice_label("out", beats) when beats > 32, do: "← parou há #{round(beats)} batidas"
  defp voice_label("in", beats) when beats > 32, do: "entra em #{round(beats)} batidas →"
  defp voice_label("out", _), do: "voz para"
  defp voice_label("in", _), do: "voz entra"

  defp lane_extent(beats), do: "width:#{position(beats)}%"
  defp position(beats), do: Float.round(max(0, 32 - beats) * 50 / 32, 2)
  defp voice_position("out", beats), do: "left:#{position(beats)}%"
  defp voice_position("in", beats), do: "right:#{position(beats)}%"

  defp origin(:record_end), do: " · no fim"
  defp origin(:protected), do: " · final protegido"
  defp origin(_), do: ""
  defp title(track), do: track.tag_title || track.filename
  defp bpm(nil), do: nil
  defp bpm(beat), do: 60_000 / beat
  defp tempo(%{out_beat_ms: nil}), do: "Sem BPM"
  defp tempo(%{in_beat_ms: nil}), do: "Sem BPM"
  defp tempo(%{out_beat_ms: beat, in_beat_ms: beat}), do: "Mesmo andamento"

  defp tempo(reading) do
    "Cada uma no seu BPM, #{round(bpm(reading.out_beat_ms))} e #{round(bpm(reading.in_beat_ms))}"
  end

  defp seconds(ms) when rem(ms, 1000) == 0, do: div(ms, 1000)

  defp seconds(ms),
    do: Float.round(ms / 1_000, 1) |> Float.to_string() |> String.replace(".", ",")

  defp number(%{gap_beats: beats, estimated?: true}) when is_integer(beats), do: "≈#{beats}"
  defp number(%{gap_beats: beats}) when is_integer(beats), do: beats
  defp number(_), do: "—"

  defp description(nil), do: "Sem duração medida. Verifique o arquivo."
  defp description(%{out_beats: nil}), do: "Sem medida da última voz"
  defp description(%{in_beats: nil}), do: "A que entra ainda não tem letra transcrita"

  defp description(reading) do
    unit = if reading.gap_beats == 1, do: "batida", else: "batidas"
    estimate = if reading.estimated?, do: "cerca de ", else: ""
    "#{estimate}#{reading.gap_beats} #{unit} sem voz"
  end

  defp extent(nil), do: "width:0"
  defp extent(beats), do: "width:#{Float.round(max(0.0, 32 - beats) * 100 / 32, 2)}%"
end
