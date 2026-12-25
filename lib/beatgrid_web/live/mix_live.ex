defmodule BeatgridWeb.MixLive do
  @moduledoc "Curadoria: study one recorded online set — segment timeline + transition map."
  use BeatgridWeb, :live_view

  import BeatgridWeb.MixPresentation, only: [format_clock: 1, playable?: 1]
  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias Beatgrid.Library.{GenreFolders, Normalize}
  alias Beatgrid.Mixes
  alias Beatgrid.Mixes.Transition
  alias Beatgrid.Playback
  alias Beatgrid.YouTube.Link
  alias BeatgridWeb.MixPresentation
  alias BeatgridWeb.TrackNavigation
  alias Phoenix.LiveView.JS

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    case Mixes.get_with_dj_parts(id) do
      nil ->
        {:ok,
         socket |> put_flash(:error, "Set não encontrado.") |> push_navigate(to: ~p"/sets-online")}

      mix ->
        if connected?(socket), do: Mixes.subscribe()

        review? = params["revisao"] == "sem_titulo"

        first_untitled =
          if review?,
            do: Enum.find(mix.segments, &MixPresentation.untitled?/1)

        {:ok,
         assign(socket,
           review_segment_id: first_untitled && first_untitled.id,
           recordings_params: recordings_params(params),
           page_title: mix.title || "Set",
           filter: nil,
           start_at: nil,
           suggest: nil,
           split: nil,
           undo: nil,
           recognition: nil,
           progress: nil,
           recorte: nil,
           recorte_initial: nil,
           recorte_version: 0,
           latest_cut: nil,
           folders: GenreFolders.list()
         )
         |> assign_mix(mix)
         |> load_wave()}
    end
  end

  # `?situacao=` filters the list, `?t=` positions the player (never plays) and
  # `?recortar=` opens the cut editor on a segment: the links the index hands out.
  @impl true
  def handle_params(params, _uri, %{assigns: %{mix: mix}} = socket) do
    filter =
      MixPresentation.state_from_param(params["situacao"]) ||
        if(params["revisao"] == "sem_titulo", do: :untitled)

    socket =
      assign(socket,
        filter: filter,
        start_at: parse_start(params["t"]),
        rows: segment_rows(mix.segments, filter)
      )

    segment = Enum.find(mix.segments, &(&1.id == params["recortar"]))

    if segment && playable?(mix) && is_nil(socket.assigns.recorte),
      do: {:noreply, open_recorte(socket, segment)},
      else: {:noreply, socket}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp recordings_params(params) do
    if params["t"] || params["recortar"] || params["aba"] == "buscar" do
      case MixPresentation.wanted_query(params) do
        "" -> %{aba: "buscar"}
        query -> %{aba: "buscar", q: query}
      end
    else
      review? = (params["lista"] || params["revisao"]) == "sem_titulo"
      MixPresentation.recording_params(MixPresentation.recording_query(params), review?)
    end
  end

  defp parse_start(value) do
    case Integer.parse(to_string(value)) do
      {ms, ""} when ms >= 0 -> ms
      _other -> nil
    end
  end

  @impl true
  def handle_info(
        {:mix_progress, %{stage: "cut_done", mix_id: id, title: title, track_id: track_id}},
        %{assigns: %{mix: %{id: id}}} = socket
      ) do
    {:noreply, socket |> reload_mix() |> assign(latest_cut: %{id: track_id, title: title})}
  end

  def handle_info(
        {:mix_progress, %{mix_id: id, stage: stage}},
        %{assigns: %{mix: %{id: id}}} = socket
      )
      when stage in ["wave_ready", "wave_failed"] do
    {:noreply,
     assign(socket, wave_version: Mixes.wave_version(id), wave_failed: stage == "wave_failed")}
  end

  # The batch tally stays on screen until the DJ closes it: it is the receipt of a paid run.
  def handle_info(
        {:mix_progress, %{mix_id: id, stage: "recognize_done"} = payload},
        %{assigns: %{mix: %{id: id}}} = socket
      ) do
    {:noreply,
     socket
     |> reload_mix()
     |> assign(
       progress: nil,
       recognition: Map.take(payload, [:matched, :no_match, :error, :total])
     )}
  end

  # These stages tick many times per run before anything is stored, so only the
  # label moves. Every other payload (a status, a recognized segment, a finished
  # stage) follows a write and reads the mix again.
  def handle_info(
        {:mix_progress, %{mix_id: id, stage: stage} = payload},
        %{assigns: %{mix: %{id: id}}} = socket
      )
      when stage in ["segments", "boundaries", "dj_vision"] and not is_map_key(payload, :status) do
    {:noreply, assign(socket, progress: progress_label(payload))}
  end

  def handle_info(
        {:mix_progress, %{mix_id: id} = payload},
        %{assigns: %{mix: %{id: id}}} = socket
      ) do
    {:noreply, socket |> reload_mix() |> assign(progress: progress_label(payload))}
  end

  def handle_info({:mix_progress, _}, socket), do: {:noreply, socket}

  @impl true
  def handle_event("retry_wave", _, socket), do: {:noreply, load_wave(socket)}

  def handle_event(
        "save_segment",
        %{"segment_id" => id, "artist" => artist, "title" => title},
        socket
      ) do
    with %{} = seg <- segment(socket, id),
         {:ok, _} <- Mixes.identify_segment_manually(seg, artist, title) do
      {:noreply, socket |> edited() |> push_event("mix-segment-saved", %{id: seg.id})}
    else
      nil -> {:noreply, segment_gone(socket)}
      {:error, _changeset} -> {:noreply, put_flash(socket, :error, name_too_long())}
    end
  end

  # The review line: "Artista - Título", Enter, next untitled track.
  def handle_event("name_segment", %{"segment_id" => id, "name" => name}, socket) do
    {artist, title} = Mixes.parse_identification(name)

    with %{} = seg <- segment(socket, id),
         false <- title == "",
         {:ok, _} <- Mixes.identify_segment_manually(seg, artist, title) do
      {:noreply, socket |> edited() |> advance_review(seg)}
    else
      nil -> {:noreply, segment_gone(socket)}
      # An empty line is a skip: the track stays untitled and the review moves on.
      true -> {:noreply, advance_review(socket, segment(socket, id))}
      {:error, _changeset} -> {:noreply, put_flash(socket, :error, name_too_long())}
    end
  end

  def handle_event("suggest_tracks", %{"segment_id" => id, "name" => name}, socket) do
    panel? = match?(%{segment_id: ^id, panel?: true}, socket.assigns.suggest)

    {:noreply,
     assign(socket,
       suggest: %{
         segment_id: id,
         query: name,
         tracks: Mixes.library_candidates(name),
         panel?: panel?
       }
     )}
  end

  def handle_event("open_link", %{"id" => id}, socket) do
    case segment(socket, id) do
      nil ->
        {:noreply, segment_gone(socket)}

      seg ->
        query = seg.title || ""

        {:noreply,
         assign(socket,
           suggest: %{
             segment_id: id,
             query: query,
             tracks: Mixes.library_candidates(query),
             panel?: true
           }
         )}
    end
  end

  def handle_event("close_link", _params, socket), do: {:noreply, assign(socket, suggest: nil)}

  def handle_event("link_segment", %{"segment" => id, "track" => track_id}, socket) do
    with %{} = seg <- segment(socket, id),
         {:ok, _} <- Mixes.link_segment_to_track(seg, track_id) do
      socket = edited(socket)

      {:noreply,
       if(MixPresentation.untitled?(seg), do: advance_review(socket, seg), else: socket)}
    else
      nil ->
        {:noreply, segment_gone(socket)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> edited()
         |> put_flash(:error, "Essa faixa não está mais na biblioteca. Escolha outra.")}
    end
  end

  def handle_event("unlink_segment", %{"id" => id}, socket) do
    with %{} = seg <- segment(socket, id),
         {:ok, _} <- Mixes.unlink_segment(seg) do
      {:noreply, edited(socket)}
    else
      _ -> {:noreply, segment_gone(socket)}
    end
  end

  def handle_event("reject_recognition", %{"id" => id}, socket) do
    with %{} = seg <- segment(socket, id),
         {:ok, _} <- Mixes.reject_recognition(seg) do
      {:noreply, edited(socket)}
    else
      nil -> {:noreply, segment_gone(socket)}
      {:error, _reason} -> {:noreply, edited(socket)}
    end
  end

  def handle_event("show_previous", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.rows, &(&1.seg.id == id)) do
      %{previous: %{id: previous_id}, merge_version: nil} ->
        path = filter_path(socket.assigns.mix, socket.assigns.recordings_params, nil)

        {:noreply,
         socket |> push_patch(to: path) |> push_event("mix-show-previous", %{id: previous_id})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("merge_segment", %{"id" => id, "version" => version}, socket)
      when is_binary(version) do
    case Enum.find(socket.assigns.rows, &(&1.seg.id == id)) do
      %{merge_version: ^version} -> merge_reviewed(socket, id, version)
      _ -> {:noreply, socket}
    end
  end

  def handle_event("merge_segment", _params, socket), do: {:noreply, socket}

  # The player reports where it is. Nothing is written until the DJ confirms the
  # absolute recording time shown, including the current cut offset.
  def handle_event("split_at", %{"ms" => ms}, socket) when is_number(ms) do
    at_ms = round(ms)

    case Enum.find(socket.assigns.mix.segments, &contains?(&1, at_ms, socket.assigns.mix)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Nenhuma faixa nesse ponto da gravação.")}

      seg ->
        {:noreply, assign(socket, split: %{segment_id: seg.id, at_ms: at_ms}, undo: nil)}
    end
  end

  def handle_event("nudge_split", %{"delta" => delta}, %{assigns: %{split: %{} = split}} = socket)
      when delta in ~w(-5000 -1000 1000 5000) do
    at_ms = max(split.at_ms + String.to_integer(delta), 0)
    {:noreply, assign(socket, split: %{split | at_ms: at_ms})}
  end

  def handle_event("cancel_split", _params, socket), do: {:noreply, assign(socket, split: nil)}

  def handle_event("confirm_split", _params, %{assigns: %{split: %{} = split}} = socket) do
    mix = socket.assigns.mix
    index = Enum.find_index(mix.segments, &(&1.id == split.segment_id))

    case Mixes.split_segment(mix, split.segment_id, split.at_ms) do
      {:ok, %{undo: undo}} ->
        message =
          "Faixa #{(index || 0) + 1} dividida em #{format_clock(split.at_ms)}. A segunda metade ficou sem título."

        {:noreply,
         socket |> edited() |> assign(split: nil, undo: %{message: message, edit: undo})}

      {:error, reason} ->
        {:noreply, socket |> reload_mix() |> put_flash(:error, segment_edit_error(reason))}
    end
  end

  def handle_event("undo_segment_edit", _params, %{assigns: %{undo: %{edit: edit}}} = socket) do
    case Mixes.undo_segment_edit(socket.assigns.mix, edit) do
      {:ok, _count} ->
        {:noreply, socket |> edited() |> put_flash(:info, "Operação desfeita.")}

      {:error, reason} ->
        {:noreply, socket |> edited() |> put_flash(:error, segment_edit_error(reason))}
    end
  end

  def handle_event(event, _params, socket)
      when event in ~w(nudge_split confirm_split undo_segment_edit),
      do: {:noreply, socket}

  def handle_event("dismiss_recognition", _params, socket),
    do: {:noreply, assign(socket, recognition: nil)}

  def handle_event("reanalyze", _params, socket) do
    mix = socket.assigns.mix

    case Mixes.reanalyze_tracks(mix) do
      {:ok, _job} -> {:noreply, edited(socket)}
      {:error, reason} -> analysis_error(socket, reason)
    end
  end

  def handle_event("delete_audio", params, socket) do
    case Mixes.release_audio(socket.assigns.mix, params["cache"]) do
      {:ok, {_mix, disposition}} ->
        message =
          case disposition do
            :removed -> "Áudio apagado (análise preservada)."
            :shared -> "Áudio desvinculado deste set. A cópia é compartilhada com outro set."
          end

        {:noreply,
         socket
         |> put_flash(:info, message)
         |> reload_mix()}

      {:error, %Beatgrid.Error{code: :mix_audio_changed}} ->
        {:noreply,
         socket
         |> reload_mix()
         |> put_flash(:error, "A cópia de áudio mudou. Confira o set antes de apagar.")}

      {:error, %Beatgrid.Error{code: :mix_audio_in_use}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Áudio mantido. Um recorte, análise ou reconhecimento deste set ainda precisa dele."
         )}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, "Não consegui apagar o áudio. O arquivo continua no disco.")}
    end
  end

  def handle_event("redownload_audio", _params, socket) do
    case Mixes.redownload_audio(socket.assigns.mix) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Baixando o áudio de novo — atualiza quando terminar.")
         |> reload_mix()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Não consegui re-baixar o áudio.")}
    end
  end

  def handle_event("analyze_all", _p, socket) do
    case Mixes.analyze_all(socket.assigns.mix) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Analisando tudo — atualiza quando terminar.")
         |> reload_mix()}

      {:error, reason} ->
        analysis_error(socket, reason)
    end
  end

  def handle_event("recognize_all", _params, socket) do
    mix = socket.assigns.mix

    # A stale button must not queue a paid run the screen says is empty.
    with %{fresh: fresh} when fresh > 0 <- MixPresentation.audd_counts(mix.segments),
         {:ok, _} <- Mixes.recognize_unnamed(mix) do
      {:noreply, put_flash(socket, :info, "Reconhecimento iniciado — atualiza quando terminar.")}
    else
      %{fresh: 0} ->
        {:noreply, put_flash(socket, :info, "Nada novo para consultar no AudD.")}

      {:error, :no_credentials} ->
        {:noreply, put_flash(socket, :error, "Configure AUDD_API_TOKEN no .env.")}
    end
  end

  def handle_event("recognize_retry_all", _params, socket) do
    case Mixes.recognize_unnamed(socket.assigns.mix, true) do
      {:ok, _} ->
        {:noreply,
         put_flash(socket, :info, "Tentando reconhecer tudo de novo — atualiza quando terminar.")}

      {:error, :no_credentials} ->
        {:noreply, put_flash(socket, :error, "Configure AUDD_API_TOKEN no .env.")}
    end
  end

  def handle_event("recognize_seg", %{"id" => id}, socket) do
    case segment(socket, id) do
      nil ->
        {:noreply, segment_gone(socket)}

      seg ->
        case Mixes.recognize_segment(seg) do
          {:ok, _} ->
            {:noreply, put_flash(socket, :info, "Reconhecendo a faixa…")}

          {:error, :no_credentials} ->
            {:noreply, put_flash(socket, :error, "Configure AUDD_API_TOKEN no .env.")}
        end
    end
  end

  def handle_event("dj_manual", %{"timestamps" => text}, socket) do
    mix = socket.assigns.mix
    {:noreply, dj_division_result(socket, Mixes.set_dj_parts_manual(mix, text))}
  end

  def handle_event("dj_chapters", _params, socket) do
    mix = socket.assigns.mix
    {:noreply, dj_division_result(socket, Mixes.set_dj_parts_from_chapters(mix))}
  end

  def handle_event("dj_audio", _params, socket) do
    mix = socket.assigns.mix
    {:noreply, dj_detection_result(socket, Mixes.detect_djs_by_audio(mix))}
  end

  def handle_event("dj_image", _params, socket) do
    mix = socket.assigns.mix
    {:noreply, dj_detection_result(socket, Mixes.detect_djs_by_image(mix))}
  end

  def handle_event("dj_clear", _params, socket) do
    mix = socket.assigns.mix

    case Mixes.clear_dj_parts(mix) do
      {_deleted, nil} ->
        {:noreply,
         socket
         |> put_flash(:info, "Divisão por DJ removida.")
         |> reload_mix()}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Não foi possível remover a divisão por DJ.")}
    end
  end

  def handle_event("rename_dj", %{"part_id" => id, "name" => name}, socket) do
    case Mixes.rename_dj_part(id, name) do
      {:ok, _part} ->
        {:noreply, reload_mix(socket)}

      {:error, :not_found} ->
        {:noreply, reload_mix(socket)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Não foi possível renomear a divisória.")
         |> reload_mix()}
    end
  end

  def handle_event("delete_dj", %{"id" => id}, socket) do
    case Mixes.delete_dj_part(id) do
      {:ok, _part} ->
        {:noreply, socket |> put_flash(:info, "Divisória removida.") |> reload_mix()}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Não foi possível remover a divisória.")
         |> reload_mix()}
    end
  end

  def handle_event("open_recorte", params, socket) do
    {:noreply, open_recorte(socket, params["segment"] && segment(socket, params["segment"]))}
  end

  def handle_event(event, params, socket)
      when event in ~w(close_recorte recorte_mode recorte_change nudge_recorte mark_recorte create_recorte) do
    version = Integer.to_string(socket.assigns.recorte_version)

    if socket.assigns.recorte && Map.get(params, "draft_version", version) == version do
      handle_recorte(event, params, socket)
    else
      {:noreply, socket}
    end
  end

  defp open_recorte(socket, seg) do
    initial = recorte_prefill(socket.assigns.mix, seg)

    assign(socket,
      recorte: initial,
      recorte_initial: initial,
      recorte_version: socket.assigns.recorte_version + 1
    )
  end

  defp merge_reviewed(socket, id, version) do
    mix = socket.assigns.mix
    index = Enum.find_index(mix.segments, &(&1.id == id)) || 0

    case Mixes.merge_segments(mix, id, version) do
      {:ok, %{undo: undo}} ->
        socket = edited(socket)
        count = length(socket.assigns.mix.segments)

        message =
          "Faixas #{index} e #{index + 1} juntadas. #{count} #{if count == 1, do: "faixa", else: "faixas"} no set."

        {:noreply, assign(socket, undo: %{message: message, edit: undo})}

      {:error, reason} ->
        {:noreply, socket |> edited() |> put_flash(:error, segment_edit_error(reason))}
    end
  end

  defp segment(socket, id), do: Enum.find(socket.assigns.mix.segments, &(&1.id == id))

  defp segment_gone(socket),
    do:
      socket
      |> edited()
      |> put_flash(:error, "Essa faixa não existe mais. A lista foi atualizada.")

  defp name_too_long, do: "Artista e título aceitam até 255 caracteres cada."

  # Any edit to the segments ends the undo window and closes the library search.
  defp edited(socket), do: socket |> reload_mix() |> assign(undo: nil, suggest: nil)

  # Focus and player follow the review to the next untitled track after this one,
  # wrapping to the first; the hook keeps a playing set playing and a paused one paused.
  defp advance_review(socket, nil), do: socket

  defp advance_review(socket, seg) do
    untitled = Enum.filter(socket.assigns.mix.segments, &MixPresentation.untitled?/1)

    next =
      Enum.find(untitled, &(&1.position > seg.position and &1.id != seg.id)) ||
        Enum.find(untitled, &(&1.id != seg.id))

    push_event(socket, "mix-review-next", %{id: next && next.id, start_ms: next && next.start_ms})
  end

  defp contains?(seg, at_ms, mix) do
    finish = seg.end_ms || mix.duration_ms
    is_integer(finish) and at_ms >= seg.start_ms and at_ms < finish
  end

  defp segment_edit_error(%Beatgrid.Error{code: :dj_boundary}),
    do: "Esta faixa abre a parte de um DJ. Ajuste a divisão por DJ antes de juntar."

  defp segment_edit_error(%Beatgrid.Error{code: :first_segment}),
    do: "A primeira faixa não tem anterior para juntar."

  defp segment_edit_error(%Beatgrid.Error{code: :split_too_close}),
    do: "A divisão precisa ficar a pelo menos 5 s do início e do fim da faixa."

  defp segment_edit_error(%Beatgrid.Error{code: :merge_changed}),
    do: "A gravação mudou. Confira as duas faixas antes de juntar."

  defp segment_edit_error(%Beatgrid.Error{code: :segment_changed}),
    do: "As faixas mudaram depois dessa operação. Não dá mais para desfazer."

  defp segment_edit_error(_reason), do: "Essa faixa não existe mais. A lista foi atualizada."

  defp handle_recorte("close_recorte", _params, socket),
    do: {:noreply, assign(socket, recorte: nil, recorte_initial: nil)}

  defp handle_recorte("recorte_mode", %{"mode" => mode}, socket) when mode in ~w(context exact),
    do: {:noreply, assign(socket, recorte: %{socket.assigns.recorte | mode: mode})}

  # Every keystroke keeps the assign in sync so the preview players (and the
  # nudge buttons) always point at the range currently on screen.
  defp handle_recorte("recorte_change", params, socket),
    do: {:noreply, assign(socket, recorte: recorte_from_params(params, socket.assigns.recorte))}

  defp handle_recorte("nudge_recorte", %{"field" => field, "delta" => delta}, socket)
       when field in ~w(start end),
       do: {:noreply, shift_recorte(socket, field, &(&1 + String.to_integer(delta)))}

  # The DJ heard the spot in the preview (the accurate timeline) and marked it.
  defp handle_recorte("mark_recorte", %{"field" => field, "ms" => ms}, socket)
       when field in ~w(start end) and is_integer(ms),
       do: {:noreply, shift_recorte(socket, field, fn _old -> ms end)}

  defp handle_recorte("create_recorte", params, socket) do
    {from, to} = parse_range(params["range"]) || {nil, nil}

    attrs = %{
      start_ms: from,
      end_ms: to,
      artist: params["artist"],
      title: params["title"],
      folder_key: if(params["folder"] == "", do: nil, else: params["folder"]),
      segment_id: socket.assigns.recorte.segment_id
    }

    case Mixes.request_cut(socket.assigns.mix, attrs) do
      {:ok, _job} ->
        {:noreply,
         socket
         |> assign(recorte: nil, recorte_initial: nil)
         |> put_flash(:info, "Recorte na fila para salvar na biblioteca.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(recorte: recorte_from_params(params, socket.assigns.recorte))
         |> put_flash(:error, recorte_error(reason))}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:mixes} socket={@socket} viewport>
      <div
        id={"mix-study-#{@mix.id}"}
        data-mix-study
        phx-hook=".MixWorkspace"
        class="@container mx-auto max-w-[1100px] px-3 py-5 sm:px-6 desk:flex desk:min-h-0 desk:w-full desk:max-w-[1600px] desk:flex-1 desk:flex-col desk:py-2"
      >
        <div
          id="mix-study-overview"
          class="contents desk:grid desk:shrink-0 @min-[80rem]:grid-cols-[minmax(0,1fr)_auto] @min-[80rem]:items-center @min-[80rem]:gap-x-6"
        >
          <.link
            id="mix-back-recordings"
            navigate={~p"/sets-online?#{@recordings_params}"}
            class="inline-flex w-fit items-center gap-1 text-body-sm text-ink-muted hover:text-ink @min-[80rem]:col-span-full"
          >
            <.icon name="hero-arrow-left-mini" class="size-4" /> Sets gravados
          </.link>

          <header class="mt-3 min-w-0 desk:mt-1">
            <div class="flex flex-wrap items-baseline gap-2">
              <h1
                title={@mix.title || @mix.source_url}
                class="min-w-0 break-words text-[22px] font-semibold leading-tight desk:line-clamp-2"
              >
                {@mix.title || @mix.source_url}
              </h1>
              <span class={[
                "rounded-xs px-2 py-0.5 text-caption font-semibold",
                MixPresentation.status_tone(@mix.status)
              ]}>
                {MixPresentation.status_label(@mix.status)}
              </span>
            </div>
            <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-body text-ink-secondary">
              <span class="min-w-0 [overflow-wrap:anywhere]">{@mix.dj || "DJ desconhecido"}</span>
              <a
                href={@mix.source_url}
                target="_blank"
                rel="noopener"
                class="text-primary hover:underline"
              >{MixPresentation.source_link_label(@mix.source)}</a>
            </div>
          </header>

          <dl class="mt-4 grid grid-cols-2 gap-x-4 gap-y-3 border-y border-white/8 py-3 sm:grid-cols-4 desk:mt-2 desk:py-1.5 @min-[80rem]:mt-0 @min-[80rem]:gap-x-8 @min-[80rem]:border-y-0">
            <div>
              <dt class="text-body-sm text-ink-muted">Duração</dt>
              <dd class="font-mono text-body-lg font-semibold tabular-nums">
                {format_clock(@mix.duration_ms)}
              </dd>
            </div>
            <div>
              <dt class="text-body-sm text-ink-muted">Faixas</dt>
              <dd class="font-mono text-body-lg font-semibold tabular-nums">
                {length(@mix.segments)}
              </dd>
            </div>
            <div>
              <dt class="text-body-sm text-ink-muted">Na biblioteca</dt>
              <dd id="mix-coverage" class="font-mono text-body-lg font-semibold tabular-nums">
                {MixPresentation.coverage_percent(@mix.segments) || 0}%
              </dd>
            </div>
            <div>
              <dt class="text-body-sm text-ink-muted">DJs</dt>
              <dd class="font-mono text-body-lg font-semibold tabular-nums">
                {if @mix.dj_parts == [], do: "—", else: length(@mix.dj_parts)}
              </dd>
            </div>
          </dl>

          <div id="mix-study-transport" class="min-w-0 mt-2 @min-[80rem]:col-span-full">
            <div
              :if={timeline_available?(@mix) || @wave_version}
              id="mix-timeline"
              phx-hook=".MixPlayer"
              data-duration-ms={wave_duration(@mix)}
              data-segment-starts={segment_starts(@mix.segments)}
              data-readonly={to_string(!playable?(@mix))}
              data-wave-url={@wave_version && ~p"/sets-online/#{@mix.id}/waveform?v=#{@wave_version}"}
              data-audio-url={playable?(@mix) && ~p"/sets-online/#{@mix.id}/audio"}
            >
              <h2 id="mix-timeline-heading" tabindex="-1" class="sr-only">Linha do tempo</h2>
              <div class="recording-controls" id="mix-player" data-start-at={@start_at}>
                <div :if={playable?(@mix)} class="recording-keys">
                  <button
                    type="button"
                    aria-label="Faixa anterior"
                    title="Faixa anterior (↑)"
                    data-mix-prev
                    disabled={@mix.segments == []}
                  >
                    <.icon name="hero-backward-solid" class="size-4" />
                  </button>
                  <button
                    type="button"
                    aria-label="Tocar gravação"
                    data-mix-toggle
                    title="Tocar ou pausar (Espaço)"
                  >
                    <.icon name="hero-play-solid" class="size-4" />
                  </button>
                  <button
                    type="button"
                    aria-label="Próxima faixa"
                    title="Próxima faixa (↓)"
                    data-mix-next
                    disabled={@mix.segments == []}
                  >
                    <.icon name="hero-forward-solid" class="size-4" />
                  </button>
                  <audio
                    id="mix-audio"
                    preload="metadata"
                    phx-update="ignore"
                    aria-label="Player do set"
                  />
                </div>
                <span data-wave-clock class="font-mono text-heading font-semibold tabular-nums">00:00</span>
                <div class="min-w-0 recording-current">
                  <strong data-wave-title class="block truncate text-body-lg"></strong>
                  <span data-wave-detail class="block truncate text-body-sm text-ink-muted"></span>
                </div>
                <div class="recording-actions">
                  <button
                    type="button"
                    data-wave-untitled
                    title="Próxima sem título (V)"
                    hidden={@state_counts.untitled == 0}
                  >{@state_counts.untitled} sem título</button>
                  <button
                    :if={playable?(@mix) and @mix.segments != []}
                    type="button"
                    id="mix-split-here"
                    data-mix-split
                    title="Conferir a divisão antes de gravar (S)"
                  >
                    <.icon name="hero-scissors" class="size-3.5" /> Dividir aqui
                  </button>
                </div>
                <div role="group" aria-label="Zoom da gravação" class="recording-zoom">
                  <button
                    :for={
                      {label, span} <- [
                        {"Tudo", 0},
                        {"1 h", 3_600_000},
                        {"20 min", 1_200_000},
                        {"5 min", 300_000},
                        {"1 min", 60000}
                      ]
                    }
                    type="button"
                    data-wave-zoom={span}
                    aria-pressed={to_string(span == 0)}
                    hidden={span > 0 and span >= wave_duration(@mix)}
                  >{label}</button>
                </div>
              </div>
              <div class={["recording-trace", !playable?(@mix) && !@wave_version && "map-only"]}>
                <canvas
                  id="recording-wave"
                  data-recording-wave
                  phx-update="ignore"
                  role="slider"
                  tabindex="0"
                  aria-label="Posição na gravação"
                  aria-describedby="recording-keys"
                  aria-valuemin="0"
                  aria-valuemax={wave_duration(@mix) / 1000}
                  aria-valuenow="0"
                ></canvas>
                <p :if={playable?(@mix) and is_nil(@wave_version)} role="status">
                  <%= cond do %>
                    <% @wave_failed -> %>
                      Não consegui ler a onda.
                      <button type="button" phx-click="retry_wave" class="text-primary-soft underline">Tentar de novo</button>
                    <% @wave_wait -> %>
                      A leitura da onda espera a cabine ficar livre.
                    <% true -> %>
                      Lendo a onda da gravação…
                  <% end %>
                </p>
                <p role="alert" data-wave-error hidden>
                  Não consegui carregar a onda.
                  <button type="button" data-wave-reload class="text-primary-soft underline">Tentar de novo</button>
                </p>
              </div>
              <div
                data-segment-map
                role="group"
                aria-label="Navegar pelas faixas da linha do tempo"
                class="relative h-5 overflow-hidden rounded-xs bg-deep"
              >
                <a
                  :for={
                    {seg, index} <- Enum.with_index(timeline_segments(@mix.segments, @chapter_ends))
                  }
                  data-segment-marker
                  data-start-ms={seg.start_ms}
                  data-end-ms={seg.end_ms}
                  data-title={seg.title}
                  data-artist={seg.artist}
                  data-via={
                    to_string(seg.name_source == :fingerprint and not MixPresentation.untitled?(seg))
                  }
                  data-state={MixPresentation.segment_state(seg)}
                  href={"#segment-metadata-#{seg.id}"}
                  tabindex={if index == 0, do: 0, else: -1}
                  aria-label={"Ir para #{segment_title(seg)}, #{format_clock(seg.start_ms)}"}
                  title={"#{format_clock(seg.start_ms)} · #{segment_title(seg)}"}
                  class="group absolute inset-y-0 border-r border-base aria-[current=location]:after:absolute aria-[current=location]:after:inset-x-0 aria-[current=location]:after:bottom-0 aria-[current=location]:after:h-0.5 aria-[current=location]:after:bg-ink focus-visible:z-10 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-white"
                  style={timeline_style(seg, max(1, wave_duration(@mix)))}
                >
                  <span class={[
                    "pointer-events-none absolute inset-x-0 bottom-0 group-hover:brightness-125",
                    MixPresentation.state_fill(MixPresentation.segment_state(seg)),
                    case MixPresentation.segment_state(seg) do
                      :untitled -> "h-full"
                      :in_library -> "h-4/5"
                      :missing -> "h-3/5"
                    end
                  ]}></span>
                </a>
                <div
                  data-timeline-cursor
                  class="pointer-events-none absolute inset-y-0 left-0 w-px bg-white"
                >
                </div>
                <div data-wave-window hidden></div>
              </div>
              <div class="recording-help">
                <a
                  id="mix-to-tracks"
                  href="#mix-tracklist-heading"
                  class="text-primary-soft underline"
                >Ver faixas</a>
                <span id="recording-keys">
                  <span :if={playable?(@mix)}>Espaço toca ou pausa · ← → 15 s · Shift + ← → 1 s · S divide · </span>
                  V sem título · + − zoom · 0 tudo · Enter no nome
                </span>
                <span class="font-mono">{format_clock(@mix.duration_ms)}</span>
              </div>
              <p data-audio-error role="alert" class="text-body text-coral-soft" hidden>
                Não consegui tocar este trecho. Confira o arquivo e tente de novo.
              </p>
            </div>

            <div
              :if={@mix.audio_deleted_at || (is_nil(@mix.audio_path) and @mix.status != :downloading)}
              class="mt-3 flex flex-wrap items-center gap-2 desk:mt-0"
            >
              <p :if={@mix.audio_deleted_at} class="text-body-sm text-ink-muted">
                Áudio apagado (análise preservada).
              </p>
              <button
                :if={@mix.status != :downloading}
                phx-click="redownload_audio"
                class="rounded-md border border-primary/30 bg-primary/10 px-3 py-1 text-[12px] font-medium text-primary hover:bg-primary/20"
              >
                Baixar áudio de novo
              </button>
            </div>
          </div>
        </div>
        <div
          id="mix-study-workspace"
          class={[
            "desk:grid desk:min-h-0 desk:flex-1 desk:gap-x-3 desk:pt-3",
            if(@recorte,
              do:
                "desk:grid-cols-[minmax(0,1.2fr)_minmax(22rem,1fr)] desk:grid-rows-[auto_minmax(0,1fr)]",
              else: "desk:grid-cols-[minmax(0,1fr)] desk:grid-rows-[auto_auto_minmax(0,1fr)]"
            )
          ]}
        >
          <div
            id="mix-track-toolbar"
            class="min-w-0 desk:col-start-1 desk:row-start-1 desk:border-b desk:border-white/8 desk:pb-2"
          >
            <section
              class="mt-5 space-y-2 desk:mt-0"
              aria-labelledby="mix-tracklist-heading"
            >
              <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
                <h2
                  id="mix-tracklist-heading"
                  tabindex="-1"
                  class="scroll-mt-20 text-[18px] font-semibold"
                >
                  Faixas do set
                </h2>
                <nav
                  :if={@mix.segments != []}
                  id="mix-state-filter"
                  aria-label="Filtrar faixas por situação"
                  class="flex flex-wrap items-center gap-1"
                >
                  <.link
                    id="mix-filter-all"
                    patch={filter_path(@mix, @recordings_params, nil)}
                    aria-current={if is_nil(@filter), do: "true"}
                    class="booth-feedback inline-flex min-h-8 items-center gap-2 rounded-md px-2.5 text-body-sm text-ink-muted hover:text-ink aria-current:bg-surface-2 aria-current:font-semibold aria-current:text-ink"
                  >
                    Todas <span class="font-mono tabular-nums">{length(@mix.segments)}</span>
                  </.link>
                  <.link
                    :for={state <- MixPresentation.states()}
                    id={"mix-filter-#{MixPresentation.state_param(state)}"}
                    patch={filter_path(@mix, @recordings_params, state)}
                    aria-current={if @filter == state, do: "true"}
                    class="booth-feedback inline-flex min-h-8 items-center gap-2 rounded-md px-2.5 text-body-sm text-ink-muted hover:text-ink aria-current:bg-surface-2 aria-current:font-semibold aria-current:text-ink"
                  >
                    <span
                      class={["size-2 rounded-xs", MixPresentation.state_fill(state)]}
                      aria-hidden="true"
                    ></span>
                    {MixPresentation.state_label(state)}
                    <span class="font-mono tabular-nums">{@state_counts[state]}</span>
                  </.link>
                  <span
                    :if={@state_counts.untitled > 0}
                    id="mix-review-progress"
                    phx-update="ignore"
                    role="status"
                    class="ml-2 font-mono text-caption tabular-nums text-ink-muted"
                  ></span>
                  <span
                    :if={@state_counts.untitled == 0}
                    id="mix-review-complete"
                    class="ml-2 inline-flex min-h-8 items-center gap-1.5 text-body-sm text-ink-secondary"
                  >
                    <.icon name="hero-check-mini" class="size-4 text-green" />
                    Todas as faixas têm título
                  </span>
                </nav>
                <span class="ml-auto flex items-center gap-3">
                  <a
                    :if={timeline_available?(@mix) || @wave_version}
                    id="mix-to-timeline"
                    href="#mix-timeline-heading"
                    class="text-body-sm text-primary-soft underline"
                  >
                    Linha do tempo
                  </a>
                  <button
                    :if={playable?(@mix)}
                    id="recorte-open-free"
                    type="button"
                    phx-click="open_recorte"
                    disabled={not is_nil(@recorte)}
                    aria-controls="recorte-editor"
                    aria-expanded={to_string(not is_nil(@recorte) and is_nil(@recorte.segment_id))}
                    class="booth-press booth-feedback inline-flex items-center gap-1.5 rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white hover:bg-primary-deep/90 disabled:opacity-40"
                  >
                    <span class="hero-scissors size-3.5" aria-hidden="true" /> Recortar trecho
                  </button>
                </span>
              </div>
              <p
                id="mix-review-keys"
                class="flex flex-wrap items-center gap-x-3 gap-y-1 text-caption text-ink-muted"
              >
                <span :if={@state_counts.untitled > 0}>
                  <.key>Enter</.key>
                  salva o nome e avança
                </span>
                <span :if={@state_counts.untitled > 0}><.key>Tab</.key>
                pula</span>
                <span :if={playable?(@mix)}>
                  Com o foco na linha:
                  <.key>↑</.key>

                  <.key>↓</.key>
                  faixa,
                  <.key>Espaço</.key>
                  toca ou pausa,
                  <.key>←</.key>

                  <.key>→</.key>
                  15 s
                </span>
              </p>
              <.split_confirm :if={@split} split={@split} mix={@mix} />
              <div
                :if={@undo}
                id="mix-segment-undo"
                role="status"
                class="flex flex-wrap items-center justify-between gap-2 rounded-md border border-white/8 bg-surface px-3 py-1.5 text-body-sm text-ink-secondary"
              >
                <span>{@undo.message}</span>
                <button
                  type="button"
                  phx-click="undo_segment_edit"
                  class="booth-feedback booth-press rounded-md border border-white/10 px-2.5 py-1 text-body-sm font-semibold text-primary-soft hover:text-ink"
                >
                  Desfazer
                </button>
              </div>
            </section>

            <div
              :if={@latest_cut}
              role="status"
              class="mt-3 flex flex-wrap items-center gap-2 text-body-sm desk:mt-1"
            >
              <span class="text-ink-secondary">Recorte salvo na biblioteca: {@latest_cut.title}</span>
              <.link
                navigate={TrackNavigation.from_recording(@latest_cut.id, @mix.id)}
                class="text-primary hover:underline"
              >
                Abrir faixa do recorte
              </.link>
            </div>
          </div>
          <aside
            id="mix-study-tools"
            aria-label="Ferramentas da gravação"
            tabindex="0"
            class={[
              "@container desk:relative desk:min-h-0 desk:overflow-y-auto desk:overscroll-contain",
              if(@recorte,
                do:
                  "desk:col-start-2 desk:row-span-2 desk:row-start-1 desk:border-l desk:border-white/8 desk:pb-3 desk:pl-3",
                else: "desk:col-start-1 desk:row-start-2 desk:max-h-[40vh]"
              )
            ]}
          >
            <h2 class={[
              "text-body-lg font-semibold text-ink-secondary",
              if(@recorte, do: "hidden desk:block", else: "sr-only")
            ]}>
              Ferramentas da gravação
            </h2>
            <section
              :if={@recorte}
              id="recorte-editor"
              phx-hook=".RecorteDraft"
              data-origin-id={recorte_origin(@recorte_initial.segment_id)}
              data-draft-version={@recorte_version}
              data-initial-range={@recorte_initial.range}
              data-initial-artist={@recorte_initial.artist}
              data-initial-title={@recorte_initial.title}
              data-initial-folder={@recorte_initial.folder || ""}
              aria-labelledby="recorte-title"
              class="mt-4 scroll-mt-36 rounded-xl border border-primary/25 bg-surface p-3 sm:p-4 desk:mt-2 desk:scroll-mt-0 desk:p-3"
            >
              <div class="flex items-center justify-between gap-3 desk:sticky desk:top-0 desk:z-10 desk:bg-surface desk:py-1">
                <h2 id="recorte-title" tabindex="-1" class="text-[18px] font-semibold">
                  Novo recorte
                </h2>
                <button
                  id="recorte-close"
                  type="button"
                  phx-click="close_recorte"
                  phx-value-draft_version={@recorte_version}
                  aria-label="Fechar recorte"
                  data-recorte-confirm="Descartar esta edição de recorte?"
                  class="shrink-0 rounded-md border border-white/10 px-2 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
                >
                  Fechar
                </button>
              </div>
              <p class="mt-1 text-caption text-ink-muted">
                O recorte gera uma nova faixa MP3 vinculada à gravação original. O arquivo da gravação é preservado.
              </p>

              <div class="booth-context mt-4 space-y-4">
                <section>
                  <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
                    <h3 class="text-body-lg font-semibold">
                      <label for="recorte-range">Intervalo do recorte</label>
                    </h3>
                    <span class="text-caption text-ink-muted">5 segundos a 15 minutos</span>
                  </div>

                  <div class="mt-1.5 flex flex-wrap items-center gap-2">
                    <input
                      id="recorte-range"
                      form="recorte-form"
                      name="range"
                      value={@recorte.range}
                      aria-label="Trecho do recorte (início-fim)"
                      placeholder="3:59:14-4:00:50"
                      class="h-10 w-full @min-[30rem]:w-56 rounded-lg border border-white/10 bg-input px-3 font-mono text-body text-ink placeholder:text-ink-faint focus:border-primary"
                    />
                    <span
                      :if={recorte_range(@recorte)}
                      class="font-mono text-body-sm tabular-nums text-ink-secondary"
                    >
                      {recorte_summary(@recorte)}
                    </span>
                  </div>

                  <p
                    :if={is_nil(recorte_range(@recorte))}
                    class="mt-1.5 font-mono text-caption text-ink-faint"
                  >
                    aceita 3:59:14-4:00:50 · 59:14 - 1:00:50 · 3:59:14 4:00:50
                  </p>

                  <div :if={recorte_range(@recorte)} class="mt-2 flex flex-wrap items-center gap-3">
                    <div
                      :for={{field, label} <- [{"start", "início"}, {"end", "fim"}]}
                      class="flex items-center gap-1"
                    >
                      <span class="w-11 text-caption text-ink-faint">{label}</span>
                      <button
                        :for={{delta, delta_label} <- [{-5000, "−5s"}, {5000, "+5s"}]}
                        type="button"
                        phx-click="nudge_recorte"
                        phx-value-draft_version={@recorte_version}
                        phx-value-field={field}
                        phx-value-delta={delta}
                        aria-label={"#{delta_label} no #{label}"}
                        class="booth-feedback booth-press h-8 w-11 rounded-md border border-white/12 font-mono text-caption text-ink-secondary hover:border-primary/50 hover:text-ink"
                      >
                        {delta_label}
                      </button>
                    </div>
                  </div>
                </section>

                <section
                  :if={recorte_range(@recorte)}
                  id="recorte-preview"
                  tabindex="0"
                  aria-label="Prévia precisa do recorte"
                  phx-hook=".RecortePreview"
                  data-draft-version={@recorte_version}
                  data-window-start={recorte_window_start(@recorte)}
                  data-range={recorte_canonical(@recorte)}
                  data-src={recorte_preview_src(@mix, @recorte, recorte_pad(@recorte))}
                >
                  <div class="flex flex-wrap items-baseline gap-2">
                    <h3 class="text-body-lg font-semibold">Ouça e marque</h3>
                    <div class="flex flex-wrap items-center gap-2 sm:ml-auto">
                      <button
                        type="button"
                        data-recorte-copy
                        class="rounded-md border border-white/10 px-2.5 py-1 text-body-sm text-ink-secondary hover:text-ink"
                      >
                        <.icon name="hero-document-duplicate-mini" class="size-3.5" />
                        Copiar intervalo
                      </button>
                      <div class="flex rounded-md border border-white/10">
                        <button
                          :for={
                            {mode, label} <- [
                              {"context", "com 15s de contexto"},
                              {"exact", "só o corte"}
                            ]
                          }
                          type="button"
                          phx-click="recorte_mode"
                          phx-value-draft_version={@recorte_version}
                          phx-value-mode={mode}
                          aria-pressed={to_string(@recorte.mode == mode)}
                          class={[
                            "booth-feedback booth-press px-2.5 py-1 text-caption",
                            (@recorte.mode == mode && "bg-primary/20 text-primary-soft") ||
                              "text-ink-muted hover:text-ink"
                          ]}
                        >
                          {label}
                        </button>
                      </div>
                    </div>
                  </div>
                  <span role="status" data-copy-status class="text-caption text-ink-muted"></span>

                  <audio
                    id="recorte-player"
                    controls
                    preload="metadata"
                    aria-label="Prévia do recorte"
                    class="mt-1.5 w-full"
                  />

                  <div class="mt-2 flex flex-col gap-2 sm:flex-row">
                    <button
                      type="button"
                      data-mark="start"
                      title="Onde a prévia está agora vira o início do recorte (tecla I)"
                      class="booth-feedback booth-press flex h-11 flex-none items-center justify-center gap-2 rounded-lg border border-primary/50 bg-primary/10 text-body-sm font-semibold text-primary hover:bg-primary/20 sm:flex-1"
                    >
                      ⟵ marcar início
                      <kbd class="rounded bg-black/30 px-1 font-mono text-[10px]">I</kbd>
                    </button>
                    <button
                      type="button"
                      data-mark="end"
                      title="Onde a prévia está agora vira o fim do recorte (tecla O)"
                      class="booth-feedback booth-press flex h-11 flex-none items-center justify-center gap-2 rounded-lg border border-primary/50 bg-primary/10 text-body-sm font-semibold text-primary hover:bg-primary/20 sm:flex-1"
                    >
                      marcar fim <kbd class="rounded bg-black/30 px-1 font-mono text-[10px]">O</kbd> ⟶
                    </button>
                  </div>

                  <p class="mt-1.5 text-caption text-ink-faint">
                    Use a prévia para acertar os limites do recorte.
                    Com foco na prévia: <b>I</b>
                    marca início, <b>O</b>
                    marca fim e <b>espaço</b> toca/pausa quando a região está focada.
                  </p>
                </section>

                <section>
                  <div class="flex items-baseline gap-2">
                    <h3 class="text-body-lg font-semibold">Nome e destino</h3>
                  </div>

                  <form
                    id="recorte-form"
                    phx-change="recorte_change"
                    phx-submit="create_recorte"
                    class="mt-1.5 grid items-end gap-2 @min-[24rem]:grid-cols-2 @min-[48rem]:grid-cols-[minmax(0,1fr)_minmax(0,1fr)_minmax(9rem,0.7fr)_auto]"
                  >
                    <input type="hidden" name="draft_version" value={@recorte_version} />
                    <label class="min-w-0 text-caption text-ink-muted">
                      Título da música
                      <input
                        name="title"
                        value={@recorte.title}
                        required
                        placeholder="Osso duro de roer"
                        class="mt-0.5 h-10 w-full rounded-lg border border-white/12 bg-input px-3 text-body-sm text-ink placeholder:text-ink-faint focus:border-primary"
                      />
                    </label>
                    <label class="min-w-0 text-caption text-ink-muted">
                      Artista <span class="text-ink-faint">(opcional)</span>
                      <input
                        name="artist"
                        value={@recorte.artist}
                        placeholder="Os 3 do Nordeste"
                        class="mt-0.5 h-10 w-full rounded-lg border border-white/12 bg-input px-3 text-body-sm text-ink placeholder:text-ink-faint focus:border-primary"
                      />
                    </label>
                    <label class="min-w-0 text-caption text-ink-muted">
                      Pasta
                      <select
                        name="folder"
                        class="mt-0.5 h-10 w-full min-w-0 rounded-lg border border-white/12 bg-input px-2 text-body-sm text-ink focus:border-primary"
                      >
                        <option value="">_Inbox</option>
                        <option :for={f <- @folders} value={f.key} selected={@recorte.folder == f.key}>
                          {f.display_name}
                        </option>
                      </select>
                    </label>
                    <button
                      type="submit"
                      disabled={is_nil(recorte_range(@recorte))}
                      phx-disable-with="Enfileirando…"
                      class="booth-feedback booth-press h-10 rounded-lg bg-primary-deep px-4 text-body-sm font-semibold text-white hover:bg-primary-deep/90 disabled:opacity-40"
                    >
                      Salvar MP3
                    </button>
                  </form>
                </section>
              </div>
            </section>

            <details
              :if={@mix.description not in [nil, ""]}
              class="mt-3 text-body-sm text-ink-muted"
            >
              <summary class="cursor-pointer text-ink-secondary hover:text-ink">
                Sobre a gravação
              </summary>
              <p class="booth-panel mt-2 max-w-prose whitespace-pre-wrap break-words">
                {@mix.description}
              </p>
            </details>

            <p :if={@mix.status == :analyzing} class="mt-4 text-body-sm text-ink-muted">
              Analisando o set… as faixas aparecem quando terminar.
            </p>
            <p :if={@progress} role="status" class="mt-1 text-body-sm text-ink-muted font-mono">
              {@progress}
            </p>
            <p :if={@mix.status == :failed} role="alert" class="mt-4 text-body-sm text-coral">
              {if playable?(@mix),
                do: "A análise falhou. Tente analisar as faixas novamente.",
                else: "O áudio da gravação não foi baixado."}
            </p>
            <p
              :if={@mix.status == :ready and @mix.error == "tracklist_unread"}
              role="status"
              class="mt-4 text-body-sm text-ink-secondary"
            >
              A lista de faixas da descrição não foi lida. As faixas foram detectadas só pelo áudio, sem nomes. Reanalisar faixas tenta ler de novo.
            </p>

            <div class={[
              "mt-4 grid items-start gap-2 md:grid-cols-2 desk:mt-1",
              (playable?(@mix) and @mix.segments != [] and is_nil(@recorte)) && "md:grid-cols-3",
              @recorte && "desk:grid-cols-1"
            ]}>
              <details
                :if={playable?(@mix) and @mix.segments != []}
                id="mix-recognition-tools"
                phx-mounted={JS.ignore_attributes("open")}
                open={not is_nil(@recognition)}
                class="rounded-lg border border-white/8 bg-surface"
              >
                <summary class="cursor-pointer px-4 py-2 text-body-sm font-medium text-ink-secondary hover:text-ink">
                  Reconhecer com AudD <span class="text-ink-muted">· {@audd.fresh} sem consulta</span>
                </summary>
                <.audd_strip
                  audd={@audd}
                  configured?={@audd?}
                  recognition={@recognition}
                />
              </details>
              <details
                id="mix-analysis-tools"
                phx-mounted={JS.ignore_attributes("open")}
                class="rounded-lg border border-white/8 bg-surface"
              >
                <summary class="cursor-pointer px-4 py-2 text-body-sm font-medium text-ink-secondary hover:text-ink">
                  Análise e arquivo de áudio
                </summary>
                <div class="booth-panel space-y-3 border-t border-white/8 px-4 py-3">
                  <div class="flex flex-wrap items-center gap-2">
                    <button
                      phx-click="reanalyze"
                      data-confirm={
                        if @mix.segments != [],
                          do:
                            "A análise irá substituir as faixas e seus vínculos com a biblioteca, inclusive nomes já editados. Recortes salvos serão preservados. Continuar?"
                      }
                      disabled={not playable?(@mix)}
                      title={
                        unless playable?(@mix), do: "Áudio apagado — baixe de novo pra reprocessar"
                      }
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink disabled:opacity-40 disabled:cursor-not-allowed"
                    >
                      Reanalisar faixas
                    </button>
                    <button
                      phx-click="analyze_all"
                      data-confirm={
                        if @mix.segments != [] || @mix.dj_parts != [],
                          do:
                            "A análise irá substituir as faixas e seus vínculos e poderá recalcular a divisão por DJ. Recortes salvos serão preservados. Continuar?"
                      }
                      disabled={not playable?(@mix)}
                      title={
                        unless playable?(@mix), do: "Áudio apagado — baixe de novo pra reprocessar"
                      }
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink disabled:opacity-40 disabled:cursor-not-allowed"
                    >
                      Reanalisar faixas e DJs
                    </button>
                  </div>
                  <div :if={playable?(@mix)} class="border-t border-white/8 pt-3">
                    <button
                      phx-click="delete_audio"
                      phx-value-cache={Mixes.audio_cache_id(@mix)}
                      data-confirm="Apagar o áudio deste set? (a análise é preservada)"
                      title="Apagar o arquivo de áudio (mantém a análise)"
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-coral/10 hover:text-coral"
                    >
                      Apagar áudio baixado
                    </button>
                  </div>
                </div>
              </details>

              <%!-- DJ panel --%>
              <details class="rounded-lg border border-white/8 bg-surface">
                <summary class="cursor-pointer select-none px-4 py-2 text-body-sm font-medium text-ink-secondary hover:text-ink">
                  Divisão por DJ
                </summary>
                <div class="booth-panel border-t border-white/8 px-4 py-3 space-y-3">
                  <form id="dj-manual-form" phx-submit="dj_manual" class="space-y-2">
                    <label
                      for="dj-start-times"
                      class="block text-[11px] uppercase tracking-wider text-ink-faint"
                    >
                      Horários de entrada dos DJs
                    </label>
                    <textarea
                      id="dj-start-times"
                      name="timestamps"
                      rows="4"
                      aria-label="Horários de entrada dos DJs"
                      class="w-full rounded border border-white/10 bg-transparent px-2 py-1.5 text-body-sm text-ink placeholder:text-ink-faint focus:border-primary/50 font-mono"
                      placeholder="0:00 DJ A\n30:00 DJ B"
                    ></textarea>
                    <button
                      type="submit"
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink"
                    >
                      Salvar divisão
                    </button>
                  </form>
                  <div class="flex flex-wrap gap-2">
                    <button
                      phx-click="dj_chapters"
                      data-confirm={
                        if @mix.segments != [] || @mix.dj_parts != [],
                          do:
                            "Usar capítulos substitui a divisão por DJ e recalcula a lista de faixas existente. Continuar?"
                      }
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink"
                    >
                      Usar capítulos como DJs
                    </button>
                    <button
                      phx-click="dj_image"
                      data-confirm={
                        if @mix.dj_parts != [],
                          do:
                            "Detectar novamente poderá substituir a divisão atual por DJs. Continuar?"
                      }
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink"
                    >
                      Detectar por imagem
                    </button>
                    <button
                      phx-click="dj_audio"
                      data-confirm={
                        if @mix.dj_parts != [],
                          do:
                            "Detectar novamente poderá substituir a divisão atual por DJs. Continuar?"
                      }
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink"
                    >
                      Detectar por áudio
                    </button>
                    <button
                      phx-click="dj_clear"
                      data-confirm="Remover toda a divisão por DJs desta gravação?"
                      class="rounded-md border border-white/10 bg-white/5 px-3 py-1 text-[12px] font-medium text-ink-muted hover:bg-white/10 hover:text-ink"
                    >
                      Limpar divisão por DJ
                    </button>
                  </div>
                </div>
              </details>
            </div>
          </aside>
          <div
            id="mix-track-scroll"
            role="region"
            aria-labelledby="mix-tracklist-heading"
            tabindex="0"
            class={[
              "@container desk:relative desk:col-start-1 desk:min-h-0 desk:overflow-y-auto desk:overscroll-contain desk:pb-3",
              if(@recorte, do: "desk:row-start-2", else: "desk:row-start-3")
            ]}
          >
            <ol
              :if={@mix.segments != []}
              id="mix-segments"
              phx-hook=".MixReview"
              class={[
                "mt-5 desk:mt-1 @min-[42rem]:grid @min-[42rem]:gap-x-2",
                "@min-[42rem]:grid-cols-[7.25rem_4.75rem_2.75rem_minmax(9rem,1fr)_1.75rem_2.25rem_auto_fit-content(11rem)]",
                "@min-[60rem]:grid-cols-[7.25rem_4.75rem_2.75rem_minmax(9rem,1fr)_1.75rem_2.25rem_auto_fit-content(22rem)]"
              ]}
            >
              <li
                aria-hidden="true"
                class="sticky top-0 z-10 hidden bg-base py-1.5 text-caption text-ink-faint @min-[42rem]:col-span-full @min-[42rem]:grid @min-[42rem]:grid-cols-subgrid"
              >
                <span>Situação</span>
                <span>Início</span>
                <span>Dur.</span>
                <span>Faixa</span>
                <span>BPM</span>
                <span>Tom</span>
                <span>Troca</span>
                <span class="text-right">Ação</span>
              </li>
              <%= for {part, rows} <- group_rows_by_dj(@rows, @mix.dj_parts) do %>
                <li :if={@mix.dj_parts != []} class="list-none @min-[42rem]:col-span-full">
                  <.dj_divider part={part} count={length(rows)} />
                </li>
                <li
                  :for={row <- rows}
                  class="@min-[42rem]:col-span-full @min-[42rem]:grid @min-[42rem]:grid-cols-subgrid"
                >
                  <.segment_row
                    seg={row.seg}
                    chapter_end={@chapter_ends[row.seg.id]}
                    transition={row.transition}
                    same_as_previous?={row.same_as_previous?}
                    previous={row.previous}
                    merge_version={row.merge_version}
                    candidates={Map.get(@candidates, row.seg.id, 0)}
                    suggest={if @suggest && @suggest.segment_id == row.seg.id, do: @suggest}
                    review?={@review_segment_id == row.seg.id}
                    mix_id={@mix.id}
                    playable={playable?(@mix)}
                    audd?={@audd?}
                    recorte={@recorte}
                  />
                </li>
              <% end %>
            </ol>
            <p
              :if={@mix.segments != [] and @rows == []}
              id="mix-filter-empty"
              role="status"
              class="mt-4 text-body-sm text-ink-muted"
            >
              Nenhuma faixa nesta situação.
              <.link
                patch={filter_path(@mix, @recordings_params, nil)}
                class="text-primary-soft underline"
              >
                Ver todas
              </.link>
            </p>

            <nav
              :if={@mix.segments != []}
              aria-label="Navegação da lista de faixas"
              class="mt-3 flex flex-wrap items-center justify-between gap-2"
            >
              <a
                id="mix-back-to-tracks"
                href="#mix-tracklist-heading"
                class="inline-flex min-h-9 items-center gap-1 text-body text-primary-soft underline"
              >
                <span class="hero-arrow-up size-3.5" aria-hidden="true" /> Início da lista
              </a>
              <a
                :if={timeline_available?(@mix) || @wave_version}
                id="mix-back-to-timeline"
                href="#mix-timeline-heading"
                class="inline-flex min-h-9 items-center gap-1 text-body text-primary-soft underline"
              >
                Linha do tempo
              </a>
            </nav>

            <p
              :if={@mix.status == :ready and @mix.segments == []}
              class="mt-5 text-body-sm text-ink-muted"
            >
              Nenhuma faixa detectada na gravação.
            </p>
          </div>
        </div>
      </div>
    </.app_shell>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".MixWorkspace">
      export default {
        mounted() {
          this.onMerge = event => {
            const button = event.target.closest("[data-merge-previous]")
            if (!button) return
            // A merge removes a row. The version guard cannot see unsaved edits.
            for (const id of [button.dataset.mergePrevious, button.getAttribute("phx-value-id")]) {
              const inputs = this.el.querySelectorAll(
                `#seg-form-${id} input:not([type=hidden]), #segment-name-${id}`
              )
              const dirty = Array.from(inputs).find(el => el.value !== (el.dataset.savedName ?? el.defaultValue))
              if (!dirty) continue
              event.preventDefault()
              event.stopPropagation()
              const editor = dirty.closest("details")
              if (editor) editor.open = true
              const warning = dirty.closest("[data-seg]").querySelector("[data-merge-warning]")
              warning.hidden = false
              dirty.addEventListener("input", () => { warning.hidden = true }, {once: true})
              dirty.focus()
              return
            }
          }
          this.el.addEventListener("click", this.onMerge, true)
          this.onTrackAnchor = (event) => {
            if (!event.target.closest('a[href="#mix-tracklist-heading"]')) return
            const list = this.el.querySelector("#mix-track-scroll")
            // The heading lives outside the desktop scroll pane. On phones the
            // native fragment link still scrolls the document, as before.
            if (list && getComputedStyle(list).overflowY === "auto") list.scrollTop = 0
          }
          this.onReview = (event) => {
            const link = event.target.closest("[data-segment-marker]")
            if (!link || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
            // A filter may have hidden the row; then the marker only shows its title.
            const editor = document.getElementById(link.hash.slice(1))
            if (!editor) return
            event.preventDefault()
            const row = editor.closest("[data-seg]")
            const target = row.querySelector("[data-seg-name]") || editor.querySelector("summary")
            target.focus()
            row.scrollIntoView({block: "nearest"})
          }
          this.onMapFocus = (event) => {
            const marker = event.target.closest("[data-segment-marker]")
            const editor = event.target.closest("[data-seg]")?.querySelector("details")
            const hash = marker?.hash || (editor && "#" + editor.id)
            if (!hash || hash === this.mapHash) return
            this.mapHash = hash
            this.syncMap()
          }
          this.onMapKey = (event) => {
            if (!event.target.matches("[data-segment-marker]")) return
            const markers = Array.from(event.target.parentElement.querySelectorAll("[data-segment-marker]"))
            const index = markers.indexOf(event.target)
            const destinations = {ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: markers.length - 1}
            if (!Object.hasOwn(destinations, event.key)) return
            event.preventDefault()
            markers[Math.max(0, Math.min(markers.length - 1, destinations[event.key]))].focus()
          }
          this.el.addEventListener("click", this.onReview)
          this.el.addEventListener("focusin", this.onMapFocus)
          this.el.addEventListener("keydown", this.onMapKey)
          this.el.addEventListener("click", this.onTrackAnchor)
          this.handleEvent("mix-show-previous", ({id}) => {
            const editor = document.getElementById("segment-metadata-" + id)
            if (!editor) return
            editor.querySelector("summary").focus({preventScroll: true})
            editor.closest("[data-seg]").scrollIntoView({block: "center"})
          })
          this.handleEvent("mix-segment-saved", ({id}) => {
            const editor = document.getElementById("segment-metadata-" + id)
            if (!editor?.open) return
            // LiveView blurs the submitted form while it awaits the reply.
            const active = document.activeElement
            const returnFocus = active === document.body || editor.contains(active)
            editor.open = false
            if (returnFocus) editor.querySelector("summary").focus({preventScroll: true})
          })
        },
        syncMap() {
          const markers = Array.from(this.el.querySelectorAll("[data-segment-marker]"))
          const selected = markers.find(marker => marker.hash === this.mapHash)
          for (const marker of markers) {
            marker.tabIndex = marker === (selected || markers[0]) ? 0 : -1
            if (marker === selected) marker.setAttribute("aria-current", "location")
            else marker.removeAttribute("aria-current")
          }
        },
        updated() { this.syncMap() },
        destroyed() {
          this.el.removeEventListener("focusin", this.onMapFocus)
          this.el.removeEventListener("click", this.onMerge, true)
          this.el.removeEventListener("click", this.onTrackAnchor)
          this.el.removeEventListener("click", this.onReview)
          this.el.removeEventListener("keydown", this.onMapKey)
        },
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".MixReview">
      // Review by ear: type "Artista - Título", Enter, next untitled track.
      // Keys act only on a name field or on a focused row, never on other controls.
      export default {
        mounted() {
          this.region = this.el.closest("#mix-track-scroll") || this.el
          this.onKey = (event) => {
            if (event.defaultPrevented || event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
            const target = event.target
            if (target === this.region && event.key === "ArrowDown") {
              event.preventDefault()
              return this.visit(this.rows()[0])
            }
            const row = target.closest?.("[data-seg]")
            if (!row) return
            if (target.matches("[data-seg-name]")) return this.nameKey(event, target, row)
            if (target === row) this.rowKey(event, row)
          }
          this.onFocus = () => requestAnimationFrame(() => this.progress())
          this.region.addEventListener("keydown", this.onKey)
          this.region.addEventListener("focusin", this.onFocus)
          this.region.addEventListener("focusout", this.onFocus)
          this.handleEvent("mix-review-next", ({id, start_ms}) => {
            const next = id && document.getElementById("segment-name-" + id)
            if (!next) return document.getElementById("mix-tracklist-heading")?.focus({preventScroll: true})
            next.focus()
            next.closest("[data-seg]").scrollIntoView({block: "nearest"})
            this.position(start_ms)
          })
          this.progress()
        },
        updated() { this.progress() },
        destroyed() {
          this.region.removeEventListener("keydown", this.onKey)
          this.region.removeEventListener("focusin", this.onFocus)
          this.region.removeEventListener("focusout", this.onFocus)
        },
        rows() { return Array.from(this.el.querySelectorAll("[data-seg]")) },
        names() { return Array.from(this.el.querySelectorAll("[data-seg-name]")) },
        progress() {
          const out = document.getElementById("mix-review-progress")
          if (!out) return
          const names = this.names()
          const at = names.indexOf(document.activeElement)
          out.textContent = at < 0 ? "" : "revisando " + (at + 1) + " de " + names.length
        },
        // Moves the player without changing whether it is playing.
        position(ms) {
          if (ms != null) this.el.dispatchEvent(new CustomEvent("mix-position", {bubbles: true, detail: Number(ms)}))
        },
        visit(row) {
          if (!row) return
          row.focus()
          row.scrollIntoView({block: "nearest"})
          this.position(row.dataset.startMs)
        },
        nameKey(event, input, row) {
          const options = Array.from(row.querySelectorAll("[data-link-option]"))
          const active = options.findIndex(option => option.hasAttribute("data-active"))
          const choose = (index) => options.forEach((option, i) => option.toggleAttribute("data-active", i === index))
          if ((event.key === "ArrowDown" || event.key === "ArrowUp") && options.length) {
            event.preventDefault()
            const step = event.key === "ArrowDown" ? 1 : -1
            choose(Math.max(-1, Math.min(options.length - 1, active + step)))
          } else if (event.key === "Enter" && active >= 0) {
            event.preventDefault()
            options[active].click()
          } else if (event.key === "Tab" && !event.shiftKey) {
            const names = this.names()
            const next = names[names.indexOf(input) + 1]
            // The last field keeps the browser's own Tab, so the list is never a trap.
            if (!next) return
            event.preventDefault()
            next.focus()
            this.position(next.closest("[data-seg]").dataset.startMs)
          } else if (event.key === "Escape") {
            event.preventDefault()
            if (active >= 0) choose(-1)
            else row.focus()
          }
        },
        rowKey(event, row) {
          // The trace owns transport keys. Keep navigation for a list without a timeline.
          if (event.key === "Enter") {
            (row.querySelector("[data-seg-name]") || row.querySelector("summary"))?.focus()
          } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            const rows = this.rows()
            this.visit(rows[rows.indexOf(row) + (event.key === "ArrowDown" ? 1 : -1)])
          } else return
          event.preventDefault()
        },
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".RecorteDraft">
      export default {
        mounted() {
          this.study = this.el.closest("[data-mix-study]")
          this.guardDraft = (event) => {
            const button = event.target.closest("button[data-recorte-confirm]")
            if (!button) return

            const form = this.el.querySelector("#recorte-form")
            if (!form) return

            // Compare live DOM values, including edits still awaiting a phx-change
            // round trip. The server supplies the initial prefill for each draft.
            const edited = ["range", "artist", "title", "folder"].some((name) => {
              const current = form.elements.namedItem(name)?.value || ""
              const initial = this.el.getAttribute("data-initial-" + name) || ""
              return current !== initial
            })

            if (edited && !window.confirm(button.dataset.recorteConfirm)) {
              event.preventDefault()
              event.stopImmediatePropagation()
            }
          }
          window.addEventListener("click", this.guardDraft, true)
          this.guardSubmit = (event) => {
            // The replacement is on its way. Submitting this form would let its
            // acknowledgement restore focus to a control in the next draft.
            if (!this.study.querySelector('button[phx-click="open_recorte"].phx-click-loading')) return
            event.preventDefault()
            event.stopPropagation()
          }
          this.el.addEventListener("submit", this.guardSubmit)
          this.onEscape = (event) => {
            if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return
            event.preventDefault()
            event.stopPropagation()
            // The close button runs the same unsaved-draft confirmation as a click.
            this.el.querySelector("#recorte-close")?.click()
          }
          this.el.addEventListener("keydown", this.onEscape)
          this.revealDraft()
        },
        updated() {
          // Form changes and background ticks must not steal the DJ's focus.
          if (this.draftVersion !== this.el.dataset.draftVersion) this.revealDraft()
        },
        revealDraft() {
          this.draftVersion = this.el.dataset.draftVersion
          this.originId = this.el.dataset.originId
          this.el.querySelector("#recorte-title")?.focus({preventScroll: true})
          this.el.scrollIntoView({block: "start", inline: "nearest"})
        },
        destroyed() {
          window.removeEventListener("click", this.guardDraft, true)
          this.el.removeEventListener("submit", this.guardSubmit)
          this.el.removeEventListener("keydown", this.onEscape)
          // The draft has been closed or queued. Restore the exact row after
          // LiveView applies the removal (the opener may have been far below).
          requestAnimationFrame(() => {
            if (!this.study?.isConnected || this.study.querySelector("#recorte-editor")) return
            const opener = document.getElementById(this.originId) || this.study.querySelector("#mix-tracklist-heading")
            if (!opener || !this.study.contains(opener)) return
            opener.focus({preventScroll: true})
            opener.scrollIntoView({block: "center", inline: "nearest"})
          })
        },
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".RecortePreview">
      // A prévia é a ÚNICA timeline confiável (o player do set escorrega em MP3
      // longo), então marcar início/fim aqui = tempo absoluto exato no arquivo.
      export default {
        mounted() {
          this.player = this.el.querySelector("#recorte-player")
          this.sync()

          this.el.addEventListener("click", (e) => {
            const mark = e.target.closest("[data-mark]")
            if (mark) return this.mark(mark.dataset.mark)
            if (e.target.closest("[data-recorte-copy]")) {
              const status = this.el.querySelector("[data-copy-status]")
              if (!navigator.clipboard) {
                if (status) status.textContent = "Selecione o intervalo para copiar manualmente."
                return
              }
              navigator.clipboard.writeText(this.el.dataset.range || "").then(
                () => { if (status) status.textContent = "Intervalo copiado." },
                () => { if (status) status.textContent = "Selecione o intervalo para copiar manualmente." }
              )
            }
          })

          // I/O mark boundaries only while focus is in the preview.
          this.onKeys = (e) => {
            const t = e.target
            if (e.defaultPrevented || !this.el.contains(t) || t.closest("input, textarea, select, [contenteditable]")) return
            const k = e.key.toLowerCase()
            if (k === "i" || k === "o") {
              this.mark(k === "i" ? "start" : "end")
            } else if (e.key === " " && t === this.el) {
              this.player.paused ? this.player.play().catch(() => {}) : this.player.pause()
            } else {
              return
            }
            e.preventDefault()
          }
          this.el.addEventListener("keydown", this.onKeys)
          this.onPlay = () => document.getElementById("mix-audio")?.pause()
          this.player.addEventListener("play", this.onPlay)
        },

        updated() {
          this.sync()
        },

        destroyed() {
          this.el.removeEventListener("keydown", this.onKeys)
          this.player.removeEventListener("play", this.onPlay)
        },

        mark(field) {
          const at = Number(this.el.dataset.windowStart) + this.player.currentTime * 1000
          this.pushEvent("mark_recorte", {field, ms: Math.round(at), draft_version: this.el.dataset.draftVersion})
        },

        // Trocar o src de um <audio> não recarrega sozinho: sem o load() o
        // player continuaria tocando o trecho anterior depois de um ajuste.
        sync() {
          const src = this.el.dataset.src
          if (this.player && this.player.getAttribute("src") !== src) {
            this.player.setAttribute("src", src)
            this.player.load()
          }
        },
      }
    </script>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".MixPlayer">
      import {mountRecordingPlayer} from "@/js/recording_player.js"
      export default {
        mounted() {
          this.player = mountRecordingPlayer(this.el, ms => this.pushEvent("split_at", {ms}))
        },
        updated() { this.player.update() },
        destroyed() { this.player.destroy() },
      }
    </script>
    """
  end

  defp dj_division_result(socket, {:ok, _n}),
    do: socket |> put_flash(:info, "Divisão por DJ aplicada.") |> reload_mix()

  defp dj_division_result(socket, {:error, :no_chapters}),
    do: put_flash(socket, :error, "Esse set não tem capítulos.")

  defp dj_division_result(socket, {:error, :manual_present}),
    do: put_flash(socket, :error, "Limpe a divisão manual primeiro.")

  defp dj_division_result(socket, {:error, _reason}),
    do: put_flash(socket, :error, "Não foi possível aplicar a divisão por DJ.")

  defp dj_detection_result(socket, {:ok, _job}) do
    socket
    |> put_flash(:info, "Detecção iniciada — atualiza quando terminar.")
    |> reload_mix()
  end

  defp dj_detection_result(socket, {:error, _reason}),
    do: put_flash(socket, :error, "Não foi possível iniciar a detecção por DJ.")

  defp reload_mix(socket) do
    case Mixes.get_with_dj_parts(socket.assigns.mix.id) do
      nil ->
        socket |> put_flash(:error, "Set não encontrado.") |> push_navigate(to: ~p"/sets-online")

      mix ->
        previous = socket.assigns.mix
        socket = assign_mix(socket, mix)

        if previous.audio_path != mix.audio_path or
             previous.audio_deleted_at != mix.audio_deleted_at,
           do: load_wave(socket),
           else: socket
    end
  end

  # Everything the list derives from the segments is assigned here, once per
  # read or filter change. Building it in render/1 would mark it changed on
  # every event and re-send all rows, overwriting a field the DJ is correcting.
  defp assign_mix(socket, mix) do
    assign(socket,
      mix: mix,
      chapter_ends: chapter_ends(mix),
      candidates: Mixes.title_candidates(mix.segments),
      state_counts: MixPresentation.state_counts(mix.segments),
      audd: MixPresentation.audd_counts(mix.segments),
      audd?: Beatgrid.Integrations.configured?(:audd),
      rows: segment_rows(mix.segments, socket.assigns.filter)
    )
  end

  defp load_wave(socket) do
    mix = socket.assigns.mix
    version = Mixes.wave_version(mix.id)
    failed = connected?(socket) and is_nil(version) and Mixes.request_wave(mix) != :ok

    assign(socket,
      wave_version: version,
      wave_failed: failed,
      wave_wait: Playback.quiet_mode_active?()
    )
  end

  defp timeline_available?(mix),
    do:
      playable?(mix) or
        (is_integer(mix.duration_ms) and mix.duration_ms > 0 and mix.segments != [])

  defp wave_duration(%{duration_ms: ms}) when is_integer(ms) and ms > 0, do: ms

  defp wave_duration(mix),
    do: mix.segments |> Enum.map(&(&1.end_ms || 0)) |> Enum.max(fn -> 0 end)

  defp recorte_origin(nil), do: "recorte-open-free"
  defp recorte_origin(segment_id), do: "recorte-open-#{segment_id}"

  defp analysis_error(socket, %Beatgrid.Error{code: :tracks_analysis_running}) do
    {:noreply,
     put_flash(
       socket,
       :info,
       "A análise de faixas já começou. A divisão por DJ ainda não foi solicitada. Quando terminar, clique em Reanalisar faixas e DJs."
     )}
  end

  defp analysis_error(socket, :no_audio),
    do: {:noreply, put_flash(socket, :error, "Áudio apagado — não dá pra reanalisar.")}

  defp analysis_error(socket, _reason),
    do: {:noreply, put_flash(socket, :error, "Não consegui agendar a análise. Tente de novo.")}

  # ── Recortes ────────────────────────────────────────────────────────────────

  defp recorte_prefill(_mix, nil),
    do: %{range: "", artist: "", title: "", folder: nil, mode: "context", segment_id: nil}

  defp recorte_prefill(mix, seg) do
    end_ms = seg.end_ms || min(seg.start_ms + 90_000, mix.duration_ms || seg.start_ms + 90_000)

    %{
      range: range_text(seg.start_ms, end_ms),
      artist: seg.artist || "",
      title: seg.title || "",
      folder: nil,
      mode: "context",
      # Remembered so the cut LINKS BACK: the segment gets matched to the new
      # track (and named by it) instead of staying "não tenho" forever.
      segment_id: seg.id
    }
  end

  # Form params carry the typed fields; mode and segment origin live only in
  # the assign, so they ride along from the previous state.
  defp recorte_from_params(params, previous) do
    %{
      range: params["range"] || "",
      artist: params["artist"] || "",
      title: params["title"] || "",
      folder: if(params["folder"] == "", do: nil, else: params["folder"]),
      mode: previous.mode,
      segment_id: previous.segment_id
    }
  end

  # Moves one end of the range and rewrites the field the DJ reads and pastes.
  defp shift_recorte(socket, field, fun) do
    recorte = socket.assigns.recorte

    case recorte_range(recorte) do
      nil ->
        socket

      {from, to} ->
        {from, to} =
          if field == "start",
            do: {clamp_ms(fun.(from)), to},
            else: {from, clamp_ms(fun.(to))}

        assign(socket, recorte: %{recorte | range: range_text(from, to)})
    end
  end

  defp clamp_ms(ms), do: max(ms, 0)

  defp range_text(from, to), do: "#{format_clock(from)}-#{format_clock(to)}"

  # "3:59:14-4:00:50" pasted in one go — also tolerant of spaces, en/em dashes,
  # arrows and ".." so a copy from anywhere lands without hand-editing.
  defp parse_range(text) do
    parts =
      text
      |> to_string()
      |> String.replace(~r/[–—→>]+|\.\./u, "-")
      |> String.split(~r/\s*-\s*|\s+/, trim: true)

    with [start_text, end_text] <- parts,
         from when is_integer(from) <- parse_clock_ms(start_text),
         to when is_integer(to) <- parse_clock_ms(end_text),
         true <- to > from do
      {from, to}
    else
      _unparseable -> nil
    end
  end

  # "1:23:45", "43:10" or "90" → ms (nil when unparseable; validation catches it).
  defp parse_clock_ms(value) do
    parts = value |> to_string() |> String.trim() |> String.split(":")

    if parts != [] and Enum.all?(parts, &Regex.match?(~r/^\d+$/, &1)) do
      parts
      |> Enum.map(&String.to_integer/1)
      |> Enum.reduce(0, fn part, acc -> acc * 60 + part end)
      |> Kernel.*(1000)
    end
  end

  # The range currently typed, in ms — nil while it isn't a usable pair yet.
  defp recorte_range(recorte), do: parse_range(recorte.range)

  defp recorte_preview_src(mix, recorte, pad_ms) do
    {from, to} = recorte_range(recorte)
    ~p"/sets-online/#{mix.id}/audio?from=#{max(from - pad_ms, 0)}&to=#{to + pad_ms}"
  end

  # Seconds of run-up the context preview adds around the cut.
  defp context_pad_ms, do: 15_000

  defp recorte_pad(%{mode: "exact"}), do: 0
  defp recorte_pad(_recorte), do: context_pad_ms()

  # Where the preview starts in the set — the hook adds the player's own
  # position to this to turn "aqui" into an absolute time.
  defp recorte_window_start(recorte) do
    {from, _to} = recorte_range(recorte)
    max(from - recorte_pad(recorte), 0)
  end

  defp recorte_canonical(recorte) do
    {from, to} = recorte_range(recorte)
    range_text(from, to)
  end

  defp recorte_summary(recorte) do
    {from, to} = recorte_range(recorte)
    "#{format_clock(from)} → #{format_clock(to)} · #{format_clock(to - from)}"
  end

  defp recorte_error(:no_audio),
    do: "O áudio deste set foi limpo — re-baixe o áudio antes de recortar."

  defp recorte_error(:unsafe_folder), do: "A pasta deste gênero é inválida. Escolha outro gênero."

  defp recorte_error(:title_required), do: "Dê um título pro recorte."

  defp recorte_error(:invalid_range),
    do: "Tempos inválidos — use h:mm:ss ou mm:ss, fim depois do início."

  defp recorte_error(:too_short), do: "Recorte muito curto — mínimo de 5 segundos."
  defp recorte_error(:too_long), do: "Recorte muito longo — máximo de 15 minutos."
  defp recorte_error(_reason), do: "Não deu pra criar o recorte — veja os logs."

  # Resolve only the display interval. The merge token and every edit must
  # still see the stored segment, including an absent end. Work from the
  # complete recording so a list filter never extends a chapter.
  defp chapter_ends(%{segments: segments, duration_ms: duration}) do
    boundaries = Enum.map(Enum.drop(segments, 1), & &1.start_ms) ++ [duration]

    Map.new(Enum.zip(segments, boundaries), fn {seg, boundary} ->
      finish = seg.end_ms || boundary
      valid? = is_integer(seg.start_ms) and is_integer(finish) and finish > seg.start_ms
      {seg.id, if(valid?, do: finish)}
    end)
  end

  defp timeline_segments(segments, ends) do
    for seg <- segments, finish = ends[seg.id], do: %{seg | end_ms: finish}
  end

  defp timeline_style(seg, duration) do
    start_pct = min(max(seg.start_ms / duration * 100, 0), 100)
    end_pct = min(max(seg.end_ms / duration * 100, start_pct), 100)
    "left:#{start_pct}%;width:#{end_pct - start_pct}%"
  end

  defp segment_starts(segments) do
    segments
    |> Enum.map(& &1.start_ms)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
    |> Enum.map_join(",", &Integer.to_string/1)
  end

  defp source_label(:manual), do: "manual"
  defp source_label(:chapter), do: "capítulos"
  defp source_label(:image), do: "via OCR"
  defp source_label(:audio), do: "via áudio"
  defp source_label(_), do: nil

  attr :part, :map, default: nil
  attr :count, :integer, required: true

  defp dj_divider(assigns) do
    ~H"""
    <div class="mt-4 mb-2 flex flex-wrap items-center gap-2.5">
      <span class="h-px w-3 bg-white/15"></span>
      <%= if @part do %>
        <form
          id={"dj-rename-#{@part.id}"}
          phx-submit="rename_dj"
          phx-change="rename_dj"
          class="inline-flex items-center gap-1.5"
        >
          <input type="hidden" name="part_id" value={@part.id} />
          <input
            name="name"
            value={@part.dj_name}
            phx-debounce="blur"
            aria-label={"Renomear DJ: #{@part.dj_name || "Sem DJ"}"}
            class="rounded-md bg-primary/10 px-2 py-1 text-body-lg font-semibold text-primary border-0 min-w-0 w-auto max-w-[13rem]"
            placeholder="Sem DJ"
          />
        </form>
        <button
          type="button"
          phx-click="delete_dj"
          phx-value-id={@part.id}
          data-confirm="Apagar esta divisória?"
          title="Apagar divisória"
          aria-label={"Apagar divisória de #{@part.dj_name || "Sem DJ"}"}
          class="rounded px-1 py-0.5 text-[12px] text-ink-faint hover:text-coral"
        >×</button>
      <% else %>
        <span class="inline-flex items-center gap-2 rounded-full bg-primary/15 px-3 py-0.5 text-[13px] font-semibold text-primary">
          Sem DJ
        </span>
      <% end %>
      <span :if={@part} class="font-mono text-[12px] text-ink-secondary">
        {format_clock(@part.start_ms)}–{format_clock(@part.end_ms)}
      </span>
      <span
        :if={@part && source_label(@part.source)}
        class="rounded-full border border-white/10 px-2 py-0.5 text-[11px] text-ink-secondary"
      >
        {source_label(@part.source)}
      </span>
      <span class="text-[11px] text-ink-faint">
        {@count} faixa{if @count != 1, do: "s"}
      </span>
      <span class="h-px flex-1 bg-white/8"></span>
    </div>
    """
  end

  defp segment_title(segment) do
    if present?(segment.title) do
      segment.title
    else
      number = Integer.to_string(segment.position + 1) |> String.pad_leading(2, "0")
      "Faixa #{number} sem título"
    end
  end

  # One entry per visible row. The "troca" and the same-song hint compare a
  # segment with the one before it in the set, whatever the filter hides.
  defp segment_rows(segments, filter) do
    [nil | segments]
    |> Enum.zip(segments)
    |> Enum.map(fn {previous, seg} ->
      %{
        seg: seg,
        transition: previous && Transition.between(previous, seg),
        same_as_previous?: same_song?(previous, seg),
        previous: previous,
        merge_version:
          if(previous && (is_nil(filter) or MixPresentation.segment_state(previous) == filter),
            do: Mixes.merge_version(previous, seg)
          )
      }
    end)
    |> Enum.filter(&(is_nil(filter) or MixPresentation.segment_state(&1.seg) == filter))
  end

  defp same_song?(nil, _seg), do: false

  defp same_song?(previous, seg) do
    title = Normalize.normalize(seg.title)

    title != "" and title == Normalize.normalize(previous.title) and
      Normalize.normalize(seg.artist) == Normalize.normalize(previous.artist)
  end

  defp group_rows_by_dj(rows, dj_parts) do
    by_segment = Map.new(rows, &{&1.seg.id, &1})

    rows
    |> Enum.map(& &1.seg)
    |> Mixes.group_by_dj(dj_parts)
    |> Enum.map(fn {part, segs} -> {part, Enum.map(segs, &by_segment[&1.id])} end)
  end

  defp filter_path(mix, origin, state) do
    params = MixPresentation.detail_params(origin)

    params =
      if state, do: Map.put(params, :situacao, MixPresentation.state_param(state)), else: params

    ~p"/sets-online/#{mix.id}?#{params}"
  end

  defp segment_end(seg, mix), do: seg.end_ms || mix.duration_ms

  # Mirrors `Mixes.split_segment/3`, which has the last word.
  defp split_valid?(split, seg, mix) do
    finish = segment_end(seg, mix)

    is_integer(finish) and split.at_ms >= seg.start_ms + 5_000 and
      split.at_ms <= finish - 5_000
  end

  # Cut by the server at the exact millisecond, so it is what the split will store.
  defp split_preview_src(mix, split, seg) do
    to = min(split.at_ms + 10_000, segment_end(seg, mix))
    ~p"/sets-online/#{mix.id}/audio?from=#{split.at_ms}&to=#{to}"
  end

  defp segment_number(seg),
    do: (seg.position + 1) |> Integer.to_string() |> String.pad_leading(2, "0")

  defp name_value(_seg, %{query: query}), do: query
  defp name_value(%{artist: artist}, nil), do: if(present?(artist), do: "#{artist} - ", else: "")

  slot :inner_block, required: true

  defp key(assigns) do
    ~H"""
    <kbd class="rounded-xs bg-white/8 px-1 font-mono text-caption text-ink-secondary">{render_slot(
      @inner_block
    )}</kbd>
    """
  end

  attr :split, :map, required: true
  attr :mix, :map, required: true

  # The time the split will store, shown and adjustable before anything is written.
  defp split_confirm(assigns) do
    assigns =
      assign(assigns,
        segment: Enum.find(assigns.mix.segments, &(&1.id == assigns.split.segment_id))
      )

    ~H"""
    <div
      :if={@segment}
      id="mix-split-confirm"
      role="group"
      aria-labelledby="mix-split-title"
      class="flex flex-wrap items-center gap-x-3 gap-y-2 rounded-md border border-primary/25 bg-surface px-3 py-2 text-body-sm"
    >
      <p id="mix-split-title" class="text-ink-secondary">
        Dividir a {segment_title(@segment)} em
        <span class="font-mono font-semibold tabular-nums text-ink">{format_clock(@split.at_ms)}</span>
      </p>
      <div class="flex items-center gap-1">
        <button
          :for={
            {delta, label} <- [
              {-5000, "−5 s"},
              {-1000, "−1 s"},
              {1000, "+1 s"},
              {5000, "+5 s"}
            ]
          }
          type="button"
          phx-click="nudge_split"
          phx-value-delta={delta}
          aria-label={"Mover a divisão #{label}"}
          class="booth-feedback booth-press h-8 rounded-md border border-white/12 px-2 font-mono text-caption text-ink-secondary hover:border-primary/50 hover:text-ink"
        >
          {label}
        </button>
      </div>
      <audio
        :if={split_valid?(@split, @segment, @mix)}
        id="mix-split-preview"
        controls
        preload="none"
        aria-label="Prévia: os primeiros segundos da segunda metade"
        src={split_preview_src(@mix, @split, @segment)}
        class="h-8 w-56 max-w-full"
      />
      <div class="ml-auto flex items-center gap-2">
        <button
          type="button"
          id="mix-split-apply"
          phx-click="confirm_split"
          disabled={not split_valid?(@split, @segment, @mix)}
          phx-disable-with="Dividindo…"
          class="booth-feedback booth-press rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white hover:bg-primary-deep/90 disabled:opacity-40"
        >
          Dividir em {format_clock(@split.at_ms)}
        </button>
        <button
          type="button"
          phx-click="cancel_split"
          class="booth-feedback booth-press rounded-md border border-white/10 px-2.5 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
        >
          Cancelar
        </button>
      </div>
      <p class="basis-full text-caption text-ink-muted">
        {if split_valid?(@split, @segment, @mix),
          do:
            "A prévia é cortada no servidor e começa exatamente onde a segunda metade vai começar: ouça antes de dividir. O arquivo de áudio não é alterado.",
          else:
            "A divisão precisa ficar a pelo menos 5 s do início e do fim da faixa (#{format_clock(@segment.start_ms)}–#{format_clock(segment_end(@segment, @mix))})."}
      </p>
    </div>
    """
  end

  attr :audd, :map, required: true
  attr :configured?, :boolean, required: true
  attr :recognition, :map, default: nil

  # AudD is paid per query: every button says how many queries it makes.
  defp audd_strip(assigns) do
    ~H"""
    <div
      id="mix-audd"
      role="group"
      aria-label="Reconhecimento com AudD"
      class="flex flex-wrap items-center gap-x-3 gap-y-1.5 rounded-md border border-white/8 bg-surface px-3 py-1.5 text-body-sm"
    >
      <span class="text-caption font-semibold uppercase tracking-wide text-ink-faint">AudD</span>
      <p id="mix-audd-counts" class="font-mono tabular-nums text-ink-secondary">
        {counted(@audd.consulted, "consultada", "consultadas")} · {@audd.named} com nome · {@audd.no_result} sem resultado · {counted(
          @audd.fresh,
          "nunca consultada",
          "nunca consultadas"
        )}
      </p>
      <div class="ml-auto flex flex-wrap items-center gap-2">
        <.integration_gate key={:audd} />
        <button
          type="button"
          id="mix-audd-fresh"
          phx-click="recognize_all"
          disabled={@audd.fresh == 0 or not @configured?}
          data-confirm={"Consultar #{counted(@audd.fresh, "faixa", "faixas")} no AudD? Cada consulta gera cobrança."}
          class="booth-feedback booth-press rounded-md border border-white/10 bg-white/5 px-2.5 py-1 text-body-sm font-semibold text-ink-secondary hover:bg-white/10 hover:text-ink disabled:cursor-not-allowed disabled:opacity-40"
        >
          {if @audd.fresh == 0,
            do: "Nada novo para consultar",
            else: "Consultar #{counted(@audd.fresh, "faixa nova", "faixas novas")}"}
        </button>
        <button
          :if={@audd.repeat > 0}
          type="button"
          id="mix-audd-repeat"
          phx-click="recognize_retry_all"
          disabled={not @configured?}
          data-confirm={repeat_confirm(@audd)}
          class="booth-feedback booth-press rounded-md border border-coral/35 bg-coral/10 px-2.5 py-1 text-body-sm font-semibold text-coral-soft hover:bg-coral/15 disabled:cursor-not-allowed disabled:opacity-40"
        >
          Repetir {counted(@audd.repeat, "consulta já paga", "consultas já pagas")}
        </button>
      </div>
      <p
        :if={@recognition}
        id="mix-audd-result"
        role="status"
        class="flex basis-full flex-wrap items-center justify-between gap-2 border-t border-white/8 pt-1.5 font-mono tabular-nums text-ink-secondary"
      >
        <span>
          Último lote: {counted(@recognition.matched, "reconhecida", "reconhecidas")} · {@recognition.no_match} sem resultado · {counted(
            @recognition.error,
            "erro",
            "erros"
          )} (de {@recognition.total})
        </span>
        <button
          type="button"
          phx-click="dismiss_recognition"
          class="booth-feedback rounded-xs px-1 font-sans text-body-sm text-ink-muted hover:text-ink"
        >
          Fechar
        </button>
      </p>
    </div>
    """
  end

  # A retry also queries the tracks never tried: the worker's retry targets every
  # unnamed segment. The confirmation states the real total.
  defp repeat_confirm(audd) do
    fresh =
      if audd.fresh > 0,
        do:
          " O mesmo lote inclui #{counted(audd.fresh, "faixa nunca consultada", "faixas nunca consultadas")}: #{audd.repeat + audd.fresh} consultas no total.",
        else: ""

    "Repetir #{counted(audd.repeat, "consulta", "consultas")} ao AudD? Estas faixas já foram consultadas e não tiveram resultado. " <>
      "Cada consulta gera cobrança de novo.#{fresh} Nesta gravação o AudD acertou #{audd.named} de #{audd.consulted}."
  end

  attr :seg, :map, required: true
  attr :chapter_end, :integer, required: true
  attr :transition, :map, default: nil
  attr :same_as_previous?, :boolean, default: false
  attr :previous, :map, default: nil
  attr :merge_version, :string, default: nil
  attr :candidates, :integer, default: 0
  attr :suggest, :map, default: nil
  attr :review?, :boolean, required: true
  attr :mix_id, :string, required: true
  attr :playable, :boolean, required: true
  attr :audd?, :boolean, required: true
  attr :recorte, :map, required: true

  defp segment_row(assigns) do
    assigns = assign(assigns, state: MixPresentation.segment_state(assigns.seg))

    ~H"""
    <div
      data-seg
      data-start-ms={@seg.start_ms}
      data-end-ms={@chapter_end}
      tabindex="-1"
      class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 border-b border-white/8 px-1 py-1.5 @min-[42rem]:col-span-full @min-[42rem]:grid @min-[42rem]:grid-cols-subgrid @min-[42rem]:py-0.5"
    >
      <span class={[
        "inline-flex items-center gap-1 whitespace-nowrap text-caption font-semibold",
        MixPresentation.state_tone(@state)
      ]}>
        <span class={[MixPresentation.state_glyph(@state), "size-3.5"]} aria-hidden="true" />
        {MixPresentation.state_label(@state)}
      </span>
      <div>
        <button
          :if={@playable}
          type="button"
          data-seg-play
          data-start-ms={@seg.start_ms}
          aria-label={"Ouvir a partir de #{format_clock(@seg.start_ms)}"}
          class="inline-flex shrink-0 items-center gap-1 rounded-xs py-1 font-mono text-body-sm tabular-nums text-ink-secondary hover:text-primary"
        >
          <span class="hero-play size-3" aria-hidden="true" />
          {format_clock(@seg.start_ms)}
        </button>
        <span :if={not @playable} class="shrink-0 font-mono text-body-sm tabular-nums text-ink-muted">{format_clock(
          @seg.start_ms
        )}</span>
      </div>
      <span
        class="font-mono text-body-sm tabular-nums text-ink-muted"
        title="Duração da faixa"
      >
        <span class="sr-only">Duração </span>{if @chapter_end,
          do: format_clock(@chapter_end - @seg.start_ms),
          else: "—"}
      </span>
      <div class="flex min-w-48 flex-1 flex-wrap items-center gap-x-2 gap-y-1 @min-[42rem]:min-w-0">
        <form
          :if={@state == :untitled}
          id={"seg-name-#{@seg.id}"}
          phx-submit="name_segment"
          phx-change="suggest_tracks"
          class="min-w-0 flex-1"
        >
          <input type="hidden" name="segment_id" value={@seg.id} />
          <input
            id={"segment-name-#{@seg.id}"}
            name="name"
            data-seg-name
            data-saved-name={name_value(@seg, nil)}
            value={name_value(@seg, @suggest)}
            autocomplete="off"
            phx-debounce="150"
            phx-mounted={@review? && JS.focus()}
            placeholder={"Faixa #{segment_number(@seg)} · Artista - Título"}
            aria-label={"Nome da faixa #{segment_number(@seg)}, em #{format_clock(@seg.start_ms)}: artista - título"}
            aria-controls={@suggest && "segment-link-#{@seg.id}"}
            class="h-7 w-full min-w-0 rounded-md border border-white/10 bg-input px-2 text-body text-ink placeholder:text-ink-faint focus:border-primary"
          />
        </form>
        <details
          id={"segment-metadata-#{@seg.id}"}
          data-review-position={if @state == :untitled, do: @seg.position}
          phx-mounted={JS.ignore_attributes("open")}
          class={[
            "@container/metadata open:basis-full",
            if(@state == :untitled, do: "shrink-0 basis-5", else: "min-w-0 flex-1")
          ]}
        >
          <summary class="group flex min-h-7 cursor-pointer list-none items-center gap-2 rounded-xs text-ink hover:text-primary-soft [&::-webkit-details-marker]:hidden">
            <span :if={@state != :untitled} class="min-w-0 [overflow-wrap:anywhere]">
              <span class="text-body-lg font-semibold">{segment_title(@seg)}</span>
              <span :if={present?(@seg.artist)} class="text-body-sm text-ink-muted">
                · {@seg.artist}
              </span>
            </span>
            <span :if={@state == :untitled} class="sr-only">{segment_title(@seg)}</span>
            <span
              :if={@state != :untitled and @seg.name_source == :fingerprint}
              class="shrink-0 text-caption text-ink-muted"
            >
              via AudD
            </span>
            <span
              class="hero-pencil-square size-3.5 shrink-0 text-ink-muted group-hover:text-primary-soft"
              aria-hidden="true"
            />
            <span class="sr-only">Editar identificação em {format_clock(@seg.start_ms)}</span>
          </summary>
          <form
            id={"seg-form-#{@seg.id}"}
            phx-submit="save_segment"
            class="booth-panel mt-1 grid gap-2 pb-1 @min-[24rem]/metadata:grid-cols-2"
          >
            <input type="hidden" name="segment_id" value={@seg.id} />
            <label class="grid min-w-0 gap-1 text-body-sm text-ink-muted">
              Artista
              <input
                name="artist"
                value={@seg.artist || ""}
                class="w-full min-w-0 rounded-md border border-white/10 bg-input px-2 py-1.5 text-body text-ink"
              />
            </label>
            <label class="grid min-w-0 gap-1 text-body-sm text-ink-muted">
              Título
              <input
                id={"segment-title-#{@seg.id}"}
                name="title"
                value={@seg.title || ""}
                class="w-full min-w-0 rounded-md border border-white/10 bg-input px-2 py-1.5 text-body text-ink"
              />
            </label>
            <div class="col-span-full flex flex-wrap items-center gap-2">
              <button
                type="submit"
                aria-label="Salvar artista e título"
                phx-disable-with="Salvando…"
                class="booth-feedback booth-press rounded-md border border-white/10 px-2 py-1 text-body-sm font-semibold text-ink-secondary hover:text-ink"
              >Salvar</button>
              <button
                :if={@state == :missing}
                type="button"
                id={if @candidates == 0, do: "segment-link-open-#{@seg.id}"}
                phx-click="open_link"
                phx-value-id={@seg.id}
                class="booth-feedback booth-press rounded-md border border-white/10 px-2 py-1 text-body-sm text-ink-secondary hover:text-ink"
              >
                Vincular a uma faixa da biblioteca…
              </button>
              <button
                :if={@seg.matched_track_id}
                type="button"
                phx-click="unlink_segment"
                phx-value-id={@seg.id}
                class="booth-feedback booth-press rounded-md border border-white/10 px-2 py-1 text-body-sm text-ink-secondary hover:text-ink"
              >
                Desvincular da biblioteca
              </button>
              <button
                :if={@playable and @state == :untitled}
                type="button"
                id={recorte_origin(@seg.id)}
                phx-click="open_recorte"
                phx-value-segment={@seg.id}
                aria-controls="recorte-editor"
                aria-expanded={to_string(not is_nil(@recorte) and @recorte.segment_id == @seg.id)}
                data-recorte-confirm={
                  if @recorte, do: "Substituir a edição de recorte pelo trecho desta faixa?"
                }
                class="booth-feedback booth-press inline-flex items-center gap-1 rounded-md border border-white/10 px-2 py-1 text-body-sm text-ink-secondary hover:text-ink"
              >
                <span class="hero-scissors size-3.5" aria-hidden="true" /> Recortar este trecho
              </button>
              <.merge_control
                :if={@previous}
                seg={@seg}
                previous={@previous}
                version={@merge_version}
              />
              <button
                :if={@playable and not named?(@seg) and @seg.audd_attempted_at}
                type="button"
                phx-click="recognize_seg"
                phx-value-id={@seg.id}
                disabled={not @audd?}
                data-confirm={"O AudD já foi consultado para esta faixa e não teve resultado. Consultar de novo gera outra cobrança. Repetir a consulta da faixa em #{format_clock(@seg.start_ms)}?"}
                class="booth-feedback booth-press rounded-md border border-coral/35 bg-coral/10 px-2 py-1 text-body-sm text-coral-soft hover:bg-coral/15 disabled:cursor-not-allowed disabled:opacity-40"
              >
                Consultar de novo (paga outra vez)
              </button>
            </div>
          </form>
        </details>
      </div>
      <span class="font-mono text-body-sm tabular-nums text-ink-secondary">
        <%= if @seg.bpm_detected do %>
          {round(@seg.bpm_detected)}<span class="@min-[42rem]:sr-only"> BPM</span>
        <% end %>
      </span>
      <span><.camelot_seal value={@seg.camelot_detected} /></span>
      <span class="whitespace-nowrap text-body-sm text-ink-muted">
        <%= if @transition do %>
          <span class="sr-only">Troca: </span>
          <span
            :if={MixPresentation.bpm_delta_label(@transition.bpm_delta)}
            class="font-mono tabular-nums text-ink-secondary"
          >{MixPresentation.bpm_delta_label(@transition.bpm_delta)}<span class="sr-only"> BPM</span></span>
          <span :if={camelot_label(@transition.camelot)} class="sr-only @min-[62rem]:not-sr-only">{camelot_label(
            @transition.camelot
          )}</span>
        <% end %>
      </span>
      <div class="ml-auto flex flex-wrap items-center justify-end gap-x-2 gap-y-1 @min-[42rem]:ml-0">
        <.segment_actions
          seg={@seg}
          state={@state}
          candidates={@candidates}
          mix_id={@mix_id}
          playable={@playable}
          audd?={@audd?}
          recorte={@recorte}
        />
      </div>
      <p
        data-merge-warning
        hidden
        role="alert"
        class="basis-full text-body-sm text-amber @min-[42rem]:col-span-full"
      >
        Salve a edição ou recoloque o nome original antes de juntar.
      </p>
      <p
        :if={@same_as_previous?}
        data-same-song
        class="flex basis-full flex-wrap items-center gap-2 pb-1 text-body-sm text-ink-muted @min-[42rem]:col-span-full"
      >
        <span class="hero-arrows-pointing-in-mini size-3.5" aria-hidden="true" />
        Mesma música da faixa anterior.
        <.merge_control seg={@seg} previous={@previous} version={@merge_version} hint />
      </p>
      <.link_panel :if={@suggest} seg={@seg} suggest={@suggest} />
    </div>
    """
  end

  attr :seg, :map, required: true
  attr :previous, :map, required: true
  attr :version, :string, default: nil
  attr :hint, :boolean, default: false

  defp merge_control(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={if @version, do: "merge_segment", else: "show_previous"}
      phx-value-id={@seg.id}
      phx-value-version={@version}
      data-merge-previous={@previous.id}
      title={
        @version && "A faixa anterior passa a terminar onde esta termina. O áudio não é alterado."
      }
      class={[
        "booth-feedback booth-press min-w-0 rounded-md border px-2 text-left text-body-sm [overflow-wrap:anywhere]",
        if(@hint,
          do:
            "border-primary/30 bg-primary/10 py-0.5 font-semibold text-primary-soft hover:bg-primary/20",
          else: "border-white/10 py-1 text-ink-secondary hover:text-ink"
        )
      ]}
    >
      <%= if @version do %>
        Juntar com a anterior
      <% else %>
        Ver anterior fora do filtro ·
        <span class="font-mono tabular-nums">{format_clock(@previous.start_ms)}</span>
        · {segment_title(@previous)}
      <% end %>
    </button>
    """
  end

  attr :seg, :map, required: true
  attr :state, :atom, required: true
  attr :candidates, :integer, required: true
  attr :mix_id, :string, required: true
  attr :playable, :boolean, required: true
  attr :audd?, :boolean, required: true
  attr :recorte, :map, required: true

  # One next step per situation: name it, fetch it, or open it.
  defp segment_actions(assigns) do
    ~H"""
    <button
      :if={@state == :untitled and @playable and not named?(@seg) and is_nil(@seg.audd_attempted_at)}
      type="button"
      phx-click="recognize_seg"
      phx-value-id={@seg.id}
      disabled={not @audd?}
      data-confirm={"Consultar o AudD para a faixa em #{format_clock(@seg.start_ms)}? É 1 consulta, com cobrança."}
      aria-label={"Consultar AudD para a faixa em #{format_clock(@seg.start_ms)}: 1 consulta"}
      class="booth-feedback booth-press shrink-0 whitespace-nowrap rounded-md border border-white/10 bg-white/5 px-2 py-0.5 text-body-sm text-ink-secondary hover:text-ink disabled:cursor-not-allowed disabled:opacity-40"
    >
      AudD · <span class="font-mono">1</span> consulta
    </button>
    <span
      :if={@state == :untitled and not named?(@seg) and @seg.audd_attempted_at}
      title="O AudD já foi consultado para esta faixa. Para repetir a consulta, abra a edição da linha."
      class="whitespace-nowrap text-body-sm text-ink-muted"
    >
      AudD sem resultado
    </span>
    <button
      :if={@state == :missing and @seg.name_source == :fingerprint}
      type="button"
      phx-click="reject_recognition"
      phx-value-id={@seg.id}
      title="Apaga o nome que o AudD devolveu. A consulta continua registrada como paga."
      aria-label={"Não é essa: apagar o nome do AudD da faixa em #{format_clock(@seg.start_ms)}"}
      class="booth-feedback booth-press shrink-0 whitespace-nowrap rounded-md border border-white/10 px-2 py-0.5 text-body-sm text-ink-secondary hover:border-coral/35 hover:text-coral-soft"
    >
      Não é essa
    </button>
    <button
      :if={@state == :missing and @candidates > 0}
      type="button"
      id={"segment-link-open-#{@seg.id}"}
      phx-click="open_link"
      phx-value-id={@seg.id}
      title="O título bate com uma faixa da biblioteca. Confira e vincule."
      class="booth-feedback booth-press shrink-0 whitespace-nowrap rounded-md border border-green/30 bg-green/10 px-2 py-0.5 text-body-sm font-semibold text-green hover:bg-green/15"
    >
      {counted(@candidates, "possível", "possíveis")} na biblioteca
    </button>
    <a
      :if={@state == :missing and @candidates == 0}
      href={Link.search_url([@seg.artist, @seg.title])}
      target="_blank"
      rel="noopener"
      aria-label={"Buscar no YouTube: #{@seg.title} (nova aba)"}
      class="shrink-0 whitespace-nowrap text-body-sm text-ink-muted underline decoration-white/20 hover:text-ink"
    >
      YouTube
    </a>
    <button
      :if={@playable and @state == :missing}
      type="button"
      id={recorte_origin(@seg.id)}
      phx-click="open_recorte"
      phx-value-segment={@seg.id}
      aria-controls="recorte-editor"
      aria-expanded={to_string(not is_nil(@recorte) and @recorte.segment_id == @seg.id)}
      title="Recortar este trecho como uma faixa da biblioteca"
      data-recorte-confirm={
        if @recorte, do: "Substituir a edição de recorte pelo trecho desta faixa?"
      }
      aria-label={"Recortar o trecho a partir de #{format_clock(@seg.start_ms)}"}
      class="booth-feedback booth-press inline-flex shrink-0 items-center gap-1 whitespace-nowrap rounded-md border border-white/10 px-2 py-0.5 text-body-sm text-ink-secondary hover:text-ink"
    >
      <span class="hero-scissors size-3.5" aria-hidden="true" /> Recortar
    </button>
    <.link
      :if={@seg.matched_track_id}
      navigate={TrackNavigation.from_recording(@seg.matched_track_id, @mix_id)}
      aria-label={"Abrir faixa da biblioteca em #{format_clock(@seg.start_ms)}"}
      class="shrink-0 whitespace-nowrap rounded-md border border-green/30 bg-green/10 px-2 py-0.5 text-body-sm font-semibold text-green hover:bg-green/15"
    >
      Abrir faixa
    </.link>
    """
  end

  attr :seg, :map, required: true
  attr :suggest, :map, required: true

  # Library search for one row. Choosing a track saves its name and the link together.
  defp link_panel(assigns) do
    ~H"""
    <div
      id={"segment-link-#{@seg.id}"}
      data-link-panel
      class="basis-full rounded-md border border-white/8 bg-surface p-2 @min-[42rem]:col-span-full"
    >
      <form
        :if={@suggest.panel?}
        id={"segment-link-form-#{@seg.id}"}
        phx-change="suggest_tracks"
        phx-submit="suggest_tracks"
        class="mb-2 flex flex-wrap items-center gap-2"
      >
        <input type="hidden" name="segment_id" value={@seg.id} />
        <label for={"segment-link-query-#{@seg.id}"} class="text-body-sm text-ink-muted">
          Buscar na biblioteca
        </label>
        <input
          id={"segment-link-query-#{@seg.id}"}
          name="name"
          type="search"
          value={@suggest.query}
          autocomplete="off"
          phx-debounce="150"
          phx-mounted={JS.focus()}
          class="h-7 min-w-0 flex-1 rounded-md border border-white/10 bg-input px-2 text-body text-ink focus:border-primary"
        />
        <button
          type="button"
          phx-click="close_link"
          class="booth-feedback rounded-md border border-white/10 px-2 py-0.5 text-body-sm text-ink-secondary hover:text-ink"
        >
          Fechar
        </button>
      </form>
      <ul :if={@suggest.tracks != []} class="grid gap-0.5" aria-label="Faixas da biblioteca">
        <li :for={track <- @suggest.tracks}>
          <button
            type="button"
            data-link-option
            phx-click="link_segment"
            phx-value-segment={@seg.id}
            phx-value-track={track.id}
            class="booth-feedback grid w-full grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 rounded-xs px-2 py-1 text-left text-body hover:bg-white/5 data-[active]:bg-primary/15 @min-[40rem]:grid-cols-[minmax(0,1fr)_9rem_2.5rem_2.25rem]"
          >
            <span class="min-w-0 [overflow-wrap:anywhere]">
              <span class="font-semibold text-ink">{track.tag_title || track.filename}</span>
              <span :if={present?(track.tag_artist)} class="text-ink-muted">
                · {track.tag_artist}
              </span>
            </span>
            <span class="text-body-sm text-ink-muted">
              {track.genre_folder || "sem pasta"}
            </span>
            <span class="hidden font-mono text-body-sm tabular-nums text-ink-secondary @min-[40rem]:block">
              {(bpm = Library.effective(track).bpm) && round(bpm)}
            </span>
            <span class="hidden @min-[40rem]:block">
              <.camelot_seal value={effective_camelot(track)} />
            </span>
          </button>
        </li>
      </ul>
      <p :if={@suggest.tracks == []} role="status" class="px-2 py-1 text-body-sm text-ink-muted">
        {if String.trim(@suggest.query) == "",
          do: "Digite o título para buscar na biblioteca.",
          else: "Nenhuma faixa presente na biblioteca com esse título. Enter salva o texto como está."}
      </p>
      <p :if={@suggest.tracks != []} class="mt-1 px-2 text-caption text-ink-faint">
        {if @suggest.panel?,
          do: "Escolha a faixa para gravar o nome dela e o vínculo.",
          else: "↓ escolhe uma faixa da biblioteca · Enter sem escolher salva o texto como está"}
      </p>
    </div>
    """
  end

  defp named?(%{artist: a, title: t}), do: present?(a) or present?(t)
  defp present?(s), do: is_binary(s) and String.trim(s) != ""

  defp progress_label(%{stage: stage, done: done, total: total})
       when is_integer(done) and is_integer(total),
       do: "#{stage_pt(stage)} #{done}/#{total}"

  defp progress_label(%{stage: "analysis_kept"}),
    do:
      "As faixas mudaram depois do pedido, então a análise não substituiu nada. Para refazer, clique em Reanalisar faixas."

  defp progress_label(%{stage: "dj_none"}),
    do: "Nenhum DJ encontrado. A divisão atual foi mantida."

  defp progress_label(_), do: nil

  defp stage_pt("segments"), do: "Analisando faixa"
  defp stage_pt("boundaries"), do: "Detectando faixas"
  defp stage_pt("dj_vision"), do: "Lendo frame"
  defp stage_pt("dj_audio"), do: "Detectando DJs"
  defp stage_pt("recognize"), do: "Reconhecendo faixa"
  defp stage_pt(_), do: "…"

  defp camelot_label(:perfect), do: "mesmo tom"
  defp camelot_label(:compatible), do: "compatível"
  # A distant key is the normal case in a live set, so it stays blank.
  defp camelot_label(_clash_or_unknown), do: nil
end
