defmodule BeatgridWeb.ImportVersions do
  @moduledoc "Selection, audition and library links for reviewed YouTube recordings."
  use BeatgridWeb, :html

  alias BeatgridWeb.{MixPresentation, TrackNavigation}

  attr :rows, :list, required: true
  attr :review_id, :string, required: true
  attr :selected, :any, required: true
  attr :audition_id, :string, default: nil
  attr :spotify?, :boolean, required: true
  attr :search, :string, default: nil
  attr :video_matches, :map, required: true
  attr :batch, :string, default: nil

  def version_list(assigns) do
    ~H"""
    <form
      id="confirm-downloads"
      phx-change="select_downloads"
      phx-submit="confirm_downloads"
      class="mt-4 border-t border-white/10 pt-3 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
    >
      <input type="hidden" name="review_id" value={@review_id} />
      <fieldset class="min-w-0 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col">
        <legend class="booth-context mb-2 text-body font-semibold">
          {cond do
            @spotify? -> "Escolha a versão para baixar"
            @search -> "Versões para “#{@search}”"
            true -> "Confira as faixas"
          end}
        </legend>
        <p id="download-selection-count" role="status" class="mb-2 text-body-sm text-ink-muted">
          <span class="font-mono text-ink tabular-nums">{MapSet.size(@selected)}/{length(@rows)}</span>
          selecionadas
        </p>
        <button
          :if={length(@rows) > 1 && Enum.any?(@rows, & &1.playlist_url)}
          id="playlist-selection"
          type="button"
          phx-click="toggle_playlist_selection"
          phx-value-review_id={@review_id}
          class="mb-2 inline-flex min-h-9 items-center text-body-sm font-semibold text-primary-soft hover:underline"
        >{if MapSet.size(@selected) == length(@rows),
          do: "Limpar seleção",
          else: "Selecionar todas"}</button>
        <div
          role="region"
          aria-label="Vídeos disponíveis para baixar"
          tabindex="0"
          class="max-h-72 overflow-y-auto desk:min-h-0 desk:max-h-none desk:flex-1"
        >
          <div
            :for={row <- @rows}
            id={"video-preview-#{row.id}"}
            class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 border-b border-white/6 py-1"
          >
            <label class="flex min-w-0 items-start gap-2 py-2 text-body">
              <input
                type="checkbox"
                name="ids[]"
                class="mt-0.5 shrink-0 accent-primary"
                value={row.id}
                checked={MapSet.member?(@selected, row.id)}
              />
              <span class="min-w-0 break-words">
                <span class="font-semibold">{row.title}</span>
                <.video_credit video={row} />
                <span :if={row.playlist_title} class="block text-caption text-ink-muted">{row.playlist_title} · faixa {row.playlist_index}</span>
              </span>
            </label>
            <div class="flex flex-col items-start">
              <button
                id={"audition-#{row.id}"}
                type="button"
                phx-click="toggle_audition"
                phx-value-id={row.id}
                aria-label={
                  if @audition_id == row.id,
                    do: "Fechar prévia de #{row.title}",
                    else: "Ouvir prévia de #{row.title}"
                }
                aria-expanded={to_string(@audition_id == row.id)}
                aria-controls={@audition_id == row.id && "audition-panel"}
                class="booth-feedback inline-flex min-h-8 items-center gap-1.5 rounded-sm px-1 text-body-sm font-semibold text-ink hover:text-primary-soft"
              >
                <.icon
                  name={if @audition_id == row.id, do: "hero-x-mark", else: "hero-play"}
                  class="size-3.5"
                />
                {if @audition_id == row.id, do: "Fechar prévia", else: "Ouvir prévia"}
              </button>
              <a
                href={row.url}
                target="_blank"
                rel="noopener"
                class="inline-flex min-h-7 items-center px-1 text-body-sm text-primary-soft underline"
                aria-label={"Abrir #{row.title} no YouTube"}
              >Abrir no YouTube</a>
            </div>
            <.video_library_match
              ids={Map.get(@video_matches, row.id, [])}
              title={row.title}
              batch={@batch}
            />
          </div>
        </div>
      </fieldset>
      <button
        type="submit"
        disabled={MapSet.size(@selected) == 0}
        class="booth-feedback booth-press mt-3 rounded-sm bg-primary-deep px-4 py-2 text-body-sm font-semibold text-white disabled:opacity-50 desk:shrink-0 desk:self-end"
      >
        Baixar {MapSet.size(@selected)} {if MapSet.size(@selected) == 1,
          do: "faixa",
          else: "faixas"}
      </button>
    </form>
    """
  end

  attr :audition, :map, required: true

  def version_player(assigns) do
    ~H"""
    <section
      id="audition-panel"
      aria-labelledby="audition-heading"
      class="min-w-0 self-start rounded-lg border border-white/8 bg-surface p-4 desk:max-h-full desk:overflow-y-auto"
    >
      <div class="flex items-start justify-between gap-3">
        <div class="min-w-0">
          <h2
            id="audition-heading"
            tabindex="-1"
            phx-mounted={JS.focus()}
            class="break-words text-heading font-semibold"
          >
            {@audition.title}
          </h2>
          <.video_credit video={@audition} />
        </div>
        <button
          type="button"
          class="booth-feedback inline-flex min-h-8 shrink-0 items-center gap-1 rounded-sm px-2 text-body-sm text-ink-secondary hover:text-ink"
          phx-click={
            JS.push("toggle_audition", value: %{id: @audition.id})
            |> JS.focus(to: "#audition-#{@audition.id}")
          }
        >
          <.icon name="hero-x-mark" class="size-4" /> Fechar prévia
        </button>
      </div>
      <iframe
        id={"audition-player-#{@audition.id}"}
        src={"https://www.youtube-nocookie.com/embed/#{@audition.id}?autoplay=1&playsinline=1"}
        title={"Prévia de #{@audition.title} no YouTube"}
        referrerpolicy="strict-origin-when-cross-origin"
        allow="autoplay; encrypted-media; picture-in-picture; fullscreen"
        class="mt-3 aspect-video min-h-[200px] w-full max-w-4xl rounded-sm bg-input"
      ></iframe>
      <a
        href={@audition.url}
        target="_blank"
        rel="noopener"
        class="mt-2 inline-flex min-h-7 items-center gap-1 text-body-sm text-primary-soft underline"
      >
        Abrir no YouTube <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
      </a>
    </section>
    """
  end

  defp video_credit(assigns) do
    ~H"""
    <span
      :if={@video.channel || @video.duration_s}
      class="mt-0.5 flex flex-wrap gap-x-2 text-body-sm text-ink-secondary"
    >
      <span :if={@video.channel}>{@video.channel}</span>
      <span :if={@video.duration_s} class="font-mono tabular-nums">{MixPresentation.format_clock(
        @video.duration_s * 1000
      )}</span>
    </span>
    """
  end

  attr :ids, :list, required: true
  attr :title, :string, required: true
  attr :completed?, :boolean, default: false
  attr :batch, :string, default: nil

  def video_library_match(assigns) do
    ~H"""
    <div
      :if={@completed? or @ids != []}
      class="col-span-2 flex flex-wrap items-center gap-x-2 gap-y-1 pb-1 text-caption"
    >
      <%= case @ids do %>
        <% [id] -> %>
          <span :if={not @completed?} class="text-green">Já na biblioteca</span>
          <.link
            navigate={TrackNavigation.from_imports(id, :online, @batch)}
            aria-label={"Abrir faixa #{@title}"}
            class="inline-flex min-h-7 items-center text-body-sm text-primary-soft underline"
          >
            Abrir faixa
          </.link>
        <% [] -> %>
          <span class="text-ink-muted">Faixa não localizada na biblioteca</span>
        <% _ -> %>
          <span class="text-ink-muted">Mais de uma faixa com este vídeo</span>
      <% end %>
    </div>
    """
  end
end
