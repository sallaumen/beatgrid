defmodule BeatgridWeb.ChorusReviewComponent do
  @moduledoc "Auditions the lead-in to an editable chorus boundary in the global player."
  use BeatgridWeb, :live_component
  import BeatgridWeb.UI.Format, only: [timecode: 1]
  alias Beatgrid.Library.Marker
  alias Beatgrid.Markers.ChorusReview
  alias Phoenix.LiveView.JS

  @impl true
  def mount(socket), do: {:ok, assign(socket, expected: nil, position: "", feedback: nil)}

  @impl true
  def update(%{track: track} = assigns, socket) do
    cues = Enum.filter(track.cue_points || [], &(Marker.type(&1) == "cue"))
    {:ok, socket |> assign(assigns) |> assign(cues: cues)}
  end

  @impl true
  def handle_event("choose", %{"candidate" => ""}, socket),
    do: {:noreply, assign(socket, expected: nil, position: "", feedback: nil)}

  def handle_event("choose", %{"candidate" => key}, socket) do
    matches =
      Enum.filter(
        socket.assigns.cues,
        &(Marker.edit_key(&1) == key or to_string(&1["ms"]) == key)
      )

    case matches do
      [point] ->
        {:noreply,
         assign(socket, expected: point, position: timecode(point["ms"]), feedback: nil)}

      _ ->
        {:noreply,
         assign(socket, position: "", feedback: "O marcador mudou. Escolha o ponto novamente.")}
    end
  end

  def handle_event("edit", %{"position" => text}, socket),
    do: {:noreply, assign(socket, position: text, feedback: nil)}

  def handle_event("confirm", %{"position" => text}, socket) do
    %{track: track, expected: expected} = socket.assigns

    with ms when is_integer(ms) <- parse_time(text),
         {:ok, updated} <- ChorusReview.confirm(track, expected, ms, origin: :user) do
      point = Enum.find(updated.cue_points, &(&1["role"] == "chorus" and &1["ms"] == ms))

      {:noreply,
       assign(socket,
         expected: point,
         position: timecode(ms),
         feedback: "Refrão confirmado em #{timecode(ms)}."
       )}
    else
      nil -> {:noreply, assign(socket, feedback: "Use minutos e segundos, como 0:37,250.")}
      {:error, error} -> {:noreply, assign(socket, feedback: error.message)}
    end
  end

  defp parse_time(text) when is_binary(text) and byte_size(text) <= 12 do
    case Regex.run(~r/\A(\d{1,3}):([0-5]\d)(?:[,.](\d{1,3}))?\z/, String.trim(text),
           capture: :all_but_first
         ) do
      [min, sec | rest] ->
        frac = rest |> List.first("") |> String.pad_trailing(3, "0")
        (String.to_integer(min) * 60 + String.to_integer(sec)) * 1000 + String.to_integer(frac)

      _ ->
        nil
    end
  end

  defp parse_time(_), do: nil

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :ms, parse_time(assigns.position))

    ~H"""
    <details
      id="chorus-review"
      phx-mounted={JS.ignore_attributes("open")}
      class="mt-3 border-t border-white/10 pt-2"
    >
      <summary class="cursor-pointer text-body font-semibold text-ink-secondary">
        Conferir início do refrão
      </summary>
      <div class="mt-2 flex flex-col gap-2">
        <form id="chorus-select" phx-change="choose" phx-target={@myself}>
          <label class="text-caption text-ink-muted" for="chorus-candidate">Ponto de partida</label>
          <select
            id="chorus-candidate"
            name="candidate"
            class="w-full rounded-sm bg-input px-2 py-1 text-body text-ink"
          >
            <option value="" selected={is_nil(@expected)}>Marcar um novo início</option>
            <option
              :for={cue <- @cues}
              value={Marker.edit_key(cue)}
              data-ms={cue["ms"]}
              selected={cue == @expected}
            >
              {timecode(cue["ms"])} · {cue["label"] || "CUE"}
            </option>
          </select>
        </form>
        <form
          id="chorus-time"
          phx-change="edit"
          phx-submit="confirm"
          phx-target={@myself}
          class="flex flex-wrap items-end gap-2"
        >
          <label class="text-caption text-ink-muted" for="chorus-position">
            Início do refrão
            <input
              id="chorus-position"
              name="position"
              value={@position}
              placeholder="0:37,250"
              maxlength="12"
              autocomplete="off"
              class="block w-24 rounded-sm bg-input px-2 py-1 font-mono text-body text-ink"
            />
          </label>
          <button
            type="button"
            id="chorus-capture"
            data-track-id={@track.id}
            disabled
            phx-click={
              JS.dispatch("beatgrid:capture-chorus",
                to: "#player-audio",
                detail: %{track_id: @track.id}
              )
            }
            title="Use a posição desta faixa no player"
            class="rounded-sm px-2 py-1 text-body text-ink-secondary disabled:opacity-40"
          >Posição do player</button>
          <button
            type="button"
            id="chorus-listen"
            disabled={is_nil(@ms)}
            phx-click={
              JS.dispatch("beatgrid:play",
                to: "#player-audio",
                detail: %{
                  id: @track.id,
                  src: ~p"/audio/#{@track.id}",
                  at_ms: max((@ms || 0) - 4_000, 0)
                }
              )
            }
            class="rounded-sm px-2 py-1 text-body text-ink-secondary disabled:opacity-40"
          >Ouvir 4 s antes</button>
          <button
            type="submit"
            disabled={is_nil(@ms)}
            class="rounded-sm bg-surface-2 px-2 py-1 text-body font-semibold text-primary-soft disabled:opacity-40"
          >Confirmar refrão</button>
        </form>
        <p :if={@feedback} role="status" class="text-caption text-ink-secondary">{@feedback}</p>
      </div>
    </details>
    """
  end
end
