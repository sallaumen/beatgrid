defmodule BeatgridWeb.BoothTrip do
  @moduledoc """
  Modo Viagem: the essentials of the booth at full screen, to be read from afar.

  Static markup. `assets/js/dj/trip_screen.js` paints it from the engine that is already
  playing; the server never touches it.
  """
  use BeatgridWeb, :html

  @doc "The dialog, closed until the browser opens it."
  def trip_screen(assigns) do
    ~H"""
    <dialog
      id="dj-trip"
      aria-label="Modo viagem"
      phx-update="ignore"
      class="booth-sheet booth-trip"
    >
      <header class="booth-trip-header">
        <h2 class="text-heading font-semibold text-ink-secondary">
          Modo viagem
          <span class="booth-trip-offline text-coral-soft">· Sem conexão, a música segue pela reserva</span>
        </h2>
        <div class="booth-trip-feedback">
          <div
            id="trip-toast"
            role="status"
            aria-live="polite"
            aria-atomic="true"
            data-show="false"
            class="pointer-events-none rounded-lg border border-white/10 bg-surface px-4 py-2 text-lg font-semibold text-ink data-[show=false]:opacity-0"
          >
          </div>
        </div>
        <div class="booth-trip-utilities">
          <button
            type="button"
            data-trip="auto"
            id="trip-auto"
            class="booth-feedback booth-press min-h-11 rounded-lg border border-white/10 px-4 py-2 text-lg font-semibold text-ink-secondary hover:bg-white/5 hover:text-ink"
          >
            AUTO
          </button>
          <button
            type="button"
            data-trip="off"
            autofocus
            class="booth-feedback booth-press min-h-11 rounded-lg border border-white/10 px-4 py-2 text-lg font-semibold text-ink-secondary hover:bg-white/5 hover:text-ink"
          >
            Sair do modo viagem
          </button>
        </div>
      </header>

      <div class="booth-trip-content">
        <section class="booth-trip-now">
          <div
            id="trip-now-live"
            tabindex="0"
            role="status"
            aria-live="polite"
            aria-atomic="true"
            aria-label="Faixa atual"
          >
            <p id="trip-transport-label" class="text-lg font-semibold text-ink-muted">
              Sem reprodução
            </p>
            <p
              id="trip-title"
              class="mt-3 text-5xl leading-tight font-bold tracking-tight [overflow-wrap:anywhere] 2xl:text-6xl"
            >
              —
            </p>
            <p
              id="trip-artist"
              class="mt-2 text-2xl text-ink-secondary [overflow-wrap:anywhere] empty:hidden 2xl:text-3xl"
            >
            </p>
            <p
              id="trip-version"
              class="mt-2 font-mono text-base text-ink-muted [overflow-wrap:anywhere] empty:hidden"
            >
            </p>
          </div>
        </section>

        <section class="booth-trip-upcoming">
          <div
            class="booth-trip-next"
            role="region"
            aria-label="Identidade da próxima faixa"
            tabindex="0"
          >
            <p class="text-lg font-semibold text-ink-muted">Próxima faixa</p>
            <div
              id="trip-next-live"
              role="status"
              aria-live="polite"
              aria-atomic="true"
              aria-label="Próxima faixa"
            >
              <p
                id="trip-next"
                class="mt-3 text-3xl leading-tight font-semibold text-ink [overflow-wrap:anywhere] 2xl:text-4xl"
              >
                —
              </p>
              <p
                id="trip-next-artist"
                class="mt-2 text-xl text-ink-secondary [overflow-wrap:anywhere] empty:hidden"
              >
              </p>
              <p
                id="trip-next-version"
                class="mt-2 font-mono text-base text-ink-muted [overflow-wrap:anywhere] empty:hidden"
              >
              </p>
              <p
                id="trip-next-transition"
                class="mt-4 text-lg font-semibold text-ink-secondary empty:hidden"
              >
              </p>
            </div>
          </div>
        </section>
        <%!-- A faixa no ar inteira: o que já tocou, onde está e onde entra a próxima. --%>
        <div id="trip-wave" class="booth-trip-wave" aria-hidden="true">
          <canvas></canvas>
          <span data-trip-ahead></span>
          <span data-trip-head></span>
          <span data-trip-fire hidden></span>
        </div>
        <p id="trip-pos" class="font-mono text-2xl tabular-nums text-ink-secondary 2xl:text-3xl"></p>
        <div class="booth-trip-clock">
          <p class="text-lg font-semibold text-ink-muted">Passagem</p>
          <p id="trip-countdown" class="font-semibold text-ink">
            <span>—</span><strong></strong>
          </p>
        </div>
      </div>

      <footer class="booth-trip-actions">
        <button
          type="button"
          data-trip="postpone"
          class="booth-feedback booth-press min-h-16 rounded-xl border border-white/10 px-4 py-3 text-lg font-bold text-ink hover:bg-white/5"
        >
          Adiar 15 s
        </button>
        <button
          type="button"
          data-trip="fire"
          class="booth-feedback booth-press min-h-16 rounded-xl bg-primary-deep px-4 py-3 text-lg font-bold text-white hover:bg-primary-deep/90"
        >
          Disparar <kbd class="font-mono text-lg">(T)</kbd>
        </button>
        <button
          type="button"
          data-trip="cancel"
          class="booth-feedback booth-press min-h-16 rounded-xl border border-coral/40 px-4 py-3 text-lg font-bold text-coral hover:bg-coral/10"
        >
          Cancelar <kbd class="font-mono text-lg">(X)</kbd>
        </button>
      </footer>
    </dialog>
    """
  end
end
