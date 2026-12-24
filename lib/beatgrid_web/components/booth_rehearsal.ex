defmodule BeatgridWeb.BoothRehearsal do
  @moduledoc """
  The booth's rehearsal: try the next passage on the headphones before the room hears it.

  Static markup. `assets/js/dj/rehearsal_panel.js` owns everything inside `#dj-rehearsal`
  and finds its controls by the `data-` attributes and ids below.
  """
  use BeatgridWeb, :html

  @doc "The button that opens the rehearsal, the armed passage and the dialog to compare it."
  def rehearsal_panel(assigns) do
    assigns =
      assign(assigns, :kinds, [
        {"cut", "Corte na entrada", "Corte"},
        {"blend", "Mistura", "Mistura"},
        {"bass_swap", "Troca de graves", "Troca de graves"}
      ])

    ~H"""
    <div id="dj-rehearsal" phx-update="ignore">
      <span id="dj-passage-arrival" role="status" class="sr-only"></span>
      <button
        type="button"
        aria-haspopup="dialog"
        aria-controls="dj-rehearse-dialog"
        class="booth-feedback booth-press flex min-h-9 w-full items-center justify-center gap-1.5 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink"
      >
        <.icon name="hero-musical-note" class="size-4" /> Ensaiar a próxima
      </button>
      <div data-reservation hidden class="mt-2">
        <p
          id="dj-passage-clock"
          role="timer"
          aria-live="off"
          aria-label="Tempo até o ponto ensaiado em minutos e segundos"
          hidden
          class="mb-2 flex flex-wrap items-baseline justify-between gap-x-2 border-t border-white/10 pt-2"
        >
          <span class="text-body-sm font-medium text-ink-secondary"></span>
          <strong class="font-mono text-title leading-none font-semibold text-ink tabular-nums"></strong>
        </p>
        <p data-passage-state role="status" tabindex="-1" class="text-body text-ink"></p>
        <div class="mt-2 flex flex-wrap gap-2">
          <button
            type="button"
            data-confirm
            disabled
            class="min-h-9 rounded-md bg-primary-deep px-3 text-body font-semibold text-white disabled:opacity-40"
          >Confirmar para a pista</button>
          <button
            type="button"
            data-disarm
            class="min-h-9 rounded-md border border-white/10 px-3 text-body text-ink-secondary"
          >Desarmar</button>
        </div>
      </div>
      <BeatgridWeb.PassageScore.result
        id="dj-room-score"
        title="Último ensaio levado à pista"
        compare
      />
      <.rehearsal_dialog>
        <fieldset class="my-3 grid gap-x-4 text-body sm:grid-cols-3">
          <legend class="sr-only">Transição do ensaio</legend>
          <label
            :for={{kind, name, _short} <- @kinds}
            class="flex min-h-9 cursor-pointer items-center gap-2 border-b border-white/10 py-1 has-disabled:cursor-default has-disabled:text-ink-muted sm:grid sm:grid-cols-[auto_1fr] sm:gap-x-2 sm:gap-y-0"
          >
            <input
              type="radio"
              name="dj-rehearse-kind"
              value={kind}
              checked={kind == "cut"}
              disabled={kind == "bass_swap"}
              aria-describedby={kind == "bass_swap" && "dj-bass-availability"}
            />
            <span data-blend-name={kind == "blend" && "true"}>{name}</span>
            <span
              data-score-for={kind}
              hidden
              class="ml-auto shrink-0 font-mono text-body-sm tabular-nums text-ink-secondary sm:col-start-2 sm:ml-0"
            ></span>
          </label>
        </fieldset>
        <p id="dj-bass-availability" data-bass-limit hidden class="mb-2 text-body-sm text-ink-muted">
          O trecho é curto para a troca de graves.
        </p>
        <div class="relative overflow-hidden rounded-md border border-white/10 bg-base">
          <div class="flex flex-wrap items-baseline gap-x-2 px-2 pt-1">
            <span class="text-caption font-semibold uppercase tracking-wider text-amber">Sai</span>
            <span data-out class="min-w-0 text-body font-medium text-ink [overflow-wrap:anywhere]"></span>
          </div>
          <canvas
            data-wave="out"
            aria-label="Onda e volume da faixa que sai"
            role="img"
            class="block h-14 w-full"
          ></canvas>
          <div class="flex flex-wrap items-baseline gap-x-2 border-t border-white/8 px-2 pt-1">
            <span class="text-caption font-semibold uppercase tracking-wider text-green">Entra</span>
            <span data-in class="min-w-0 text-body font-medium text-ink [overflow-wrap:anywhere]"></span>
          </div>
          <canvas
            data-wave="in"
            aria-label="Onda e volume da faixa que entra"
            role="img"
            class="block h-14 w-full"
          ></canvas>
          <div class="flex items-center gap-3 border-t border-white/8 px-2 pt-1 text-body-sm text-ink-muted">
            <span>Volume dos decks</span>
            <span class="inline-flex items-center gap-1">
              <span aria-hidden="true" class="w-3 border-t-2 border-amber"></span> Saída
            </span>
            <span class="inline-flex items-center gap-1">
              <span aria-hidden="true" class="w-3 border-t-2 border-dashed border-green"></span>
              Entrada
            </span>
          </div>
          <canvas
            data-gains
            role="img"
            aria-label="Volume dos decks"
            aria-describedby="dj-rehearsal-timing"
            class="block h-8 w-full"
          ></canvas>
          <div data-bass-plot hidden class="border-t border-white/8">
            <div class="px-2 pt-1 text-body-sm text-ink-muted">Graves · 200 Hz</div>
            <canvas
              data-bass
              role="img"
              aria-label="Troca de graves entre os decks"
              aria-describedby="dj-rehearsal-timing"
              class="block h-8 w-full"
            ></canvas>
          </div>
          <span data-cursor hidden class="pointer-events-none absolute inset-y-0 w-px bg-primary"></span>
        </div>
        <p id="dj-rehearsal-timing" data-timing class="mt-1 font-mono text-body-sm text-ink-muted">
        </p>
        <BeatgridWeb.PassageScore.result id="dj-rehearsal-score" identify />
        <div class="mt-4 flex flex-wrap items-center gap-3">
          <button
            type="button"
            data-listen
            aria-describedby="dj-rehearse-status"
            disabled
            class="min-h-9 rounded-md border border-primary/40 bg-primary/15 px-3 text-body font-semibold text-ink hover:border-primary disabled:opacity-40"
          >Ouvir no fone</button>
          <button
            type="button"
            data-replay-final
            hidden
            disabled
            aria-describedby="dj-rehearse-status"
            class="min-h-9 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink disabled:opacity-40"
          >Ouvir do início no fone</button>
          <label class="flex items-center gap-2 text-body">
            Fone
            <select data-pan class="h-9 rounded-md border border-white/10 bg-input px-2 text-body">
              <option value="0">Estéreo</option>
              <option value="-1">Só esquerda</option>
              <option value="1">Só direita</option>
            </select>
          </label>
        </div>
        <div class="mt-2 flex flex-wrap items-center gap-x-2 gap-y-1">
          <label for="dj-compare-with" class="text-body text-ink-secondary">Comparar com</label>
          <select
            id="dj-compare-with"
            data-compare-with
            class="h-9 rounded-md border border-white/10 bg-input px-2 text-body"
          >
            <option
              :for={{kind, name, short} <- @kinds}
              value={kind}
              data-short={short}
              selected={kind == "blend"}
              disabled={kind != "blend"}
              hidden={kind != "blend"}
            >
              {name}
            </option>
          </select>
          <button
            type="button"
            data-listen-both
            aria-describedby="dj-rehearse-status"
            aria-controls="dj-heard-differences"
            disabled
            class="min-h-9 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink disabled:opacity-40"
          >Ouvir as duas</button>
        </div>
        <table id="dj-heard-differences" hidden class="mt-3 w-full table-fixed text-left text-body">
          <caption class="pb-1 text-left font-semibold text-ink">Diferenças no fone</caption>
          <thead>
            <tr class="text-ink-secondary">
              <th scope="col" class="w-1/4 py-1 pr-2 font-normal">Leitura</th>
              <th :for={_ <- 1..2} scope="col" class="py-1 pr-2 font-semibold"></th>
            </tr>
          </thead>
          <tbody></tbody>
          <template>
            <tr class="border-t border-white/10 align-top">
              <th scope="row" class="py-1.5 pr-2 font-normal text-ink-secondary"></th>
              <td :for={_ <- 1..2} class="py-1.5 pr-2">
                <span data-value class="tabular-nums"></span>
                <span
                  data-state
                  class="block text-body-sm text-ink-muted data-[state=watch]:text-amber data-[state=poor]:text-coral-soft"
                ></span>
              </td>
            </tr>
          </template>
        </table>
        <section data-cue-assist hidden aria-label="Encaixe da entrada no fone" class="mt-3">
          <div class="flex flex-wrap items-center gap-x-3">
            <span class="text-body font-semibold text-ink">Encaixe da entrada</span>
            <button
              type="button"
              data-cue-check
              class="min-h-9 text-body font-semibold text-primary-soft hover:underline disabled:text-ink-muted aria-disabled:text-ink-muted"
            >Verificar encaixe</button>
            <button
              type="button"
              data-cue-try
              hidden
              class="min-h-9 text-body font-semibold text-primary-soft hover:underline disabled:text-ink-muted"
            >Experimentar ajuste</button>
            <button
              type="button"
              data-cue-restore
              hidden
              class="min-h-9 text-body font-semibold text-primary-soft hover:underline"
            >Restaurar CUE</button>
          </div>
          <p data-cue-note aria-live="polite" tabindex="-1" class="text-body text-ink-muted"></p>
        </section>
        <details class="mt-3 border-y border-white/10 py-2">
          <summary class="booth-feedback cursor-pointer text-body font-semibold text-ink">
            Ajustar no fone
          </summary>
          <p class="mt-2 text-body text-ink-muted">
            Edite a cópia no fone. Ao confirmar, os dois decks usam os ajustes salvos no ponto da passagem.
          </p>
          <p data-sync-hint hidden class="mt-2 text-body text-ink-secondary">
            O SYNC precisa do BPM dos dois decks. Use o pitch para acertar o andamento de ouvido.
          </p>
          <div class="booth-panel mt-3 grid gap-4 sm:grid-cols-2">
            <fieldset
              :for={{side, label} <- [{"out", "Saída"}, {"into", "Entrada"}]}
              data-side={side}
              disabled
              class="disabled:[&_button]:opacity-40 disabled:[&_input]:opacity-40"
            >
              <legend class="text-body font-semibold text-ink">
                {label} · <span data-mix-deck></span>
              </legend>
              <div class="my-2 flex items-center justify-between gap-2">
                <span data-tempo class="font-mono text-body text-ink-secondary"></span>
                <button
                  type="button"
                  data-sync
                  title="Igualar o BPM ao outro deck no fone e manter o CUE."
                  class="min-h-9 rounded-md border border-white/10 px-2 text-body disabled:opacity-40"
                >SYNC</button>
              </div>
              <button
                type="button"
                data-pulse-sync
                hidden
                disabled
                class="mb-2 min-h-9 rounded-md border border-white/10 px-2 py-1 text-left text-body text-ink"
              >
                Ouvir outra contagem
              </button>
              <label
                :for={
                  {key, name, low, high} <- [
                    {"rate", "Pitch", -20, 20},
                    {"filter", "Filtro", -100, 100},
                    {"tone", "Tom (EQ)", -100, 100},
                    {"level", "Volume", 0, 100}
                  ]
                }
                for={"rehearsal-#{side}-#{key}"}
                class="grid grid-cols-[1fr_auto] items-center gap-x-2 py-1 text-body"
              >
                <span>{name}</span><output data-readout={key} class="font-mono text-ink-secondary"></output>
                <input
                  type="range"
                  id={"rehearsal-#{side}-#{key}"}
                  data-mix={key}
                  min={low}
                  max={high}
                  step={if key == "rate", do: "0.1", else: "1"}
                  class="col-span-2 w-full accent-primary"
                />
              </label>
              <label class="mt-2 flex items-center gap-2 text-body">
                <input type="checkbox" data-mix="vinyl" /> Vinil (muda a afinação)
              </label>
              <div
                :if={side == "into"}
                data-cue-manual
                role="group"
                aria-label="Ataque da entrada no fone"
                aria-describedby="dj-cue-offset"
                class="mt-3"
              >
                <div class="flex flex-wrap items-baseline justify-between gap-x-2">
                  <span class="text-body font-semibold text-ink">Ataque da entrada</span>
                  <span
                    id="dj-cue-offset"
                    data-cue-offset
                    class="font-mono text-body-sm tabular-nums text-ink-secondary"
                  ></span>
                </div>
                <div class="mt-1 flex flex-wrap gap-2">
                  <button
                    :for={
                      {step, label} <- [{"earlier", "25 ms mais cedo"}, {"later", "25 ms mais tarde"}]
                    }
                    type="button"
                    data-cue-step={step}
                    disabled
                    class="min-h-9 rounded-md border border-white/10 px-2 text-body text-ink-secondary hover:border-primary/50 disabled:opacity-40 aria-disabled:opacity-40"
                  >{label}</button>
                </div>
              </div>
            </fieldset>
          </div>
          <button
            type="button"
            data-copy-mix
            disabled
            class="mt-3 min-h-9 rounded-md border border-white/10 px-3 text-body disabled:opacity-40"
          >
            Copiar ajustes atuais da cabine
          </button>
        </details>
        <div class="mt-4 flex flex-wrap items-center gap-x-3 gap-y-1">
          <button
            id="dj-rehearsal-arm"
            type="button"
            data-arm
            aria-describedby="dj-rehearse-status"
            disabled
            class="min-h-9 rounded-md border border-primary/40 px-3 text-body font-semibold text-ink hover:border-primary disabled:opacity-40"
          >Armar esta passagem</button>
          <button
            type="button"
            data-select-compared
            hidden
            aria-controls="dj-rehearsal-arm"
            class="min-h-11 text-body font-semibold text-primary-soft hover:underline"
          ></button>
        </div>
      </.rehearsal_dialog>
    </div>
    """
  end

  slot :inner_block, required: true

  defp rehearsal_dialog(assigns) do
    ~H"""
    <dialog
      id="dj-rehearse-dialog"
      aria-labelledby="dj-rehearse-title"
      class="booth-sheet fixed inset-0 m-auto hidden max-h-[90dvh] w-[min(94vw,40rem)] flex-col overflow-hidden rounded-xl border border-white/10 bg-surface text-ink shadow-[var(--shadow-elevated)] open:flex backdrop:bg-black/70"
    >
      <header class="flex shrink-0 items-center justify-between gap-3 border-b border-white/8 px-4 py-1 sm:px-5">
        <div class="min-w-0 py-2">
          <h2 id="dj-rehearse-title" class="text-heading font-semibold">Ensaiar a próxima</h2>
          <p
            id="dj-rehearse-status"
            role="status"
            class="mt-1 text-body text-ink-secondary empty:hidden"
          >
          </p>
        </div>
        <button
          type="button"
          data-close
          aria-label="Fechar ensaio"
          class="booth-feedback booth-press grid size-11 shrink-0 place-items-center rounded-md text-ink-secondary hover:bg-input hover:text-ink"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </header>
      <div class="min-h-0 overflow-y-auto overscroll-contain px-4 pt-3 pb-5 sm:px-5">
        <p class="text-body text-ink-muted">Compare a mesma entrada com as faixas dos decks.</p>
        {render_slot(@inner_block)}
      </div>
    </dialog>
    """
  end
end
