defmodule BeatgridWeb.MixesLive do
  @moduledoc "Curadoria: import + study recorded online DJ sets — the index/list."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.Mixes
  alias BeatgridWeb.MixPresentation

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Mixes.subscribe()

    {:ok,
     assign(socket,
       page_title: "Sets gravados",
       mixes: Mixes.list_mixes(),
       wanted: Mixes.named_unmatched_segments(),
       url: "",
       query: "",
       toast: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     assign(socket,
       review_only?: params["revisao"] == "sem_titulo",
       tab: if(params["aba"] == "buscar", do: :wanted, else: :recordings)
     )}
  end

  @impl true
  def handle_event("import", %{"url" => url}, socket) do
    url = String.trim(url)

    if url == "" do
      {:noreply, socket}
    else
      socket = assign(socket, url: url)

      case Mixes.import_url(url) do
        {:ok, mix} ->
          {:noreply,
           assign(socket,
             mixes: Mixes.list_mixes(),
             url: "",
             toast: %{kind: :ok, message: "Gravação adicionada à fila.", mix_id: mix.id}
           )}

        {:error, :unsupported_source} ->
          {:noreply,
           assign(socket,
             toast: %{
               kind: :error,
               message: "Cole um link do YouTube ou SoundCloud.",
               mix_id: nil
             }
           )}

        {:error, _changeset} ->
          {:noreply, existing_recording_feedback(socket, url)}
      end
    end
  end

  def handle_event("search", %{"query" => query}, socket),
    do: {:noreply, assign(socket, query: query)}

  def handle_event("clear_search", _params, socket), do: {:noreply, assign(socket, query: "")}

  @impl true
  def handle_info({:mix_progress, _payload}, socket) do
    {:noreply,
     assign(socket, mixes: Mixes.list_mixes(), wanted: Mixes.named_unmatched_segments())}
  end

  # Exact URL matches are the existing recording, even if the current search hides it.
  defp existing_recording_feedback(socket, url) do
    mixes = Mixes.list_mixes()

    toast =
      case Enum.find(mixes, &(&1.source_url == url)) do
        nil ->
          %{kind: :error, message: "Não foi possível importar esse link.", mix_id: nil}

        mix ->
          %{kind: :ok, message: "Já existe uma gravação para esse link.", mix_id: mix.id}
      end

    assign(socket, mixes: mixes, toast: toast)
  end

  @impl true
  def render(assigns) do
    pending =
      Map.new(assigns.mixes, fn mix ->
        {mix.id, Enum.count(mix.segments, &MixPresentation.untitled?/1)}
      end)

    matches = search_mixes(assigns.mixes, assigns.query)

    visible =
      if assigns.review_only?, do: Enum.filter(matches, &(pending[&1.id] > 0)), else: matches

    assigns =
      assign(assigns,
        visible_mixes: visible,
        pending: pending,
        review_count: Enum.count(matches, &(pending[&1.id] > 0)),
        repeated_titles:
          assigns.mixes
          |> Enum.frequencies_by(& &1.title)
          |> Enum.filter(fn {title, count} -> title && count > 1 end)
          |> MapSet.new(&elem(&1, 0))
      )

    ~H"""
    <.app_shell flash={@flash} active={:mixes} socket={@socket} viewport>
      <header class="shrink-0 border-b border-white/6 bg-rail">
        <div class="mx-auto grid max-w-[1600px] desk:min-[2000px]:max-w-[2120px] gap-3 px-3 py-3 sm:px-6 desk:grid-cols-[minmax(0,1fr)_minmax(0,32rem)] desk:items-center">
          <h1 class="text-title font-semibold">Sets gravados</h1>
          <form
            id="mix-import-form"
            phx-submit="import"
            class="min-w-0"
          >
            <label
              for="mix-source-url"
              class="mb-1 block text-body-sm text-ink-secondary"
            >
              Link do YouTube ou SoundCloud
            </label>
            <div class="flex min-w-0 flex-1 flex-col gap-2 sm:flex-row">
              <input
                id="mix-source-url"
                type="url"
                name="url"
                value={@url}
                required
                placeholder="Cole o link da gravação"
                class="min-w-0 flex-1 rounded-md border border-white/10 bg-input px-3 py-2 text-body"
              />
              <button
                phx-disable-with="Importando..."
                class="booth-feedback booth-press rounded-md bg-primary-deep px-3 py-2 text-body-sm font-semibold text-white hover:bg-primary-deep/90"
              >
                Importar gravação
              </button>
            </div>
          </form>
        </div>
      </header>
      <div class="@container mx-auto max-w-[1600px] desk:min-[2000px]:max-w-[2120px] px-3 py-5 sm:px-6 desk:flex desk:min-h-0 desk:w-full desk:flex-1 desk:flex-col desk:py-3">
        <div
          :if={@toast}
          id="mix-import-feedback"
          class="mb-3 flex shrink-0 flex-wrap items-center justify-between gap-x-3 gap-y-1"
        >
          <p
            role="status"
            class={[
              "min-w-0 text-body",
              if(@toast.kind == :error, do: "text-coral", else: "text-ink-secondary")
            ]}
          >
            {@toast.message}
          </p>
          <.link
            :if={@toast.mix_id}
            id="mix-import-open"
            navigate={~p"/sets-online/#{@toast.mix_id}"}
            class="inline-flex min-h-9 items-center gap-1.5 rounded-md border border-primary/40 bg-primary/10 px-3 py-1.5 text-body font-semibold text-primary hover:bg-primary/20"
          >
            Abrir ficha <span class="hero-chevron-right size-3.5" aria-hidden="true" />
          </.link>
        </div>

        <section
          id="recorded-mixes"
          class="desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
        >
          <div
            id="recordings-toolbar"
            class="flex shrink-0 flex-wrap items-center justify-between gap-3"
          >
            <h2 class="text-[18px] font-semibold">
              Gravações
              <span class="ml-1 font-mono text-body font-normal text-ink-muted" aria-hidden="true">{length(
                @visible_mixes
              )}/{length(@mixes)}</span>
              <span class="sr-only">{length(@visible_mixes)} de {length(@mixes)} gravações</span>
            </h2>
            <form
              :if={@mixes != [] and @tab == :recordings}
              id="mix-search"
              phx-change="search"
              phx-submit="search"
              class="flex min-w-0 items-center gap-2"
            >
              <label for="mix-query" class="sr-only">Buscar gravações por título ou DJ</label>
              <input
                id="mix-query"
                name="query"
                type="search"
                value={@query}
                phx-debounce="150"
                placeholder="Título ou DJ"
                class="w-full min-w-0 rounded-md border border-white/10 bg-input px-3 py-2 text-body sm:w-56"
              />
              <button
                :if={@query != ""}
                type="button"
                id="mix-search-clear"
                phx-click={JS.focus() |> JS.push("clear_search")}
                phx-remove={JS.focus(to: "#mix-search:has(#mix-search-clear:focus) #mix-query")}
                aria-label="Limpar busca de gravações"
                class="booth-feedback booth-press inline-flex min-h-8 items-center rounded-sm px-1 text-body-sm text-ink-secondary hover:text-ink"
              >Limpar</button>
            </form>
          </div>
          <nav
            :if={@mixes != []}
            aria-label="Filtrar gravações por identificação"
            class="mt-2 flex shrink-0 flex-wrap items-center gap-1 border-b border-white/8 pb-2"
          >
            <.link
              id="recordings-all-filter"
              patch={~p"/sets-online"}
              aria-current={if @tab == :recordings and not @review_only?, do: "true"}
              class="booth-feedback rounded-md px-2.5 py-1.5 text-body-sm text-ink-muted hover:text-ink aria-current:bg-surface-2 aria-current:font-semibold aria-current:text-ink"
            >Todas</.link>
            <.link
              id="recordings-review-filter"
              patch={~p"/sets-online?revisao=sem_titulo"}
              aria-current={if @tab == :recordings and @review_only?, do: "true"}
              class="booth-feedback inline-flex items-center gap-2 rounded-md px-2.5 py-1.5 text-body-sm text-ink-muted hover:text-ink aria-current:bg-surface-2 aria-current:font-semibold aria-current:text-ink"
            >
              Com faixas sem título <span class="font-mono tabular-nums">{@review_count}</span>
            </.link>
            <.link
              id="recordings-wanted-tab"
              patch={~p"/sets-online?aba=buscar"}
              aria-current={if @tab == :wanted, do: "true"}
              title="Faixas com nome que ainda não estão na biblioteca, de todas as gravações"
              class="booth-feedback inline-flex items-center gap-2 rounded-md px-2.5 py-1.5 text-body-sm text-ink-muted hover:text-ink aria-current:bg-surface-2 aria-current:font-semibold aria-current:text-ink"
            >
              Para buscar <span class="font-mono tabular-nums">{length(@wanted)}</span>
            </.link>
          </nav>
          <.wanted_list :if={@tab == :wanted} wanted={@wanted} />
          <div
            :if={@tab == :recordings}
            id="recordings-scroll"
            role="region"
            aria-label="Gravações encontradas"
            tabindex="0"
            class="desk:relative desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-contain desk:pb-2"
          >
            <p :if={@mixes == []} class="mt-3 text-body text-ink-muted">
              Importe uma gravação para conferir as faixas, estudar as transições e salvar recortes na biblioteca.
            </p>
            <p
              :if={@mixes != [] && @visible_mixes == []}
              role="status"
              class="mt-3 text-body text-ink-muted"
            >
              {if @review_only?,
                do: "Nenhuma gravação com faixas sem título neste recorte.",
                else: "Nenhuma gravação corresponde à busca."}
            </p>
            <div
              :if={@visible_mixes != []}
              class="mt-3 divide-y divide-white/8 border-y border-white/8 @min-[48rem]:grid @min-[48rem]:grid-cols-[minmax(0,1fr)_11rem_24rem] @min-[48rem]:gap-x-4 @min-[70rem]:grid-cols-[minmax(0,1fr)_minmax(10rem,0.45fr)_minmax(10rem,0.35fr)_24rem]"
            >
              <div
                aria-hidden="true"
                class="sticky top-0 z-10 hidden bg-base py-2 text-caption text-ink-muted @min-[48rem]:col-span-full @min-[48rem]:grid @min-[48rem]:grid-cols-subgrid"
              >
                <span>Gravação</span>
                <span class="hidden @min-[70rem]:block">DJ</span>
                <span>Situação das faixas</span>
                <div class="grid grid-cols-4 gap-x-4">
                  <span :for={label <- ["Duração", "Faixas", "AudD", "Importado"]}>
                    {label}
                  </span>
                </div>
              </div>
              <article
                :for={mix <- @visible_mixes}
                id={"recorded-mix-#{mix.id}"}
                class="grid gap-y-3 py-3 @min-[48rem]:col-span-full @min-[48rem]:grid-cols-subgrid @min-[48rem]:items-center @min-[48rem]:py-2"
              >
                <div class="min-w-0">
                  <.link
                    navigate={~p"/sets-online/#{mix.id}"}
                    class="group flex min-h-9 min-w-0 items-start justify-between gap-3 rounded-xs text-ink hover:text-primary sm:min-h-0 @min-[48rem]:justify-start"
                  >
                    <span class="min-w-0 text-body-lg font-semibold [overflow-wrap:anywhere] group-hover:underline">
                      {mix.title || mix.source_url}
                      <span
                        :if={MapSet.member?(@repeated_titles, mix.title)}
                        data-title-tag
                        class="ml-1 font-mono text-body-sm font-normal text-ink-muted"
                      >{source_tag(mix)}</span>
                    </span>
                    <span class="inline-flex shrink-0 items-center gap-1 text-body-sm font-semibold text-ink-muted group-hover:text-primary group-focus-visible:text-primary">
                      <span class="@min-[48rem]:sr-only">Abrir ficha</span>
                      <span class="hero-chevron-right size-3.5" aria-hidden="true" />
                    </span>
                  </.link>
                  <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-body text-ink-muted">
                    <span class={[
                      "shrink-0 rounded-xs px-2 py-0.5 text-caption font-semibold",
                      MixPresentation.status_tone(mix.status)
                    ]}>
                      {MixPresentation.status_label(mix.status)}
                    </span>
                    <span :if={mix.audio_deleted_at} class="text-caption text-ink-muted">Áudio apagado</span>
                    <span class="min-w-0 [overflow-wrap:anywhere] @min-[70rem]:hidden">{mix.dj ||
                      "DJ desconhecido"}</span>
                    <a
                      href={mix.source_url}
                      target="_blank"
                      rel="noopener"
                      class="inline-flex min-h-7 items-center gap-1 text-ink-muted underline decoration-white/20 hover:text-ink hover:decoration-current"
                      aria-label={"#{MixPresentation.source_link_label(mix.source)}: #{mix.title || mix.source_url} (nova aba)"}
                    >
                      {MixPresentation.source_link_label(mix.source)}
                      <span class="hero-arrow-up-right size-3" aria-hidden="true" />
                    </a>
                  </div>
                  <p
                    :if={mix.status == :failed and mix.error}
                    class="mt-1 text-body-sm text-coral [overflow-wrap:anywhere]"
                  >
                    {mix.error}
                  </p>
                </div>

                <p class="hidden min-w-0 text-body text-ink-secondary [overflow-wrap:anywhere] @min-[70rem]:block">
                  <span class="sr-only">DJ </span>{mix.dj || "DJ desconhecido"}
                </p>

                <.situation mix={mix} />

                <% audd = MixPresentation.audd_counts(mix.segments) %>
                <dl class="grid grid-cols-2 gap-x-4 gap-y-2 @min-[25rem]:grid-cols-4">
                  <.mix_fact label="Duração" value={MixPresentation.format_clock(mix.duration_ms)} />
                  <.mix_fact label="Faixas" value={length(mix.segments)} />
                  <.mix_fact
                    label="AudD"
                    title="Faixas já consultadas no AudD / faixas da gravação"
                    value={
                      if mix.segments == [],
                        do: "—",
                        else: "#{audd.consulted}/#{length(mix.segments)}"
                    }
                  />
                  <.mix_fact label="Importado" value={format_date(mix.inserted_at)} />
                </dl>
              </article>
            </div>
            <p
              :if={@visible_mixes != []}
              id="recordings-legend"
              class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-caption text-ink-faint"
            >
              <span :for={state <- situation_order()} class="inline-flex items-center gap-1.5">
                <span
                  class={["size-2 rounded-xs", MixPresentation.state_fill(state)]}
                  aria-hidden="true"
                ></span>
                {MixPresentation.state_label(state)}
              </span>
              <span>AudD: consultadas / faixas</span>
            </p>
          </div>
        </section>
      </div>
    </.app_shell>
    """
  end

  defp search_mixes(mixes, query) do
    query = query |> String.trim() |> String.downcase()

    Enum.filter(mixes, fn mix ->
      [mix.title, mix.dj, mix.source_url]
      |> Enum.reject(&is_nil/1)
      |> Enum.any?(&String.contains?(String.downcase(&1), query))
    end)
  end

  # Green, violet, amber: the order the bar and its counts are read in.
  defp situation_order, do: [:in_library, :missing, :untitled]

  # A short handle from the link, for recordings that share a title.
  defp source_tag(mix) do
    uri = URI.parse(mix.source_url || "")
    video = uri.query && URI.decode_query(uri.query)["v"]
    video || (uri.path || "") |> String.split("/", trim: true) |> List.last() || ""
  end

  defp source_name(:fingerprint), do: "AudD"
  defp source_name(:manual), do: "manual"
  defp source_name(:description), do: "descrição"
  defp source_name(_other), do: "—"

  defp youtube_search_url(segment) do
    query = [segment.artist, segment.title] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
    "https://www.youtube.com/results?search_query=" <> URI.encode_www_form(query)
  end

  attr :mix, :map, required: true

  # One bar per recording, in the detail's three colours; each count opens the
  # detail already filtered.
  defp situation(assigns) do
    assigns = assign(assigns, counts: MixPresentation.state_counts(assigns.mix.segments))

    ~H"""
    <div id={"mix-situation-#{@mix.id}"} class="min-w-0">
      <span
        :if={@mix.segments == []}
        class="text-body-sm text-ink-muted"
        aria-label="Sem faixas identificadas"
      >—</span>
      <div
        :if={@mix.segments != []}
        aria-hidden="true"
        class="flex h-1.5 gap-px overflow-hidden rounded-full bg-white/8"
      >
        <span
          :for={state <- situation_order()}
          :if={@counts[state] > 0}
          data-state={state}
          class={MixPresentation.state_fill(state)}
          style={"flex-grow:#{@counts[state]}"}
        ></span>
      </div>
      <p
        :if={@mix.segments != []}
        class="mt-1 flex items-center gap-2 font-mono text-body-sm tabular-nums"
      >
        <.link
          :for={state <- [:in_library, :missing]}
          navigate={~p"/sets-online/#{@mix.id}?situacao=#{MixPresentation.state_param(state)}"}
          aria-label={"#{@counts[state]} #{String.downcase(MixPresentation.state_label(state))} em #{@mix.title || @mix.source_url}"}
          title={MixPresentation.state_label(state)}
          class={[
            "booth-feedback inline-flex min-h-7 items-center rounded-xs hover:underline",
            MixPresentation.state_tone(state)
          ]}
        >
          {@counts[state]}
        </.link>
        <.link
          id={"review-recording-#{@mix.id}"}
          navigate={~p"/sets-online/#{@mix.id}?revisao=sem_titulo"}
          aria-label={"Revisar #{@counts.untitled} #{if @counts.untitled == 1, do: "faixa", else: "faixas"} sem título de #{@mix.title || @mix.source_url}"}
          title="Sem título"
          class={[
            "booth-feedback inline-flex min-h-7 items-center rounded-xs hover:underline",
            MixPresentation.state_tone(:untitled)
          ]}
        >
          {@counts.untitled}
        </.link>
      </p>
    </div>
    """
  end

  attr :wanted, :list, required: true

  # The shopping list a study of recorded sets produces.
  defp wanted_list(assigns) do
    ~H"""
    <div
      id="wanted-scroll"
      role="region"
      aria-label="Faixas para buscar"
      tabindex="0"
      class="@container desk:relative desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-contain desk:pb-2"
    >
      <p :if={@wanted == []} role="status" class="mt-3 text-body text-ink-muted">
        Nenhuma faixa com nome fora da biblioteca. Dê nome às faixas de uma gravação para montar esta lista.
      </p>
      <ul
        :if={@wanted != []}
        id="wanted-tracks"
        class="mt-3 divide-y divide-white/8 border-y border-white/8 @min-[52rem]:grid @min-[52rem]:grid-cols-[minmax(10rem,1.2fr)_minmax(8rem,1fr)_4.5rem_4.5rem_auto] @min-[52rem]:gap-x-4"
      >
        <li
          aria-hidden="true"
          class="sticky top-0 z-10 hidden bg-base py-2 text-caption text-ink-muted @min-[52rem]:col-span-full @min-[52rem]:grid @min-[52rem]:grid-cols-subgrid"
        >
          <span>Faixa</span>
          <span>Gravação</span>
          <span>Início</span>
          <span>Nome</span>
          <span class="text-right">Ação</span>
        </li>
        <li
          :for={segment <- @wanted}
          id={"wanted-#{segment.id}"}
          class="flex flex-wrap items-center gap-x-4 gap-y-1 py-2 @min-[52rem]:col-span-full @min-[52rem]:grid @min-[52rem]:grid-cols-subgrid"
        >
          <p class="min-w-0 basis-full [overflow-wrap:anywhere]">
            <span class="text-body-lg font-semibold text-ink">{segment.title}</span>
            <span :if={segment.artist not in [nil, ""]} class="text-body-sm text-ink-muted">
              · {segment.artist}
            </span>
          </p>
          <p class="min-w-0 text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
            {segment.mix.title || segment.mix.source_url}
          </p>
          <span class="font-mono text-body-sm tabular-nums text-ink-secondary">
            {MixPresentation.format_clock(segment.start_ms)}
          </span>
          <span class="text-body-sm text-ink-muted">
            <span class="sr-only">Nome: </span>{source_name(segment.name_source)}
          </span>
          <div class="ml-auto flex flex-wrap items-center justify-end gap-x-3 gap-y-1 text-body-sm @min-[52rem]:ml-0">
            <.link
              navigate={~p"/sets-online/#{segment.mix_id}?t=#{segment.start_ms}"}
              aria-label={"Ouvir #{segment.title} no set, em #{MixPresentation.format_clock(segment.start_ms)}"}
              class="text-primary-soft underline"
            >
              Ouvir no set
            </.link>
            <a
              href={youtube_search_url(segment)}
              target="_blank"
              rel="noopener"
              aria-label={"Buscar no YouTube: #{segment.title} (nova aba)"}
              class="text-ink-muted underline decoration-white/20 hover:text-ink"
            >
              YouTube
            </a>
            <.link
              :if={segment.mix.audio_path && is_nil(segment.mix.audio_deleted_at)}
              navigate={~p"/sets-online/#{segment.mix_id}?recortar=#{segment.id}"}
              aria-label={"Recortar #{segment.title} da gravação"}
              class="booth-feedback inline-flex items-center gap-1 rounded-md border border-white/10 px-2 py-0.5 text-ink-secondary hover:text-ink"
            >
              <span class="hero-scissors size-3.5" aria-hidden="true" /> Recortar
            </.link>
          </div>
        </li>
      </ul>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :title, :string, default: nil

  defp mix_fact(assigns) do
    ~H"""
    <div title={@title}>
      <dt class="text-caption text-ink-muted @min-[48rem]:sr-only">{@label}</dt>
      <dd class="mt-0.5 font-mono text-body tabular-nums text-ink-secondary">{@value}</dd>
    </div>
    """
  end

  defp format_date(nil), do: "—"
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%d/%m/%Y")
  defp format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%d/%m/%Y")
end
