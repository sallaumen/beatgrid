defmodule BeatgridWeb.FindLive do
  @moduledoc """
  "Achar": one field, open from any screen with ⌘K, that hears a song, takes it to a set and
  opens songs, sets and screens with only the arrows and Enter.

  Rendered once as a sticky nested LiveView in `app_shell`. It reads nothing until it opens.
  The dialog, the cursor and the keys belong to the `.Find` hook, so an arrow answers at once;
  the server only says which options the current step has.
  """
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI

  alias Beatgrid.{Library, Playback, Sets}
  alias Beatgrid.Library.{Normalize, Tracks}
  alias BeatgridWeb.Navigation

  @tracks 7
  @latest 5
  @sets 4

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Playback.subscribe()
      Playback.subscribe_show_start()
    end

    {:ok, reset(socket), layout: false}
  end

  # This sticky surface owns both the finder and the release sheet. Check the
  # shared player too, since a single song need not hold a quiet-mode claim.
  @impl true
  def handle_event("guide_check", _params, socket) do
    quiet = not Playback.sounding?() and is_nil(Playback.now_playing().track_id)
    {:reply, %{quiet: quiet}, socket}
  end

  def handle_event("open", params, socket) do
    context = %{
      booth?: params["path"] == "/discotecagem",
      queue?: params["queue"] == true,
      set_id: cast_id(params["set"]),
      track_id: cast_id(params["track"])
    }

    socket = assign(socket, context: context)

    case present(params["pick"]) do
      [track] -> {:noreply, socket |> assign(track: track) |> step(:set)}
      [] -> {:noreply, step(socket, :find)}
    end
  end

  def handle_event("close", _params, socket), do: {:noreply, reset(socket)}

  def handle_event("find", %{"q" => query}, socket),
    do: {:noreply, socket |> assign(query: String.trim(query)) |> load()}

  def handle_event("back", _params, %{assigns: %{step: :set}} = socket),
    do: {:noreply, step(socket, :track)}

  def handle_event("back", _params, socket), do: {:noreply, step(socket, :find)}

  def handle_event("pick_track", %{"id" => id}, socket) do
    case present(id) do
      [track] -> {:noreply, socket |> assign(track: track) |> step(:track)}
      [] -> {:noreply, socket |> assign(notice: "Essa música saiu da biblioteca.") |> load()}
    end
  end

  def handle_event("choose_set", _params, %{assigns: %{track: %{}}} = socket),
    do: {:noreply, step(socket, :set)}

  def handle_event("add", %{"id" => id}, %{assigns: %{track: %{} = track}} = socket) do
    with uuid when is_binary(uuid) <- cast_id(id),
         %{} = set <- Sets.get(uuid),
         {:ok, added} <- Sets.append_many(set, [track]) do
      better = if added != [], do: Sets.better_place(set, track)

      {:noreply,
       socket |> assign(set: set, added?: added != [], better: better, place: nil) |> step(:added)}
    else
      _ -> {:noreply, assign(socket, notice: "Não foi possível pôr nesse set. Escolha outro.")}
    end
  end

  def handle_event("place", _params, %{assigns: %{better: %{position: position}}} = socket) do
    %{set: set, track: track} = socket.assigns

    case Sets.move_to_position(set, track.id, position) do
      {:ok, place} ->
        {:noreply, socket |> assign(better: nil, place: place) |> step(:added)}

      {:error, _changed} ->
        {:noreply,
         socket
         |> assign(better: nil)
         |> step(:added)
         |> assign(notice: "O set mudou enquanto isso. Escolha o lugar nele.")}
    end
  end

  def handle_event("undo", _params, %{assigns: %{step: :added, added?: true}} = socket) do
    %{set: set, track: track} = socket.assigns
    Sets.remove(set, track)

    {:noreply, socket |> step(:set) |> assign(notice: "“#{title(track)}” saiu de “#{set.name}”.")}
  end

  # A late click on a step that already passed.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:show_started, socket), do: {:noreply, push_event(socket, "guide_hide", %{})}

  def handle_info({:now_playing, %{track_id: id}}, socket) when not is_nil(id),
    do: {:noreply, push_event(socket, "guide_hide", %{})}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp reset(socket) do
    assign(socket,
      open?: false,
      step: :find,
      query: "",
      track: nil,
      set: nil,
      added?: false,
      better: nil,
      place: nil,
      notice: nil,
      context: %{booth?: false, queue?: false, set_id: nil, track_id: nil},
      groups: []
    )
  end

  defp step(socket, step) do
    socket
    |> assign(open?: true, step: step, query: "", notice: nil)
    |> push_event("find_step", %{})
    |> load()
  end

  defp load(socket), do: assign(socket, groups: number(groups(socket.assigns)))

  # Options carry one running number across the groups, for the listbox.
  defp number(groups) do
    {groups, _next} =
      groups
      |> Enum.reject(fn {_name, options} -> options == [] end)
      |> Enum.map_reduce(0, fn {name, options}, first ->
        {{name, Enum.with_index(options, first)}, first + length(options)}
      end)

    groups
  end

  defp groups(%{step: :find, query: "", context: context}) do
    at_hand = at_hand(context)
    known = MapSet.new(at_hand, & &1.id)

    latest =
      (@latest + length(at_hand))
      |> Tracks.latest_present()
      |> Enum.reject(&(&1.id in known))
      |> Enum.take(@latest)

    [
      {"À mão", Enum.map(at_hand, &track_option/1) ++ booth_option(context)},
      {"Chegaram por último", Enum.map(latest, &track_option/1)},
      {"Telas", Enum.map(Navigation.destinations(), &screen_option/1)}
    ]
  end

  defp groups(%{step: :find, query: query} = assigns) do
    [
      {"Músicas", query |> Tracks.find_present(@tracks) |> Enum.map(&track_option/1)},
      {"Sets", assigns |> sets() |> Enum.take(@sets) |> Enum.map(&open_set_option/1)},
      {"Telas",
       for(item <- Navigation.destinations(), named?(item.label, query), do: screen_option(item))}
    ]
  end

  defp groups(%{step: :track, track: track, query: query, context: context}) do
    options = [
      unless(context.booth?, do: play_option(track)),
      context.queue? && queue_option(track, "next", "Tocar em seguida", "hero-forward"),
      context.queue? && queue_option(track, "end", "Pôr no fim da fila", "hero-plus"),
      %{label: "Pôr num set…", icon: "hero-queue-list", event: "choose_set"},
      %{label: "Abrir a faixa", icon: "hero-musical-note", go: ~p"/track/#{track.id}"}
    ]

    [{nil, Enum.filter(options, &(&1 && named?(&1.label, query)))}]
  end

  defp groups(%{step: :set} = assigns),
    do: [{"Em qual set?", assigns |> sets() |> Enum.map(&add_option/1)}]

  defp groups(%{step: :added} = assigns) do
    %{set: set, track: track, context: context, query: query} = assigns

    options = [
      assigns.better && place_option(assigns.better),
      %{
        label: "Ver no set",
        icon: "hero-queue-list",
        go: ~p"/set/#{set.id}?#{%{faixa: track.id}}"
      },
      unless(context.booth?,
        do: %{
          label: "Abrir o set na cabine",
          icon: "hero-adjustments-vertical",
          go: ~p"/discotecagem?#{%{set: set.id}}"
        }
      ),
      %{label: "Achar outra música", icon: "hero-magnifying-glass", event: "back"},
      assigns.added? && %{label: "Desfazer", icon: "hero-arrow-uturn-left", event: "undo"}
    ]

    [{nil, Enum.filter(options, &(&1 && named?(&1.label, query)))}]
  end

  # What the DJ is looking at or hearing: the song playing, then the page's own song.
  defp at_hand(context) do
    [Playback.now_playing().track_id, context.track_id]
    |> Enum.uniq()
    |> Enum.flat_map(&present/1)
  end

  defp present(id) do
    case cast_id(id) do
      nil -> []
      id -> Tracks.library(%{ids: [id]})
    end
  end

  # The open set goes to the booth from here; in the booth it is already playing.
  defp booth_option(%{booth?: false, set_id: id}) when is_binary(id) do
    case Sets.get(id) do
      nil ->
        []

      set ->
        [
          %{
            label: "Abrir “#{set.name}” na cabine",
            icon: "hero-adjustments-vertical",
            go: ~p"/discotecagem?#{%{set: id}}"
          }
        ]
    end
  end

  defp booth_option(_context), do: []

  # The set of the page comes first, then the newest.
  defp sets(%{query: query, context: context}) do
    summaries = Sets.summaries()

    Sets.list()
    |> Enum.filter(&named?(&1.name, query))
    |> Enum.sort_by(&(&1.id != context.set_id))
    |> Enum.map(&{&1, summaries[&1.id], &1.id == context.set_id})
  end

  defp named?(name, query) do
    name = Normalize.normalize(name)
    query |> Normalize.normalize() |> String.split() |> Enum.all?(&String.contains?(name, &1))
  end

  defp track_option(track) do
    %{bpm: bpm, camelot: camelot} = Library.effective(track)

    %{
      label: title(track),
      sub: track.tag_artist,
      icon: "hero-musical-note",
      facts: [bpm && round(bpm), camelot, track.duration_ms && format_ms(track.duration_ms)],
      event: "pick_track",
      id: track.id
    }
  end

  defp open_set_option(row), do: row |> set_option() |> Map.put(:go, ~p"/set/#{elem(row, 0).id}")

  defp add_option({set, _summary, _open?} = row),
    do: row |> set_option() |> Map.merge(%{event: "add", id: set.id})

  defp set_option({set, summary, open?}) do
    %{
      label: set.name,
      sub: open? && "aberto agora",
      icon: "hero-queue-list",
      facts: [if(summary, do: "#{summary.count} faixas", else: "vazio")]
    }
  end

  defp screen_option(item), do: %{label: item.label, icon: item.icon, go: item.href}

  defp play_option(track) do
    %{
      label: "Ouvir",
      icon: "hero-play",
      run:
        JS.dispatch("beatgrid:play",
          to: "#player-audio",
          detail: %{src: ~p"/audio/#{track.id}", id: track.id, preview: true}
        )
    }
  end

  # The queue belongs to the booth on the page, which answers there (assets/js/dj/queue_edit.js).
  defp queue_option(track, at, label, icon) do
    %{
      label: label,
      icon: icon,
      run: JS.dispatch("beatgrid:queue", to: "#dj-booth", detail: %{track: track.id, at: at})
    }
  end

  # Enter on the way in takes the song from the end to the passage it ties together.
  defp place_option(%{position: position, previous: previous, next: next}) do
    %{
      label: "Levar para a #{position}, onde casa melhor",
      sub:
        if(next,
          do: "entre #{title(previous)} e #{title(next)}",
          else: "depois de #{title(previous)}"
        ),
      icon: "hero-arrows-up-down",
      event: "place"
    }
  end

  defp title(track), do: track.tag_title || track.filename

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp prompt(:find), do: "Música, set ou tela"
  defp prompt(:set), do: "Nome do set"
  defp prompt(_step), do: "O que fazer"

  @impl true
  def render(assigns) do
    ~H"""
    <div id="find-root" phx-hook=".Find" data-query={@query} data-step={@step}>
      <BeatgridWeb.WhatsNew.sheet />
      <dialog
        id="find"
        class="find"
        aria-label="Achar música, set ou tela"
        phx-mounted={JS.ignore_attributes("open")}
      >
        <div class="find-panel">
          <div class="find-field">
            <span class="hero-magnifying-glass size-4 shrink-0" aria-hidden="true" />
            <input
              id="find-input"
              type="text"
              role="combobox"
              aria-expanded="true"
              aria-controls="find-options"
              aria-label={prompt(@step)}
              placeholder={prompt(@step)}
              autocomplete="off"
              spellcheck="false"
              phx-mounted={JS.ignore_attributes("aria-activedescendant")}
            />
            <kbd class="dj-keycap" aria-hidden="true">Esc</kbd>
          </div>

          <div :if={@track && @step != :find} class="find-track">
            <div class="min-w-0">
              <p class="find-track-title">{title(@track)}</p>
              <p class="find-sub">{@track.tag_artist}</p>
            </div>
            <p class="find-facts">{facts(track_option(@track))}</p>
            <div id={"find-wave-#{@track.id}"} phx-update="ignore" class="find-wave">
              <canvas data-src={
                ~p"/audio/#{@track.id}/waveform?v=#{DateTime.to_unix(@track.updated_at)}"
              } />
            </div>
          </div>

          <p :if={@step == :added} role="status" class="find-notice" data-tone={@added? && "done"}>
            {cond do
              @place -> "Agora é a #{@place} de"
              @added? -> "Entrou no fim de"
              true -> "Já estava em"
            end} “{@set.name}”.
          </p>
          <p :if={@notice} role="status" class="find-notice">{@notice}</p>

          <div id="find-options" role="listbox" aria-label={prompt(@step)} class="find-options">
            <div :for={{name, options} <- @groups} role="group" aria-label={name}>
              <p :if={name} class="find-group" aria-hidden="true">{name}</p>
              <.option :for={{option, n} <- options} option={option} n={n} />
            </div>
          </div>
          <p :if={@open? and @groups == []} class="find-empty">
            Nada com “{@query}”. Confira a grafia ou procure por uma palavra só.
          </p>

          <p class="find-keys" aria-hidden="true">
            <kbd class="dj-keycap">↑</kbd><kbd class="dj-keycap">↓</kbd>
            escolhe <kbd class="dj-keycap">Enter</kbd>
            segue <kbd class="dj-keycap">Esc</kbd>
            {if @step == :find, do: "fecha", else: "volta"}
          </p>
        </div>
      </dialog>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Find">
        import Find from "@/js/find.js"
        export default Find
      </script>
    </div>
    """
  end

  attr :option, :map, required: true
  attr :n, :integer, required: true

  defp option(%{option: %{go: _path}} = assigns) do
    ~H"""
    <.link
      navigate={@option.go}
      id={"find-option-#{@n}"}
      role="option"
      tabindex="-1"
      class="find-option"
    >
      <.option_text option={@option} />
    </.link>
    """
  end

  defp option(assigns) do
    ~H"""
    <button
      type="button"
      id={"find-option-#{@n}"}
      role="option"
      tabindex="-1"
      class="find-option"
      data-closes={@option[:run] && true}
      phx-click={@option[:event] || @option.run}
      phx-value-id={@option[:id]}
    >
      <.option_text option={@option} />
    </button>
    """
  end

  attr :option, :map, required: true

  defp option_text(assigns) do
    ~H"""
    <span class={[@option.icon, "size-4 shrink-0"]} aria-hidden="true" />
    <span class="min-w-0 flex-1">
      <span class="find-label">{@option.label}</span>
      <span :if={@option[:sub]} class="find-sub">{@option.sub}</span>
    </span>
    <span :if={@option[:facts]} class="find-facts">{facts(@option)}</span>
    """
  end

  defp facts(option), do: option.facts |> Enum.filter(& &1) |> Enum.join(" · ")
end
