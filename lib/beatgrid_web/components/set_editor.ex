defmodule BeatgridWeb.SetEditor do
  @moduledoc "Controls for editing a running order and merging saved sets."
  use BeatgridWeb, :html

  alias BeatgridWeb.SetChoices

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp group(assigns) do
    ~H"""
    <div role="group" aria-label={@label} class="grid gap-1">
      <span class="text-caption font-semibold text-ink-muted">{@label}</span>
      <div class="flex flex-wrap items-center gap-2">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  attr :set, :map, required: true
  attr :sets, :list, required: true
  attr :entries, :list, required: true
  attr :details, :map, required: true
  attr :busy?, :boolean, required: true

  def tools(assigns) do
    assigns =
      assign(assigns,
        multiple?: match?([_, _ | _], assigns.entries),
        other_sets: Enum.reject(assigns.sets, &(&1.id == assigns.set.id))
      )

    ~H"""
    <details id={"set-tools-#{@set.id}"} class="min-w-0 open:basis-full">
      <summary class="booth-feedback w-fit cursor-pointer rounded-md border border-white/10 bg-input px-3 py-1.5 text-body-sm font-semibold text-primary-soft hover:text-ink">
        Mais
      </summary>
      <div class="booth-panel mt-1 space-y-2 border-t border-white/8 py-2">
        <div class="flex flex-wrap items-start gap-x-6 gap-y-2">
          <.group :if={@multiple?} label="Ordem">
            <button
              type="button"
              phx-click={JS.focus(to: "#set-position-#{hd(@entries).track.id}")}
              class="rounded-md bg-input px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >
              Ajustar ordem
            </button>
            <button
              phx-click="remix"
              phx-value-set_id={@set.id}
              disabled={@busy?}
              class="rounded-md border border-white/10 bg-input px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink disabled:opacity-40"
              title="Reordena as mesmas faixas em trios e recalcula as passagens"
            >
              Remixar
            </button>
            <button
              phx-click="connect_all"
              phx-value-set_id={@set.id}
              class="rounded-md border border-white/10 bg-input px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink"
              title="Conectar todas as faixas com transições sugeridas (BPM/marcadores)"
            >
              Conectar todas
            </button>
          </.group>
          <.group label="Preparar">
            <button
              phx-click="transcribe_lyrics"
              disabled={@entries == []}
              class="rounded-md border border-white/10 px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink disabled:opacity-40"
              title="Transcreve com o Whisper local as letras das faixas sem letra, para aparecerem na cabine"
            >
              Transcrever letras
            </button>
          </.group>
          <.group label="Arquivo">
            <button
              phx-click="duplicate_set"
              phx-value-id={@set.id}
              class="rounded-md border border-white/10 px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink"
              title="Criar uma cópia com as faixas deste set"
            >
              Duplicar set
            </button>
            <button
              phx-click="export"
              disabled={@entries == []}
              class="rounded-md border border-white/10 px-3 py-1.5 text-body-sm font-semibold text-ink-secondary disabled:opacity-40"
            >
              Exportar M3U
            </button>
          </.group>
          <button
            phx-click="delete_set"
            phx-value-id={@set.id}
            data-confirm="Excluir este set?"
            class="ml-auto self-end rounded-md px-3 py-1.5 text-body-sm font-semibold text-coral-soft hover:text-coral"
          >
            Excluir set
          </button>
        </div>
        <form
          id="set-merge"
          phx-submit="merge_sets"
          class="flex flex-wrap items-end gap-x-2 gap-y-1"
        >
          <input type="hidden" name="set_id" value={@set.id} />
          <label class="min-w-0 max-w-full text-caption text-ink-muted">
            Agrupar com outro set
            <select
              name="other_id"
              disabled={@other_sets == []}
              required
              aria-describedby="set-merge-hint"
              class="mt-1 block h-8 w-full max-w-80 rounded-md border border-white/10 bg-input px-2 text-body-sm text-ink"
            >
              <option value="">
                {if @other_sets == [], do: "Nenhum outro set", else: "Escolha o segundo set"}
              </option>
              <option :for={other <- @other_sets} value={other.id}>
                {SetChoices.label(other, @details)}
              </option>
            </select>
          </label>
          <button
            type="submit"
            disabled={@busy? or @other_sets == []}
            class="rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white disabled:opacity-40"
          >
            Mesclar em novo set
          </button>
          <p id="set-merge-hint" class="w-full text-caption text-ink-muted">
            <%= if @other_sets == [] do %>
              Crie outro set para poder agrupar as faixas dos dois.
            <% else %>
              Reordena as faixas dos dois sets em trios. Gravações em comum entram uma vez.
            <% end %>
          </p>
        </form>
      </div>
    </details>
    """
  end
end
