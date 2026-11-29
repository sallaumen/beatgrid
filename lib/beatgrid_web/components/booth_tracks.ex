defmodule BeatgridWeb.BoothTracks do
  @moduledoc """
  Track lists and recording identity presentation in the DJ booth.

  The function components accept the LiveView's current display data and emit
  its existing browse, search and deck-load commands. DiscotecagemLive owns
  every event, the selected tracks and the playback state.
  """
  use BeatgridWeb, :html

  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias Beatgrid.Sets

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

  @doc "Opens the recording identity in a separate tab without leaving the booth."
  def booth_track_link(assigns) do
    ~H"""
    <.link
      href={booth_track_path(@track.id, @set_id)}
      target="_blank"
      rel="noopener"
      aria-label={"Abrir ficha de #{@track.tag_title || @track.filename} — #{@track.rel_path} em outra aba"}
      class={[
        "block min-w-0 break-words leading-tight text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]",
        if(@emphasis, do: "text-body-lg font-semibold", else: "text-body font-medium")
      ]}
    >
      {@track.tag_title || @track.filename}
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
        "shrink-0 rounded bg-white/6 px-1.5 py-px text-body-sm font-semibold",
        if(deck == "a", do: "text-primary", else: "text-info")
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
      class="inline-flex shrink-0 items-center gap-1 rounded bg-green/15 px-1.5 py-px text-[9px] font-bold uppercase tracking-wider text-green"
      title="Já tocada nesta sessão do set"
    >
      <span class="hero-check-mini size-3" aria-hidden="true" /> tocada
    </span>
    """
  end

  attr :set, :map, default: nil
  attr :entries, :list, default: []
  attr :pointer_id, :string, default: nil
  attr :playing, :boolean, default: false
  attr :ambiguous_ids, :any, default: %MapSet{}
  attr :deck_ids, :list, default: []
  attr :hint, :map, default: nil
  attr :rail_tab, :string, default: "fila"
  attr :played, :any, default: %MapSet{}

  # Fila do set — sempre visível na coluna do meio. O botão do título marca esta
  # lista como a ativa do browse (a controladora anda por ela); as teclas de
  # seção da controladora fazem o mesmo via `rail_tab`.
  @doc "Renders the selected set queue, its pointer and browse/load affordances."
  def queue_panel(assigns) do
    ~H"""
    <section
      id="dj-queue-panel"
      class={[
        "booth-feedback flex min-w-0 flex-col overflow-hidden rounded-2xl border bg-surface p-3 desk:min-h-0 desk:p-2",
        @entries != [] &&
          "max-h-[50dvh] min-h-64 @min-[60rem]:max-h-[calc(100dvh-600px)] desk:min-h-0 desk:max-h-none",
        @rail_tab == "fila" && "border-primary/40",
        @rail_tab != "fila" && "border-white/8"
      ]}
    >
      <div class="flex shrink-0 flex-wrap items-center justify-between gap-2">
        <h2 class="flex min-w-0 items-center">
          <button
            type="button"
            phx-click="rail_tab"
            phx-value-tab="fila"
            aria-pressed={to_string(@rail_tab == "fila")}
            title="Marcar a fila como a lista que o browse navega"
            class="flex min-h-6 flex-wrap items-center gap-2"
          >
            <span class="text-[10px] font-bold uppercase tracking-[0.12em] text-ink-secondary">
              {fila_tab_label(@entries, @pointer_id)}
            </span>
            <span
              :if={@rail_tab == "fila"}
              class="rounded bg-primary/15 px-1.5 py-px text-[8px] font-bold uppercase tracking-wider text-primary"
            >
              Browse ativo
            </span>
          </button>
        </h2>
        <.link
          :if={@set}
          href={~p"/set/#{@set.id}"}
          target="_blank"
          rel="noopener"
          aria-label={"Editar set #{@set.name} em outra aba"}
          class="inline-flex shrink-0 items-center gap-1 text-body-sm font-semibold text-primary hover:underline"
        >
          Editar set <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
        </.link>
      </div>

      <p :if={!@set} class="mt-3 text-[12px] text-ink-faint">
        Escolha um set para abrir a fila. Use A/B para carregar faixas.
      </p>

      <p :if={@set && @entries == []} class="mt-3 text-body text-ink-muted">
        Este set não tem faixas.
      </p>

      <ol
        :if={@set}
        id="dj-queue-list"
        class="mt-2 flex min-h-0 flex-1 flex-col gap-1 overflow-auto pr-1"
      >
        <li
          :for={e <- @entries}
          id={"dj-queue-track-#{e.track.id}"}
          data-dj-entry
          data-track-id={e.track.id}
          data-position={e.position}
          class={[
            "grid grid-cols-[1.25rem_auto_minmax(0,1fr)_auto] items-start gap-x-2 gap-y-1 rounded-lg border px-2 py-1.5",
            @pointer_id == e.track.id && "border-primary/40 bg-primary/10",
            @hint && @hint.track.id == e.track.id && @pointer_id != e.track.id &&
              "border-amber/30 bg-amber/6",
            @pointer_id != e.track.id && !(@hint && @hint.track.id == e.track.id) &&
              "border-transparent hover:bg-white/3"
          ]}
        >
          <span class="text-right font-mono text-body-sm text-ink-muted">{e.position}</span>
          <.cover src={cover_src(e.track)} artist={e.track.tag_artist} size={28} />
          <div class="min-w-0">
            <.booth_track_link track={e.track} set_id={@set.id} />
            <p class="break-words text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
              {e.track.tag_artist || "—"}
            </p>
          </div>
          <.load_buttons track={e.track} />
          <.version_path
            :if={MapSet.member?(@ambiguous_ids, e.track.id)}
            track={e.track}
            class="col-start-3 col-span-2"
          />
          <div class="col-start-3 col-span-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
            <span
              :if={@pointer_id == e.track.id}
              data-queue-state="current"
              class="text-body-sm font-semibold text-primary"
            >
              {if @playing, do: "Atual do set", else: "Ponto do set"}
            </span>
            <span
              :if={@hint && @hint.track.id == e.track.id && @pointer_id != e.track.id}
              data-queue-state="next"
              class="text-body-sm font-semibold text-amber"
            >Próxima</span>
            <.loaded_decks track_id={e.track.id} deck_ids={@deck_ids} />
            <.played_seal :if={MapSet.member?(@played, e.track.id)} />
            <span class="font-mono text-body-sm text-ink-muted">{bpm_text(
              Library.effective(e.track).bpm
            )} BPM</span>
            <span
              :if={e.transition}
              class={[
                "rounded px-1.5 py-px text-[9px] font-bold uppercase",
                e.transition["type"] == "echo" && "bg-amber/15 text-amber",
                e.transition["type"] != "echo" && "bg-white/6 text-ink-muted"
              ]}
              title={e.transition["reason"] || "Transição de entrada desta faixa"}
            >
              {if Sets.breather?(e), do: "Respiro · "}{transition_label(e.transition["type"])}
            </span>
          </div>
        </li>
      </ol>
    </section>
    """
  end

  attr :set_id, :string, default: nil
  attr :rail_tab, :string, default: "fila"
  attr :lib_query, :string, default: ""
  attr :lib_tracks, :list, default: []
  attr :played, :any, default: %MapSet{}
  attr :member_ids, :any, default: %MapSet{}
  attr :ambiguous_ids, :any, default: %MapSet{}
  attr :deck_ids, :list, default: []

  # Biblioteca — sempre visível na coluna da direita. Mesma mecânica de "lista
  # ativa" da fila: o browse navega a que estiver marcada.
  @doc "Renders the crate search, its current result and browse/load affordances."
  def library_panel(assigns) do
    ~H"""
    <section class={[
      "booth-feedback flex min-w-0 flex-col overflow-hidden rounded-2xl border bg-surface p-3 desk:min-h-0 desk:p-2",
      @lib_tracks != [] &&
        "max-h-[50dvh] min-h-64 @min-[60rem]:max-h-[calc(100dvh-600px)] desk:min-h-0 desk:max-h-none",
      @rail_tab == "biblioteca" && "border-primary/40",
      @rail_tab != "biblioteca" && "border-white/8"
    ]}>
      <h2 class="flex shrink-0">
        <button
          type="button"
          phx-click="rail_tab"
          phx-value-tab="biblioteca"
          aria-pressed={to_string(@rail_tab == "biblioteca")}
          title="Marcar a biblioteca como a lista que o browse navega"
          class="flex min-h-6 w-full items-center gap-2"
        >
          <span class="text-[10px] font-bold uppercase tracking-[0.12em] text-ink-secondary">
            Biblioteca
          </span>
          <span
            :if={@rail_tab == "biblioteca"}
            class="rounded bg-primary/15 px-1.5 py-px text-[8px] font-bold uppercase tracking-wider text-primary"
          >
            Browse ativo
          </span>
        </button>
      </h2>

      <form
        id="dj-lib-search"
        phx-change="search_library"
        phx-submit="search_library"
        class="mt-2 flex shrink-0 items-center gap-1.5"
      >
        <input
          id="dj-lib-query"
          type="search"
          name="q"
          value={@lib_query}
          placeholder="Buscar na biblioteca…"
          aria-label="Buscar na biblioteca"
          aria-controls="dj-lib-list"
          phx-debounce="250"
          autocomplete="off"
          class="w-full min-w-0 rounded-lg border border-white/10 bg-input px-3 py-1.5 text-[12px] text-ink placeholder:text-ink-faint focus:border-primary/60"
        />
        <button
          :if={@lib_query != ""}
          id="dj-lib-clear"
          type="button"
          aria-label="Limpar busca da biblioteca"
          phx-click={JS.focus() |> JS.push("search_library", value: %{q: ""})}
          phx-remove={JS.focus(to: "#dj-lib-search:has(#dj-lib-clear:focus) #dj-lib-query")}
          class="booth-feedback shrink-0 rounded-md px-2 py-1.5 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink"
        >
          Limpar
        </button>
      </form>
      <p
        id="dj-lib-search-status"
        role="status"
        class={if @lib_tracks == [], do: "mt-2 text-body-sm text-ink-muted", else: "sr-only"}
      >
        {case @lib_tracks do
          [] ->
            if String.trim(@lib_query) == "",
              do: "Nenhuma faixa disponível na biblioteca.",
              else: "Nenhuma faixa corresponde à busca."

          [_] ->
            "1 faixa exibida."

          tracks ->
            "#{length(tracks)} faixas exibidas."
        end}
      </p>
      <ol id="dj-lib-list" class="mt-2 flex min-h-0 flex-1 flex-col gap-1 overflow-auto pr-1">
        <li
          :for={t <- @lib_tracks}
          id={"dj-library-track-#{t.id}"}
          data-dj-entry
          data-track-id={t.id}
          class="grid grid-cols-[auto_minmax(0,1fr)_auto] items-start gap-x-2 gap-y-1 rounded-lg border border-transparent px-2 py-1.5 hover:bg-white/3"
        >
          <.cover src={cover_src(t)} artist={t.tag_artist} size={28} />
          <div class="min-w-0">
            <.booth_track_link track={t} set_id={@set_id} />
            <p class="break-words text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
              {t.tag_artist || "—"}
            </p>
          </div>
          <.load_buttons track={t} />
          <.version_path
            :if={MapSet.member?(@ambiguous_ids, t.id)}
            track={t}
            class="col-start-2 col-span-2"
          />
          <div class="col-start-2 col-span-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
            <span
              :if={MapSet.member?(@member_ids, t.id)}
              class="rounded bg-primary/15 px-1.5 py-px text-[9px] font-bold uppercase tracking-wider text-primary"
              title="Já está no set atual"
            >no set</span>
            <.loaded_decks track_id={t.id} deck_ids={@deck_ids} />
            <.played_seal :if={MapSet.member?(@played, t.id)} />
            <span class="font-mono text-body-sm text-ink-muted">{bpm_text(Library.effective(t).bpm)} BPM</span>
            <.camelot_seal value={Library.effective(t).camelot} />
            <span
              :if={t.rating}
              class="font-mono text-body-sm font-bold"
              style={"color:#{rating_color(t.rating)}"}
            >Nota {t.rating}</span>
          </div>
        </li>
      </ol>
      <p :if={length(@lib_tracks) >= 50} class="mt-1.5 text-center text-[10px] text-ink-faint">
        50 faixas · refine a busca para ver mais
      </p>
    </section>
    """
  end

  # Com o set tocando, a própria aba mostra o progresso (visível mesmo com a
  # Biblioteca aberta): "Fila 7/20".
  defp fila_tab_label(entries, pointer_id) do
    with true <- is_binary(pointer_id),
         idx when is_integer(idx) <- Enum.find_index(entries, &(&1.track.id == pointer_id)) do
      "Fila #{idx + 1}/#{length(entries)}"
    else
      _ -> "Fila do set"
    end
  end

  attr :track, :map, required: true

  defp load_buttons(assigns) do
    ~H"""
    <div class="flex gap-1">
      <button
        type="button"
        phx-click="load_deck"
        phx-value-deck="a"
        phx-value-track_id={@track.id}
        aria-label={"Carregar #{@track.tag_title || @track.filename} no deck A — #{@track.rel_path}"}
        title="Carregar no deck A"
        class="flex size-6 items-center justify-center rounded-md border border-white/10 text-[10px] font-bold text-primary transition-colors hover:border-primary hover:bg-primary/15"
      >
        A
      </button>
      <button
        type="button"
        phx-click="load_deck"
        phx-value-deck="b"
        phx-value-track_id={@track.id}
        aria-label={"Carregar #{@track.tag_title || @track.filename} no deck B — #{@track.rel_path}"}
        title="Carregar no deck B"
        class="flex size-6 items-center justify-center rounded-md border border-white/10 text-[10px] font-bold text-info transition-colors hover:border-info hover:bg-info/15"
      >
        B
      </button>
    </div>
    """
  end

  @doc "Formats an effective BPM value consistently across booth track surfaces."
  @spec bpm_text(term()) :: String.t()
  def bpm_text(bpm) when is_number(bpm), do: bpm |> round() |> Integer.to_string()
  def bpm_text(_bpm), do: "—"
end
