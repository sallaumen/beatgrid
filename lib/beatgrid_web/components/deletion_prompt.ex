defmodule BeatgridWeb.DeletionPrompt do
  @moduledoc "One pending permanent deletion, initially focused on Cancel."
  use BeatgridWeb, :html

  @spec error_message(term()) :: String.t()
  def error_message(:outside_root),
    do: "O caminho contém um link ou sai da biblioteca. Confira a pasta da faixa."

  def error_message(reason) when reason in [:source_missing, :source_changed],
    do: "Nada foi apagado: a faixa ou o arquivo mudou agora há pouco. Confira e tente de novo."

  def error_message(:different_take),
    do:
      "Nada foi apagado: este arquivo não é o que o app guardou para esta faixa e pode ser outra gravação. Para apagar, confira na pasta. Para só tirar da biblioteca, use a quarentena."

  def error_message(_reason), do: "Não foi possível apagar a faixa."

  defp consequence(%{file: :absent}),
    do: "O arquivo não foi encontrado. Só o registro será apagado. Isso não tem volta."

  defp consequence(%{recognized?: false}),
    do:
      "O app não reconhece este arquivo. Ele pode ter mudado em outro programa ou ser outra gravação. Ouça antes de apagar: não tem volta."

  defp consequence(_prompt), do: "O arquivo sai do disco e não tem volta."

  attr :prompt, :map, required: true
  attr :event, :string, required: true

  def dialog(assigns) do
    ~H"""
    <div
      id={"delete-warning-#{@prompt.token}"}
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4"
      phx-window-keydown="cancel_delete"
      phx-key="Escape"
      phx-remove={JS.focus(to: "#prepare-delete-#{@prompt.id}")}
    >
      <.focus_wrap
        id="delete-warning"
        role="alertdialog"
        aria-modal="true"
        aria-labelledby="delete-question"
        aria-describedby="delete-credit delete-path delete-consequence"
        phx-mounted={JS.focus(to: "#cancel-delete")}
        class="max-h-[85vh] w-full max-w-md overflow-y-auto rounded-lg border border-white/10 bg-surface p-5"
      >
        <h2 id="delete-question" class="[overflow-wrap:anywhere] text-heading font-semibold text-ink">
          {if @prompt.title in [nil, ""],
            do: "Apagar esta faixa de vez?",
            else: "Apagar “#{@prompt.title}” de vez?"}
        </h2>
        <p id="delete-credit" class="text-body-lg text-ink-secondary [overflow-wrap:anywhere]">
          {@prompt.artist}
        </p>
        <p
          id="delete-path"
          class="mt-2 text-body-sm font-mono text-ink-muted [overflow-wrap:anywhere]"
        >
          {@prompt.rel_path}
        </p>
        <p id="delete-consequence" class="mt-2 text-body text-ink-secondary">
          {consequence(@prompt)}
        </p>
        <div class="mt-5 flex flex-wrap justify-end gap-3">
          <button
            type="button"
            id="cancel-delete"
            phx-click="cancel_delete"
            class="min-h-11 rounded-md border border-white/10 bg-input px-3 text-body font-semibold text-ink-secondary hover:text-ink"
          >
            Cancelar
          </button>
          <button
            type="button"
            phx-click={@event}
            phx-value-id={@prompt.id}
            phx-value-token={@prompt.token}
            phx-disable-with="Conferindo…"
            class="min-h-11 rounded-md border border-coral/40 bg-coral/10 px-3 text-body font-semibold text-coral-soft hover:bg-coral/20"
          >
            Apagar definitivamente
          </button>
        </div>
      </.focus_wrap>
    </div>
    """
  end
end
