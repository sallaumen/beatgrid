defmodule BeatgridWeb.BoothTracks do
  @moduledoc """
  Track lists and recording identity presentation in the DJ booth.

  The function components accept the LiveView's current display data and emit
  its existing browse, search and deck-load commands. DiscotecagemLive owns
  every event, the selected tracks and the playback state.
  """
  use BeatgridWeb, :html
  alias BeatgridWeb.RecordOpening

  import BeatgridWeb.UI

  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library
  import Beatgrid.Library.Track, only: [playback_id: 1]
  alias BeatgridWeb.BoothLibrary

  attr :track, :map, required: true
  attr :class, :string, default: ""

  @doc "Renders the full path for distinguishing versions of a recording."
  def version_path(assigns) do
    ~H"""
    <p
      data-version-path
      class={[
        "min-w-0 break-words font-mono text-body-sm leading-tight text-ink-secondary [overflow-wrap:anywhere]",
        @class
      ]}
    >
      {@track.rel_path}
    </p>
    """
  end

  attr :track, :map, required: true

  attr :set_id, :string, default: nil
  attr :emphasis, :boolean, default: false
  attr :in_row, :boolean, default: false

  @doc "Opens the recording identity in a separate tab without leaving the booth."
  def booth_track_link(assigns) do
    ~H"""
    <.link
      draggable={if @in_row, do: "false"}
      href={booth_track_path(@track.id, @set_id)}
      target="_blank"
      rel="noopener"
      aria-label={"Abrir ficha de #{@track.tag_title || @track.filename} — #{@track.rel_path} em outra aba"}
      class={[
        "block min-w-0 break-words leading-tight text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]",
        if(@emphasis, do: "text-body-lg font-semibold", else: "text-body-lg font-medium")
      ]}
    >
      <RecordOpening.source track={@track} />
      <span data-drag-title>{@track.tag_title || @track.filename}</span>
      <.icon name="hero-arrow-top-right-on-square" class="inline-block size-3 text-ink-muted" />
    </.link>
    """
  end

  defp booth_track_path(id, nil), do: ~p"/track/#{id}"
  defp booth_track_path(id, set_id), do: ~p"/track/#{id}?#{%{set_id: set_id}}"

  attr :track_id, :string, required: true
  attr :deck_ids, :list, default: []

  defp loaded_decks(assigns) do
    ~H"""
    <span
      :for={{deck, id} <- @deck_ids}
      :if={id == @track_id}
      data-loaded-deck={deck}
      class={[
        "shrink-0 rounded-xs bg-white/6 px-1.5 py-px text-caption font-semibold",
        if(deck == "a", do: "text-primary-soft", else: "text-info")
      ]}
    >
      Deck {String.upcase(deck)}
    </span>
    """
  end

  # Selo "já tocada nesta sessão do set" — carimba a mesma faixa na Fila e na
  # Biblioteca, para o DJ rastrear o que já rodou.
  defp played_seal(assigns) do
    ~H"""
    <span
      class="inline-flex shrink-0 items-center gap-1 rounded-xs bg-green/15 px-1.5 py-px text-caption font-semibold text-green"
      title="Já tocada nesta sessão"
    >
      <span class="hero-check-mini size-3" aria-hidden="true" /> tocada
    </span>
    """
  end

  attr :set, :map, default: nil
  attr :night, :map, default: nil
  attr :breathers, :any, default: %MapSet{}
  attr :entries, :list, default: []
  attr :pointer_id, :string, default: nil
  attr :playing, :boolean, default: false
  attr :ambiguous_ids, :any, default: %MapSet{}
  attr :deck_ids, :list, default: []
  attr :hint, :map, default: nil
  attr :hint_position, :integer, default: nil
  attr :hint_deck, :string, default: nil
  attr :rail_tab, :string, default: "fila"
  attr :played, :any, default: %MapSet{}
  attr :announce, :string, default: ""
  attr :undo, :map, default: nil
  attr :health, :map, default: %{}, doc: "track id => booth problems, gravest first"
  attr :swap, :map, default: nil, doc: "the entry whose seat is being handed to another recording"

  # O botão do título da fila marca esta
  # lista como a ativa do browse (a controladora anda por ela); as teclas de
  # seção da controladora fazem o mesmo via `rail_tab`.
  @doc "Renders the selected set queue, its pointer and browse/load affordances."
  def queue_panel(assigns) do
    current =
      assigns.pointer_id &&
        Enum.find(assigns.entries, &(playback_id(&1.track) == assigns.pointer_id))

    # Records with an alert still to come: past the set's point and not yet played.
    ahead =
      Enum.filter(assigns.entries, fn e ->
        alerts(assigns.health, e.track.id) != [] and
          not MapSet.member?(assigns.played, playback_id(e.track)) and
          (is_nil(current) or e.position > current.position)
      end)

    assigns =
      assign(assigns, current_entry: current, alerts_ahead: ahead, count: length(assigns.entries))

    ~H"""
    <section
      id="dj-queue-panel"
      aria-labelledby="dj-queue-title"
      class={[
        "dj-source-panel dj-source-queue booth-feedback flex min-w-0 flex-col overflow-hidden rounded-xl border bg-surface desk:min-h-0",
        @entries != [] &&
          "max-h-[50dvh] min-h-64 @min-[60rem]:max-h-[calc(100dvh-600px)] desk:min-h-0 desk:max-h-none",
        @rail_tab == "fila" && "border-primary/40",
        @rail_tab != "fila" && "border-white/8"
      ]}
    >
      <div class="dj-source-heading flex shrink-0 flex-wrap items-center justify-between gap-x-2 gap-y-1">
        <h2 id="dj-queue-title" class="flex min-w-0 items-center">
          <button
            type="button"
            phx-click="rail_tab"
            phx-value-tab="fila"
            aria-pressed={to_string(@rail_tab == "fila")}
            title="Usar o seletor da controladora para percorrer a fila"
            class="flex min-h-7 flex-wrap items-center gap-2"
          >
            <span class="text-body-lg font-semibold text-ink">
              {if @current_entry,
                do: "Fila #{@current_entry.position}/#{@count}",
                else: if(match?(%Session{}, @set), do: "Fila da sessão", else: "Fila do set")}
            </span>
            <span
              :if={@rail_tab == "fila"}
              class="rounded-xs bg-primary/15 px-1.5 py-px text-caption font-semibold text-primary-soft"
            >
              Alvo MIDI
            </span>
          </button>
        </h2>
        <button
          :if={@set}
          id="dj-queue-find"
          type="button"
          class={[
            @entries == [] && "hidden",
            "size-7 shrink-0 rounded-md text-ink-secondary hover:bg-input hover:text-ink"
          ]}
          aria-label="Buscar na fila"
          title="Buscar na fila"
          aria-controls="dj-queue-search"
          aria-expanded="false"
          phx-mounted={JS.ignore_attributes("aria-expanded")}
        ><.icon name="hero-magnifying-glass" class="size-4" /></button>
        <div
          :if={@set}
          id="dj-queue-search"
          phx-update="ignore"
          role="search"
          aria-label="Busca na fila"
          hidden
        >
          <input
            type="search"
            id="dj-queue-query"
            aria-label="Localizar título ou artista na fila"
            aria-keyshortcuts="Enter Shift+Enter ArrowDown Escape"
            aria-describedby="dj-queue-find-help"
            placeholder="Buscar na fila…"
            autocomplete="off"
            aria-controls="dj-queue-list"
            class="min-w-0 flex-1 rounded-md border border-white/10 bg-input px-2 text-body text-ink"
          />
          <span id="dj-queue-find-help" class="sr-only">
            Enter avança, Shift com Enter volta. Seta para baixo leva à faixa encontrada.
            Esc fecha a busca.
          </span>
          <output class="font-mono text-caption text-ink-secondary" for="dj-queue-query"></output>
          <button
            type="button"
            data-step="-1"
            aria-label="Resultado anterior"
            title="Anterior · Shift + Enter"
          >
            <.icon name="hero-chevron-up" class="size-4" />
          </button>
          <button
            type="button"
            data-step="1"
            aria-label="Próximo resultado"
            title="Próximo · Enter"
          >
            <.icon name="hero-chevron-down" class="size-4" />
          </button>
          <button
            type="button"
            id="dj-queue-jump"
            class="booth-press text-body font-semibold text-primary-soft"
            aria-label="Ir à faixa encontrada"
            title="Ir à faixa · ↓"
            hidden
          >Ir</button>
          <button type="button" aria-label="Fechar busca da fila" title="Fechar · Esc">
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>
        <span :if={@entries == []} class="dj-queue-empty-label text-body-sm text-ink-muted">
          {case @set do
            %Session{} -> "Fila vazia"
            nil -> "Sem fila"
            _ -> "Set vazio"
          end}
        </span>
        <div :if={@set} class="ml-auto flex flex-wrap items-center justify-end gap-x-2 gap-y-1">
          <button
            :if={@undo}
            id="dj-queue-undo"
            type="button"
            phx-click="queue_undo"
            data-undo-track={playback_id(@undo.entry.track)}
            phx-value-token={@undo.token}
            phx-value-set_id={@set.id}
            title={"Devolver #{@undo.entry.track.tag_title || @undo.entry.track.filename} ao nº #{@undo.entry.position}"}
            aria-label={"Desfazer remoção de #{@undo.entry.track.tag_title || @undo.entry.track.filename} da fila, nº #{@undo.entry.position}"}
            class="booth-feedback booth-press inline-flex min-h-7 items-center gap-1 rounded-sm px-1 text-body-sm font-semibold text-primary-soft hover:bg-input"
          >
            <.icon name="hero-arrow-uturn-left" class="size-4" /> Desfazer
          </button>
          <button
            :if={next = List.first(@alerts_ahead)}
            type="button"
            id="dj-queue-next-alert"
            aria-controls={"dj-queue-track-#{playback_id(next.track)}"}
            aria-label={"#{length(@alerts_ahead)} com alerta pela frente. Localizar a próxima: #{next.position} · #{next.track.tag_title || next.track.filename}"}
            title="Localizar a próxima faixa com alerta pela frente"
            phx-click={locate_in_queue(playback_id(next.track))}
            class="booth-feedback booth-press inline-flex min-h-7 items-center gap-1 rounded-sm px-1 text-body-sm font-semibold text-amber hover:bg-input"
          >
            <span class="font-mono tabular-nums">{length(@alerts_ahead)}</span> com alerta
          </button>
          <button
            :if={@current_entry}
            type="button"
            id="dj-queue-locate-current"
            aria-controls={"dj-queue-track-#{@pointer_id}"}
            aria-label={"Localizar o ponto da fila: #{@current_entry.position} · #{@current_entry.track.tag_title || @current_entry.track.filename}"}
            phx-click={locate_in_queue(@pointer_id)}
            class="booth-feedback booth-press inline-flex min-h-7 items-center gap-1 rounded-sm px-1 text-body-sm font-semibold text-primary-soft hover:bg-input"
          >
            <.icon name="hero-viewfinder-circle" class="size-4" /> Localizar atual
          </button>
          <.link
            :if={!match?(%Session{}, @set)}
            href={~p"/set/#{@set.id}"}
            target="_blank"
            rel="noopener"
            aria-label={"Editar set #{@set.name} em outra aba"}
            class="inline-flex shrink-0 items-center gap-1 text-body-sm font-semibold text-primary hover:underline"
          >
            Editar set <.icon name="hero-arrow-top-right-on-square" class="size-3" />
          </.link>
        </div>
      </div>

      <div
        :if={match?(%Session{}, @set)}
        id="session-origin"
        class="flex shrink-0 flex-wrap items-center gap-x-2 border-t border-white/8 bg-rail px-3 py-1.5 text-body-sm"
      >
        <div class="flex w-full min-w-0 items-baseline gap-2">
          <strong class="min-w-0 flex-1 truncate text-ink" title={@set.name}>Grupo · {@set.name}</strong>
          <span class="text-ink-muted">Só a fila muda</span>
        </div>
        <select
          :if={@entries != []}
          id="session-block-jump"
          aria-label="Localizar bloco na fila"
          title="Localizar a primeira faixa do bloco sem carregar um deck"
          aria-controls="dj-queue-list"
          phx-hook=".LocateBlock"
          class="h-7 min-w-0 flex-1 truncate rounded-md border border-white/10 bg-input px-1 text-body-sm text-ink"
        >
          <option value="">Ir ao bloco…</option>
          <option
            :for={entry <- Enum.uniq_by(@entries, & &1.block["number"])}
            value={playback_id(entry.track)}
          >
            {if entry.block["number"] > 0, do: pad_block(entry.block["number"]) <> " · "}{entry.block[
              "name"
            ]} · nº {entry.position}
          </option>
        </select>
        <.link
          :if={@set.group_id}
          href={~p"/grupos/#{@set.group_id}"}
          target="_blank"
          rel="noopener"
          class="text-primary-soft hover:underline"
        >Ver grupo ↗</.link>
        <button
          id="copy-session"
          type="button"
          phx-click="copy_session"
          phx-disable-with="Salvando…"
          phx-value-id={@set.id}
          class="ml-auto min-h-7 font-semibold text-primary-soft hover:underline"
        >Salvar cópia</button>
      </div>
      <p :if={!@set} class="dj-queue-empty px-3 py-4 text-body text-ink-muted">
        Escolha um set ou grupo para abrir a fila. Use A/B para carregar faixas.
      </p>

      <p :if={@set && @entries == []} class="dj-queue-empty px-3 py-4 text-body text-ink-muted">
        {if match?(%Session{}, @set),
          do: "Fila vazia. Use + na biblioteca para adicionar uma faixa à sessão.",
          else: "Este set não tem faixas."}
      </p>

      <p id="dj-queue-announce" class="sr-only" aria-live="polite">{@announce}</p>
      <p id="dj-queue-help" class="sr-only">
        Toque no número ou arraste para mudar a ordem. Alt com seta para cima ou para baixo move a faixa. Delete tira da fila.
      </p>
      <.crate_legend :if={@entries != []} queue />
      <ol
        :if={@set}
        id="dj-queue-list"
        data-night-ready={to_string(is_map(@night))}
        phx-hook=".QueueFind"
        data-set-id={@set.id}
        aria-describedby="dj-queue-help"
        class="dj-source-list min-h-0 flex-1 overflow-auto"
      >
        <li
          :for={e <- @entries}
          :key={playback_id(e.track)}
          id={"dj-queue-track-#{playback_id(e.track)}"}
          data-dj-entry
          draggable="true"
          data-track-id={playback_id(e.track)}
          data-position={e.position}
          data-title={e.track.tag_title || e.track.filename}
          data-artist={e.track.tag_artist}
          data-bpm={Library.effective(e.track).bpm}
          data-key={Library.effective(e.track).camelot}
          data-blocked={to_string(not is_nil(load_blocker(@health, e.track.id)))}
          data-levels={if is_nil(load_blocker(@health, e.track.id)), do: wave_path(e.track)}
          data-breather={to_string(breathes?(@breathers, e.track))}
          data-ms={@night[playback_id(e.track)][:ms] || e.track.duration_ms}
          data-in-ms={@night[playback_id(e.track)][:in_ms] || 0}
          data-rest-ms={@night[playback_id(e.track)][:rest_ms] || 0}
          data-jump={@night[playback_id(e.track)][:jump]}
          data-relation={@night[playback_id(e.track)][:relation]}
          data-block={e[:block] && e.block["number"]}
          style={e[:block] && block_color(e.block["color"])}
          aria-current={@pointer_id == playback_id(e.track) && "step"}
          class={[
            "dj-source-row",
            @pointer_id == playback_id(e.track) && "bg-primary/10",
            @hint && playback_id(@hint.track) == playback_id(e.track) &&
              @pointer_id != playback_id(e.track) &&
              "bg-amber/6",
            @pointer_id != playback_id(e.track) &&
              !(@hint && playback_id(@hint.track) == playback_id(e.track)) &&
              "hover:bg-white/3"
          ]}
        >
          <span class="dj-source-position font-mono text-body-sm tabular-nums text-ink-muted">
            <%= if @count > 1 and @pointer_id != playback_id(e.track) do %>
              <span class="relative block">
                <span aria-hidden="true" class="invisible">{e.position}</span>
                <select
                  data-queue-position
                  aria-label={"Mover #{e.track.tag_title || e.track.filename} na fila, nº #{e.position} de #{@count}"}
                  title="Mover na fila"
                  aria-keyshortcuts="ArrowUp ArrowDown"
                  class="booth-feedback absolute inset-x-0 top-1/2 h-7 -translate-y-1/2 cursor-pointer appearance-none rounded-xs border border-white/10 bg-input text-center text-primary-soft hover:border-primary hover:bg-primary/15 pointer-coarse:-inset-x-1 pointer-coarse:h-10"
                >
                  <option :if={e.position > 1} value="up">Subir para nº {e.position - 1}</option>
                  <option value="" selected>{e.position}</option>
                  <option :if={e.position < @count} value="down">
                    Descer para nº {e.position + 1}
                  </option>
                </select>
              </span>
            <% else %>
              {e.position}
            <% end %>
          </span>
          <div class="dj-source-cover">
            <.cover src={cover_src(e.track)} artist={e.track.tag_artist} size={30} />
          </div>
          <div class="dj-source-identity min-w-0">
            <span
              :if={e[:block]}
              class="block truncate text-caption font-semibold"
              style="color: var(--block-color)"
              title={e.block["name"]}
            >
              <span :if={e.block["number"] > 0} class="font-mono">{pad_block(e.block["number"])} · </span>{e.block[
                "name"
              ]}
            </span>
            <.booth_track_link in_row track={e.track} set_id={if !e[:block], do: @set.id} />
            <p
              data-drag-detail
              class="dj-source-artist break-words text-body-sm leading-tight text-ink-muted [overflow-wrap:anywhere]"
              data-missing={is_nil(e.track.tag_artist)}
            >
              {e.track.tag_artist || "—"}
            </p>
          </div>
          <.load_buttons
            track={e.track}
            deck_ids={@deck_ids}
            blocker={load_blocker(@health, e.track.id)}
            queue={:remove}
            on_air={@pointer_id == playback_id(e.track)}
            set_id={@set.id}
          />
          <.version_path
            :if={MapSet.member?(@ambiguous_ids, e.track.id)}
            track={e.track}
            class="dj-source-version"
          />
          <div class="dj-source-meta">
            <.musical_data track={e.track} />
            <span
              :if={e.transition}
              class={[
                "dj-source-extra rounded-xs px-1.5 py-px text-caption font-semibold uppercase",
                e.transition["type"] == "echo" && "bg-amber/15 text-amber",
                e.transition["type"] != "echo" && "bg-white/6 text-ink-muted"
              ]}
              title={e.transition["reason"] || "Transição de entrada desta faixa"}
            >
              {if breathes?(@breathers, e.track), do: "Respiro · "}{transition_label(
                e.transition["type"]
              )}
            </span>
          </div>
          <div
            :if={
              @pointer_id == playback_id(e.track) ||
                (@hint && playback_id(@hint.track) == playback_id(e.track)) ||
                loaded?(@deck_ids, playback_id(e.track)) ||
                MapSet.member?(@played, playback_id(e.track)) ||
                alerts(@health, e.track.id) != []
            }
            class="dj-source-state"
          >
            <span
              :if={@pointer_id == playback_id(e.track)}
              data-queue-state="current"
              class="text-body-sm font-semibold text-primary-soft"
            >
              {if match?(%Session{}, @set) do
                if @playing, do: "Atual do grupo", else: "Ponto do grupo"
              else
                if @playing, do: "Atual do set", else: "Ponto do set"
              end}
            </span>
            <span
              :if={
                @hint && playback_id(@hint.track) == playback_id(e.track) &&
                  @pointer_id != playback_id(e.track)
              }
              data-queue-state="next"
              class="text-body-sm font-semibold text-amber"
            >Próxima</span>
            <.loaded_decks track_id={playback_id(e.track)} deck_ids={@deck_ids} />
            <.played_seal :if={MapSet.member?(@played, playback_id(e.track))} />
            <.health_chips
              problems={alerts(@health, e.track.id)}
              max={2}
              severities={[:blocking, :preparation]}
            />
            <%!-- A record on a deck keeps its seat, on air or put there by hand. The armed
                 Próxima is the exception: the edit re-arms the free deck, as removing it does. --%>
            <button
              :if={
                alerts(@health, e.track.id) != [] &&
                  (!loaded?(@deck_ids, playback_id(e.track)) ||
                     (@hint && playback_id(@hint.track) == playback_id(e.track)))
              }
              type="button"
              data-swap
              phx-click={if swapping?(@swap, e), do: "swap_cancel", else: "swap_start"}
              phx-value-set_id={@set.id}
              phx-value-track_id={playback_id(e.track)}
              aria-pressed={to_string(swapping?(@swap, e))}
              aria-controls="dj-library-panel"
              aria-label={"Trocar a gravação do nº #{e.position}, #{e.track.tag_title || e.track.filename}, por outra da biblioteca"}
              title="Escolher outra gravação para este lugar da fila"
              class={state_action_class()}
            >
              {if swapping?(@swap, e), do: "Cancelar troca", else: "Trocar"}
            </button>
            <.defect_toggle
              :if={
                loaded?(@deck_ids, playback_id(e.track)) ||
                  MapSet.member?(@played, playback_id(e.track))
              }
              track={e.track}
              marked={:defective in alerts(@health, e.track.id)}
            />
          </div>
        </li>
      </ol>
      <div
        :if={@hint}
        id="dj-queue-cue"
        class="dj-queue-cue items-center gap-3 border-t border-white/10 bg-surface-2 px-3 py-1.5"
      >
        <div class="min-w-0 flex-1">
          <p class="flex flex-wrap items-baseline gap-x-2 text-body-sm">
            <span class="font-semibold text-amber">Próxima</span>
            <span class="text-ink-secondary">
              {if @hint_position, do: "Nº #{@hint_position}", else: "Fora da fila"} · {if @hint_deck,
                do: "Deck #{String.upcase(@hint_deck)}",
                else: "Aguardando deck"}
            </span>
          </p>
          <p
            class="text-body-lg leading-tight text-ink [overflow-wrap:anywhere]"
            title={@hint.track.rel_path}
          >
            <strong class="font-semibold">{@hint.track.tag_title || @hint.track.filename}</strong>
            <span :if={@hint.track.tag_artist} class="text-body-sm text-ink-muted">
              · {@hint.track.tag_artist}
            </span>
          </p>
        </div>
        <button
          :if={@hint_position}
          type="button"
          aria-controls={"dj-queue-track-#{playback_id(@hint.track)}"}
          aria-label={"Localizar #{@hint.track.tag_title || @hint.track.filename} na fila"}
          phx-click={locate_in_queue(playback_id(@hint.track))}
          class="booth-feedback booth-press inline-flex min-h-7 shrink-0 items-center gap-1.5 rounded-md px-2 text-body-sm font-semibold text-ink-secondary hover:bg-white/5 hover:text-ink"
        >
          <.icon name="hero-viewfinder-circle" class="size-4" /> Localizar
        </button>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".LocateBlock">
        export default {
          mounted() {
            this.el.onchange = () => {
              const key = this.el.value
              this.el.value = ""
              if (!key) return
              const row = document.getElementById("dj-queue-track-" + key)
              const list = row?.closest("#dj-queue-list")
              if (!list) return
              // Only the list should scroll. Centering all ancestors hides the queue controls.
              const rect = row.getBoundingClientRect()
              list.scrollTop += rect.top - list.getBoundingClientRect().top - Math.max(0, (list.clientHeight - rect.height) / 2)
              row.querySelector(".dj-source-identity a")?.focus({preventScroll: true})
            }
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".QueueFind">
        import {queueFind} from "@/js/dj/queue_find.js"
        export default queueFind
      </script>
    </section>
    """
  end

  attr :set_id, :string, default: nil
  attr :rail_tab, :string, default: "fila"
  attr :crate, :map, required: true
  attr :folders, :list, required: true
  attr :lyric_pick, :map, default: %{}
  attr :lyric_announce, :string, default: ""
  attr :played, :any, default: %MapSet{}
  attr :queue_positions, :map, default: %{}
  attr :ambiguous_ids, :any, default: %MapSet{}
  attr :deck_ids, :list, default: []
  attr :health, :map, default: %{}, doc: "track id => booth problems, gravest first"
  attr :swap, :map, default: nil, doc: "the queue entry whose seat a result can take"

  # Biblioteca — mesma mecânica de "lista
  # ativa" da fila: o browse navega a que estiver marcada.
  @doc "Renders the crate search, its current result and browse/load affordances."
  def library_panel(assigns) do
    assigns =
      assign(assigns,
        inverted_bpm: BoothLibrary.inverted?(assigns.crate),
        lib_query: assigns.crate.query,
        lib_tracks: assigns.crate.tracks,
        lib_rows: Enum.map(assigns.crate.tracks, &library_row_data(&1, assigns)),
        page: BoothLibrary.page(assigns.crate),
        pages: BoothLibrary.pages(assigns.crate)
      )

    ~H"""
    <section
      id="dj-library-panel"
      data-sort={@crate.sort}
      aria-labelledby="dj-library-title"
      class={[
        "dj-source-panel dj-source-library booth-feedback flex min-w-0 flex-col overflow-hidden rounded-xl border bg-surface desk:min-h-0",
        @lib_tracks != [] &&
          "max-h-[50dvh] min-h-64 @min-[60rem]:max-h-[calc(100dvh-600px)] desk:min-h-0 desk:max-h-none",
        @rail_tab == "biblioteca" && "border-primary/40",
        @rail_tab != "biblioteca" && "border-white/8"
      ]}
    >
      <div class="dj-source-library-header shrink-0">
        <h2 id="dj-library-title" class="dj-source-heading flex shrink-0">
          <button
            type="button"
            phx-click="rail_tab"
            phx-value-tab="biblioteca"
            aria-pressed={to_string(@rail_tab == "biblioteca")}
            title="Usar o seletor da controladora para percorrer a biblioteca"
            class="flex min-h-7 w-full flex-wrap items-center gap-2"
          >
            <span class="text-body-lg font-semibold text-ink">
              Biblioteca
            </span>
            <span
              :if={@rail_tab == "biblioteca"}
              class="rounded-xs bg-primary/15 px-1.5 py-px text-caption font-semibold text-primary-soft"
            >
              Alvo MIDI
            </span>
          </button>
        </h2>

        <form
          id="dj-lib-search"
          phx-change="search_library"
          phx-submit="search_library"
          class="dj-source-search flex shrink-0 items-center gap-1.5"
        >
          <div class="relative flex min-w-0 flex-1 items-center">
            <.icon
              name="hero-magnifying-glass"
              class="pointer-events-none absolute left-2 size-4 text-ink-muted"
            />
            <input
              id="dj-lib-query"
              type="search"
              name="q"
              value={@lib_query}
              placeholder="Buscar…"
              aria-label="Buscar na biblioteca"
              aria-controls="dj-lib-list"
              aria-keyshortcuts="ArrowDown"
              aria-describedby="dj-lib-browse-help"
              phx-debounce="250"
              autocomplete="off"
              class="peer w-full min-w-0 rounded-md border border-white/10 bg-input py-1.5 pl-7 pr-2 text-body text-ink placeholder:text-ink-faint focus:border-primary/60 focus:placeholder-shown:pr-14"
            />
            <span
              :if={@lib_tracks != []}
              aria-hidden="true"
              class="pointer-events-none absolute right-2 hidden items-center gap-1 text-caption text-ink-muted peer-focus:peer-placeholder-shown:inline-flex"
            >
              <.icon name="hero-arrow-down" class="size-3" /> Faixas
            </span>
          </div>
          <span id="dj-lib-browse-help" class="sr-only">
            Seta para baixo entra nos resultados. Use as setas para cima e para baixo
            para percorrer as faixas e Tab para chegar aos botões de carregar nos decks.
          </span>
          <button
            :if={@lib_query != ""}
            id="dj-lib-clear"
            type="button"
            aria-label="Limpar busca da biblioteca"
            phx-click={JS.focus() |> JS.push("clear_library")}
            phx-remove={JS.focus(to: "#dj-lib-search:has(#dj-lib-clear:focus) #dj-lib-query")}
            class="booth-feedback shrink-0 rounded-md px-2 py-1.5 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink"
          >
            <.icon name="hero-x-mark" class="size-4" /><span class="sr-only">Limpar</span>
          </button>
          <div class="dj-lib-sort">
            <select id="dj-lib-sort" name="sort" aria-label="Ordenar biblioteca por">
              <option
                :for={{field, label} <- BoothLibrary.sorts()}
                value={field}
                selected={field == @crate.sort}
              >
                {label}
              </option>
            </select>
            <button
              id="dj-lib-direction"
              type="button"
              phx-click="reverse_library"
              aria-label={
                if @crate.dir == :asc, do: "Usar ordem decrescente", else: "Usar ordem crescente"
              }
              title="Inverter ordem"
            >
              <.icon
                name={if @crate.dir == :asc, do: "hero-arrow-up", else: "hero-arrow-down"}
                class="size-4"
              />
            </button>
          </div>
          <details
            id="dj-lib-filters"
            phx-mounted={JS.ignore_attributes("open")}
            phx-click-away={JS.remove_attribute("open")}
          >
            <summary
              aria-controls="dj-lib-options"
              title="Filtrar biblioteca"
              aria-label={"Filtros da biblioteca · #{map_size(@crate.filters)} ativos"}
            >
              <.icon name="hero-adjustments-horizontal" class="size-4" />
              <span class="dj-lib-label">Filtros</span>
              <b :if={map_size(@crate.filters) > 0}>{map_size(@crate.filters)}</b>
            </summary>
            <div id="dj-lib-options">
              <label class="dj-lib-folder">
                Pasta
                <select name="genre_folder">
                  <option value="">Todas</option>
                  <option
                    :for={folder <- @folders}
                    value={folder.key}
                    selected={@crate.filters[:genre_folder] == folder.key}
                  >
                    {folder.display_name}
                  </option>
                </select>
              </label>
              <label :for={{key, label} <- [bpm_min: "BPM mín.", bpm_max: "BPM máx."]}>
                {label}
                <input
                  type="number"
                  name={key}
                  min="1"
                  max="999"
                  placeholder="Livre"
                  aria-invalid={@inverted_bpm && "true"}
                  aria-describedby={@inverted_bpm && "dj-lib-search-status"}
                  value={@crate.filters[key] || ""}
                  phx-debounce="250"
                />
              </label>
              <label>
                Tom
                <select name="camelot">
                  <option value="">Todos</option>
                  <option
                    :for={code <- for(n <- 1..12, side <- ~w(A B), do: "#{n}#{side}")}
                    value={code}
                    selected={@crate.filters[:camelot] == code}
                  >
                    {code}
                  </option>
                </select>
              </label>
              <label>
                Nota mín.
                <select name="rating_min">
                  <option value="">Todas</option>
                  <option :for={n <- 1..10} value={n} selected={@crate.filters[:rating_min] == n}>
                    {n}+
                  </option>
                </select>
              </label>
              <p
                :if={@lib_tracks == []}
                aria-hidden="true"
                class="col-span-full text-body-sm text-ink-secondary"
              >
                {empty_library_message(@crate, @inverted_bpm)}
              </p>
              <div class="dj-lib-filter-actions">
                <button
                  type="button"
                  id="dj-lib-reset"
                  phx-click={JS.focus() |> JS.push("reset_library")}
                  disabled={@crate.filters == %{}}
                >Limpar filtros</button>
                <button
                  :if={@inverted_bpm}
                  id="dj-lib-swap-bpm"
                  type="button"
                  phx-click={JS.focus(to: "#dj-lib-reset") |> JS.push("swap_library_bpm")}
                >Inverter BPM</button>
                <button
                  :if={!@inverted_bpm}
                  type="button"
                  phx-click={
                    JS.remove_attribute("open", to: "#dj-lib-filters")
                    |> JS.focus(to: "#dj-lib-query")
                  }
                >Ver {if @crate.total == 1, do: "1 faixa", else: "#{@crate.total} faixas"}</button>
              </div>
            </div>
          </details>
        </form>
        <nav id="dj-lib-pages" aria-label="Páginas da biblioteca">
          <button
            type="button"
            id="dj-lib-prev"
            phx-click="library_page"
            phx-value-action="prev"
            phx-value-revision={@crate.revision}
            aria-label="Página anterior"
            disabled={@page <= 1}
          >
            <.icon name="hero-chevron-left" class="size-4" />
          </button>
          <span
            title={"Página #{@page} de #{@pages} · #{@crate.total} faixas"}
            aria-label={"Página #{@page} de #{@pages} · #{@crate.total} faixas"}
          >
            {@page}<span> / </span>{@pages}
          </span>
          <button
            type="button"
            id="dj-lib-next"
            phx-click="library_page"
            phx-value-action="next"
            phx-value-revision={@crate.revision}
            aria-label="Próxima página"
            disabled={@page >= @pages}
          >
            <.icon name="hero-chevron-right" class="size-4" />
          </button>
        </nav>
      </div>
      <div class="dj-source-catalog flex min-h-0 flex-1 flex-col">
        <div
          :if={@crate.filters != %{}}
          id="dj-lib-applied"
          role="group"
          aria-label="Filtros ativos"
          class="flex shrink-0 flex-wrap items-center gap-x-1 border-b border-white/8 px-2 py-0.5"
        >
          <button
            :for={{field, value} <- BoothLibrary.active_filters(@crate)}
            id={"dj-lib-remove-#{field}"}
            type="button"
            phx-click={JS.focus(to: "#dj-lib-filters summary") |> JS.push("remove_library_filter")}
            phx-value-field={field}
            phx-value-current={value}
            class="booth-feedback inline-flex min-h-7 max-w-full items-center gap-0.5 rounded-sm px-0.5 text-body-sm text-ink-secondary pointer-coarse:min-h-8 pointer-coarse:px-1.5 hover:bg-white/5 hover:text-ink"
          >
            <span class="sr-only">Remover filtro </span>
            <span class="truncate">{filter_label(field, value, @folders)}</span>
            <.icon name="hero-x-mark" class="size-3 shrink-0 text-ink-muted" />
          </button>
        </div>
        <div
          :if={@swap}
          id="dj-swap"
          class="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1 border-b border-white/10 bg-surface-2 px-3 py-1.5 text-body-sm"
        >
          <p role="status" class="min-w-0 flex-1 text-ink-secondary [overflow-wrap:anywhere]">
            Trocando nº <span class="font-mono tabular-nums">{@swap.position}</span>
            ·
            <strong class="font-semibold text-ink">{@swap.track.tag_title || @swap.track.filename}</strong>
            <span :if={@swap.track.tag_artist}>— {@swap.track.tag_artist}</span>
            <span
              :if={
                @crate.total == length(@lib_tracks) &&
                  Enum.all?(@lib_tracks, &@queue_positions[&1.id])
              }
              id="dj-swap-empty"
              class="block text-ink-muted"
            >
              Nenhuma outra gravação nesta busca.
            </span>
          </p>
          <button
            :if={
              @crate.total == length(@lib_tracks) && Enum.all?(@lib_tracks, &@queue_positions[&1.id])
            }
            type="button"
            phx-click="queue_remove"
            phx-value-set_id={@set_id}
            phx-value-track_id={playback_id(@swap.track)}
            class={state_action_class()}
          >
            Tirar da fila
          </button>
          <button type="button" phx-click="swap_cancel" class={state_action_class()}>
            Cancelar
          </button>
        </div>
        <p
          id="dj-lib-search-status"
          role="status"
          class={if @lib_tracks == [], do: "px-3 py-4 text-body text-ink-muted", else: "sr-only"}
        >
          {case @lib_tracks do
            [] ->
              empty_library_message(@crate, @inverted_bpm)

            [_] ->
              "1 faixa exibida."

            tracks ->
              "#{length(tracks)} faixas exibidas."
          end}
        </p>
        <button
          :if={@lib_tracks == [] && @crate.filters != %{}}
          id="dj-lib-relax"
          type="button"
          class="booth-press self-start rounded-md px-3 py-1.5 text-body font-semibold text-primary-soft hover:bg-input"
          phx-click={
            JS.focus(to: "#dj-lib-query")
            |> JS.push(if(@inverted_bpm, do: "swap_library_bpm", else: "reset_library"))
          }
        >
          {if @inverted_bpm, do: "Inverter BPM", else: "Limpar filtros"}
        </button>
        <.crate_legend :if={@lib_tracks != []} />
        <%!-- One announcement for the list, written only when the DJ steps a verse:
             a live region per row would speak every row's count on each keystroke. --%>
        <p id="dj-lib-announce" class="sr-only" aria-live="polite">{@lyric_announce}</p>
        <ol
          id="dj-lib-list"
          data-query={@lib_query}
          data-revision={@crate.revision}
          data-action={@crate.action}
          data-before={to_string(@crate.start > 0)}
          data-after={to_string(@crate.start + length(@lib_tracks) < @crate.total)}
          phx-hook=".LibraryWindow"
          class="dj-source-list min-h-0 flex-1 overflow-auto"
        >
          <.library_row :for={row <- @lib_rows} :key={row.track.id} row={row} />
        </ol>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".LibraryWindow">
        import {libraryWindow} from "@/js/dj/library_window.js"
        export default libraryWindow
      </script>
    </section>
    """
  end

  # Feed each keyed component only its own state. A new page or an edit to
  # another recording can then skip this row entirely during a LiveView patch.
  defp library_row_data(track, assigns) do
    %{
      track: track,
      set_id: assigns.set_id,
      swap: assigns.swap,
      positions: Map.get(assigns.queue_positions, track.id, []),
      deck_ids: Enum.filter(assigns.deck_ids, fn {_deck, id} -> id == track.id end),
      played?: MapSet.member?(assigns.played, track.id),
      ambiguous?: MapSet.member?(assigns.ambiguous_ids, track.id),
      lyric_query: if(track.lyric_hits != [], do: assigns.crate.query),
      lyric_index: lyric_index(track, assigns.lyric_pick),
      blocker: load_blocker(assigns.health, track.id),
      problems: alerts(assigns.health, track.id)
    }
  end

  attr :row, :map, required: true

  defp library_row(assigns) do
    ~H"""
    <li
      id={"dj-library-track-#{@row.track.id}"}
      data-dj-entry
      draggable={to_string(!is_nil(@row.set_id))}
      data-track-id={@row.track.id}
      data-lyric-ms={@row.track.lyric_only && Enum.at(@row.track.lyric_hits, @row.lyric_index).ms}
      class="dj-source-row hover:bg-white/3"
    >
      <div class="dj-source-cover">
        <.cover src={cover_src(@row.track)} artist={@row.track.tag_artist} size={30} />
      </div>
      <div class="dj-source-identity min-w-0">
        <.booth_track_link in_row track={@row.track} set_id={@row.set_id} />
        <p
          data-drag-detail
          class="dj-source-artist break-words text-body-sm leading-tight text-ink-muted [overflow-wrap:anywhere]"
          data-missing={is_nil(@row.track.tag_artist)}
        >
          {@row.track.tag_artist || "—"}
        </p>
      </div>
      <span class="dj-source-folder text-body-sm text-ink-muted [overflow-wrap:anywhere]">
        {recording_folder(@row.track.rel_path)}
      </span>
      <span class="dj-source-duration font-mono text-body-sm tabular-nums text-ink-secondary">
        {if is_integer(@row.track.duration_ms) and @row.track.duration_ms > 0,
          do: format_ms(@row.track.duration_ms),
          else: "—"}
      </span>
      <.load_buttons
        track={@row.track}
        deck_ids={@row.deck_ids}
        blocker={@row.blocker}
        queue={@row.set_id && @row.positions == [] && if(@row.swap, do: :swap, else: :add)}
        set_id={@row.set_id}
        swap={@row.swap}
      />
      <.version_path
        :if={@row.swap || @row.ambiguous?}
        track={@row.track}
        class="dj-source-version"
      />
      <.lyric_hit
        :if={@row.track.lyric_hits != []}
        track={@row.track}
        blocked={not is_nil(@row.blocker)}
        index={@row.lyric_index}
        phrase={@row.lyric_query}
      />
      <div class="dj-source-meta">
        <.musical_data track={@row.track} />
        <span
          :if={@row.track.rating}
          class="dj-source-extra font-mono text-body-sm font-bold"
          style={"color:#{rating_color(@row.track.rating)}"}
        ><span class="dj-source-unit">Nota </span>{@row.track.rating}</span>
      </div>
      <div
        :if={
          @row.positions != [] || @row.deck_ids != [] ||
            @row.played? || @row.problems != []
        }
        class="dj-source-state"
      >
        <button
          :for={{position, key} <- @row.positions}
          type="button"
          aria-controls={"dj-queue-track-#{key}"}
          aria-label={"Fila nº #{position} — Localizar #{@row.track.tag_title || @row.track.filename} — #{@row.track.rel_path}"}
          phx-click={locate_in_queue(key)}
          class="booth-feedback booth-press inline-flex min-h-6 items-center gap-1 rounded-xs px-1.5 text-body-sm font-semibold text-primary-soft hover:bg-primary/10 hover:underline"
        >
          <.icon name="hero-viewfinder-circle" class="size-3.5" /> Fila nº
          <span class="font-mono tabular-nums">{position}</span>
        </button>
        <.loaded_decks track_id={@row.track.id} deck_ids={@row.deck_ids} />
        <.played_seal :if={@row.played?} />
        <.health_chips
          problems={@row.problems}
          max={2}
          severities={[:blocking, :preparation]}
        />
        <.defect_toggle
          :if={@row.deck_ids != [] || @row.played?}
          track={@row.track}
          marked={:defective in @row.problems}
        />
      </div>
    </li>
    """
  end

  attr :queue, :boolean, default: false

  defp crate_legend(assigns) do
    ~H"""
    <div class="dj-source-legend" aria-hidden="true">
      <span>{if @queue, do: "Nº"}</span>
      <span>Gravação</span>
      <span class="dj-source-artist-heading">Artista</span>
      <span :if={!@queue} class="dj-source-folder">Pasta</span>
      <span :if={!@queue} class="dj-source-duration">Duração</span>
      <span>BPM</span>
      <span>Tom</span>
      <span>{if @queue, do: "Entrada", else: "Nota"}</span>
      <span>Deck</span>
    </div>
    """
  end

  attr :track, :map, required: true

  defp musical_data(assigns) do
    assigns = assign(assigns, :effective, Library.effective(assigns.track))

    ~H"""
    <span class="dj-source-bpm whitespace-nowrap font-mono text-body-sm tabular-nums text-ink-secondary">
      {bpm_text(@effective.bpm)}<span class="dj-source-unit"> BPM</span>
    </span>
    <span class="dj-source-key" title="Tom na roda de Camelot">
      <.camelot_seal value={@effective.camelot} />
    </span>
    """
  end

  defp filter_label(:genre_folder, key, folders),
    do: Enum.find_value(folders, key, &(&1.key == key && &1.display_name))

  defp filter_label(:bpm_min, bpm, _), do: "BPM ≥#{bpm}"
  defp filter_label(:bpm_max, bpm, _), do: "BPM ≤#{bpm}"
  defp filter_label(:rating_min, rating, _), do: "Nota #{rating}+"
  defp filter_label(:camelot, key, _), do: "Tom #{key}"

  defp recording_folder(path) do
    case Path.dirname(path) do
      "." -> "Raiz"
      folder -> folder
    end
  end

  defp locate_in_queue(id),
    do: JS.dispatch("dj:locate-queue-track", to: "#dj-queue-track-#{id} .dj-source-identity a")

  defp loaded?(deck_ids, id), do: Enum.any?(deck_ids, fn {_deck, track_id} -> track_id == id end)

  defp alerts(health, id), do: Map.get(health, id, [])

  defp breathes?(breathers, track), do: MapSet.member?(breathers, playback_id(track))

  defp load_blocker(health, id),
    do: Enum.find(alerts(health, id), &(Library.Health.severity(&1) == :blocking))

  defp swapping?(swap, entry), do: !!swap && playback_id(swap.track) == playback_id(entry.track)

  # Text actions of a row's state line: below the deck buttons, so a slip never loads a deck.
  defp state_action_class,
    do:
      "booth-feedback booth-press inline-flex min-h-6 items-center gap-1 rounded-xs px-1.5 text-body-sm font-semibold text-ink-secondary hover:bg-white/5 hover:text-ink disabled:cursor-not-allowed disabled:opacity-40 disabled:hover:bg-transparent"

  attr :track, :map, required: true
  attr :marked, :boolean, required: true

  # The DJ's own defect mark, offered only on a record heard this session.
  defp defect_toggle(assigns) do
    ~H"""
    <button
      type="button"
      data-defect
      phx-click="toggle_defect"
      phx-value-track_id={@track.id}
      aria-pressed={to_string(@marked)}
      aria-label={"#{if @marked, do: "Desmarcar", else: "Marcar"} defeito em #{@track.tag_title || @track.filename}"}
      title={
        if @marked,
          do: "Tirar a tag “com defeito” desta gravação",
          else: "Pôr a tag “com defeito” nesta gravação"
      }
      class={state_action_class()}
    >
      {if @marked, do: "Desmarcar defeito", else: "Marcar defeito"}
    </button>
    """
  end

  attr :track, :map, required: true
  attr :deck_ids, :list, default: []
  attr :queue, :any, default: nil, doc: ":add or :swap (library), :remove (queue) or nil"
  attr :set_id, :string, default: nil
  attr :on_air, :boolean, default: false
  attr :swap, :map, default: nil
  attr :blocker, :atom, required: true

  defp load_buttons(assigns) do
    ~H"""
    <div class="dj-source-load flex gap-1" role="group" aria-label="Fila e decks">
      <button
        :if={@queue == :add}
        type="button"
        data-queue-add
        data-set-id={@set_id}
        data-track-id={playback_id(@track)}
        aria-keyshortcuts="Shift+Enter"
        aria-label={"Pôr #{@track.tag_title || @track.filename} no fim da fila — Shift faz dela a Próxima"}
        title="Pôr no fim da fila · ⇧ faz dela a Próxima"
        class="booth-feedback booth-press flex size-7 items-center justify-center rounded-xs border border-white/10 bg-input text-ink-secondary hover:border-primary hover:bg-primary/15 hover:text-ink"
      >
        <.icon name="hero-plus" class="size-4" />
      </button>
      <button
        :if={@queue == :swap}
        id={"dj-swap-track-#{playback_id(@track)}"}
        type="button"
        phx-click="queue_replace"
        phx-value-token={@swap.token}
        phx-value-set_id={@set_id}
        phx-value-track_id={playback_id(@track)}
        aria-label={"Trocar o nº #{@swap.position} da fila por #{@track.tag_title || @track.filename} — #{@track.rel_path}"}
        title={"Pôr esta gravação no nº #{@swap.position} da fila"}
        class="booth-feedback booth-press flex size-7 items-center justify-center rounded-xs border border-white/10 bg-input text-ink-secondary hover:border-amber hover:bg-amber/15 hover:text-ink"
      >
        <.icon name="hero-arrows-right-left" class="size-4" />
      </button>
      <button
        :if={@queue == :remove}
        type="button"
        phx-click="queue_remove"
        phx-value-set_id={@set_id}
        phx-value-track_id={playback_id(@track)}
        disabled={@on_air}
        aria-keyshortcuts="Delete"
        aria-label={"Tirar #{@track.tag_title || @track.filename} da fila — continua na biblioteca"}
        title={if @on_air, do: "A faixa no ar não sai da fila", else: "Tirar da fila · Del"}
        class="booth-feedback booth-press flex size-7 items-center justify-center rounded-xs border border-white/10 bg-input text-ink-muted hover:border-coral hover:bg-coral/15 hover:text-ink disabled:cursor-not-allowed disabled:opacity-40 disabled:hover:border-white/10 disabled:hover:bg-input"
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
      <button
        type="button"
        phx-click="load_deck"
        phx-value-deck="a"
        phx-value-track_id={playback_id(@track)}
        aria-label={"Carregar #{@track.tag_title || @track.filename} no deck A — #{@track.rel_path}"}
        disabled={not is_nil(@blocker)}
        title={if @blocker, do: health_label(@blocker), else: "Carregar no deck A"}
        class={[
          "disabled:cursor-not-allowed disabled:opacity-40 disabled:hover:border-white/10 disabled:hover:bg-input",
          "booth-feedback booth-press flex size-7 items-center justify-center rounded-xs border font-mono text-body-sm font-semibold text-primary-soft hover:border-primary hover:bg-primary/15",
          if({"a", playback_id(@track)} in @deck_ids,
            do: "border-primary/50 bg-primary/15",
            else: "border-white/10 bg-input"
          )
        ]}
      >
        A
      </button>
      <button
        type="button"
        phx-click="load_deck"
        phx-value-deck="b"
        phx-value-track_id={playback_id(@track)}
        aria-label={"Carregar #{@track.tag_title || @track.filename} no deck B — #{@track.rel_path}"}
        disabled={not is_nil(@blocker)}
        title={if @blocker, do: health_label(@blocker), else: "Carregar no deck B"}
        class={[
          "disabled:cursor-not-allowed disabled:opacity-40 disabled:hover:border-white/10 disabled:hover:bg-input",
          "booth-feedback booth-press flex size-7 items-center justify-center rounded-xs border font-mono text-body-sm font-semibold text-info hover:border-info hover:bg-info/15",
          if({"b", playback_id(@track)} in @deck_ids,
            do: "border-info/50 bg-info/15",
            else: "border-white/10 bg-input"
          )
        ]}
      >
        B
      </button>
    </div>
    """
  end

  defp lyric_index(track, pick),
    do: min(Map.get(pick, track.id, 0), length(track.lyric_hits) - 1)

  attr :track, :map, required: true
  attr :index, :integer, required: true
  attr :phrase, :string, required: true
  attr :blocked, :boolean, required: true

  # The sung line a phrase search found, with a load that cues the deck on it.
  # A phrase sung more than once steps through its verses in place.
  defp lyric_hit(assigns) do
    hit = Enum.at(assigns.track.lyric_hits, assigns.index)
    {before, match, rest} = Library.Tracks.lyric_split(hit.label, assigns.phrase)

    assigns =
      assign(assigns,
        hit: hit,
        count: length(assigns.track.lyric_hits),
        before: before,
        match: match,
        rest: rest
      )

    ~H"""
    <div class="dj-source-lyric text-body-sm leading-tight">
      <span class="flex min-w-0 flex-[1_1_16rem] items-baseline gap-1.5">
        <span class="shrink-0 font-mono tabular-nums text-ink-secondary">{format_ms(@hit.ms)}</span>
        <span class="min-w-0 text-ink-secondary [overflow-wrap:anywhere]">
          <span class="sr-only">Verso: </span>{@before}<mark class="bg-transparent font-semibold text-ink underline underline-offset-2">{@match}</mark>{@rest}
        </span>
      </span>
      <span :if={@count > 1} class="flex items-center" role="group" aria-label="Versos com a frase">
        <button
          :for={
            {dir, label, icon} <- [
              {"-1", "Verso anterior com a frase", "hero-chevron-left-mini"},
              {"1", "Próximo verso com a frase", "hero-chevron-right-mini"}
            ]
          }
          type="button"
          phx-click="step_lyric_hit"
          phx-value-track_id={@track.id}
          phx-value-dir={dir}
          aria-label={label}
          title={label}
          class={[
            "booth-feedback flex size-6 items-center justify-center rounded-xs text-ink-muted hover:bg-white/5 hover:text-ink",
            dir == "1" && "order-last"
          ]}
        >
          <.icon name={icon} class="size-4" />
        </button>
        <span class="px-0.5 font-mono tabular-nums text-ink-secondary" aria-hidden="true">
          {@index + 1}/{@count}
        </span>
      </span>
      <span
        :if={!@blocked}
        class="dj-source-lyric-load"
        role="group"
        aria-label="Carregar neste verso"
      >
        <span aria-hidden="true" class="text-caption text-ink-muted">No verso</span>
        <button
          :for={
            {deck, tone} <- [
              {"a", "text-primary-soft hover:border-primary hover:bg-primary/15"},
              {"b", "text-info hover:border-info hover:bg-info/15"}
            ]
          }
          type="button"
          phx-click="load_deck"
          phx-value-deck={deck}
          phx-value-track_id={@track.id}
          phx-value-at_ms={@hit.ms}
          aria-label={"Carregar #{@track.tag_title || @track.filename} no deck #{String.upcase(deck)}, parado no verso de #{format_ms(@hit.ms)}: #{@hit.label}"}
          title={"Carregar no deck #{String.upcase(deck)}, parado em #{format_ms(@hit.ms)}"}
          class={[
            "booth-feedback booth-press flex h-6 min-w-7 items-center justify-center rounded-xs border border-white/10 bg-input px-1 font-mono text-body-sm font-semibold",
            tone
          ]}
        >
          {String.upcase(deck)}
        </button>
      </span>
    </div>
    """
  end

  @doc "Formats an effective BPM value consistently across booth track surfaces."
  @spec bpm_text(term()) :: String.t()
  def bpm_text(bpm) when is_number(bpm), do: bpm |> round() |> Integer.to_string()
  def bpm_text(_bpm), do: "—"

  defp empty_library_message(_, true), do: "O BPM mínimo é maior que o máximo."

  defp empty_library_message(%{query: query, filters: filters}, false) do
    case {String.trim(query) != "", filters != %{}} do
      {true, true} -> "Nenhuma faixa corresponde à busca e aos filtros."
      {false, true} -> "Nenhuma faixa corresponde aos filtros."
      {true, false} -> "Nenhuma faixa corresponde à busca."
      {false, false} -> "Nenhuma faixa disponível na biblioteca."
    end
  end
end
