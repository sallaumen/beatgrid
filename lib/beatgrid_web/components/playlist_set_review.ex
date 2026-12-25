defmodule BeatgridWeb.PlaylistSetReview do
  @moduledoc "Batch version review for the recordings missing from a Spotify set."
  use BeatgridWeb, :html

  alias BeatgridWeb.MixPresentation

  attr :rows, :list, required: true
  attr :review_id, :string, required: true

  def versions(assigns) do
    pending = Enum.count(assigns.rows, & &1[:local_options])
    missing = Enum.count(assigns.rows, &is_nil(&1.library_id))

    assigns =
      assign(assigns,
        local: length(assigns.rows) - pending - missing,
        pending: pending,
        missing: missing
      )

    ~H"""
    <form
      id="playlist-set-versions"
      phx-hook=".PlaylistLinks"
      phx-submit="confirm_playlist_set"
      class="-mx-1 mt-2 min-h-0 space-y-2 overflow-y-auto px-1 pb-1"
    >
      <input type="hidden" name="review_id" value={@review_id} />
      <h3 class="text-body font-semibold">Versões para o set</h3>
      <p id="playlist-set-summary" class="text-body-sm text-ink-muted">
        {if @local == 1, do: "1 local", else: "#{@local} locais"} · {@pending} a conferir · {@missing} do YouTube
      </p>
      <ol class="divide-y divide-white/10">
        <li :for={{row, index} <- Enum.with_index(@rows)} class="min-w-0 py-2">
          <p id={"set-version-title-#{index}"} class="block break-words text-body font-semibold">
            {index + 1}. {row.artist} · {row.title}
          </p>
          <p :if={row.library_id && !row[:local_options]} class="text-body-sm text-ink-muted">
            Usar faixa da biblioteca <span class="break-all">{row[:local_path]}</span>
          </p>
          <p :if={row[:library_review]} class="text-body-sm text-primary-soft">
            Só parte dos artistas coincide. Escolha um arquivo local ou cole um link do YouTube.
          </p>
          <div :if={row[:local_options]} class="relative mt-1">
            <select
              id={"set-version-#{index}"}
              name={"versions[#{index}]"}
              aria-labelledby={"set-version-title-#{index}"}
              class="h-9 w-full min-w-0 appearance-none truncate rounded-sm border border-white/10 bg-input pl-2 pr-8 text-body-sm"
            >
              <option :if={row[:library_review]} value="">Escolha uma faixa local</option>
              <option :for={file <- row.local_options} value={file.id}>{file.rel_path}</option>
            </select>
            <span
              aria-hidden="true"
              class="hero-chevron-down pointer-events-none absolute right-2 top-1/2 size-4 -translate-y-1/2 text-ink-secondary"
            ></span>
          </div>
          <input
            :if={row[:library_review]}
            id={"set-alternative-#{index}"}
            type="url"
            name={"alternatives[#{index}]"}
            aria-label={"Link de outra versão de #{row.title} no YouTube"}
            placeholder="Link de outra versão no YouTube"
            class="mt-1 min-h-9 w-full rounded-sm border border-white/10 bg-input px-2 text-body-sm"
          />
          <div :if={!row.library_id && row.versions != []} class="relative mt-1">
            <select
              data-alternative={"set-alternative-#{index}"}
              id={"set-version-#{index}"}
              aria-labelledby={"set-version-title-#{index}"}
              name={"versions[#{index}]"}
              class="h-9 w-full min-w-0 appearance-none truncate rounded-sm border border-white/10 bg-input pl-2 pr-8 text-body-sm"
            >
              <option :for={video <- row.versions} value={video.id}>
                {video_label(video)}
              </option>
              <option value="link">Usar outro link do YouTube</option>
            </select>
            <span
              aria-hidden="true"
              class="hero-chevron-down pointer-events-none absolute right-2 top-1/2 size-4 -translate-y-1/2 text-ink-secondary"
            ></span>
          </div>
          <input
            :if={!row.library_id && row.versions != []}
            id={"set-alternative-#{index}"}
            name={"alternatives[#{index}]"}
            aria-label={"Outro link de #{row.title} no YouTube"}
            type="url"
            hidden
            placeholder="Cole o link do vídeo escolhido"
            class="mt-1 min-h-9 w-full rounded-sm border border-white/10 bg-input px-2 text-body-sm"
          />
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
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PlaylistLinks">
      export default {
        mounted() {
          this.change = event => {
            if (event.target.matches("[data-alternative]")) this.sync(event.target);
          };
          this.el.addEventListener("change", this.change);
          this.syncAll();
        },
        updated() { this.syncAll(); },
        syncAll() {
          this.el.querySelectorAll("[data-alternative]").forEach(select => this.sync(select));
        },
        sync(select) {
          const field = this.el.querySelector("#" + select.dataset.alternative);
          const custom = select.value === "link";
          field.hidden = !custom;
          field.disabled = !custom;
          field.required = custom;
        },
        destroyed() { this.el.removeEventListener("change", this.change); }
      }
    </script>
    """
  end

  defp video_label(video) do
    time = if video[:duration_s], do: MixPresentation.format_clock(video.duration_s * 1000)
    Enum.join(Enum.reject([time, video.title, video[:channel]], &is_nil/1), " · ")
  end
end
