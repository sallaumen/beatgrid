defmodule BeatgridWeb.NightPortraitLive do
  @moduledoc """
  Retrato da noite — a whole set, or a group's sets one after the other, as one
  landscape made of the recordings' real waveforms. It plays through the app's player and saves the poster the DJ sends to
  whoever asks "que música era aquela?". The drawing lives in `night_portrait.js`;
  this page only hands it the records.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Library, Playback, SetGroups, Sets}
  alias Beatgrid.Library.Health

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = source <- source(socket.assigns.live_action, id) do
      if connected?(socket), do: Playback.subscribe()

      {:ok,
       assign(socket,
         page_title: "Retrato · #{source.name}",
         source: Map.take(source, [:name, :back, :origin]),
         set_ids: Enum.map(source.blocks, & &1.set_id),
         changes: max(0, Enum.count(source.blocks, &(&1.entries != [])) - 1),
         empty?: Enum.all?(source.blocks, &(&1.entries == [])),
         night: Jason.encode!(night(source))
       )}
    else
      _ -> {:ok, not_found(socket, socket.assigns.live_action)}
    end
  end

  defp source(:show, id) do
    with %{} = set <- Sets.get(id) do
      block = %{set_id: set.id, name: nil, entries: Sets.entries(set)}
      %{name: set.name, back: ~p"/set/#{set.id}", origin: "Montagem", blocks: [block]}
    end
  end

  defp source(:group, id) do
    with %{group: group, blocks: blocks} <- SetGroups.plan(id) do
      blocks =
        for %{set_id: set_id, name: name} <- blocks, set = Sets.get(set_id) do
          %{set_id: set_id, name: name, entries: Sets.entries(set)}
        end

      %{name: group.name, back: ~p"/grupos/#{group.id}", origin: "Grupo", blocks: blocks}
    end
  end

  defp not_found(socket, :group),
    do: socket |> put_flash(:error, "Grupo não encontrado.") |> push_navigate(to: ~p"/grupos")

  defp not_found(socket, :show),
    do: socket |> put_flash(:error, "Set não encontrado.") |> push_navigate(to: ~p"/set")

  @impl true
  def handle_info({:now_playing, now}, socket),
    do: {:noreply, push_event(socket, "night:now", here(now, socket.assigns.set_ids))}

  def handle_info(_message, socket), do: {:noreply, socket}

  # A record can also be playing as a single preview; only its own set's playback moves the line.
  defp here(%{set_id: set_id, track_id: track_id}, set_ids) do
    if set_id in set_ids, do: %{track_id: track_id, set_id: set_id}, else: here(nil, set_ids)
  end

  defp here(_now, _set_ids), do: %{track_id: nil, set_id: nil}

  defp night(%{name: name, blocks: blocks}) do
    entries = Enum.flat_map(blocks, & &1.entries)

    %{
      name: name,
      gap: Sets.breather_gap_s(),
      playing: here(Playback.now_playing(), Enum.map(blocks, & &1.set_id)),
      folders:
        for(
          key <- entries |> Enum.map(& &1.track.genre_folder) |> Enum.uniq(),
          into: %{},
          do: {to_string(key), [folder_name(key), folder_color(key)]}
        ),
      tracks: Enum.flat_map(blocks, &records/1)
    }
  end

  defp records(%{entries: entries} = block) do
    # `breather?` belongs to the entry that comes after the pause.
    pauses = entries |> Enum.drop(1) |> Enum.map(&Sets.breather?/1)

    entries
    |> Enum.zip_with(pauses ++ [false], &record/2)
    |> Enum.with_index(fn record, at ->
      # The first record of a group's block carries the block's name.
      Map.merge(record, %{set: block.set_id, block: if(at == 0, do: block.name)})
    end)
  end

  defp record(%{track: track}, breather?) do
    heard = Library.effective(track)

    %{
      id: track.id,
      title: present(track.tag_title) || track.filename,
      artist: present(track.tag_artist) || "",
      ms: track.duration_ms || 0,
      bpm: heard.bpm,
      camelot: heard.camelot,
      energy: heard.energy,
      lufs: track.loudness_lufs && Float.round(track.loudness_lufs, 1),
      gold: track |> Library.gold() |> elem(0),
      folder: to_string(track.genre_folder),
      gone: Health.blocking_problem(track) != nil,
      breather: breather?,
      # A gain write or a new download changes the row, so the cached wave goes with it.
      version: DateTime.to_unix(track.updated_at)
    }
  end

  defp present(text) when is_binary(text), do: if(String.trim(text) != "", do: text)
  defp present(_none), do: nil

  defp folder_name(nil), do: "Sem pasta"
  defp folder_name(key), do: folder_label(key)

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell
      flash={@flash}
      active={if @live_action == :group, do: :groups, else: :sets}
      socket={@socket}
      viewport
    >
      <div
        :if={!@empty?}
        id="night-portrait"
        phx-hook="NightPortrait"
        phx-update="ignore"
        data-night={@night}
      >
        <header>
          <div class="min-w-0">
            <.link navigate={@source.back} class="night-back">
              <.icon name="hero-arrow-left-mini" class="size-4" /> {@source.origin}
            </.link>
            <.after_party />
            <h1 id="night-name"></h1>
            <p id="night-stats" class="mono"></p>
          </div>
          <div id="night-now"></div>
          <div class="controls">
            <label>
              Início <input id="night-start" class="mono" type="time" value="22:00" />
            </label>
            <button id="night-play" class="quiet" type="button"></button>
            <button
              id="night-hall-open"
              class="quiet"
              type="button"
              title="A música no ar, em letras para o salão. Abra o retrato noutra janela, leve ao projetor e toque na cabine: ele acompanha."
            >
              Telão
            </button>
            <button
              id="night-full"
              class="quiet icon"
              type="button"
              title="Tela cheia"
              aria-label="Tela cheia"
            >
              <.icon name="hero-arrows-pointing-out" class="size-4" />
            </button>
            <button
              :if={@changes > 0}
              id="night-turns"
              class="quiet"
              type="button"
              aria-haspopup="dialog"
              aria-controls="night-changes"
            >
              Trocas <span class="mono">{@changes}</span>
            </button>
            <button
              id="night-copy"
              class="quiet"
              type="button"
              title="Copiar as músicas com a hora, para colar numa mensagem"
            >
              Copiar lista
            </button>
            <button
              id="night-story"
              class="quiet"
              type="button"
              title="Salvar o pôster em pé, 9:16, para stories"
              disabled
            >
              Story
            </button>
            <button id="night-save" class="loud" type="button" disabled>Salvar pôster</button>
          </div>
        </header>
        <dialog id="night-book" aria-labelledby="night-book-title">
          <div data-poster="art"></div>
          <section>
            <h2 id="night-book-title">Pôster da noite</h2>
            <p data-poster="status" aria-live="polite"></p>
            <div class="night-book-pages">
              <button type="button" class="quiet" data-poster="back">← Anterior</button>
              <button type="button" class="quiet" data-poster="next">Próxima →</button>
            </div>
            <label>
              Buscar pela hora prevista <input type="time" data-poster="when" />
            </label>
            <button type="button" class="loud" data-poster="save">Salvar esta página</button>
            <button type="button" class="quiet" data-poster="all">Imagem única compacta</button>
            <p role="status" data-poster="note"></p>
            <button type="button" class="quiet" data-poster="close">Fechar</button>
          </section>
        </dialog>
        <dialog
          :if={@changes > 0}
          id="night-changes"
          aria-labelledby="night-changes-label"
          aria-describedby="night-changes-note"
        >
          <div class="turns-heading">
            <h2 id="night-changes-label" class="text-heading font-semibold">Trocas de set</h2>
            <form method="dialog"><button class="quiet">Fechar <kbd>Esc</kbd></button></form>
          </div>
          <p id="night-changes-note">
            A conta inclui as faixas inteiras e os respiros. As sobreposições podem adiantar a troca.
          </p>
          <ol aria-label="Escolha uma troca para localizar a entrada no retrato"></ol>
          <div class="turns-actions">
            <span role="status">↑ ↓ escolhem · Enter localiza a entrada</span>
            <button type="button" class="quiet" data-copy-turns>
              {if @changes == 1, do: "Copiar troca", else: "Copiar #{@changes} trocas"}
            </button>
          </div>
        </dialog>
        <div id="night-stage" class="stage write">
          <canvas id="night-land" aria-hidden="true"></canvas>
          <ol id="night-recs" aria-label="Gravações, em ordem"></ol>
          <canvas id="night-live" aria-hidden="true"></canvas>
        </div>
        <footer>
          <ul id="night-folders" aria-label="Pastas"></ul>
          <span id="night-reading" class="mono" role="status"></span>
          <ul class="key" aria-label="Legenda">
            <li>
              <svg width="22" height="12" aria-hidden="true">
                <path d="M1 11.5h20M4 8.5h14M7 5.5h8M9.5 2.5h3" stroke="currentColor" />
              </svg>
              serra: energia
            </li>
            <li>
              <svg width="18" height="12" aria-hidden="true">
                <path
                  d="M1.5 12V8M4.5 12V5M7.5 12V7M10.5 12V3M13.5 12V6M16.5 12V9"
                  stroke="currentColor"
                />
              </svg>
              traço: volume
            </li>
            <li>
              <svg width="12" height="12" aria-hidden="true">
                <circle cx="6" cy="6" r="5" fill="currentColor" />
                <path d="M6 6l3.5-3.5" stroke="var(--color-base)" stroke-width="1.5" />
              </svg>
              disco: tom, mais alto com mais BPM
            </li>
            <li>
              <svg width="16" height="12" aria-hidden="true">
                <path d="M0 9.5h5M11 9.5h5" stroke="currentColor" />
                <path d="M8 1v11" stroke="var(--color-green)" stroke-width="1.5" />
              </svg>
              <span id="night-gapkey"></span>
            </li>
            <li class="keys">
              <kbd>espaço</kbd>toca <kbd>setas</kbd>escolhem <kbd>enter</kbd>toca daqui
            </li>
          </ul>
        </footer>
        <div id="night-tip" aria-hidden="true"></div>
        <section id="night-hall" aria-label="Telão" hidden></section>
        <div id="night-toast" role="status"></div>
      </div>
      <div
        :if={@empty?}
        id="night-empty"
        phx-hook="NightPortrait"
        class="mx-auto max-w-[36rem] px-6 py-16"
      >
        <h1 class="text-[22px] font-semibold">{@source.name}</h1>
        <p class="mt-2 text-body text-ink-secondary">
          O retrato nasce das ondas das faixas, e aqui ainda não há nenhuma.
        </p>
        <.link
          navigate={@source.back}
          class="mt-4 inline-flex rounded-md bg-primary-deep px-3 py-1.5 text-body font-semibold text-white"
        >
          {if @live_action == :group, do: "Voltar ao grupo", else: "Montar o set"}
        </.link>
        <.after_party />
      </div>
    </.app_shell>
    """
  end

  defp after_party(assigns) do
    ~H"""
    <button id="night-after-open" type="button" aria-haspopup="dialog" aria-controls="night-after">
      Depois da festa
    </button>
    <dialog id="night-after" aria-labelledby="night-after-title">
      <div class="after-heading">
        <h2 id="night-after-title">Depois da festa</h2>
        <select aria-label="Registro da cabine" id="night-after-select"></select>
        <form method="dialog"><button>Fechar <kbd>Esc</kbd></button></form>
      </div>
      <p id="night-after-empty">
        Ainda não há registro. Toque uma faixa na saída principal da Discotecagem e volte aqui.
        O histórico fica só neste navegador.
      </p>
      <div id="night-after-report" hidden>
        <div class="after-columns">
          <section tabindex="0" aria-label="Ordem observada na cabine">
            <div class="after-label">
              <h3 id="night-after-count"></h3>
              <span id="night-after-order">Fila inicial → pista</span>
            </div>
            <button
              type="button"
              id="night-after-diff"
              aria-pressed="false"
              aria-controls="night-after-plays"
            >Só mudanças</button>
            <button type="button" id="night-after-jump" aria-controls="night-after-missing"></button>
            <ol id="night-after-plays"></ol>
            <div id="night-after-missing" tabindex="-1">
              <h3>Na fila inicial, sem registro na pista</h3>
              <ol></ol>
            </div>
          </section>
          <section tabindex="0" aria-label="Passagens com pontos no Placar">
            <h3 class="after-review">Para rever</h3>
            <ol id="night-after-review"></ol>
            <h3 class="after-repeat">Para repetir</h3>
            <ol id="night-after-repeat"></ol>
            <p>Só entram as passagens que ganharam ou perderam pontos no Placar.</p>
          </section>
        </div>
        <div class="after-actions">
          <div>
            <strong id="night-after-limit"></strong>
            <p>
              A cabine registra o deck à frente na saída principal. Entradas rápidas podem escapar.
            </p>
            <p>Fila na primeira entrada · Até seis registros neste navegador.</p>
            <span id="night-after-hint" hidden>Role para ver o restante ↓</span>
          </div>
          <span id="night-after-note" role="status"></span>
          <button type="button" id="night-after-copy">Copiar resumo</button>
          <button type="button" id="night-after-forget">Apagar registro</button>
        </div>
      </div>
    </dialog>
    """
  end
end
