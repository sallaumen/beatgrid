defmodule BeatgridWeb.NightPortraitLive do
  @moduledoc """
  Retrato da noite — a whole set as one landscape made of its recordings' real
  waveforms. It plays through the app's player and saves the poster the DJ sends to
  whoever asks "que música era aquela?". The drawing lives in `night_portrait.js`;
  this page only hands it the set.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Library, Playback, Sets}
  alias Beatgrid.Library.Health

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id), %{} = set <- Sets.get(id) do
      if connected?(socket), do: Playback.subscribe()
      entries = Sets.entries(set)

      {:ok,
       assign(socket,
         page_title: "Retrato · #{set.name}",
         set: Map.take(set, [:id, :name]),
         empty?: entries == [],
         night: Jason.encode!(night(set, entries))
       )}
    else
      _ ->
        {:ok, socket |> put_flash(:error, "Set não encontrado.") |> push_navigate(to: ~p"/set")}
    end
  end

  @impl true
  def handle_info({:now_playing, now}, socket),
    do: {:noreply, push_event(socket, "night:now", %{track_id: here(now, socket.assigns.set.id)})}

  def handle_info(_message, socket), do: {:noreply, socket}

  # The set can also be playing from a single preview; only its own playback moves the line.
  defp here(%{set_id: id, track_id: track_id}, id), do: track_id
  defp here(_now, _set_id), do: nil

  defp night(set, entries) do
    # `breather?` belongs to the entry that comes after the pause.
    pauses = entries |> Enum.drop(1) |> Enum.map(&Sets.breather?/1)

    %{
      id: set.id,
      name: set.name,
      gap: Sets.breather_gap_s(),
      playing: here(Playback.now_playing(), set.id),
      folders:
        for(
          key <- entries |> Enum.map(& &1.track.genre_folder) |> Enum.uniq(),
          into: %{},
          do: {to_string(key), [folder_name(key), folder_color(key)]}
        ),
      tracks: Enum.zip_with(entries, pauses ++ [false], &record/2)
    }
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
    <.app_shell flash={@flash} active={:sets} socket={@socket} viewport>
      <div
        :if={!@empty?}
        id="night-portrait"
        phx-hook="NightPortrait"
        phx-update="ignore"
        data-night={@night}
      >
        <header>
          <div class="min-w-0">
            <.link navigate={~p"/set/#{@set.id}"} class="night-back">
              <.icon name="hero-arrow-left-mini" class="size-4" /> Montagem
            </.link>
            <h1 id="night-name"></h1>
            <p id="night-stats" class="mono"></p>
          </div>
          <div id="night-now"></div>
          <div class="controls">
            <label>
              Início <input id="night-start" class="mono" type="time" value="22:00" />
            </label>
            <button id="night-play" class="quiet" type="button"></button>
            <button id="night-full" class="quiet" type="button">Tela cheia</button>
            <button id="night-save" class="loud" type="button" disabled>Salvar pôster</button>
          </div>
        </header>
        <div id="night-stage" class="stage write">
          <canvas id="night-land" aria-hidden="true"></canvas>
          <ol id="night-recs" aria-label="Gravações do set, em ordem"></ol>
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
        <div id="night-toast" role="status"></div>
      </div>
      <div :if={@empty?} class="mx-auto max-w-[36rem] px-6 py-16">
        <h1 class="text-[22px] font-semibold">{@set.name}</h1>
        <p class="mt-2 text-body text-ink-secondary">
          O retrato nasce das ondas das faixas, e este set ainda não tem nenhuma.
        </p>
        <.link
          navigate={~p"/set/#{@set.id}"}
          class="mt-4 inline-flex rounded-md bg-primary-deep px-3 py-1.5 text-body font-semibold text-white"
        >
          Montar o set
        </.link>
      </div>
    </.app_shell>
    """
  end
end
