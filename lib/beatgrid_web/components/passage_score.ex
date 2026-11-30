defmodule BeatgridWeb.PassageScore do
  @moduledoc "Presentation for a transition measured from a rehearsal or the program output."
  use BeatgridWeb, :html

  attr :id, :string, required: true
  attr :compare, :boolean, default: false
  attr :identify, :boolean, default: false
  attr :title, :string, default: "Nota da passagem"

  @doc "Renders the measurement panel and its persistent announcement target."
  def result(assigns) do
    ~H"""
    <div id={@id} phx-update="ignore" class="@container">
      <section
        hidden
        data-score-panel
        aria-labelledby={"#{@id}-title"}
        class="mt-3 border-y border-white/10 py-3"
      >
        <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
          <h3 id={"#{@id}-title"} class="text-body-lg font-semibold" data-score-title>{@title}</h3>
          <p data-score-total hidden class="flex items-baseline gap-1 font-mono">
            <span data-score-readable class="sr-only"></span>
            <span
              data-score-number
              aria-hidden="true"
              class="text-title font-semibold leading-none tabular-nums"
            ></span>
            <span data-score-scale aria-hidden="true" class="text-body text-ink-muted">/100</span>
          </p>
        </div>
        <div data-score-ruler hidden aria-hidden="true" class="passage-ruler">
          <span>0</span>
          <span class="passage-ruler-track">
            <span data-score-mark class="passage-ruler-mark"></span>
            <span data-score-benchmark hidden class="passage-ruler-benchmark"></span>
          </span>
          <span>100</span>
        </div>
        <p data-score-delta hidden class="mt-1 text-body font-medium text-ink"></p>
        <p
          :if={@compare or @identify}
          data-score-pair
          hidden
          class="mt-1 break-words text-body text-ink-secondary"
        >
        </p>
        <p data-score-summary class="mt-1 text-body text-ink-secondary"></p>
        <p data-score-practice hidden class="mt-1 text-body text-ink"></p>
        <dl data-score-metrics hidden class="mt-3 grid gap-x-3 gap-y-2 @md:grid-cols-3"></dl>
        <details :if={@compare} data-score-reference hidden class="mt-2">
          <summary
            data-score-reference-label
            class="cursor-pointer py-1.5 text-body font-semibold text-ink-secondary"
          >
          </summary>
          <dl data-score-reference-metrics class="mt-1 grid gap-x-3 gap-y-2 @md:grid-cols-3"></dl>
        </details>
      </section>
      <p data-score-announce aria-live="polite" aria-atomic="true" class="sr-only"></p>
      <template data-score-template>
        <div class="grid min-w-0 items-baseline gap-x-2 border-t border-white/8 pt-1.5 @2xs:grid-cols-2 @md:block">
          <dt data-reading-label class="text-body-sm font-medium text-ink-muted"></dt>
          <dd class="flex min-w-0 flex-wrap items-baseline gap-x-2 @2xs:justify-end @md:justify-start">
            <span data-reading-value class="font-mono text-body tabular-nums"></span>
            <span
              data-reading-state
              class="text-body-sm text-ink-muted data-[state=good]:text-green data-[state=watch]:text-amber data-[state=poor]:text-coral-soft"
            ></span>
          </dd>
        </div>
      </template>
    </div>
    """
  end
end
