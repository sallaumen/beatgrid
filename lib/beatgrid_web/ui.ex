defmodule BeatgridWeb.UI do
  @moduledoc """
  Beatgrid design-system building blocks: the small recurring function
  components (badges, chips, Camelot seal, cover) plus delegates to the pure
  display formatters in `BeatgridWeb.UI.Format`.
  """
  use Phoenix.Component

  alias Beatgrid.Library.{Health, Marker}
  alias BeatgridWeb.NameDiff
  alias BeatgridWeb.UI.Format
  alias Phoenix.LiveView.JS

  defdelegate folder_color(key), to: Format
  defdelegate folder_label(key), to: Format
  defdelegate cover_src(track), to: Format
  defdelegate rating_color(rating), to: Format
  defdelegate camelot_color(code), to: Format
  defdelegate confidence_color(level), to: Format
  defdelegate confidence_label(level), to: Format
  defdelegate transition_label(type), to: Format
  defdelegate format_lufs(lufs), to: Format
  defdelegate format_gain(gain), to: Format
  defdelegate loudness_delta_class(delta), to: Format
  defdelegate format_views(views), to: Format
  defdelegate format_age(date), to: Format
  defdelegate format_ms(ms), to: Format
  defdelegate counted(count, one, many), to: Format
  defdelegate track_count(count), to: Format
  defdelegate moved_label(moved, failed), to: Format
  defdelegate local_time(at), to: Format
  defdelegate local_time(at, format), to: Format
  defdelegate effective_bpm(track), to: Format
  defdelegate effective_camelot(track), to: Format
  defdelegate initials(artist), to: Format
  defdelegate cover_gradient(seed), to: Format

  attr :track, :map, required: true
  attr :interactive, :boolean, default: false

  @doc """
  Selo Ouro (dourado quando confirmado/popular/manual; âmbar com ? quando candidato).
  Com `interactive`, vira um botão clicável (`toggle_gold`) SEMPRE visível — aceso quando
  Ouro (clique remove/reverte), apagado quando não (clique marca). Sem `interactive` (listas),
  é um selo estático que só aparece quando Ouro.
  """
  def ouro_badge(assigns) do
    {is_gold, reason} = Beatgrid.Gold.effective(assigns.track)
    assigns = assign(assigns, gold?: is_gold, reason: reason)

    ~H"""
    <button
      :if={@interactive}
      type="button"
      phx-click="toggle_gold"
      phx-value-id={@track.id}
      title={if @gold?, do: ouro_tooltip(@reason, @track), else: "Clique para marcar como Ouro"}
      aria-label="Selo Ouro"
      aria-pressed={to_string(@gold?)}
      class={[
        "booth-feedback booth-press inline-flex shrink-0 items-center gap-0.5 rounded-full px-1.5 py-px text-[10px] font-semibold",
        @gold? && @reason == :raro_candidato && "bg-amber/15 text-amber",
        @gold? && @reason != :raro_candidato && "bg-gold/20 text-gold",
        not @gold? && "bg-white/5 text-ink-muted hover:text-gold"
      ]}
    >
      <span
        class={[if(@gold?, do: "hero-star-solid", else: "hero-star"), "size-3"]}
        aria-hidden="true"
      />
      <span :if={@gold? && @reason == :raro_candidato} aria-hidden="true">?</span>
    </button>
    <span
      :if={not @interactive and @gold?}
      class={[
        "inline-flex shrink-0 items-center gap-0.5 rounded-full px-1.5 py-px text-[10px] font-semibold",
        @reason == :raro_candidato && "bg-amber/15 text-amber",
        @reason != :raro_candidato && "bg-gold/20 text-gold"
      ]}
      title={ouro_tooltip(@reason, @track)}
      role="img"
      aria-label={ouro_tooltip(@reason, @track)}
    >
      <span class="hero-star-solid size-3" aria-hidden="true" />
      <span :if={@reason == :raro_candidato} aria-hidden="true">?</span>
    </span>
    """
  end

  defp ouro_tooltip(:manual, _t), do: "Ouro — marcado por você"
  defp ouro_tooltip(:popular, t), do: "Ouro — clássico (#{format_views(t.youtube_views)} views)"
  defp ouro_tooltip(:raro_confirmado, _t), do: "Ouro — não está no Soundcharts"
  defp ouro_tooltip(:raro_candidato, _t), do: "Ouro? — candidato (palpite)"
  defp ouro_tooltip(_, _t), do: "Ouro"

  @doc """
  Track cover: the album art (`src`) when available, falling back to a stable
  gradient + initials placeholder (also shown if the image fails to load).
  """
  attr :artist, :string, default: nil
  attr :src, :string, default: nil
  attr :size, :integer, default: 38

  attr :show_initials, :boolean, default: true

  def cover(assigns) do
    {a, b} = cover_gradient(assigns.artist)

    assigns =
      assign(assigns,
        a: a,
        b: b,
        initials: initials(assigns.artist),
        radius: if(assigns.size > 60, do: 14, else: 7)
      )

    ~H"""
    <div
      class="relative flex shrink-0 items-center justify-center overflow-hidden font-semibold text-white/90"
      style={"width:#{@size}px;height:#{@size}px;border-radius:#{@radius}px;font-size:#{max(round(@size / 3.4), 10)}px;background:linear-gradient(135deg,#{@a},#{@b})"}
    >
      <span :if={@show_initials} aria-hidden="true">{@initials}</span>
      <img
        :if={@src}
        src={@src}
        loading="lazy"
        onerror="this.remove()"
        alt=""
        class="absolute inset-0 h-full w-full object-cover"
      />
    </div>
    """
  end

  @doc "Plays this file in the current tab, or toggles it when it is already selected there."
  def toggle_track(detail) do
    JS.dispatch("beatgrid:play",
      to: "#player-audio",
      detail: Map.put(detail, :toggle_if_current, true)
    )
  end

  @doc """
  A round ▶ button that plays a track in the global player (`#player-audio`).
  `preview` jumps to the backend-configured offset; otherwise it starts at 0.
  """
  attr :src, :string, required: true, doc: "the /audio/:id URL"
  attr :track_id, :string, required: true, doc: "track id, for the now-playing lookup"
  attr :preview, :boolean, default: false
  attr :size, :integer, default: 28
  attr :class, :string, default: nil

  attr :set_id, :string,
    default: nil,
    doc: "when set, plays in set-mode (auto-advance) from this track"

  attr :playing?, :boolean,
    default: false,
    doc: "true when this is the current track: shows a spinning disc; click toggles play/pause"

  attr :at_ms, :integer, default: nil, doc: "absolute source start for a prepared recording"

  def play_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={
        toggle_track(%{src: @src, id: @track_id, preview: @preview, set_id: @set_id, at_ms: @at_ms})
      }
      class={[
        "booth-feedback booth-press flex shrink-0 items-center justify-center rounded-full",
        !@playing? && "bg-primary/15 text-primary hover:bg-primary/25",
        @class
      ]}
      style={"width:#{@size}px;height:#{@size}px"}
      title={if @playing?, do: "Tocar ou pausar", else: "Tocar"}
      aria-label={if @playing?, do: "Tocar ou pausar", else: "Tocar"}
    >
      <.vinyl :if={@playing?} size={@size} />
      <span
        :if={!@playing?}
        class={["hero-play-solid", if(@size >= 28, do: "size-4", else: "size-3")]}
        aria-hidden="true"
      />
    </button>
    """
  end

  @doc "Spinning vinyl indicator for the currently-playing track (spin gated by CSS)."
  attr :size, :integer, default: 28

  def vinyl(assigns) do
    ~H"""
    <span
      class="now-playing-disc flex shrink-0 items-center justify-center rounded-full motion-safe:animate-spin"
      style={"width:#{@size}px;height:#{@size}px;background:radial-gradient(circle,#0c0c0f 30%,#3a3a44 33%,#0c0c0f 37%,#3a3a44 46%,#0c0c0f 50%)"}
      aria-hidden="true"
    >
      <span class="block rounded-full bg-primary" style="width:34%;height:34%"></span>
    </span>
    """
  end

  @doc """
  Album cover with a visible play control that targets the global player.
  The overlay is a sibling button (never wrap it in a navigate link, or the click
  would also navigate — keep it outside any `<.link>`).
  """
  attr :src, :string, default: nil, doc: "cover image URL"
  attr :artist, :string, default: nil
  attr :size, :integer, default: 38
  attr :play_src, :string, required: true, doc: "the /audio/:id URL"
  attr :track_id, :string, required: true
  attr :preview, :boolean, default: true

  attr :playing?, :boolean,
    default: false,
    doc: "true when this is the current track: a persistent spinning disc; click toggles"

  def cover_play(assigns) do
    assigns = assign(assigns, :radius, if(assigns.size > 60, do: 14, else: 7))

    ~H"""
    <div class="cover-preview relative shrink-0" style={"width:#{@size}px;height:#{@size}px"}>
      <.cover src={@src} artist={@artist} size={@size} show_initials={false} />
      <button
        type="button"
        phx-click={toggle_track(%{src: @play_src, id: @track_id, preview: @preview})}
        class={[
          "booth-feedback absolute inset-0 flex text-white",
          if(@playing?,
            do: "items-center justify-center bg-black/40",
            else: "items-end justify-end p-0.5 hover:bg-black/55 focus-visible:bg-black/55"
          )
        ]}
        style={"border-radius:#{@radius}px"}
        title={if @playing?, do: "Tocar ou pausar", else: "Tocar"}
        aria-label={if @playing?, do: "Tocar ou pausar", else: "Tocar"}
      >
        <.vinyl :if={@playing?} size={max(trunc(@size * 0.5), 16)} />
        <span
          :if={!@playing?}
          class="cover-preview-glyph grid size-4 place-items-center rounded-full bg-black/70"
          aria-hidden="true"
        >
          <span class="hero-play-solid size-2.5" />
        </span>
      </button>
    </div>
    """
  end

  @doc """
  Manageable list of a track's cue-point markers. Display-only: the host LiveView
  handles `rename_marker` (form submit, Enter saves) and `remove_marker` (✕). The
  time button either seeks the live player (`seekable: true`) or plays this track
  from that marker. Shared by the player popover and the track page.
  """
  attr :markers, :list, required: true, doc: ~s(list of %{"ms" => int, "label" => str | nil})
  attr :track_id, :string, required: true
  attr :play_src, :string, required: true, doc: "the /audio/:id URL (for play-from-marker)"

  attr :seekable, :boolean,
    default: false,
    doc: "true → time button seeks the live player; false → plays this track from the marker"

  attr :id_prefix, :string,
    default: "marker",
    doc:
      "scopes the per-row form ids so two instances (player popover + track page) don't collide"

  attr :empty_hint, :string, default: "Nenhum marcador ainda — toque a faixa e use ＋ para marcar."

  attr :review, :boolean,
    default: false,
    doc:
      "track page: editable time with nudges, listen-before, confirm/discard of detected markers"

  attr :reviewing, :string, default: nil, doc: "edit key of the marker under sequence review"
  attr :sacred, :boolean, default: false, doc: "the ending is protected: Auto ignores the exit"

  def marker_list(assigns) do
    counts = Enum.frequencies_by(assigns.markers, & &1["ms"])

    rows =
      for {point, index} <- Enum.with_index(assigns.markers) do
        ms = point["ms"]
        key = Marker.edit_key(point)
        row_id = if counts[ms] == 1, do: ms, else: "#{key}-#{index}"
        phrase = if point["vocal_source"] == "manual", do: Marker.vocal_label(point)
        {point, phrase, row_id, key}
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <div class="flex flex-col gap-1.5">
      <p :if={@markers == []} class="text-caption text-ink-faint">{@empty_hint}</p>
      <div
        :for={{m, phrase, row_id, key} <- @rows}
        id={@review && "#{@id_prefix}-marker-#{row_id}"}
        data-marker-ms={@review && m["ms"]}
        data-marker-type={@review && Marker.type(m)}
        class={[
          "group flex items-center gap-1.5 rounded-md border bg-white/3 px-2 py-1",
          if(@reviewing == key, do: "border-primary/60", else: "border-white/8"),
          (phrase || @review) && "flex-wrap"
        ]}
      >
        <form
          :if={@review}
          id={"#{@id_prefix}-move-#{row_id}"}
          phx-submit="move_marker"
          class="shrink-0"
        >
          <input type="hidden" name="track_id" value={@track_id} />
          <input type="hidden" name="ms" value={m["ms"]} />
          <input type="hidden" name="marker_key" value={key} />
          <input
            type="text"
            name="position"
            value={Format.timecode(m["ms"])}
            inputmode="decimal"
            autocomplete="off"
            aria-label={"Posição de #{marker_type_name(Marker.type(m))} (#{Format.timecode(m["ms"])}); Enter salva"}
            title="Corrigir a posição (Enter salva)"
            class="w-[4.75rem] rounded-sm bg-transparent px-1 py-0.5 font-mono text-body tabular-nums focus:bg-white/5"
            style={"color:#{Marker.color(m)}"}
          />
        </form>
        <button
          :if={!@review}
          type="button"
          phx-click={
            if @seekable,
              do: JS.dispatch("beatgrid:seek", to: "#player-audio", detail: %{ms: m["ms"]}),
              else:
                JS.dispatch("beatgrid:play",
                  to: "#player-audio",
                  detail: %{src: @play_src, id: @track_id, at_ms: m["ms"]}
                )
          }
          class="min-h-6 shrink-0 font-mono text-[11px] hover:underline"
          style={"color:#{Marker.color(m)}"}
          title="Pular para este ponto"
        >
          {format_ms(m["ms"])}
        </button>
        <div class="flex shrink-0 overflow-hidden rounded border border-white/10">
          <button
            :for={t <- Marker.types()}
            type="button"
            phx-click="set_marker_type"
            phx-value-ms={m["ms"]}
            phx-value-marker_key={key}
            phx-value-track_id={@track_id}
            phx-value-type={t}
            aria-pressed={to_string(Marker.type(m) == t)}
            aria-label={"#{marker_type_title(t)} em #{format_ms(m["ms"])}"}
            class={[
              "font-semibold leading-none marker-type-button",
              if(@review,
                do: "min-h-7 px-1.5 text-caption",
                else: "min-h-6 min-w-6 px-1 text-[9px] uppercase"
              ),
              (Marker.type(m) == t && "text-black") || "text-ink-muted hover:text-ink"
            ]}
            style={
              if(Marker.type(m) == t,
                do: "background:#{Marker.color(m)}"
              )
            }
            title={marker_type_title(t)}
          >
            {if @review, do: marker_type_name(t), else: marker_type_abbrev(t)}
          </button>
        </div>
        <%!-- The name is what the DJ reads: it keeps a floor and the actions wrap first. --%>
        <form
          id={"#{@id_prefix}-rename-#{row_id}"}
          phx-submit="rename_marker"
          class={["flex-1", if(@review, do: "min-w-28", else: "min-w-0")]}
        >
          <input type="hidden" name="track_id" value={@track_id} />
          <input type="hidden" name="ms" value={m["ms"]} />
          <input type="hidden" name="marker_key" value={key} />
          <input
            type="text"
            name="label"
            value={m["label"]}
            placeholder={
              if Marker.type(m) == "vocal",
                do: "Palavra ou frase cantada",
                else: "nomear (Enter salva)…"
            }
            aria-label={
              if Marker.type(m) == "vocal",
                do: "Frase cantada em #{format_ms(m["ms"])}",
                else: "Nome do marcador em #{format_ms(m["ms"])}"
            }
            class="w-full rounded bg-transparent px-1 py-0.5 text-[12px] text-ink placeholder:text-ink-faint focus:bg-white/5"
          />
        </form>
        <span
          :if={@review && marker_fact(m, @sacred)}
          class="shrink-0 font-mono text-caption text-ink-muted"
        >
          {marker_fact(m, @sacred)}
        </span>
        <button
          :if={@review}
          type="button"
          phx-click={
            JS.dispatch("beatgrid:play",
              to: "#player-audio",
              detail: %{src: @play_src, id: @track_id, at_ms: max(m["ms"] - 4_000, 0)}
            )
          }
          aria-label={"Ouvir 4 s antes de #{Format.timecode(m["ms"])}"}
          title="Ouvir 4 s antes"
          class="inline-flex min-h-7 shrink-0 items-center gap-1 rounded-sm px-1.5 font-mono text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink"
        >
          <span class="hero-play-solid size-3" aria-hidden="true" /> −4 s
        </button>
        <button
          :if={@review && confirmable?(m)}
          type="button"
          phx-click="confirm_marker"
          phx-value-track_id={@track_id}
          phx-value-ms={m["ms"]}
          phx-value-marker_key={key}
          aria-label={"Confirmar #{marker_type_name(Marker.type(m))} em #{Format.timecode(m["ms"])}"}
          class="min-h-7 shrink-0 rounded-sm border border-white/10 px-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
        >
          Confirmar
        </button>
        <button
          :if={@review && Marker.type(m) == "cue" && m["role"] != "chorus"}
          type="button"
          phx-click="confirm_chorus"
          phx-value-ms={m["ms"]}
          phx-value-marker_key={key}
          aria-label={"É o refrão em #{Format.timecode(m["ms"])}"}
          title="Grava este ponto como o início do refrão"
          class={[
            "min-h-7 shrink-0 rounded-sm border px-2 text-body-sm font-semibold",
            if(recurrence?(m),
              do: "border-primary/40 bg-primary/10 text-primary hover:bg-primary/20",
              else: "border-white/10 text-ink-secondary hover:text-ink"
            )
          ]}
        >
          É o refrão
        </button>
        <span
          :if={Marker.auto?(m) && !(@review && confirmable?(m))}
          class="text-ink-faint shrink-0 rounded bg-white/5 px-1 text-[9px] uppercase"
          title="Marcador automático (análise de áudio)"
        >
          auto
        </span>
        <span
          :if={@review && !Marker.auto?(m) && is_integer(m["detected_ms"])}
          class="shrink-0 text-caption text-green"
          title="Detectado pela análise e conferido por você"
        >
          conferido
        </span>
        <button
          type="button"
          phx-click="remove_marker"
          phx-value-track_id={@track_id}
          phx-value-ms={m["ms"]}
          phx-value-marker_key={key}
          class="grid size-6 shrink-0 place-items-center rounded-sm text-ink-muted hover:bg-white/5 hover:text-coral"
          title={remove_marker_label(m, phrase, @review)}
          aria-label={remove_marker_label(m, phrase, @review)}
        >
          <span class="hero-x-mark size-4" aria-hidden="true" />
        </button>
        <div
          :if={@review}
          class={[
            "w-full gap-1.5 pb-0.5",
            if(@reviewing == key, do: "flex", else: "hidden group-focus-within:flex")
          ]}
        >
          <button
            :for={{label, name, attrs} <- marker_nudges()}
            type="button"
            phx-click="nudge_marker"
            phx-value-track_id={@track_id}
            phx-value-ms={m["ms"]}
            phx-value-marker_key={key}
            aria-label={"#{name} em #{Format.timecode(m["ms"])}"}
            class="min-h-7 rounded-sm border border-white/10 px-2 font-mono text-caption text-ink-secondary hover:text-ink"
            {attrs}
          >
            {label}
          </button>
        </div>
        <div
          :if={phrase}
          class="flex w-full items-center gap-2 border-t border-white/8 pt-1"
        >
          <label
            for={"#{@id_prefix}-vocal-label-#{row_id}"}
            class="shrink-0 text-caption font-semibold text-primary-soft"
          >
            Voz<span class="sr-only"> em {format_ms(m["ms"])}</span>
          </label>
          <form
            id={"#{@id_prefix}-vocal-#{row_id}"}
            phx-submit="rename_vocal_marker"
            class="min-w-0 flex-1"
          >
            <input type="hidden" name="track_id" value={@track_id} />
            <input type="hidden" name="ms" value={m["ms"]} />
            <input type="hidden" name="marker_key" value={key} />
            <input
              id={"#{@id_prefix}-vocal-label-#{row_id}"}
              type="text"
              name="label"
              value={phrase}
              title="Editar frase cantada (Enter salva)"
              class="w-full rounded-sm bg-transparent px-1 py-0.5 text-body text-ink focus:bg-white/5"
            />
          </form>
          <button
            type="button"
            phx-click="remove_vocal_marker"
            phx-value-ms={m["ms"]}
            phx-value-marker_key={key}
            phx-value-track_id={@track_id}
            aria-label={"Remover apenas a frase vocal em #{format_ms(m["ms"])}"}
            title="Remover apenas a frase vocal"
            class="grid size-6 shrink-0 place-items-center rounded-sm text-ink-muted hover:bg-white/5 hover:text-coral"
          >
            <span class="hero-x-mark size-4" aria-hidden="true" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp remove_marker_label(_marker, phrase, _review) when is_binary(phrase),
    do: "Remover marcador e frase vocal"

  defp remove_marker_label(marker, _phrase, true) do
    verb = if Marker.auto?(marker), do: "Descartar", else: "Remover"
    "#{verb} #{marker_type_name(Marker.type(marker))} em #{Format.timecode(marker["ms"])}"
  end

  defp remove_marker_label(_marker, _phrase, _review), do: "Remover marcador"

  defp marker_nudges do
    [
      {"−1 batida", "Recuar uma batida", %{"phx-value-beats" => "-1"}},
      {"−0,1 s", "Recuar um décimo de segundo", %{"phx-value-delta_ms" => "-100"}},
      {"+0,1 s", "Avançar um décimo de segundo", %{"phx-value-delta_ms" => "100"}},
      {"+1 batida", "Avançar uma batida", %{"phx-value-beats" => "1"}}
    ]
  end

  # A detected recurrence feeds the set's entry choice only while it stays automatic.
  defp confirmable?(m), do: Marker.auto?(m) && !recurrence?(m)

  defp recurrence?(m),
    do: Marker.auto?(m) and m["role"] in ["repeated_vocal", "repeated_section"]

  # The one stored fact a DJ needs beside the time; never lyric text.
  defp marker_fact(%{"type" => "outro"}, true), do: "ignorada pelo Auto"

  defp marker_fact(%{"type" => "outro", "drop_db" => drop}, _sacred) when is_number(drop),
    do: "queda de #{decimal(drop)} dB"

  defp marker_fact(%{"role" => "chorus"}, _sacred), do: "refrão"

  defp marker_fact(%{"role" => role, "repeat_ms" => later}, _sacred)
       when role in ["repeated_vocal", "repeated_section"] and is_integer(later),
       do: "refrão? repete em #{Format.timecode(later)}"

  defp marker_fact(_marker, _sacred), do: nil

  defp decimal(number), do: number |> Float.round(1) |> to_string() |> String.replace(".", ",")

  defp marker_type_name("intro"), do: "Entrada"
  defp marker_type_name("outro"), do: "Saída"
  defp marker_type_name("vocal"), do: "Voz"
  defp marker_type_name(_cue), do: "Cue"

  defp marker_type_abbrev("intro"), do: "in"
  defp marker_type_abbrev("outro"), do: "out"
  defp marker_type_abbrev("vocal"), do: "voz"
  defp marker_type_abbrev(_cue), do: "cue"

  defp marker_type_title("intro"), do: "Entrada (mix-in)"
  defp marker_type_title("outro"), do: "Saída (mix-out)"
  defp marker_type_title("vocal"), do: "Voz · marque o início da palavra ou frase cantada"
  defp marker_type_title(_cue), do: "Cue genérico"

  @doc """
  The address of a recording's wave. Only the sound renews it: a new tag or score keeps the
  wave the browser already has.
  """
  @spec wave_path(Beatgrid.Library.Track.t()) :: String.t()
  def wave_path(track) do
    version = :erlang.phash2({track.content_sha256, track.file_size_bytes, track.loudness_lufs})
    "/audio/#{track.id}/waveform?v=#{version}"
  end

  @doc "App shell: left nav rail + main content + the sticky global player."
  attr :active, :atom, default: :biblioteca
  attr :socket, Phoenix.LiveView.Socket, required: true
  # Every page passes @flash — the shell is the ONE place flashes render (there
  # is no LiveView layout; without this, every put_flash in the app is invisible).
  attr :flash, :map, default: %{}
  attr :viewport, :boolean, default: false, doc: "opts into a bounded desktop workspace"

  attr :blocked, :integer,
    default: nil,
    doc: "tracks that will not play, for a page that keeps the count live; nil reads it once"

  slot :inner_block, required: true

  def app_shell(assigns) do
    ~H"""
    <BeatgridWeb.Layouts.flash_group flash={@flash} />
    <div
      class="beatgrid-shell flex min-h-screen flex-col bg-base text-ink md:flex-row"
      data-workspace={if @viewport, do: "viewport"}
    >
      <a
        href="#workspace-content"
        class="sr-only focus:fixed focus:top-2 focus:left-2 focus:z-50 focus:not-sr-only focus:rounded-md focus:bg-surface focus:px-3 focus:py-2 focus:text-ink"
      >
        Ir para o conteúdo
      </a>
      <BeatgridWeb.Navigation.menu active={@active} blocked={@blocked}>
        <:arrival>
          {live_render(@socket, BeatgridWeb.ArrivalLive, id: "arrival-view", sticky: true)}
        </:arrival>
      </BeatgridWeb.Navigation.menu>
      <main
        id="workspace-content"
        tabindex="-1"
        phx-mounted={
          if @active == :biblioteca,
            do: JS.focus(to: "body:not(:has(:focus)) #library-empty a:first-of-type")
        }
        class="min-w-0 flex-1"
      >
        {render_slot(@inner_block)}
      </main>
      {live_render(@socket, BeatgridWeb.PlayerLive, id: "player", sticky: true)}
      {live_render(@socket, BeatgridWeb.FindLive, id: "find-view", sticky: true)}
    </div>
    """
  end

  @doc "Genre-folder badge."
  attr :folder, :string, required: true

  def folder_badge(assigns) do
    ~H"""
    <span
      class="bg-folder-badge inline-flex max-w-full items-center rounded-sm px-2 py-[2px] text-[10px] font-semibold [overflow-wrap:anywhere]"
      style={"--c:#{folder_color(@folder)}"}
    >
      {folder_label(@folder)}
    </span>
    """
  end

  @doc "Match-confidence chip."
  attr :level, :atom, default: nil

  def confidence_chip(assigns) do
    ~H"""
    <span
      class="bg-token-chip inline-flex items-center rounded-xs px-[7px] py-[2px] text-[9.5px] font-bold uppercase tracking-wide"
      style={"--c:#{confidence_color(@level)}"}
      data-confidence={if @level in [:high, :medium, :low], do: @level, else: :none}
    >
      {confidence_label(@level)}
    </span>
    """
  end

  @health_labels %{
    not_in_library: {"Fora da biblioteca", "A faixa está em quarentena ou saiu da biblioteca."},
    missing_file: {"Arquivo ausente", "O arquivo não está mais no disco."},
    corrupt: {"Corrompido", "O arquivo não decodifica até o fim."},
    truncated: {"Mais curta", "A gravação é mais curta que a do catálogo."},
    defective: {"Com defeito", "Você marcou esta gravação com a tag “com defeito”."},
    gain_pending:
      {"Ganho pendente", "O volume medido está fora da tolerância e o ganho não foi aplicado."},
    no_lyrics: {"Sem letra", "A faixa ainda não foi transcrita."},
    no_exit:
      {"Sem saída", "A duração da faixa é desconhecida; a passagem não sabe onde ela termina."},
    no_bpm: {"Sem BPM", "Nenhum BPM manual, de catálogo ou detectado."},
    move_pending: {"Sugestão de pasta", "Há uma sugestão de pasta esperando sua decisão."},
    rename_pending: {"Renomear", "Há uma sugestão de nome de arquivo esperando sua decisão."},
    duplicate_suspect: {"Duplicata", "A faixa está num grupo de duplicatas ainda não resolvido."}
  }

  @doc "The pt-BR name of a `Beatgrid.Library.Health` problem, as the chips and filters write it."
  @spec health_label(Health.problem()) :: String.t()
  def health_label(problem), do: @health_labels |> Map.fetch!(problem) |> elem(0)

  @doc "One sentence saying what a `Beatgrid.Library.Health` problem means for the DJ."
  @spec health_hint(Health.problem()) :: String.t()
  def health_hint(problem), do: @health_labels |> Map.fetch!(problem) |> elem(1)

  @doc "The colour token of a health severity: coral blocks, amber prepares, muted ink waits."
  @spec health_color(Health.severity()) :: String.t()
  def health_color(:blocking), do: "var(--color-coral)"
  def health_color(:preparation), do: "var(--color-amber)"
  def health_color(:curation), do: "var(--color-ink-muted)"

  @doc """
  The problems of a track (`Beatgrid.Library.Health.for_tracks/1`) as chips,
  gravest first: at most `max`, then "+N". Renders nothing for a healthy track.
  Pass `severities` to keep a dense row to the serious ones.
  """
  attr :problems, :list, required: true
  attr :max, :integer, default: 2
  attr :severities, :list, default: [:blocking, :preparation, :curation]
  attr :click, :string, default: nil, doc: "event pushed with `problem` when a chip is clicked"
  attr :rest, :global

  def health_chips(assigns) do
    {shown, hidden} =
      Health.problems()
      |> Enum.filter(&(&1 in assigns.problems and Health.severity(&1) in assigns.severities))
      |> Enum.split(assigns.max)

    assigns =
      assign(assigns,
        shown: shown,
        hidden: Enum.map_join(hidden, ", ", &health_label/1),
        more: length(hidden)
      )

    ~H"""
    <span :if={@shown != []} class="inline-flex min-w-0 items-center gap-1" data-health {@rest}>
      <%= for problem <- @shown do %>
        <button
          :if={@click}
          type="button"
          phx-click={@click}
          phx-value-problem={problem}
          class={health_chip_class()}
          style={"--c:#{health_color(Health.severity(problem))}"}
          data-problem={problem}
          data-severity={Health.severity(problem)}
          title={health_hint(problem)}
        >
          {health_label(problem)}
        </button>
        <span
          :if={!@click}
          class={health_chip_class()}
          style={"--c:#{health_color(Health.severity(problem))}"}
          data-problem={problem}
          data-severity={Health.severity(problem)}
          title={health_hint(problem)}
        >
          {health_label(problem)}
        </span>
      <% end %>
      <span :if={@more > 0} class="font-mono text-caption text-ink-muted" title={@hidden}>
        +{@more}<span class="sr-only">: {@hidden}</span>
      </span>
    </span>
    """
  end

  defp health_chip_class,
    do:
      "bg-token-chip inline-flex items-center whitespace-nowrap rounded-xs px-1.5 py-0.5 text-caption font-bold uppercase tracking-wide"

  @doc "Camelot seal (mono pill)."
  attr :value, :string, default: nil

  def camelot_seal(assigns) do
    ~H"""
    <span
      :if={@value}
      class="bg-token-chip inline-flex items-center justify-center rounded-full font-mono text-[11px] font-semibold"
      style={"--c:#{camelot_color(@value)};min-width:30px;height:21px;padding:0 6px"}
    >
      {@value}
    </span>
    <span :if={!@value} class="text-ink-faint text-[11px]">—</span>
    """
  end

  @doc "Decodes a rating control value, keeping an unrated track distinct from zero."
  @spec parse_rating(term()) :: {:ok, 0..10 | nil} | :error
  def parse_rating("clear"), do: {:ok, nil}

  def parse_rating(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 0..10 -> {:ok, n}
      _ -> :error
    end
  end

  def parse_rating(_value), do: :error

  @doc "A single-track score. The compact arrangement fits a library row's action menu."
  attr :value, :integer, default: nil
  attr :compact, :boolean, default: false
  attr :event, :string, default: "set_rating"
  attr :track_id, :string, default: nil

  def rating_control(assigns) do
    ~H"""
    <div
      id={if @track_id, do: "library-score-#{@track_id}", else: "track-score"}
      phx-hook=".RatingKeys"
      role="toolbar"
      aria-label="Nota da faixa"
      class={["grid grid-cols-6 gap-1", !@compact && "sm:flex"]}
      style={"--rating-color:#{rating_color(@value)}"}
    >
      <button
        :for={n <- 0..10}
        type="button"
        phx-click={@event}
        phx-value-n={n}
        phx-value-track_id={@track_id}
        aria-label={"Nota #{n}"}
        tabindex={if n == @value, do: "0", else: "-1"}
        aria-pressed={to_string(n == @value)}
        class="booth-feedback booth-press min-h-8 min-w-0 flex-1 rounded-md border border-white/8 bg-input font-mono text-body font-semibold text-ink-muted hover:border-white/20"
        style={
          is_integer(@value) && n <= @value &&
            "background:var(--rating-color);color:var(--color-base)"
        }
      >
        {n}
      </button>
      <button
        type="button"
        phx-click={@event}
        phx-value-n="clear"
        phx-value-track_id={@track_id}
        tabindex={if is_nil(@value), do: "0", else: "-1"}
        aria-pressed={to_string(is_nil(@value))}
        class="booth-feedback booth-press min-h-8 rounded-md border border-white/8 bg-input px-1 text-caption font-semibold leading-tight text-ink-muted hover:text-ink aria-pressed:text-ink"
      >
        Sem nota
      </button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".RatingKeys">
      export default {
        mounted() {
          this.onFocus = (event) => this.tabStop(event.target);
          this.onKey = (event) => {
            if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
            const buttons = Array.from(this.el.querySelectorAll("button"));
            const index = buttons.indexOf(event.target);
            if (index < 0) return;

            let next;
            switch (event.key) {
              case "Home": next = 0; break;
              case "End": next = buttons.length - 1; break;
              case "ArrowLeft": next = (index + buttons.length - 1) % buttons.length; break;
              case "ArrowRight": next = (index + 1) % buttons.length; break;
              case "ArrowUp":
              case "ArrowDown": {
                // The compact score wraps into rows; find the button in the same column.
                const sibling = buttons.find(button =>
                  button !== event.target && button.offsetLeft === event.target.offsetLeft &&
                  (event.key === "ArrowUp" ? button.offsetTop < event.target.offsetTop : button.offsetTop > event.target.offsetTop));
                if (!sibling) return;
                next = buttons.indexOf(sibling);
                break;
              }
              default: return;
            }
            event.preventDefault();
            buttons[next].focus();
          };
          this.el.addEventListener("focusin", this.onFocus);
          this.el.addEventListener("keydown", this.onKey);
        },
        updated() {
          if (this.el.contains(document.activeElement)) this.tabStop(document.activeElement);
        },
        tabStop(target) {
          if (target.tagName !== "BUTTON") return;
          for (const button of this.el.querySelectorAll("button")) button.tabIndex = button === target ? 0 : -1;
        },
        destroyed() {
          this.el.removeEventListener("focusin", this.onFocus);
          this.el.removeEventListener("keydown", this.onKey);
        }
      }
    </script>
    """
  end

  # ── Mixing console (REC SET) ───────────────────────────────────────────────

  @dimension_colors %{
    style: "#8b7bf0",
    harmony: "#2d9cff",
    intensity: "#5ad1a0",
    bpm: "#ffb020",
    rating: "#ff5d6c"
  }

  @doc "Hex color for a scoring dimension (matches the fader colors)."
  def dimension_color(key), do: Map.get(@dimension_colors, key, "#9498a6")

  @doc """
  A vertical weight fader — one channel of the REC SET mixing console. The native
  range is rotated (`writing-mode: vertical-lr; direction: rtl`) so dragging up =
  more weight; a colocated `.Fader` hook pushes `set_weight` on slider *release*
  (the native `change` event). The recessed track shows a fill in the dimension's
  color so the channel reads at a glance.
  """
  attr :dim, :atom, required: true, doc: ":style | :harmony | :intensity | :bpm | :rating"
  attr :label, :string, required: true
  attr :value, :integer, required: true

  attr :nonce, :integer,
    default: 0,
    doc: "bump to force the native range to re-mount (e.g. on Resetar)"

  def fader(assigns) do
    assigns =
      assign(assigns,
        color: dimension_color(assigns.dim),
        dim_str: Atom.to_string(assigns.dim),
        id: "fader-#{assigns.nonce}-#{assigns.dim}",
        fill: max(min(assigns.value, 100), 0)
      )

    ~H"""
    <div class="flex w-12 shrink-0 flex-col items-center gap-2">
      <span class="font-mono text-[13px] font-semibold tabular-nums" style={"color:#{@color}"}>
        {@value}
      </span>
      <div
        class="relative flex h-36 w-7 items-end justify-center overflow-hidden rounded-md border border-white/8 bg-deep"
        style="box-shadow:inset 0 1px 3px rgba(0,0,0,.6)"
      >
        <div
          class="pointer-events-none absolute inset-x-0 bottom-0 rounded-b-md"
          style={"height:#{@fill}%;background:linear-gradient(180deg,color-mix(in srgb,#{@color} 70%,transparent),color-mix(in srgb,#{@color} 22%,transparent))"}
        >
        </div>
        <span
          class="pointer-events-none absolute inset-x-1 top-1/2 h-px -translate-y-1/2 bg-white/8"
          aria-hidden="true"
        ></span>
        <input
          id={@id}
          type="range"
          min="0"
          max="100"
          step="1"
          value={@value}
          phx-hook=".Fader"
          data-dim={@dim_str}
          data-value={@value}
          aria-label={"Peso: #{@label}"}
          class="relative h-32 w-7 cursor-pointer appearance-none bg-transparent"
          style={"writing-mode:vertical-lr;direction:rtl;accent-color:#{@color}"}
        />
      </div>
      <span class="text-[10px] font-semibold uppercase tracking-wide text-ink-muted">{@label}</span>
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".Fader">
      export default {
        mounted() {
          this.el.addEventListener("change", () => {
            this.pushEvent("set_weight", { dim: this.el.dataset.dim, value: this.el.value })
          })
        },
        updated() {
          this.el.value = this.el.dataset.value
        }
      }
    </script>
    """
  end

  @doc """
  Score-composition bar for one candidate: five inline segments whose widths are
  each dimension's contribution (`weight × breakdown[dim]`) normalized to the row
  total, colored by `dimension_color/1`. Reads as "what's driving this match".
  """
  attr :breakdown, :map, required: true
  attr :weights, :map, required: true

  def composition_bar(assigns) do
    assigns = assign(assigns, :segments, composition_segments(assigns.breakdown, assigns.weights))

    ~H"""
    <div class="flex h-1.5 w-full overflow-hidden rounded-full bg-white/6" aria-hidden="true">
      <span
        :for={{dim, pct} <- @segments}
        :if={pct > 0}
        class="h-full first:rounded-l-full last:rounded-r-full"
        style={"width:#{pct}%;background:#{dimension_color(dim)}"}
        title={"#{dimension_label(dim)} #{Float.round(pct, 0) |> trunc()}%"}
      ></span>
    </div>
    """
  end

  @composition_dims [:style, :harmony, :intensity, :bpm, :rating]

  defp composition_segments(breakdown, weights) do
    contributions =
      Map.new(@composition_dims, fn dim ->
        weight = Map.get(weights, dim, 0)
        part = Map.get(breakdown, dim, 0.0) || 0.0
        {dim, weight * part}
      end)

    total = contributions |> Map.values() |> Enum.sum()

    if total > 0 do
      Enum.map(@composition_dims, fn dim ->
        {dim, Map.fetch!(contributions, dim) / total * 100}
      end)
    else
      Enum.map(@composition_dims, fn dim -> {dim, 0.0} end)
    end
  end

  defp dimension_label(:style), do: "Estilo"
  defp dimension_label(:harmony), do: "Tom"
  defp dimension_label(:intensity), do: "Energia"
  defp dimension_label(:bpm), do: "Tempo"
  defp dimension_label(:rating), do: "Nota"

  @doc "Compact rating badge (table)."
  attr :value, :integer, default: nil

  def rating_badge(assigns) do
    ~H"""
    <span
      :if={is_integer(@value)}
      class="bg-token-chip inline-flex items-center justify-center rounded-sm font-mono text-[12px] font-semibold"
      style={"--c:#{rating_color(@value)};width:28px;height:22px"}
    >
      {@value}
    </span>
    <span :if={!is_integer(@value)} class="text-ink-faint text-[12px]">–</span>
    """
  end

  @doc """
  Review card for one suggestion (a rename or an AI classification). Presentational:
  the LiveView maps a suggestion to these attrs and handles the `toggle_select`/
  `reject`/`edit_start`/`edit_save`/`edit_cancel` events (each carries `id` + `type`).

  Selection (`selected`) is ephemeral UI state owned by the LiveView — ticking the
  checkbox never mutates the row, so the list never reorders mid-review. Only the
  "Aplicar" action writes to disk.
  """
  attr :id, :string, required: true
  attr :type, :atom, required: true, doc: ":rename | :classification"
  attr :status, :atom, required: true, doc: ":pending | :rejected | :applied …"
  attr :selected, :boolean, default: false, doc: "checkbox state (queued to apply)"
  attr :selectable, :boolean, default: true, doc: "false hides the checkbox (e.g. Auditoria)"
  attr :editing, :boolean, default: false
  attr :return_focus, :boolean, default: false
  attr :artist, :string, default: nil
  attr :title, :string, default: nil
  attr :from, :string, default: nil, doc: "rename: old filename (struck)"
  attr :to, :string, default: nil, doc: "rename: new filename; classification: target folder key"

  attr :from_folder, :string,
    default: nil,
    doc: "classification: current folder key (nil = inbox)"

  attr :confidence_level, :atom, default: nil
  attr :rationale, :string, default: nil, doc: "classification: AI justification"
  attr :apply_error, :string, default: nil, doc: "recoverable error while applying this review"
  attr :audit, :string, default: nil, doc: "rename: audit flag text"
  attr :folders, :list, default: [], doc: "classification: folder options for the edit picker"
  attr :audio_src, :string, default: nil, doc: "URL to preview the track (▶ skips to 20s)"
  attr :track_id, :string, default: nil, doc: "track id for the global player"
  attr :track_path, :string, default: nil, doc: "optional contextual track detail route"
  attr :cover_src, :string, default: nil, doc: "album art URL"
  attr :playing?, :boolean, default: false, doc: "true when this card's track is the current one"
  slot :extra, doc: "optional extra action buttons (e.g. audit-tab actions)"
  slot :action, doc: "optional quiet action beside Editar"

  def suggestion_card(assigns) do
    {from_parts, to_parts} =
      if assigns.type == :rename, do: NameDiff.parts(assigns.from, assigns.to), else: {[], []}

    assigns = assign(assigns, from_parts: from_parts, to_parts: to_parts)

    ~H"""
    <article
      id={@id}
      aria-labelledby={"review-title-#{@id}"}
      class={[
        "booth-feedback grid min-w-0 grid-cols-[auto_minmax(0,1fr)] items-start gap-x-3 gap-y-2 px-2 py-2 @2xl:grid-cols-[auto_minmax(0,1fr)_minmax(0,2fr)_auto] @2xl:px-3",
        @selected && "bg-green/5",
        @status == :rejected && "bg-coral/5",
        @playing? && "ring-1 ring-inset ring-primary/50"
      ]}
    >
      <.cover_play
        :if={@audio_src && @track_id}
        src={@cover_src}
        artist={@artist}
        size={42}
        play_src={@audio_src}
        track_id={@track_id}
        preview={true}
        playing?={@playing?}
      />
      <.cover :if={!(@audio_src && @track_id)} src={@cover_src} artist={@artist} size={42} />
      <div class="min-w-0">
        <h2
          id={"review-title-#{@id}"}
          class="text-body-lg font-semibold text-ink [overflow-wrap:anywhere]"
        >
          <.link
            :if={@track_id}
            navigate={@track_path || "/track/#{@track_id}"}
            class="hover:text-primary hover:underline"
          >
            {@title}
          </.link>
          <%= if !@track_id do %>
            {@title}
          <% end %>
        </h2>
        <div class="mt-1 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
          <p :if={@artist} class="text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
            {@artist}
          </p>
          <.confidence_chip level={@confidence_level} />
          <span
            :if={@audit}
            class="bg-token-chip inline-flex min-w-0 items-center gap-1 rounded-xs px-1.5 py-0.5 text-caption font-bold uppercase tracking-wide [overflow-wrap:anywhere]"
            style="--c:var(--color-amber)"
          >
            <span class="hero-exclamation-triangle size-3 shrink-0" aria-hidden="true" /> {@audit}
          </span>
        </div>
      </div>

      <div class="col-span-full min-w-0 @2xl:col-span-1">
        <%!-- Stacked in one mono column, the two names line up and the change shows itself. --%>
        <dl :if={!@editing and @type == :rename} class="font-mono text-body leading-[1.5]">
          <dt class="sr-only">Atual</dt>
          <dd class="text-ink-muted [overflow-wrap:anywhere]">
            <.name_parts parts={@from_parts} changed="text-coral-soft" />
          </dd>
          <dt class="sr-only">Proposta</dt>
          <dd class="text-ink [overflow-wrap:anywhere]">
            <.name_parts parts={@to_parts} changed="rounded-xs bg-green/12 text-green" />
          </dd>
        </dl>
        <dl
          :if={!@editing and @type == :classification}
          class="flex flex-wrap items-center gap-x-2 gap-y-1"
        >
          <dt class="sr-only">Atual</dt>
          <dd class="min-w-0">
            <.folder_badge :if={@from_folder} folder={@from_folder} />
            <span :if={!@from_folder} class="text-body text-ink-secondary">Inbox</span>
          </dd>
          <dt class="flex items-center text-green">
            <span class="hero-arrow-right-mini size-4" aria-hidden="true" />
            <span class="sr-only">Proposta</span>
          </dt>
          <dd class="min-w-0"><.folder_badge folder={@to} /></dd>
        </dl>

        <form
          :if={@editing}
          id={"edit-#{@id}"}
          phx-mounted={JS.focus(to: "#value-#{@id}")}
          phx-submit="edit_save"
          class="booth-context grid gap-2 sm:grid-cols-[minmax(0,1fr)_auto]"
        >
          <input type="hidden" name="sid" value={@id} />
          <input type="hidden" name="type" value={@type} />
          <div class="min-w-0">
            <label for={"value-#{@id}"} class="mb-1 block text-body-sm font-medium text-ink-secondary">
              {if @type == :classification, do: "Pasta proposta", else: "Nome proposto"}
            </label>
            <select
              :if={@type == :classification}
              id={"value-#{@id}"}
              name="value"
              class="w-full rounded-md border border-white/10 bg-input px-3 py-2 text-body"
            >
              <option :for={f <- @folders} value={f.key} selected={f.key == @to}>
                {f.display_name}
              </option>
            </select>
            <input
              :if={@type != :classification}
              id={"value-#{@id}"}
              name="value"
              value={@to}
              class="w-full rounded-md border border-white/10 bg-input px-3 py-2 font-mono text-body"
            />
          </div>
          <div class="flex flex-wrap items-end justify-end gap-2">
            <button
              type="button"
              phx-click="edit_cancel"
              class="booth-feedback booth-press rounded-md px-3 py-2 text-body text-ink-secondary hover:text-ink"
            >
              Cancelar
            </button>
            <button class="booth-feedback booth-press rounded-md bg-primary-deep px-3 py-2 text-body font-semibold text-white">
              Salvar
            </button>
          </div>
        </form>
        <p
          :if={@rationale}
          class="mt-0.5 text-body-sm text-ink-secondary [overflow-wrap:anywhere]"
        >
          <span class="font-semibold text-ink-muted">IA:</span> {@rationale}
        </p>
      </div>

      <p
        :if={@apply_error}
        class="col-span-full text-body text-ink-secondary @2xl:col-start-2 @2xl:col-end-5"
      >
        {@apply_error}
      </p>

      <div class="col-span-full flex flex-wrap items-center gap-1.5 @2xl:col-span-1 @2xl:col-start-4 @2xl:row-start-1 @2xl:justify-end">
        <button
          :if={@selectable and @status != :rejected}
          type="button"
          phx-click="toggle_select"
          phx-value-id={@id}
          aria-pressed={to_string(@selected)}
          aria-label={"#{if @selected, do: "Marcada", else: "Marcar"}: #{@title}"}
          class={[
            "booth-feedback booth-press inline-flex items-center justify-center gap-1.5 rounded-md px-3 py-2 text-body font-semibold",
            select_btn_class(@selected)
          ]}
        >
          <span class={[
            "flex size-4 items-center justify-center rounded-[4px] border",
            checkbox_class(@selected)
          ]}>
            <span :if={@selected} class="hero-check-mini size-3" aria-hidden="true" />
          </span>
          {if @selected, do: "Marcada", else: "Marcar"}
        </button>
        {render_slot(@action)}
        <span
          :if={@status == :rejected}
          class="rounded-md border border-coral/30 bg-coral/10 px-3 py-2 text-center text-body font-semibold text-coral"
        >
          Rejeitada
        </span>
        <button
          :if={!@editing}
          id={"review-edit-#{@id}"}
          phx-mounted={if @return_focus, do: JS.focus()}
          phx-click="edit_start"
          phx-value-id={@id}
          phx-value-type={@type}
          aria-label={"Editar sugestão: #{@title}"}
          class="booth-feedback booth-press rounded-md px-3 py-2 text-body text-ink-secondary hover:bg-input hover:text-ink"
        >
          Editar
        </button>
        <button
          phx-click="reject"
          phx-value-id={@id}
          phx-value-type={@type}
          aria-label={"#{if @status == :rejected, do: "Reabrir", else: "Rejeitar"} sugestão: #{@title}"}
          class={[
            "booth-feedback booth-press rounded-md px-3 py-2 text-body",
            reject_btn_class(@status)
          ]}
        >
          {if @status == :rejected, do: "Reabrir", else: "Rejeitar"}
        </button>
      </div>

      <div
        :if={@extra != []}
        class="col-span-full flex flex-wrap items-center gap-1.5 @2xl:col-start-2 @2xl:col-end-5"
      >
        {render_slot(@extra)}
      </div>
    </article>
    """
  end

  attr :parts, :list, required: true
  attr :changed, :string, required: true

  defp name_parts(assigns) do
    ~H"""
    <span
      :for={{kind, text} <- @parts}
      class={["whitespace-pre-wrap", kind == :changed && @changed]}
      phx-no-format
    >{text}</span>
    """
  end

  attr :key, :atom, required: true

  @doc "Inline warning when an integration isn't configured; renders nothing when it is."
  def integration_gate(assigns) do
    ~H"""
    <span :if={not Beatgrid.Integrations.configured?(@key)} class="text-[11px] text-amber-300/90">
      Configure {Beatgrid.Integrations.missing_env(@key)} no <code>.env</code>
    </span>
    """
  end

  defp select_btn_class(true), do: "bg-green text-[#0b0c10]"

  defp select_btn_class(false),
    do: "bg-green/12 text-green border border-green/30 hover:bg-green/20"

  defp checkbox_class(true), do: "border-[#0b0c10] bg-[#0b0c10] text-green"
  defp checkbox_class(false), do: "border-green/45"

  defp reject_btn_class(:rejected),
    do: "border border-white/10 bg-input text-ink-secondary hover:text-ink"

  defp reject_btn_class(_), do: "text-ink-muted hover:bg-coral/10 hover:text-coral"
  @doc "Use the same numbered colors in the night plan and performance."
  def block_color(index) do
    token =
      Enum.at(~w(primary-soft amber coral-soft green violet-pink blue color-ink-secondary), index)

    "--block-color:var(--#{token})"
  end

  def pad_block(number), do: String.pad_leading(to_string(number), 2, "0")
end
