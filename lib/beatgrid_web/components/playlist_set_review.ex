defmodule BeatgridWeb.PlaylistSetReview do
  @moduledoc "Batch version review for the recordings missing from a Spotify set."
  use BeatgridWeb, :html

  attr :rows, :list, required: true
  attr :review_id, :string, required: true

  def versions(assigns) do
    ~H"""
    <form
      id="playlist-set-versions"
      phx-submit="confirm_playlist_set"
      class="mt-3 min-h-0 space-y-3 overflow-y-auto"
    >
      <input type="hidden" name="review_id" value={@review_id} />
      <h3 class="text-body font-semibold">Versões para o set</h3>
      <ol class="divide-y divide-white/10">
        <li :for={{row, index} <- Enum.with_index(@rows)} class="min-w-0 py-2">
          <p id={"set-version-title-#{index}"} class="block break-words text-body font-semibold">
            {index + 1}. {row.artist} · {row.title}
          </p>
          <p :if={row.library_id && !row[:local_options]} class="text-body-sm text-ink-muted">
            Usar faixa da biblioteca
          </p>
          <select
            :if={row[:local_options]}
            id={"set-version-#{index}"}
            name={"versions[#{index}]"}
            aria-labelledby={"set-version-title-#{index}"}
            class="mt-1 min-h-9 w-full rounded-sm border border-white/10 bg-input px-2 text-body-sm"
          >
            <option :for={file <- row.local_options} value={file.id}>{file.rel_path}</option>
          </select>
          <select
            :if={!row.library_id && row.versions != []}
            id={"set-version-#{index}"}
            aria-labelledby={"set-version-title-#{index}"}
            name={"versions[#{index}]"}
            class="mt-1 min-h-9 w-full rounded-sm border border-white/10 bg-input px-2 text-body-sm"
          >
            <option :for={video <- row.versions} value={video.id}>
              {video.title}{if video[:channel], do: " · #{video.channel}"}
            </option>
          </select>
          <div :if={!row.library_id && row.versions == []}>
            <p id={"set-version-hint-#{index}"} class="text-body-sm text-ink-muted">
              Nenhuma versão disponível na busca. Cole o link do vídeo para incluir esta faixa.
            </p>
            <input
              required
              type="url"
              id={"set-version-#{index}"}
              aria-labelledby={"set-version-title-#{index}"}
              name={"versions[#{index}]"}
              aria-describedby={"set-version-hint-#{index}"}
              placeholder="Link do vídeo no YouTube"
              class="mt-1 min-h-9 w-full rounded-sm border border-white/10 bg-input px-2 text-body-sm"
            />
          </div>
        </li>
      </ol>
      <button
        type="submit"
        class="booth-feedback booth-press min-h-9 rounded-sm bg-primary-deep px-4 py-2 text-body-sm font-semibold text-white"
      >
        Criar set e baixar as que faltam
      </button>
    </form>
    """
  end
end
