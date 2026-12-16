defmodule BeatgridWeb.RecordOpening do
  @moduledoc "YouTube attribution and the non-destructive opening comparison."
  use BeatgridWeb, :html
  alias Beatgrid.Library.MusicalOpening
  alias Beatgrid.Markers.OpeningReview

  attr :track, :map, required: true

  def source(assigns) do
    ~H"""
    <svg
      :if={MusicalOpening.youtube?(@track)}
      role="img"
      aria-label="YouTube"
      viewBox="0 0 24 18"
      class="inline-block h-3 w-4 shrink-0 align-middle text-coral"
    >
      <title>Origem YouTube</title>
      <rect x="0" y="1" width="24" height="16" rx="4" fill="currentColor" />
      <path d="M10 5v8l7-4z" class="fill-deep" />
    </svg>
    """
  end

  attr :track, :map, required: true

  def bench(assigns) do
    assigns =
      assign(assigns,
        info: MusicalOpening.info(assigns.track),
        editable: OpeningReview.editable?(assigns.track),
        key: OpeningReview.key(assigns.track)
      )

    ~H"""
    <div id="opening-review" class="mt-3 space-y-2 border-y border-white/10 py-3 text-body">
      <div class="flex flex-wrap items-center gap-2">
        <.source track={@track} />
        <strong>Entrada musical</strong>
        <span class="font-mono text-ink-secondary">{summary(@info)}</span>
        <span :if={@info.beat_ms} class="text-body-sm text-ink-muted">
          Batida após {if @info.confidence == :review, do: "a sugestão", else: "a entrada"}
          <span class="font-mono">{seconds(@info.beat_ms)} s</span>
        </span>
      </div>
      <p class="text-ink-secondary">{description(@info)}</p>
      <div class="flex flex-wrap items-center gap-2">
        <button
          :for={{id, action, label} <- controls(@info, @editable)}
          id={"opening-#{id}"}
          type="button"
          phx-click="opening_choice"
          phx-value-action={action}
          phx-value-key={@key}
          class="booth-feedback rounded-md border border-white/10 bg-input px-3 py-2 font-medium text-ink hover:border-primary"
        >
          {label}
        </button>
      </div>
      <form
        :if={@editable}
        id="opening-adjust"
        phx-submit="opening_adjust"
        class="flex flex-wrap items-center gap-2"
      >
        <input type="hidden" name="key" value={@key} />
        <label for="opening-seconds">Início em segundos</label>
        <input
          id="opening-seconds"
          name="seconds"
          inputmode="decimal"
          required
          maxlength="12"
          value={seconds(@info.suggested_ms || @info.start_ms)}
          class="w-24 rounded-md border border-white/10 bg-input px-2 py-2 font-mono"
        />
        <button
          type="submit"
          class="booth-feedback rounded-md bg-primary-deep px-3 py-2 font-semibold text-white"
        >
          Guardar entrada
        </button>
      </form>
      <p :if={!@editable} class="text-ink-muted">Ajuste a entrada manual na lista de marcadores.</p>
    </div>
    """
  end

  defp controls(info, editable) do
    can_choose = info.suggested_ms && editable

    [
      {"original", "original", "Ouvir original"},
      auto_preview(info),
      if(info.suggested_ms || info.start_ms > 0,
        do:
          {"listen", "listen",
           if(info.confidence == :review, do: "Ouvir sugestão", else: "Ouvir entrada")}
      ),
      if(can_choose, do: {"accept", "accept", "Usar sugestão"}),
      if(can_choose, do: {"reject", "reject", "Manter original"}),
      if(info.confidence == :manual and editable, do: {"reset", "reset", "Voltar à análise"})
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp auto_preview(%{confidence: :review, start_ms: ms}) when ms > 0,
    do: {"auto", "auto", "Ouvir Auto"}

  defp auto_preview(_), do: nil

  def summary(%{confidence: :manual, start_ms: ms}), do: "Manual · #{seconds(ms)} s"
  def summary(%{confidence: :high, start_ms: ms}), do: "Pula #{seconds(ms)} s"

  def summary(%{confidence: :review, start_ms: start, suggested_ms: ms}) when start > 0,
    do: "Pula #{seconds(start)} s · Conferir #{seconds(ms)} s"

  def summary(%{confidence: :review, suggested_ms: ms}), do: "Conferir · #{seconds(ms)} s"
  def summary(_), do: "Original"

  def description(%{confidence: :review, start_ms: ms, reason: why}) when ms > 0 do
    warning =
      if why == :voice, do: "Há voz antes da sugestão.", else: "O ritmo muda depois de uma pausa."

    "O Auto pula só o silêncio hachurado. #{warning} A linha tracejada é uma sugestão."
  end

  def description(info), do: reason(info.reason)

  def reason(:manual), do: "Vale sua marca, mesmo depois de detectar de novo."

  def reason(:video),
    do:
      "O Auto detectou uma abertura longa de vídeo antes da música. Compare com o original ou ajuste a entrada."

  def reason(:silence), do: "Silêncio inicial. O Auto preserva uma margem antes do primeiro som."

  def reason(:change),
    do: "O ritmo muda depois de uma pausa. O Auto mantém o original até você conferir."

  def reason(:voice), do: "Há voz marcada antes deste ponto. O Auto mantém o original."
  def reason(:original), do: "Sem separação segura para pular a abertura."

  def reason(:unmeasured),
    do: "Use Detectar para analisar esta gravação. Por enquanto, toca do início."

  defp seconds(ms),
    do: :erlang.float_to_binary(ms / 1000, [:compact, decimals: 3]) |> String.replace(".", ",")
end
