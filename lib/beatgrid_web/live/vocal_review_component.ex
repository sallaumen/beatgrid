defmodule BeatgridWeb.VocalReviewComponent do
  @moduledoc "Track-local review of machine-transcribed lines before saving manual vocal markers."
  use BeatgridWeb, :live_component
  import BeatgridWeb.UI.Format, only: [timecode: 1]

  alias Beatgrid.Library.{Marker, Tracks}
  alias Beatgrid.{Lyrics, VocalReview}
  alias Phoenix.LiveView.JS

  @impl true
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         poll: nil,
         feedback: nil,
         editing: nil,
         draft: nil,
         edit_error: nil,
         refocus: nil
       )}

  @impl true
  def update(%{poll: true}, socket) do
    {:ok, socket |> assign(poll: nil) |> refresh()}
  end

  def update(%{track: track} = assigns, socket) do
    markers = Marker.vocal_labels(track.cue_points || [])
    feedback = if socket.assigns[:markers] == markers, do: socket.assigns.feedback
    {:ok, socket |> assign(assigns) |> assign(markers: markers, feedback: feedback) |> refresh()}
  end

  defp refresh(socket) do
    status = VocalReview.status(socket.assigns.track)
    socket = assign(socket, status: status)

    if connected?(socket) and status == :running and is_nil(socket.assigns.poll) do
      assign(socket, poll: send_update_after(socket.assigns.myself, [poll: true], 1_500))
    else
      socket
    end
  end

  @impl true
  def handle_event("transcribe_voice", _params, socket) do
    case VocalReview.enqueue(socket.assigns.track) do
      {:ok, _} -> {:noreply, socket |> assign(feedback: nil) |> refresh()}
      {:error, error} -> {:noreply, assign(socket, feedback: message(error))}
    end
  end

  def handle_event("confirm_vocal_line", params, socket) do
    with {:ok, ms} <- Marker.parse_position(params["ms"]),
         label when is_binary(label) <- params["label"],
         {:ok, track} <- VocalReview.confirm(socket.assigns.track, ms, label, origin: :user) do
      markers = Marker.vocal_labels(track.cue_points || [])

      {:noreply,
       assign(socket, track: track, markers: markers, feedback: "Marcador vocal confirmado.")}
    else
      {:error, error} ->
        {:noreply, socket |> refresh() |> assign(feedback: message(error))}

      _ ->
        {:noreply,
         assign(socket, feedback: "Trecho inválido. Selecione uma linha da transcrição.")}
    end
  end

  def handle_event("edit_vocal_line", %{"ms" => ms}, socket) do
    case Marker.parse_position(ms) do
      {:ok, ms} ->
        {:noreply, assign(socket, editing: ms, draft: nil, edit_error: nil, refocus: nil)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_vocal_line", _params, socket), do: {:noreply, close_editor(socket)}

  def handle_event("correct_vocal_line", params, socket) do
    with {:ok, ms} <- Marker.parse_position(params["ms"]),
         label when is_binary(label) <- params["label"],
         {:ok, _} <- Lyrics.correct_line(socket.assigns.track, ms, label, origin: :user) do
      # The parent reloads the track on its own; reading the cues here keeps this
      # message from being cleared as "markers changed under the DJ".
      markers = current_markers(socket.assigns.track)

      feedback =
        if markers == socket.assigns.markers,
          do: "Frase corrigida.",
          else: "Frase corrigida. O marcador vocal desta posição acompanhou."

      {:noreply,
       socket |> close_editor() |> assign(markers: markers, feedback: feedback) |> refresh()}
    else
      {:error, %{code: :invalid_line} = error} ->
        # The refused words stay in the field: a long phrase is trimmed, not retyped.
        {:noreply, assign(socket, draft: params["label"], edit_error: message(error))}

      {:error, error} ->
        {:noreply, socket |> close_editor() |> refresh() |> assign(feedback: message(error))}

      _ ->
        {:noreply,
         assign(socket, feedback: "Trecho inválido. Selecione uma linha da transcrição.")}
    end
  end

  defp close_editor(socket),
    do: assign(socket, editing: nil, draft: nil, edit_error: nil, refocus: socket.assigns.editing)

  defp current_markers(track) do
    case Tracks.get(track.id) do
      nil -> %{}
      fresh -> Marker.vocal_labels(fresh.cue_points || [])
    end
  end

  defp message(%{code: code}) when code in [:file_missing, :missing_audio],
    do: "Arquivo de áudio indisponível."

  defp message(%{code: :missing_model}),
    do: "Modelo de voz indisponível. Confira a configuração local do Whisper."

  defp message(%{code: :missing_executable}),
    do: "Ferramenta de transcrição indisponível. Confira a instalação do Whisper e do FFmpeg."

  defp message(%{code: :track_too_long}), do: "A transcrição aceita faixas de até 30 minutos."
  defp message(%{code: :decode_failed}), do: "Não foi possível ler o áudio desta faixa."
  defp message(%{code: :timeout}), do: "A transcrição excedeu o tempo de processamento."

  defp message(%{code: :preview_changed}),
    do: "A transcrição mudou. Atualize e revise o trecho novamente."

  defp message(%{code: :marker_conflict}), do: "Já existe um marcador nessa posição."

  defp message(%{code: :preview_unavailable}),
    do: "A transcrição expirou. Transcreva a faixa novamente."

  defp message(%{code: :enqueue_failed}), do: "Não foi possível iniciar a transcrição."
  defp message(%{message: message}) when is_binary(message), do: message

  defp request_label(:idle), do: "Transcrever"
  defp request_label({:error, _}), do: "Tentar novamente"
  defp request_label({:ready, _}), do: "Transcrever novamente"

  defp line_status(nil, _label), do: :pending

  defp line_status(labels, label), do: if(label in labels, do: :confirmed, else: :occupied)

  @impl true
  def render(assigns) do
    ~H"""
    <section
      id="track-vocal-review"
      aria-labelledby="track-vocal-heading"
      class="mt-4 border-t border-white/10 pt-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h3 id="track-vocal-heading" class="text-body font-semibold text-ink">Transcrição vocal</h3>
        <button
          :if={@status != :running}
          type="button"
          phx-click="transcribe_voice"
          phx-target={@myself}
          phx-disable-with="Solicitando…"
          class="min-h-7 rounded-md border border-white/10 bg-input px-2.5 text-body-sm font-semibold text-ink-secondary hover:text-ink"
        >
          {request_label(@status)}
        </button>
      </div>
      <p class="mt-1 text-body-sm text-ink-muted">
        Reconhecimento de voz local. Confira as palavras no áudio e corrija o que ele ouviu errado antes de marcar.
      </p>
      <p role="status" class="mt-1 text-body-sm text-ink-secondary">
        <%= case @status do %>
          <% :running -> %>
            Aguardando a transcrição da faixa…
          <% {:error, error} -> %>
            {message(error)}
          <% {:ready, []} -> %>
            Nenhuma frase reconhecida nesta faixa.
          <% _ -> %>
        <% end %>
      </p>
      <%= case @status do %>
        <% {:ready, [_ | _] = lines} -> %>
          <details id="track-vocal-lines" phx-mounted={JS.ignore_attributes("open")} class="mt-2">
            <summary class="w-fit cursor-pointer rounded-sm py-1 text-body-sm font-semibold text-primary-soft">
              Revisar trechos <span class="font-mono text-caption">({length(lines)})</span>
            </summary>
            <ol
              aria-label="Trechos reconhecidos"
              class="mt-1 max-h-64 overflow-y-auto overscroll-contain"
            >
              <li
                :for={line <- lines}
                id={"track-vocal-line-#{line["ms"]}"}
                class="flex items-baseline gap-2 border-t border-white/6 py-1.5 text-body-sm"
              >
                <button
                  type="button"
                  phx-click={
                    JS.dispatch("beatgrid:play",
                      to: "#player-audio",
                      detail: %{id: @track.id, src: ~p"/audio/#{@track.id}", at_ms: line["ms"]}
                    )
                  }
                  aria-label={"Ouvir a partir de #{timecode(line["ms"])}: #{line["label"]}"}
                  title="Ouvir a partir deste ponto"
                  class="inline-flex min-h-7 shrink-0 items-center gap-1 rounded-sm px-1 font-mono text-primary-soft hover:underline focus-visible:-outline-offset-2"
                >
                  <span class="hero-play-mini size-3" aria-hidden="true"></span>
                  {timecode(line["ms"])}
                </button>
                <%= if @editing == line["ms"] do %>
                  <form
                    id={"track-vocal-edit-#{line["ms"]}"}
                    phx-submit="correct_vocal_line"
                    phx-target={@myself}
                    class="flex min-w-0 flex-1 flex-wrap items-center gap-1.5"
                  >
                    <input type="hidden" name="ms" value={line["ms"]} />
                    <input
                      id={"track-vocal-edit-label-#{line["ms"]}"}
                      type="text"
                      name="label"
                      value={@draft || line["label"]}
                      maxlength="240"
                      autocomplete="off"
                      spellcheck="true"
                      lang="pt-BR"
                      aria-label={"Frase cantada em #{timecode(line["ms"])}"}
                      aria-invalid={@edit_error && "true"}
                      aria-describedby={@edit_error && "track-vocal-edit-error-#{line["ms"]}"}
                      title="Enter salva, Esc cancela"
                      phx-mounted={JS.focus()}
                      phx-keydown="cancel_vocal_line"
                      phx-key="Escape"
                      phx-target={@myself}
                      class={[
                        "min-w-40 flex-1 rounded-md border bg-input px-2 py-1 text-body-sm text-ink",
                        if(@edit_error, do: "border-coral/50", else: "border-white/10")
                      ]}
                    />
                    <span class="flex shrink-0 gap-1.5">
                      <button
                        type="submit"
                        phx-disable-with="Salvando…"
                        class="min-h-7 shrink-0 rounded-md border border-white/10 bg-input px-2 font-semibold text-ink-secondary hover:text-ink"
                      >
                        Salvar
                      </button>
                      <button
                        type="button"
                        phx-click="cancel_vocal_line"
                        phx-target={@myself}
                        class="min-h-7 shrink-0 rounded-md px-2 font-medium text-ink-muted hover:text-ink"
                      >
                        Cancelar
                      </button>
                    </span>
                    <p
                      :if={@edit_error}
                      id={"track-vocal-edit-error-#{line["ms"]}"}
                      role="alert"
                      class="w-full text-body-sm text-coral"
                    >
                      {@edit_error}
                    </p>
                  </form>
                <% else %>
                  <span class="min-w-0 flex-1 break-words text-ink">
                    {line["label"]}
                    <span
                      :if={line["edited"]}
                      title="Corrigida por você. Uma nova transcrição mantém este texto."
                      class="ml-1 text-caption text-ink-muted"
                    >
                      editado
                    </span>
                  </span>
                  <button
                    type="button"
                    id={"track-vocal-edit-open-#{line["ms"]}"}
                    phx-click="edit_vocal_line"
                    phx-value-ms={line["ms"]}
                    phx-target={@myself}
                    phx-mounted={@refocus == line["ms"] && JS.focus()}
                    aria-label={"Corrigir a frase em #{timecode(line["ms"])}: #{line["label"]}"}
                    title="Corrigir a frase"
                    class="grid size-7 shrink-0 place-items-center self-center rounded-sm text-ink-muted hover:bg-white/5 hover:text-ink focus-visible:-outline-offset-2"
                  >
                    <span class="hero-pencil-mini size-3.5" aria-hidden="true"></span>
                  </button>
                  <%= case line_status(@markers[line["ms"]], line["label"]) do %>
                    <% :pending -> %>
                      <button
                        type="button"
                        phx-target={@myself}
                        phx-click="confirm_vocal_line"
                        phx-value-ms={line["ms"]}
                        phx-value-label={line["label"]}
                        aria-label={"Confirmar marcador vocal em #{timecode(line["ms"])}: #{line["label"]}"}
                        phx-disable-with="Confirmando…"
                        class="min-h-7 shrink-0 rounded-md border border-white/10 px-2 font-medium text-ink-secondary hover:text-ink focus-visible:-outline-offset-2"
                      >
                        Confirmar
                      </button>
                    <% :confirmed -> %>
                      <span class="text-caption text-green">Confirmado</span>
                    <% :occupied -> %>
                      <span class="text-caption text-ink-muted">Outra frase marcada</span>
                  <% end %>
                <% end %>
              </li>
            </ol>
          </details>
        <% _ -> %>
      <% end %>
      <p :if={@feedback} role="status" class="mt-2 text-body-sm text-ink-secondary">{@feedback}</p>
    </section>
    """
  end
end
