defmodule BeatgridWeb.TrackLive do
  @moduledoc "Detalhe da faixa — metadata, rating, tags, note, harmonic next track."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI
  import BeatgridWeb.UI.Format, only: [timecode: 1]
  import BeatgridWeb.RecommendationComponents, only: [rec_row: 1]

  alias Beatgrid.Analysis
  alias Beatgrid.Library

  alias Beatgrid.Library.{
    EndingVoice,
    GenreFolders,
    Health,
    Marker,
    MusicalOpening,
    Track,
    Tracks
  }

  alias Beatgrid.Loudness
  alias Beatgrid.Lyrics
  alias Beatgrid.Markers.{ChorusReview, OpeningReview}
  alias Beatgrid.Mixes
  alias Beatgrid.Mixing
  alias Beatgrid.Operations
  alias Beatgrid.Playback
  alias Beatgrid.Repertoire
  alias Beatgrid.Rescue
  alias Beatgrid.Sets
  alias Beatgrid.VocalReview

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    EnrichWorker,
    GainApplyWorker,
    IntegrityCheckWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    RecommendWorker
  }

  alias Beatgrid.YouTube
  alias BeatgridWeb.{DeletionPrompt, LibraryNavigation, RecordOpening, TrackNavigation}
  import BeatgridWeb.MarkerEvents, only: [is_edit: 1]
  alias BeatgridWeb.MarkerEvents
  alias Phoenix.LiveView.JS

  # The only fields the inline pencils may edit. `phx-value-field` is client-supplied,
  # so edit_field whitelists against this before any String.to_existing_atom.
  @editable_fields ~w(title artist album year genre bpm key filename)
  @header_fields ~w(title artist bpm key)a

  # Work the health strip can start on this one track, by the queue step it waits on.
  @health_steps ~w(integrity loudness gain lyrics)

  # Extensions we treat as a "real" audio extension when the user renames a file —
  # anything else (or a name with no extension) keeps the original extension.
  @audio_exts ~w(.mp3 .m4a .flac .wav .aac .ogg)

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    if connected?(socket), do: Tracks.subscribe_ratings()
    origin = track_origin(params)

    case fetch_track(id) do
      nil ->
        {:ok,
         socket |> put_flash(:error, "Faixa não encontrada.") |> push_navigate(to: origin.path)}

      track ->
        {:ok,
         socket
         |> assign(
           origin: origin,
           neighbors: library_neighbors(origin, track.id),
           planner: planner_action(origin, track.id),
           track: track,
           folders: GenreFolders.list(),
           versions: Tracks.same_song_versions_of(track),
           gain_backup: Operations.latest_gain_backup(track.id),
           next: Mixing.rank(prev: track, exclude: [track.id], limit: 8),
           deletion: nil,
           tag_draft: "",
           rating_error: nil,
           editing_field: nil,
           all_tags: Tracks.all_tags(),
           rename_undo: nil,
           analysis_job: nil,
           enriching?: false,
           recs: load_recs(track.id),
           recommending?: false,
           toast: nil,
           queued: MapSet.new(),
           markers_tab: :markers,
           reviewing: nil,
           review_done?: false,
           marker_error: nil,
           playing_track_id: Playback.now_playing().track_id,
           page_title: title(track)
         )
         |> assign_preparation(track)
         |> maybe_auto_analyze()}
    end
  end

  defp load_recs(track_id),
    do:
      Repertoire.list_recommendations(
        track_id: track_id,
        source: :match,
        statuses: [:new, :imported]
      )

  # Auto-run local analysis the first time a track is opened without it. Runs in
  # the background (AnalyzeWorker), so it survives navigation; the `unique`
  # constraint dedupes if a job is already in flight. Connected mount only, so we
  # subscribe + enqueue once over the websocket — not during the dead render.
  # Subscribe before enqueueing so a fast result cannot arrive before this page is listening.
  defp maybe_auto_analyze(socket) do
    track = socket.assigns.track

    if connected?(socket) do
      Analysis.subscribe_track(track.id)
      YouTube.subscribe_enrich()
      Repertoire.subscribe()
      Playback.subscribe()
      Playback.subscribe_markers()
      Rescue.subscribe()

      if is_nil(track.analyzed_at) and not needs_recovery?(track),
        do: enqueue_analyze(socket),
        else: socket
    else
      socket
    end
  end

  defp enqueue_analyze(socket) do
    case AnalyzeWorker.enqueue(socket.assigns.track.id) do
      {:ok, job} ->
        # Only wait for a job whose result this page can identify.
        assign(socket, analysis_job: job.id)

      {:error, _reason} ->
        assign(socket, toast: {:error, "Não foi possível iniciar a análise de áudio."})
    end
  end

  @impl true
  def handle_event("set_rating", params, socket) do
    with {:ok, value} <- parse_rating(params["n"]),
         {:ok, _} <- Tracks.set_rating(socket.assigns.track.id, value, origin: :track_detail) do
      {:noreply, socket |> reload() |> assign(rename_undo: nil, rating_error: nil)}
    else
      {:error, %{code: :track_unavailable}} ->
        {:noreply,
         socket
         |> put_flash(:error, "Faixa não encontrada.")
         |> push_navigate(to: socket.assigns.origin.path)}

      :error ->
        {:noreply,
         assign(socket, :rating_error, "Nota inválida. Escolha um valor de 0 a 10 ou Sem nota.")}
    end
  end

  def handle_event("toggle_sacred_ending", _params, socket) do
    track = socket.assigns.track

    case Tracks.set_sacred_ending(track, not track.sacred_ending, origin: :track_detail) do
      {:ok, _} ->
        {:noreply, reload(socket)}

      {:error, _changeset} ->
        {:noreply, assign(socket, toast: {:error, "Não foi possível salvar o final sagrado."})}
    end
  end

  def handle_event("toggle_gold", _params, socket) do
    {:ok, _} = Library.toggle_gold(socket.assigns.track)
    {:noreply, reload(socket)}
  end

  # Change the track's genre folder. This is a PHYSICAL move on disk (undoable via
  # the operations log) + a genre-tag write, not just a DB field — so it reuses
  # `Library.move_to_folder`. The empty placeholder and a no-op reselection are
  # ignored; failures surface as a toast without leaving a half-moved file.
  def handle_event("change_folder", %{"folder" => key}, socket)
      when key in ["", nil] do
    {:noreply, socket}
  end

  def handle_event("change_folder", %{"folder" => key}, socket) do
    track = socket.assigns.track

    if key == track.genre_folder do
      {:noreply, socket}
    else
      case Library.move_to_folder(track, key) do
        {:ok, _moved, _batch_id} ->
          {:noreply,
           socket |> reload() |> assign(toast: {:ok, "Movida para #{folder_label(key)}."})}

        {:error, :already_there} ->
          {:noreply, socket}

        {:error, :unsafe_folder} ->
          {:noreply,
           assign(socket,
             toast: {:error, "A pasta deste gênero é inválida. Escolha outro gênero."}
           )}

        {:error, :unknown_folder} ->
          {:noreply, assign(socket, toast: {:error, "Pasta desconhecida."})}

        {:error, _reason} ->
          {:noreply, assign(socket, toast: {:error, "Não foi possível mover o arquivo."})}
      end
    end
  end

  def handle_event("add_tag", %{"tag" => tag}, socket) do
    tag = String.trim(tag)

    if tag == "" do
      {:noreply, socket}
    else
      :ok = Tracks.add_tag(socket.assigns.track.id, tag)

      {:noreply,
       socket
       |> reload()
       |> assign(rename_undo: nil, tag_draft: "", all_tags: Tracks.all_tags())}
    end
  end

  def handle_event("remove_tag", %{"tag" => tag}, socket) do
    :ok = Tracks.remove_tag(socket.assigns.track.id, tag)
    {:noreply, socket |> reload() |> assign(rename_undo: nil, all_tags: Tracks.all_tags())}
  end

  def handle_event("save_note", %{"note" => note}, socket) do
    {:noreply, save(socket, %{personal_note: note})}
  end

  # --- inline field editing ---

  def handle_event("edit_field", %{"field" => field}, socket) when field in @editable_fields do
    {:noreply, assign(socket, editing_field: String.to_existing_atom(field))}
  end

  def handle_event("edit_field", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, editing_field: nil)}
  end

  def handle_event("save_field", %{"field" => field, "value" => value}, socket) do
    {:noreply,
     socket |> apply_field_edit(field, String.trim(value)) |> assign(editing_field: nil)}
  end

  def handle_event("undo_rename", _params, socket) do
    case socket.assigns.rename_undo do
      nil ->
        {:noreply, socket}

      old ->
        case Library.rename(socket.assigns.track, old) do
          {:ok, %{filename: ^old}} ->
            {:noreply, socket |> reload() |> assign(rename_undo: nil)}

          {:ok, _suffixed} ->
            # The original name was taken again in the meantime; rename/2 kept the
            # file safe with a " (N)" suffix rather than overwriting. Tell the user.
            {:noreply,
             socket
             |> reload()
             |> assign(
               rename_undo: nil,
               toast: {:error, "O nome original já estava em uso; restaurado com sufixo."}
             )}

          {:error, _reason} ->
            {:noreply, assign(socket, toast: {:error, "Não foi possível desfazer a renomeação."})}
        end
    end
  end

  def handle_event("dismiss_rename", _params, socket),
    do: {:noreply, assign(socket, rename_undo: nil)}

  def handle_event("restore_gain_backup", _params, socket) do
    case Operations.latest_gain_operation(socket.assigns.track.id) do
      nil ->
        {:noreply, assign(socket, toast: {:error, "Nenhum backup original disponível."})}

      operation ->
        toast =
          case Operations.undo_operation(operation) do
            :undone -> {:ok, "Backup original restaurado."}
            :failed -> {:error, "Não foi possível restaurar o backup desta faixa."}
          end

        {:noreply, socket |> reload() |> assign(toast: toast)}
    end
  end

  def handle_event(event, params, socket) when is_edit(event) do
    track = socket.assigns.track

    case MarkerEvents.apply_edit(track, event, params) do
      {:ok, _} ->
        {:noreply, socket |> assign(marker_error: nil, reviewing: nil) |> reload()}

      {:error, %Beatgrid.Error{message: message}} ->
        {:noreply, assign(socket, marker_error: message)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("confirm_chorus", %{"marker_key" => key}, socket) do
    {:noreply, socket |> assign(reviewing: nil) |> confirm_chorus(find_marker(socket, key))}
  end

  # Move the exit just past the last heard phrase: the position the verdict offered.
  def handle_event("move_exit_past_voice", _params, socket) do
    track = socket.assigns.track

    with {:cuts_phrase, %{suggested_ms: ms}} when is_integer(ms) <- socket.assigns.verdict,
         %{} = outro <- Marker.outro(track),
         {:ok, _} <- Tracks.move_marker(track, {outro["ms"], Marker.edit_key(outro)}, ms) do
      {:noreply, socket |> assign(marker_error: nil) |> reload()}
    else
      _ -> {:noreply, assign(socket, marker_error: "A saída mudou. Confira a marca de novo.")}
    end
  end

  def handle_event("set_markers_tab", %{"tab" => tab}, socket) when tab in ~w(markers lyrics),
    do: {:noreply, assign(socket, markers_tab: String.to_existing_atom(tab))}

  # --- sequence review: one detected marker at a time, by keyboard ---

  def handle_event("start_review", _params, socket) do
    case pending_markers(socket.assigns.track) do
      [first | _] -> {:noreply, socket |> assign(markers_tab: :markers) |> audition(first)}
      [] -> {:noreply, socket}
    end
  end

  def handle_event("review_key", %{"key" => key}, %{assigns: %{reviewing: current}} = socket)
      when is_binary(current) do
    case find_marker(socket, current) do
      nil -> {:noreply, assign(socket, reviewing: nil)}
      point -> {:noreply, review_step(socket, point, key)}
    end
  end

  def handle_event("review_key", _params, socket), do: {:noreply, socket}

  def handle_event("health_action", %{"step" => step}, socket) when step in @health_steps do
    track = socket.assigns.track

    case enqueue_step(step, track) do
      {:ok, _job} ->
        {:noreply, assign(socket, queued: MapSet.put(socket.assigns.queued, step))}

      {:error, _reason} ->
        {:noreply,
         assign(socket, toast: {:error, "Não foi possível colocar este trabalho na fila."})}
    end
  end

  # Reversible removal: the file moves to _Quarantine and comes back from Resgate.
  def handle_event("quarantine_track", _params, socket) do
    case Library.quarantine_by_hand(socket.assigns.track, Uniq.UUID.uuid7()) do
      {:ok, _} ->
        {:noreply,
         socket
         |> reload()
         |> assign(toast: {:ok, "Faixa movida para a quarentena. Ela volta pelo Resgate."})}

      {:error, _reason} ->
        {:noreply,
         assign(socket, toast: {:error, "Não foi possível mover a faixa para a quarentena."})}
    end
  end

  def handle_event("reread_file", _params, socket) do
    case Rescue.reread(socket.assigns.track) do
      {:ok, _track} ->
        {:noreply,
         socket
         |> reload()
         |> assign(toast: {:ok, "Arquivo lido. Ele toca até o fim."})}

      {:error, reason} ->
        {:noreply, assign(socket, toast: {:error, reread_error(reason)})}
    end
  end

  def handle_event("opening_choice", %{"action" => action, "key" => key}, socket) do
    track = socket.assigns.track
    info = MusicalOpening.info(track)

    case action do
      "original" ->
        {:noreply, push_event(socket, "track:audition", %{at_ms: 0})}

      "auto" ->
        {:noreply, push_event(socket, "track:audition", %{at_ms: info.start_ms})}

      "listen" ->
        {:noreply,
         push_event(socket, "track:audition", %{at_ms: info.suggested_ms || info.start_ms})}

      "accept" ->
        save_opening(socket, key, :accept)

      "reject" ->
        save_opening(socket, key, 0)

      "reset" ->
        save_opening(socket, key, :reset)

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("opening_adjust", %{"key" => key, "seconds" => value}, socket)
      when is_binary(value) do
    if Regex.match?(~r/\A[0-9]{1,7}([.,][0-9]{1,3})?\z/, value) do
      {seconds, ""} = value |> String.replace(",", ".") |> Float.parse()
      save_opening(socket, key, round(seconds * 1000))
    else
      {:noreply, assign(socket, marker_error: "Informe o início em segundos, por exemplo 12,4.")}
    end
  end

  def handle_event("detect_markers", _params, socket) do
    {:ok, _job} = MarkerAnalyzeWorker.enqueue(socket.assigns.track.id)

    {:noreply,
     put_flash(socket, :info, "Detectando marcadores… (intro/saída por análise de áudio)")}
  end

  def handle_event("reanalyze", _params, socket) do
    {:noreply, enqueue_analyze(socket)}
  end

  def handle_event("enrich_track", _params, socket) do
    if Beatgrid.Integrations.configured?(:soundcharts) do
      {:ok, _job} = EnrichWorker.enqueue("track", id: socket.assigns.track.id)
      {:noreply, assign(socket, enriching?: true, toast: nil)}
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         "Configure SOUNDCHARTS_APP_ID + SOUNDCHARTS_API_KEY no .env."
       )}
    end
  end

  def handle_event("fetch_matches", _params, socket) do
    {:ok, _job} = RecommendWorker.enqueue_for_track(socket.assigns.track.id)

    {:noreply, assign(socket, recommending?: true)}
  end

  def handle_event("dismiss_rec", %{"id" => id}, socket) do
    case Repertoire.get_recommendation(id) do
      nil -> :ok
      rec -> Repertoire.set_recommendation_status(rec, :dismissed)
    end

    {:noreply, assign(socket, recs: load_recs(socket.assigns.track.id))}
  end

  def handle_event("dismiss_toast", _params, socket) do
    {:noreply, assign(socket, toast: nil)}
  end

  def handle_event("prepare_delete", %{"version" => version}, socket) do
    case Library.prepare_deletion(socket.assigns.track, version) do
      {:ok, prompt} -> {:noreply, assign(socket, deletion: prompt)}
      {:error, reason} -> deletion_error(socket, reason)
    end
  end

  def handle_event(
        "delete_track",
        %{"id" => id, "token" => token},
        %{assigns: %{deletion: %{id: id, token: token} = prompt}} = socket
      ) do
    socket = assign(socket, deletion: nil)

    case Library.hard_delete(socket.assigns.track, prompt) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Faixa apagada.")
         |> push_navigate(to: socket.assigns.origin.path)}

      {:error, reason} ->
        deletion_error(socket, reason)
    end
  end

  def handle_event(event, _, socket)
      when event in ~w(prepare_delete cancel_delete delete_track),
      do: {:noreply, assign(socket, deletion: nil)}

  defp reread_error(:different_take),
    do: "Este arquivo pode ser outra gravação. Para tirar daqui, mova a faixa para a quarentena."

  defp reread_error(:copy_corrupt), do: "O arquivo não toca até o fim. Nada mudou aqui."
  defp reread_error(:copy_changed), do: "O arquivo mudou durante a leitura. Tente de novo."
  defp reread_error(:source_missing), do: "Arquivo de áudio não encontrado."
  defp reread_error(_reason), do: "Não foi possível ler o arquivo. Tente de novo."

  defp deletion_error(socket, reason) do
    socket = if reason in [:source_missing, :source_changed], do: reload(socket), else: socket

    {:noreply,
     assign(socket, deletion: nil, toast: {:error, DeletionPrompt.error_message(reason)})}
  end

  @impl true
  def handle_info(
        {:analysis_finished, id, job_id, outcome},
        %{assigns: %{track: %{id: id}}} = socket
      ) do
    socket = reload(socket)

    if socket.assigns.analysis_job == job_id do
      socket = assign(socket, analysis_job: nil)

      case outcome do
        :done ->
          {:noreply, socket}

        :file_missing ->
          {:noreply, assign(socket, toast: {:error, "Arquivo de áudio não encontrado."})}

        :failed ->
          {:noreply,
           assign(socket, toast: {:error, "A análise de áudio falhou. Tente novamente."})}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:analysis_tick}, socket), do: {:noreply, reload(socket)}

  # This track's enrich job finished (the topic is global; ignore other tracks'
  # progress and the batch/pending scope, which the dashboard owns).
  def handle_info({:enrich_progress, %{id: id, status: :done} = p}, socket)
      when id == socket.assigns.track.id do
    {:noreply, socket |> assign(enriching?: false, toast: enrich_done_toast(p)) |> reload()}
  end

  def handle_info({:enrich_progress, _payload}, socket), do: {:noreply, socket}

  # This track's "songs that pair" recommendation finished. Reload the persisted
  # matches and clear the spinner; ignore ticks for other tracks (topic is global).
  def handle_info({:recommend_progress, %{scope: "track", key: id, status: status}}, socket)
      when status in [:done, :error] do
    if id == socket.assigns.track.id do
      {:noreply, assign(socket, recommending?: false, recs: load_recs(id))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:recommend_progress, _payload}, socket), do: {:noreply, socket}

  def handle_info({:ratings_changed, ids}, socket) do
    %{track: track, origin: origin} = socket.assigns

    cond do
      track.id in ids ->
        {:noreply, reload(socket)}

      rating_order_or_filter?(origin) ->
        {:noreply, assign(socket, :neighbors, library_neighbors(origin, track.id))}

      true ->
        {:noreply, socket}
    end
  end

  # Global now-playing pointer changed — light up this page if it's our track.
  def handle_info({:now_playing, np}, socket) do
    {:noreply, assign(socket, playing_track_id: np.track_id)}
  end

  # Our track's cue points changed (e.g. a marker added from the player) — reload the list.
  def handle_info({:markers_changed, id}, %{assigns: %{track: %{id: id}}} = socket),
    do: {:noreply, reload(socket)}

  def handle_info({:markers_changed, _id}, socket), do: {:noreply, socket}

  def handle_info({:integrity_checked, id}, %{assigns: %{track: %{id: id}}} = socket) do
    socket = update(socket, :queued, &MapSet.delete(&1, "integrity"))
    {:noreply, reload(socket)}
  end

  # Another track's verdict, or a batch the Resgate page follows.
  def handle_info({event, _payload}, socket)
      when event in [:integrity_checked, :backups_restored],
      do: {:noreply, socket}

  defp enqueue_step("integrity", track), do: IntegrityCheckWorker.enqueue(track.id)
  defp enqueue_step("loudness", track), do: LoudnessWorker.enqueue(track.id)
  # The same job the Manutenção batch runs, as a batch of one: backup first, undoable there.
  defp enqueue_step("gain", track), do: GainApplyWorker.enqueue(track.id, Uniq.UUID.uuid7())
  defp enqueue_step("lyrics", track), do: VocalReview.enqueue(track)

  defp save_opening(socket, key, action) do
    case OpeningReview.save(socket.assigns.track, key, action, origin: :user) do
      {:ok, _} -> {:noreply, socket |> assign(marker_error: nil, reviewing: nil) |> reload()}
      {:error, error} -> {:noreply, socket |> reload() |> assign(marker_error: error.message)}
    end
  end

  defp find_marker(socket, key),
    do: Enum.find(socket.assigns.track.cue_points || [], &(Marker.edit_key(&1) == key))

  defp pending_markers(track), do: Enum.filter(track.cue_points || [], &Marker.auto?/1)

  defp confirm_chorus(socket, nil),
    do: assign(socket, marker_error: "O marcador mudou. Confira a lista de novo.")

  defp confirm_chorus(socket, point) do
    case ChorusReview.confirm(socket.assigns.track, point, point["ms"], origin: :user) do
      {:ok, _} -> socket |> assign(marker_error: nil) |> reload()
      {:error, error} -> assign(socket, marker_error: error.message)
    end
  end

  defp audition(socket, point) do
    socket
    |> assign(reviewing: Marker.edit_key(point), review_done?: false, marker_error: nil)
    |> push_event("track:audition", %{at_ms: max(point["ms"] - 4_000, 0)})
  end

  defp review_step(socket, _point, "Escape"), do: assign(socket, reviewing: nil)

  defp review_step(socket, point, "Enter") do
    track = socket.assigns.track

    socket =
      cond do
        # A repeated section the DJ kept (even after a nudge) is the chorus.
        point["role"] in ["repeated_vocal", "repeated_section"] ->
          confirm_chorus(socket, point)

        not Marker.auto?(point) ->
          socket

        true ->
          {:ok, _} = Tracks.confirm_marker(track, {point["ms"], Marker.edit_key(point)})
          reload(socket)
      end

    review_next(socket, point["ms"])
  end

  defp review_step(socket, point, "Backspace") do
    track = socket.assigns.track
    {:ok, _} = Tracks.remove_marker(track, {point["ms"], Marker.edit_key(point)})
    socket |> reload() |> review_next(point["ms"])
  end

  defp review_step(socket, point, key) when key in ["ArrowLeft", "ArrowRight"] do
    track = socket.assigns.track
    ms = max(point["ms"] + if(key == "ArrowLeft", do: -100, else: 100), 0)

    with {:ok, updated} <- Tracks.move_marker(track, {point["ms"], Marker.edit_key(point)}, ms),
         %{} = moved <-
           Enum.find(
             updated.cue_points,
             &(&1["ms"] == ms and Marker.type(&1) == Marker.type(point))
           ) do
      socket |> reload() |> audition(moved)
    else
      _ -> assign(socket, marker_error: "Use uma posição dentro da faixa.")
    end
  end

  defp review_step(socket, _point, _key), do: socket

  # The next detected marker after the one just handled, wrapping to any still pending.
  defp review_next(socket, after_ms) do
    pending = pending_markers(socket.assigns.track)

    case Enum.find(pending, &(&1["ms"] > after_ms)) || List.first(pending) do
      nil -> assign(socket, reviewing: nil, review_done?: true)
      point -> audition(socket, point)
    end
  end

  defp enrich_done_toast(%{budget_exhausted: true}), do: {:error, "Cota Soundcharts esgotada."}

  defp enrich_done_toast(%{resolved: r}) when is_integer(r) and r > 0,
    do: {:ok, "Metadados atualizados — revise na Central de Revisão."}

  defp enrich_done_toast(_p), do: {:ok, "Sem match no Soundcharts; classificação atualizada."}

  # BPM/tom: a manual override (wins over Soundcharts/detected); blank reverts to auto,
  # invalid is ignored. Metadata: writes the tag_* column and tracks the field in
  # manual_fields (for the "edited" dot); blank clears it.
  defp apply_field_edit(socket, "bpm", ""), do: save(socket, %{bpm_manual: nil})

  defp apply_field_edit(socket, "bpm", value) do
    case Float.parse(value) do
      {n, _} when n > 0 -> save(socket, %{bpm_manual: Float.round(n, 1)})
      _ -> socket
    end
  end

  defp apply_field_edit(socket, "key", ""), do: save(socket, %{camelot_manual: nil})

  defp apply_field_edit(socket, "key", value) do
    if value =~ ~r/^(1[0-2]|[1-9])[ab]$/i,
      do: save(socket, %{camelot_manual: String.upcase(value)}),
      else: socket
  end

  defp apply_field_edit(socket, "year", ""),
    do: save_metadata(socket, "year", :tag_year, nil)

  # A blank year clears it; garbage ("19xx", "abc") is ignored so a typo can't
  # silently wipe a good year — mirrors the bpm/key override behaviour.
  defp apply_field_edit(socket, "year", value) do
    case parse_year(value) do
      nil -> socket
      year -> save_metadata(socket, "year", :tag_year, year)
    end
  end

  defp apply_field_edit(socket, field, value) when field in ~w(title artist album genre),
    do: save_metadata(socket, field, String.to_existing_atom("tag_#{field}"), blank_to_nil(value))

  defp apply_field_edit(socket, "filename", ""), do: socket

  defp apply_field_edit(socket, "filename", value) do
    track = socket.assigns.track
    old = track.filename

    case Library.rename(track, ensure_ext(value, old)) do
      {:ok, _renamed} ->
        socket |> reload() |> assign(rename_undo: old)

      {:error, :invalid_filename} ->
        assign(socket,
          toast: {:error, "Nome de arquivo inválido (use apenas um nome, sem barras)."}
        )

      {:error, _reason} ->
        assign(socket, toast: {:error, "Não foi possível renomear o arquivo."})
    end
  end

  defp apply_field_edit(socket, _field, _value), do: socket

  # Keep the original extension unless the user typed a real audio extension. Can't
  # rely on `Path.extname == ""` — "Mr. Big - Song" has a non-empty extname (". Big
  # - Song") yet no real extension, so checking against @audio_exts is what keeps
  # the file playable.
  defp ensure_ext(name, fallback) do
    if String.downcase(Path.extname(name)) in @audio_exts,
      do: name,
      else: name <> Path.extname(fallback)
  end

  defp save_metadata(socket, field, column, value) do
    track = socket.assigns.track
    current = track.manual_fields || []

    manual_fields =
      cond do
        # Blank clears the override and the "edited" mark.
        value in [nil, ""] -> List.delete(current, field)
        # Re-submitting the existing value (e.g. Enter without changes) is not an
        # edit — don't light up the "•" dot for a no-op.
        value == Map.get(track, column) -> current
        true -> Enum.uniq([field | current])
      end

    save(socket, %{column => value, :manual_fields => manual_fields})
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # Require the whole input to be a positive integer — "19xx" must be rejected
  # (nil), not silently truncated to 19. The "" trailing match enforces that.
  defp parse_year(value) do
    case Integer.parse(value) do
      {y, ""} when y > 0 -> y
      _ -> nil
    end
  end

  defp edited?(track, field), do: field in (track.manual_fields || [])

  defp save(socket, attrs) do
    case Tracks.update(socket.assigns.track, attrs) do
      # Any non-rename edit retires the "Arquivo renomeado · Desfazer" banner so its
      # one-level undo can't dangle past an unrelated change.
      {:ok, _} -> socket |> reload() |> assign(rename_undo: nil)
      {:error, changeset} -> put_flash(socket, :error, save_error(changeset))
    end
  end

  defp save_error(changeset) do
    too_long? =
      Enum.any?(changeset.errors, fn {_field, {_msg, opts}} -> opts[:validation] == :length end)

    if too_long?,
      do: "Texto longo demais: use até #{Track.tag_max_length()} caracteres.",
      else: "Não foi possível salvar a alteração."
  end

  defp reload(socket) do
    case Tracks.get_with_song(socket.assigns.track.id) do
      nil ->
        socket
        |> put_flash(:error, "Faixa não encontrada.")
        |> push_navigate(to: socket.assigns.origin.path)

      track ->
        socket
        |> assign(
          track: track,
          neighbors: library_neighbors(socket.assigns.origin, track.id),
          versions: Tracks.same_song_versions_of(track),
          gain_backup: Operations.latest_gain_backup(track.id)
        )
        |> assign_preparation(track)
    end
  end

  # What the bench shows about readiness, read fresh with the track: the stored
  # lyric timing, the exit verdict the set engine would reach, and the shared health.
  defp assign_preparation(socket, track) do
    lines = Lyrics.lines(track.id)

    assign(socket,
      lines: lines,
      verdict: EndingVoice.verdict(track, lines),
      health: Health.for_track(track)
    )
  end

  defp fetch_track(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Tracks.get_with_song(uuid)
      :error -> nil
    end
  end

  defp track_origin(%{"set_id" => id} = params) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = set <- Sets.get(uuid) do
      %{
        path: ~p"/set/#{set.id}?#{%{faixa: params["id"]}}",
        label: "Voltar ao set · #{set.name}",
        set: set,
        active: :sets,
        params: %{set_id: set.id}
      }
    else
      _ -> library_origin(params)
    end
  end

  defp track_origin(params) do
    case TrackNavigation.origin(params) do
      %{active: :mixes, params: %{"mix_id" => id}} = origin ->
        if Mixes.get_mix(id), do: origin, else: library_origin(params)

      nil ->
        library_origin(params)

      origin ->
        origin
    end
  end

  defp library_origin(params) do
    path = LibraryNavigation.return_path(params["library"])
    query = if path == ~p"/", do: %{}, else: %{library: path}

    %{
      path: path,
      label: "Biblioteca",
      set: nil,
      active: :biblioteca,
      params: query,
      library_filters: LibraryNavigation.row_filters(path, params["id"])
    }
  end

  defp rating_order_or_filter?(%{library_filters: filters}) when is_map(filters),
    do:
      match?({:rating, _}, filters.sort) or is_map_key(filters, :rating_min) or
        is_map_key(filters, :rating_max)

  defp rating_order_or_filter?(_origin), do: false

  defp library_neighbors(%{library_filters: filters, path: path}, id) when is_map(filters) do
    case Tracks.library_neighbors(id, filters) do
      nil ->
        nil

      %{previous: nil, next: nil} ->
        nil

      neighbors ->
        base = LibraryNavigation.path(filters, filters.sort, nil, LibraryNavigation.view(path))

        %{
          previous: neighbor_path(neighbors.previous, base),
          next: neighbor_path(neighbors.next, base)
        }
    end
  end

  defp library_neighbors(_origin, _id), do: nil

  defp neighbor_path(nil, _base), do: nil

  defp neighbor_path(id, base),
    do: ~p"/track/#{id}?library=#{LibraryNavigation.focus_path(base, id)}"

  defp planner_action(%{set: nil} = origin, id) do
    context = if origin.active == :biblioteca, do: %{library: origin.path}, else: origin.params
    %{path: ~p"/set?#{Map.put(context, :track_id, id)}", label: "Usar em um set"}
  end

  defp planner_action(%{set: set}, id) do
    query = %{track_id: id, set_id: set.id}

    if Sets.member?(set.id, id) do
      %{path: ~p"/set?#{query}", label: "Usar em outro set"}
    else
      %{path: ~p"/set/#{set.id}?#{query}", label: "Usar neste set"}
    end
  end

  defp needs_recovery?(track), do: Health.blocking_problem(track) != nil

  defp file_status(%{status: :quarantined}), do: "Arquivo na quarentena"
  defp file_status(%{status: :missing}), do: health_label(:missing_file)
  defp file_status(track), do: track |> Health.blocking_problem() |> health_label()

  # Parse ms (no crash on junk), re-read the track fresh (no lost update), mutate, reload.
  @impl true
  def render(assigns) do
    {imported, pending} = Enum.split_with(assigns.recs, &(&1.status == :imported))

    assigns =
      assign(assigns,
        pending_recs: pending,
        imported_recs: imported,
        pending_markers: pending_markers(assigns.track)
      )

    ~H"""
    <.app_shell viewport flash={@flash} active={@origin.active} socket={@socket}>
      <DeletionPrompt.dialog :if={@deletion} prompt={@deletion} event="delete_track" />
      <div
        id="track-workspace"
        phx-hook=".TrackPanelNavigation"
        data-track-id={@track.id}
        data-audio-src={~p"/audio/#{@track.id}"}
        data-reviewing={@reviewing}
        class="mx-auto w-full max-w-[1280px] px-3 py-4 sm:px-5 lg:px-6 lg:py-5 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:overflow-hidden desk:px-4 desk:py-3"
      >
        <div
          id="track-navigation"
          class="flex min-w-0 items-center justify-between gap-3 desk:shrink-0"
        >
          <.link
            id="track-return"
            navigate={@origin.path}
            class="inline-flex max-w-full items-center gap-1.5 text-body-sm text-ink-secondary hover:text-ink hover:underline"
          >
            <.icon name="hero-arrow-left-mini" class="size-4 shrink-0" />
            <span class="break-words">{@origin.label}</span>
          </.link>
          <nav
            :if={@neighbors}
            id="track-library-neighbors"
            aria-label="Faixas na ordem da Biblioteca"
            class="flex shrink-0 items-center gap-1"
          >
            <.link
              :if={@neighbors.previous}
              id="track-library-previous"
              navigate={@neighbors.previous}
              aria-label="Faixa anterior na Biblioteca"
              class="booth-feedback inline-flex min-h-9 items-center gap-1 rounded-sm px-2 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink desk:min-h-7"
            >
              <.icon name="hero-chevron-left-mini" class="size-4" /> Anterior
            </.link>
            <.link
              :if={@neighbors.next}
              id="track-library-next"
              navigate={@neighbors.next}
              aria-label="Faixa seguinte na Biblioteca"
              class="booth-feedback inline-flex min-h-9 items-center gap-1 rounded-sm px-2 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink desk:min-h-7"
            >
              Seguinte <.icon name="hero-chevron-right-mini" class="size-4" />
            </.link>
          </nav>
        </div>

        <.enrich_toast :if={@toast} toast={@toast} />

        <header class="mt-3 min-w-0 rounded-xl border border-white/6 bg-surface p-4 desk:mt-2 desk:shrink-0 desk:p-3">
          <div class="track-identity grid grid-cols-[auto_minmax(0,1fr)] items-start gap-3 md:grid-cols-[auto_minmax(0,1fr)_auto] md:gap-4">
            <div class={[
              "shrink-0 rounded-xl",
              @track.id == @playing_track_id && "ring-2 ring-primary"
            ]}>
              <.cover src={cover_src(@track)} artist={@track.tag_artist} size={82} />
            </div>

            <div class="min-w-0 flex-1">
              <div class="flex min-w-0 items-start gap-1">
                <h1 class={[
                  "min-w-0 break-words font-semibold leading-tight [overflow-wrap:anywhere]",
                  if(String.length(title(@track)) > 48,
                    do: "text-title",
                    else: "text-[24px] sm:text-[28px]"
                  )
                ]}>
                  {title(@track)}
                </h1>
                <.edit_trigger field={:title} label="Título" />
              </div>
              <div class="mt-1 flex min-w-0 items-center gap-1">
                <p class={[
                  "min-w-0 break-words text-body-lg [overflow-wrap:anywhere]",
                  if(@track.tag_artist in [nil, ""], do: "text-ink-muted", else: "text-ink-secondary")
                ]}>
                  {if @track.tag_artist in [nil, ""],
                    do: "Artista não informado",
                    else: @track.tag_artist}
                </p>
                <.edit_trigger field={:artist} label="Artista" />
              </div>

              <div class="mt-2 flex min-w-0 flex-wrap items-center gap-2">
                <.track_gold_toggle track={@track} />
                <span
                  :if={@track.sacred_ending}
                  id="track-sacred-badge"
                  class="inline-flex shrink-0 items-center rounded-md border border-white/10 px-2 py-1 text-body-sm font-semibold text-ink"
                  title="A próxima faixa espera o último som"
                >
                  Final sagrado
                </span>
                <span
                  :if={@track.id == @playing_track_id}
                  class="inline-flex shrink-0 items-center gap-1.5 rounded-full bg-primary/15 px-2.5 py-1 text-[11px] font-semibold text-primary"
                >
                  <.vinyl size={12} /> Tocando agora
                </span>
                <.confidence_chip level={@track.sc_match_confidence} />
              </div>
            </div>

            <dl
              id="track-mix-data"
              aria-label="Dados para mixagem"
              class="col-span-2 flex min-w-0 flex-wrap items-end gap-x-5 gap-y-2 md:col-span-1 md:col-start-2 md:row-start-2"
            >
              <div class="space-y-1">
                <dt class="text-caption font-semibold uppercase tracking-wider text-ink-faint">
                  BPM
                </dt>
                <dd class="flex min-h-8 items-center gap-1 font-mono text-body-lg font-semibold text-primary">
                  {bpm(@track)}
                  <.edit_trigger field={:bpm} label="BPM" />
                </dd>
              </div>
              <div class="space-y-1">
                <dt class="text-caption font-semibold uppercase tracking-wider text-ink-faint">
                  Tom
                </dt>
                <dd class="flex min-h-8 items-center gap-1">
                  <.camelot_seal value={camelot(@track)} />
                  <.edit_trigger field={:key} label="Tom" />
                </dd>
              </div>
              <.stat
                :if={is_integer(@track.duration_ms) and @track.duration_ms > 0}
                label="Duração"
                value={format_ms(@track.duration_ms)}
              />
            </dl>

            <div
              :if={@editing_field in header_fields()}
              id="track-header-edit"
              class="col-span-2 md:col-span-1 md:col-start-2"
            >
              <.header_edit track={@track} field={@editing_field} />
            </div>

            <div
              :if={not needs_recovery?(@track)}
              class="track-transport col-span-2 flex flex-wrap items-center gap-3 md:col-span-1 md:col-start-3 md:row-span-2 md:row-start-1 md:flex-col md:items-end md:justify-self-end"
            >
              <button
                id="play-track"
                type="button"
                phx-click={
                  toggle_track(%{src: ~p"/audio/#{@track.id}", id: @track.id, preview: false})
                }
                class="booth-feedback booth-press inline-flex items-center justify-center gap-2 rounded-full bg-primary-deep px-4 py-2 text-[13px] font-semibold text-white hover:bg-primary-deep/90"
                title="Tocar no player global"
              >
                <.vinyl :if={@track.id == @playing_track_id} size={17} />
                <.icon :if={@track.id != @playing_track_id} name="hero-play-mini" class="size-4" />
                {if @track.id == @playing_track_id, do: "Tocar / pausar", else: "Tocar faixa"}
              </button>
              <.link
                id="track-use-in-set"
                navigate={@planner.path}
                class="inline-flex min-h-11 items-center gap-1.5 rounded-md px-2 text-body-sm font-semibold text-primary-soft hover:bg-white/5 hover:underline"
              >
                <.icon name="hero-queue-list-mini" class="size-4 shrink-0" />
                {@planner.label}
              </.link>
            </div>
          </div>

          <.health_strip
            items={health_items(assigns)}
            queued={@queued}
          />

          <.link
            :if={is_binary((@track.raw_tags || %{})["recorte_mix_id"])}
            navigate={~p"/sets-online/#{@track.raw_tags["recorte_mix_id"]}"}
            class="mt-3 inline-block text-body-sm text-primary hover:underline"
          >
            Set de origem: {@track.raw_tags["recorte_mix_title"] || "abrir gravação"}
          </.link>
        </header>

        <div
          id="track-sections"
          class="mt-3 desk:grid desk:min-h-0 desk:flex-1 desk:grid-cols-[10.5rem_minmax(0,1fr)] desk:gap-3"
        >
          <nav
            id="track-sections-nav"
            aria-label="Seções da ficha"
            class="flex flex-wrap items-baseline gap-x-4 gap-y-1.5 rounded-xl border border-white/6 bg-surface p-3 text-body-sm desk:min-h-0 desk:flex-col desk:flex-nowrap desk:items-stretch desk:gap-1 desk:overflow-y-auto desk:overscroll-contain"
          >
            <.track_section_link target="track-prepare">Preparar</.track_section_link>
            <.track_section_link target="track-file">Arquivo</.track_section_link>
            <.track_section_link target="track-analysis">Análise e origem</.track_section_link>
            <.track_section_link target="track-versions">Versões</.track_section_link>
            <.track_section_link target="track-next">Combina com</.track_section_link>
          </nav>
          <%!-- relative: sr-only text is absolute and must scroll with this pane, or it stretches the page. --%>
          <div
            id="track-panel-scroll"
            class="relative mt-4 min-w-0 space-y-4 desk:mt-0 desk:min-h-0 desk:space-y-0 desk:overflow-y-auto desk:overscroll-contain desk:p-1"
          >
            <div
              id="track-prepare"
              data-track-panel="true"
              data-current="true"
              role="region"
              aria-label="Preparar"
              tabindex="-1"
              class="min-w-0 scroll-mt-4 space-y-4 desk:hidden desk:grid-cols-[minmax(0,1fr)_340px] desk:items-start desk:gap-3 desk:space-y-0 desk:data-[current=true]:grid"
            >
              <section
                id="track-markers"
                aria-label="Marcadores"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <div class="flex flex-wrap items-center justify-between gap-3">
                  <.section_label major>Marcadores</.section_label>
                  <div class="flex flex-wrap items-center gap-2">
                    <span
                      :if={@pending_markers != []}
                      id="track-review-count"
                      class="font-mono text-body-sm text-amber"
                    >
                      {length(@pending_markers)} de {length(@track.cue_points || [])} por conferir
                    </span>
                    <button
                      :if={@pending_markers != [] and not needs_recovery?(@track)}
                      id="track-review-start"
                      type="button"
                      phx-click="start_review"
                      class="booth-feedback rounded-md bg-primary-deep px-3 py-1.5 text-body font-semibold text-white"
                      title="Toca 4 s antes de cada marcador detectado para você confirmar ou descartar"
                    >
                      Conferir em sequência
                    </button>
                    <button
                      type="button"
                      phx-click="detect_markers"
                      aria-describedby="track-detect-help"
                      class="rounded-md border border-white/10 bg-input px-2.5 py-1 text-[11px] text-ink-secondary hover:text-ink"
                    >
                      Detectar
                    </button>
                  </div>
                </div>
                <p id="track-detect-help" class="mt-1 text-body-sm text-ink-muted">
                  Detectar refaz entrada e saída automáticas. Marcadores conferidos ficam.
                </p>

                <RecordOpening.bench
                  :if={MusicalOpening.youtube?(@track) and not needs_recovery?(@track)}
                  track={@track}
                />
                <.ruler
                  :if={is_integer(@track.duration_ms) and @track.duration_ms > 0}
                  track={@track}
                  lines={@lines}
                />

                <fieldset
                  id="track-add-marker"
                  data-track-id={@track.id}
                  disabled
                  aria-describedby="track-add-marker-help"
                  title="Toque esta faixa antes de adicionar um marcador"
                  class="mt-3 flex min-w-0 flex-wrap items-center gap-2 disabled:opacity-40"
                >
                  <legend class="sr-only">Marcar a posição atual do player</legend>
                  <span class="text-caption font-semibold uppercase tracking-wider text-ink-faint">
                    Marcar em
                    <span
                      id="track-mark-position"
                      phx-update="ignore"
                      class="font-mono text-ink-secondary"
                    >—</span>
                  </span>
                  <button
                    :for={{type, label, key} <- mark_buttons()}
                    type="button"
                    data-mark-type={type}
                    aria-keyshortcuts={key}
                    phx-click={
                      JS.dispatch("beatgrid:add-marker",
                        to: "#player-audio",
                        detail: %{track_id: @track.id, type: type}
                      )
                    }
                    class="inline-flex min-h-7 items-center gap-1.5 rounded-md border border-white/10 bg-input px-2.5 text-body font-semibold hover:bg-white/5 disabled:cursor-not-allowed"
                    style={"color:#{Marker.color(%{"type" => type})}"}
                  >
                    {label}
                    <kbd class="rounded-sm border border-white/10 px-1 font-mono text-caption font-normal text-ink-muted">{key}</kbd>
                  </button>
                </fieldset>
                <p id="track-add-marker-help" class="mt-2 text-body-sm text-ink-muted">
                  Toque esta faixa no player desta aba e avance até a posição do marcador.
                </p>

                <.exit_verdict verdict={@verdict} track={@track} />

                <p
                  :if={@reviewing}
                  id="track-review-status"
                  role="status"
                  class="mt-3 rounded-md border border-primary/40 bg-primary/10 px-3 py-2 text-body-sm text-ink"
                >
                  Conferindo em sequência. <kbd class="font-mono">Enter</kbd>
                  confirma, <kbd class="font-mono">Backspace</kbd>
                  descarta, <kbd class="font-mono">←</kbd> <kbd class="font-mono">→</kbd>
                  ajustam 0,1 s, <kbd class="font-mono">Esc</kbd> encerra.
                </p>
                <p
                  :if={@review_done?}
                  id="track-review-done"
                  role="status"
                  class="mt-3 flex flex-wrap items-center gap-3 text-body-sm text-ink-secondary"
                >
                  Nenhum marcador detectado ficou por conferir.
                  <.link
                    :if={@neighbors && @neighbors.next}
                    navigate={@neighbors.next}
                    class="font-semibold text-primary hover:underline"
                  >
                    Faixa seguinte
                  </.link>
                </p>
                <p
                  :if={@marker_error}
                  id="track-marker-error"
                  role="alert"
                  class="mt-2 text-body-sm text-coral"
                >
                  {@marker_error}
                </p>

                <div
                  role="tablist"
                  aria-label="Marcadores e letra"
                  class="mt-3 flex gap-4 border-b border-white/8"
                >
                  <button
                    :for={
                      {tab, label, count} <- [
                        {:markers, "Marcadores", length(@track.cue_points || [])},
                        {:lyrics, "Letra", length(@lines)}
                      ]
                    }
                    id={"track-tab-#{tab}"}
                    type="button"
                    role="tab"
                    aria-selected={to_string(@markers_tab == tab)}
                    aria-controls={"track-tabpanel-#{tab}"}
                    phx-click="set_markers_tab"
                    phx-value-tab={tab}
                    class="-mb-px min-h-7 border-b-2 border-transparent px-0.5 text-body font-semibold text-ink-muted hover:text-ink aria-selected:border-primary aria-selected:text-ink"
                  >
                    {label}
                    <span class="font-mono text-caption font-normal text-ink-muted">{count}</span>
                  </button>
                </div>
                <div
                  id="track-tabpanel-markers"
                  role="tabpanel"
                  aria-labelledby="track-tab-markers"
                  hidden={@markers_tab != :markers}
                  class="mt-3"
                >
                  <.marker_list
                    markers={@track.cue_points || []}
                    track_id={@track.id}
                    play_src={~p"/audio/#{@track.id}"}
                    seekable={false}
                    id_prefix="track"
                    review
                    reviewing={@reviewing}
                    sacred={@track.sacred_ending}
                    empty_hint="Nenhum marcador ainda. Toque a faixa e marque entrada, cue, voz ou saída."
                  />
                  <div class="mt-3 flex items-start gap-3 border-t border-white/6 pt-3">
                    <button
                      id="track-sacred-toggle"
                      type="button"
                      role="switch"
                      aria-checked={to_string(@track.sacred_ending)}
                      aria-labelledby="track-sacred-label"
                      aria-describedby="track-sacred-help"
                      phx-click="toggle_sacred_ending"
                      class="booth-fxswitch mt-0.5"
                    ></button>
                    <div class="min-w-0">
                      <p id="track-sacred-label" class="text-body font-semibold text-ink">
                        Final sagrado
                      </p>
                      <p id="track-sacred-help" class="text-body-sm text-ink-muted">
                        A próxima faixa espera o último som. O Auto não abre passagem antes.
                      </p>
                    </div>
                  </div>
                </div>
                <div
                  id="track-tabpanel-lyrics"
                  role="tabpanel"
                  aria-labelledby="track-tab-lyrics"
                  hidden={@markers_tab != :lyrics}
                >
                  <.live_component
                    module={BeatgridWeb.VocalReviewComponent}
                    id={"vocal-review-#{@track.id}"}
                    track={@track}
                  />
                </div>
              </section>

              <div class="min-w-0 space-y-4 desk:space-y-3">
                <section
                  id="track-curation"
                  aria-label="Nota e tags"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
                >
                  <.section_label major>Minha nota e tags</.section_label>
                  <div class="mt-3"><.rating_control value={@track.rating} /></div>
                  <p :if={@rating_error} role="alert" class="mt-1 text-body-sm text-coral">
                    {@rating_error}
                  </p>

                  <div class="mt-4 border-t border-white/6 pt-3">
                    <.section_label>Minhas tags</.section_label>
                    <div class="mt-2 flex flex-wrap gap-1.5">
                      <span
                        :for={tag <- @track.tags || []}
                        class="inline-flex min-w-0 max-w-full items-center gap-1 rounded-sm border border-primary/40 bg-primary/15 px-2 py-1 text-[11px] text-ink"
                      >
                        <span class="min-w-0 break-words [overflow-wrap:anywhere]">{tag}</span>
                        <button
                          phx-click="remove_tag"
                          phx-value-tag={tag}
                          aria-label={"Remover tag #{tag}"}
                          class="shrink-0 text-ink-muted hover:text-coral"
                        >
                          <span class="hero-x-mark-mini size-3" aria-hidden="true" />
                        </button>
                      </span>
                      <span :if={(@track.tags || []) == []} class="text-body-sm text-ink-faint">Sem tags ainda.</span>
                    </div>
                    <form id="track-add-tag" phx-submit="add_tag" class="mt-2.5 flex gap-2">
                      <input
                        type="text"
                        name="tag"
                        value={@tag_draft}
                        list="tag-suggestions"
                        aria-label="Nova tag"
                        placeholder="+ nova tag"
                        class="min-w-0 flex-1 rounded-md border border-white/8 bg-input px-2.5 py-1.5 text-body-sm focus:border-primary/50"
                      />
                      <datalist id="tag-suggestions">
                        <option :for={t <- @all_tags} value={t} />
                      </datalist>
                      <button class="rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white">Adicionar</button>
                    </form>
                  </div>

                  <form
                    id="track-note"
                    phx-change="save_note"
                    class="mt-4 border-t border-white/6 pt-3"
                  >
                    <.section_label>Anotação pessoal</.section_label>
                    <textarea
                      name="note"
                      rows="3"
                      phx-debounce="600"
                      aria-label="Anotação pessoal"
                      placeholder="Observações suas sobre a faixa…"
                      class="mt-2 w-full resize-none rounded-md border border-white/8 bg-input px-3 py-2 text-body-sm focus:border-primary/50"
                    >{@track.personal_note}</textarea>
                  </form>
                </section>
                <section
                  id="track-loudness"
                  aria-label="Volume"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
                >
                  <div class="flex items-center justify-between gap-3">
                    <.section_label major>Volume (loudness)</.section_label>
                    <span class="text-caption text-ink-faint">
                      Alvo {format_lufs(Loudness.target_lufs())}
                    </span>
                  </div>

                  <dl
                    :if={@track.loudness_lufs}
                    class="mt-3 grid grid-cols-[7rem_minmax(0,1fr)] items-baseline gap-x-3 gap-y-2 text-body-sm"
                  >
                    <dt class="text-ink-faint">Arquivo atual</dt>
                    <dd class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1">
                      <span class="text-amber font-mono">{format_lufs(@track.loudness_lufs)}</span>
                      <span :if={@track.true_peak_dbtp} class="text-ink-secondary font-mono">
                        {Float.round(@track.true_peak_dbtp, 1)} dBTP
                      </span>
                    </dd>
                    <dt class="text-ink-faint">Ganho recomendado</dt>
                    <dd class="font-mono text-primary">
                      {format_gain(Loudness.gain_db(@track.loudness_lufs, @track.true_peak_dbtp))}
                    </dd>

                    <dt :if={@track.original_loudness_lufs} class="text-ink-faint">
                      Backup original
                    </dt>
                    <dd
                      :if={@track.original_loudness_lufs}
                      class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1"
                    >
                      <span class="font-mono text-ink-secondary">
                        {format_lufs(@track.original_loudness_lufs)}
                      </span>
                      <span :if={@track.original_true_peak_dbtp} class="font-mono text-ink-muted">
                        {Float.round(@track.original_true_peak_dbtp, 1)} dBTP
                      </span>
                    </dd>

                    <dt :if={@track.gain_applied_at} class="text-ink-faint">Ganho aplicado</dt>
                    <dd
                      :if={@track.gain_applied_at}
                      class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1"
                    >
                      <span class="font-mono text-primary">{format_gain(@track.gain_applied_db)}</span>
                      <span class="text-ink-muted">{if @gain_backup,
                        do: "Backup original disponível",
                        else: "Sem backup original disponível"}</span>
                    </dd>
                  </dl>

                  <p :if={!@track.loudness_lufs} class="text-ink-faint mt-3 text-caption">
                    Loudness ainda não medido.
                    <.link
                      navigate={~p"/manutencao" <> "#maintenance-loudness"}
                      class="text-primary hover:underline"
                    >
                      Medir loudness em Manutenção
                    </.link>
                  </p>

                  <div :if={@gain_backup} class="mt-3 flex flex-wrap gap-2">
                    <button
                      type="button"
                      phx-click={
                        JS.dispatch("beatgrid:play",
                          to: "#player-audio",
                          detail: %{
                            src: ~p"/audio/#{@track.id}/original",
                            id: @track.id,
                            preview: true
                          }
                        )
                      }
                      class="inline-flex items-center justify-center gap-2 rounded-md border border-primary/35 bg-primary/10 px-3 py-2 text-[12px] font-semibold text-primary hover:bg-primary/20"
                    >
                      <span class="hero-play-mini size-4 shrink-0" aria-hidden="true" />
                      Tocar original
                    </button>
                    <button
                      type="button"
                      phx-click="restore_gain_backup"
                      data-confirm="Restaurar o backup original (pré-ganho) por cima do arquivo atual?"
                      class="inline-flex items-center justify-center rounded-md border border-amber/35 bg-amber/10 px-3 py-2 text-[12px] font-semibold text-amber hover:bg-amber/20"
                    >
                      Restaurar backup original
                    </button>
                  </div>
                </section>
              </div>
            </div>

            <div
              id="track-file"
              data-track-panel="true"
              role="region"
              aria-label="Arquivo"
              tabindex="-1"
              class="min-w-0 scroll-mt-4 space-y-4 desk:hidden desk:space-y-3 desk:data-[current=true]:block"
            >
              <section
                id="track-edit"
                aria-label="Arquivo e tags"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <.section_label major>Arquivo e tags</.section_label>
                <p class="mt-1 text-body-sm text-ink-muted">
                  Use o lápis para corrigir um campo. Título, artista, BPM e tom ficam no cabeçalho.
                </p>
                <div class="mt-2 desk:grid desk:grid-cols-[minmax(0,1.1fr)_minmax(0,0.9fr)] desk:items-start desk:gap-4">
                  <div class="min-w-0 divide-y divide-white/4">
                    <.editable_row
                      field={:album}
                      label="Álbum"
                      value={@track.tag_album}
                      display={@track.tag_album}
                      editing={@editing_field}
                      edited?={edited?(@track, "album")}
                    />
                    <.editable_row
                      field={:year}
                      label="Ano"
                      type="number"
                      value={@track.tag_year}
                      display={@track.tag_year}
                      editing={@editing_field}
                      edited?={edited?(@track, "year")}
                    />
                    <.editable_row
                      field={:genre}
                      label="Tag de gênero"
                      value={@track.tag_genre}
                      display={@track.tag_genre}
                      editing={@editing_field}
                      edited?={edited?(@track, "genre")}
                    />
                  </div>
                  <div class="mt-4 min-w-0 border-t border-white/6 pt-3 desk:mt-0 desk:border-t-0 desk:border-l desk:pt-0 desk:pl-4">
                    <.section_label>Arquivo no disco</.section_label>
                    <.editable_row
                      field={:filename}
                      label="Nome"
                      value={@track.filename}
                      display={@track.filename}
                      editing={@editing_field}
                    />
                    <div class="mt-2">
                      <form
                        id="track-folder"
                        phx-change="change_folder"
                        class="flex min-w-0 flex-wrap items-center gap-2"
                      >
                        <label for="track-folder-select" class="text-body-sm text-ink-secondary">
                          Mover para outra pasta
                        </label>
                        <select
                          id="track-folder-select"
                          name="folder"
                          class="h-8 min-w-0 max-w-full rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm text-ink focus:border-primary/50 sm:max-w-48"
                          title="Mover a faixa para outra pasta (move o arquivo no disco)"
                        >
                          <option :if={is_nil(@track.genre_folder)} value="" selected>
                            — sem pasta —
                          </option>
                          <option
                            :for={f <- @folders}
                            value={f.key}
                            selected={f.key == @track.genre_folder}
                          >
                            {f.display_name}
                          </option>
                        </select>
                      </form>
                    </div>
                  </div>
                </div>
                <div
                  :if={@rename_undo}
                  class="mt-2 flex items-center justify-between gap-3 rounded-lg border border-green/30 bg-green/10 px-3 py-2 text-body-sm"
                >
                  <span class="truncate">Arquivo renomeado no disco.</span>
                  <div class="flex shrink-0 items-center gap-3">
                    <button
                      phx-click="undo_rename"
                      class="font-semibold text-primary hover:underline"
                    >
                      Desfazer
                    </button>
                    <button
                      phx-click="dismiss_rename"
                      class="text-ink-muted hover:text-ink"
                      title="Dispensar"
                      aria-label="Dispensar aviso de renomeação"
                    >
                      <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
                    </button>
                  </div>
                </div>
              </section>

              <section
                id="track-remove"
                aria-label="Tirar da biblioteca"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <.section_label major>Tirar da biblioteca</.section_label>
                <div class="mt-3 flex flex-wrap items-center justify-between gap-3">
                  <p class="min-w-0 flex-1 basis-64 text-body-sm text-ink-muted">
                    A quarentena tira a faixa da biblioteca e guarda o arquivo em _Quarantine. Ela volta pelo Resgate.
                  </p>
                  <button
                    :if={@track.status == :present}
                    id="track-quarantine"
                    type="button"
                    phx-click="quarantine_track"
                    phx-disable-with="Movendo…"
                    class="rounded-md border border-white/10 bg-input px-3 py-1.5 text-body font-semibold text-ink-secondary hover:text-ink"
                  >
                    Mover para a quarentena
                  </button>
                </div>
                <div
                  :if={@track.status != :missing}
                  class="mt-4 flex flex-wrap items-center justify-between gap-3 border-t border-white/6 pt-3"
                >
                  <p class="min-w-0 flex-1 basis-64 text-body-sm text-ink-muted">
                    Outro programa gravou neste arquivo? Leia de novo para poder apagar ou usar no Resgate. Título e artista daqui não mudam.
                  </p>
                  <button
                    id="reread-file"
                    type="button"
                    phx-click="reread_file"
                    phx-disable-with="Lendo…"
                    class="rounded-md border border-white/10 bg-input px-3 py-1.5 text-body font-semibold text-ink-secondary hover:text-ink"
                  >
                    Ler este arquivo de novo
                  </button>
                </div>
                <div class="mt-4 flex flex-wrap items-center justify-between gap-3 border-t border-white/6 pt-3">
                  <p class="min-w-0 flex-1 basis-64 text-body-sm text-ink-muted">
                    Apagar remove o arquivo do disco. Não tem volta.
                  </p>
                  <button
                    type="button"
                    id={"prepare-delete-#{@track.id}"}
                    phx-click="prepare_delete"
                    phx-value-version={Library.deletion_version(@track)}
                    phx-disable-with="Conferindo…"
                    aria-haspopup="dialog"
                    class="rounded-md border border-coral/40 px-2.5 py-1 text-[11px] font-semibold text-coral hover:bg-coral/10"
                  >
                    Apagar definitivamente
                  </button>
                </div>
              </section>
            </div>

            <div
              id="track-analysis"
              data-track-panel="true"
              role="region"
              aria-label="Análise e origem"
              tabindex="-1"
              class="min-w-0 scroll-mt-4 space-y-4 desk:hidden desk:space-y-3 desk:data-[current=true]:block"
            >
              <section
                aria-label="Análise"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <div class="flex flex-wrap items-center justify-between gap-2">
                  <.section_label major>Análise de BPM e tom</.section_label>
                  <button
                    phx-click="reanalyze"
                    disabled={not is_nil(@analysis_job)}
                    class="rounded-md border border-white/10 bg-input px-2.5 py-1 text-[11px] text-ink-secondary hover:text-ink disabled:opacity-50"
                  >
                    {if @analysis_job, do: "Analisando…", else: "Reanalisar áudio local"}
                  </button>
                </div>
                <div class="mt-3 grid grid-cols-2 gap-4">
                  <div>
                    <p class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
                      Soundcharts
                    </p>
                    <div class="mt-1 flex items-center gap-2 text-body-sm">
                      <span class="font-mono text-primary">{sc_bpm(@track) || "—"}</span>
                      <span class="text-ink-faint">BPM</span>
                      <.camelot_seal value={sc_camelot(@track)} />
                    </div>
                  </div>
                  <div>
                    <p class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
                      Detectado (local)
                    </p>
                    <div class="mt-1 flex items-center gap-2 text-body-sm">
                      <span class="font-mono text-amber">
                        {(@track.bpm_detected && round(@track.bpm_detected)) ||
                          if(@analysis_job, do: "…", else: "—")}
                      </span>
                      <span class="text-ink-faint">BPM</span>
                      <.camelot_seal value={@track.camelot_detected} />
                    </div>
                  </div>
                </div>
                <p :if={bpm_discrepancy?(@track)} class="mt-2 text-caption text-amber">
                  Os BPMs divergem bastante (possível erro de dobro/metade) — confira ouvindo na onda.
                </p>
              </section>
              <section
                id="track-origin"
                aria-label="Origem"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <div class="flex flex-wrap items-center justify-between gap-2">
                  <.section_label major>Metadados de origem</.section_label>
                  <div class="flex flex-wrap items-center gap-2">
                    <button
                      phx-click="enrich_track"
                      data-confirm="Atualizar metadados consulta o Soundcharts (gasta cota). Continuar?"
                      disabled={@enriching? or not Beatgrid.Integrations.configured?(:soundcharts)}
                      class="rounded-md border border-primary/40 bg-primary/10 px-2.5 py-1 text-[11px] font-semibold text-primary hover:bg-primary/20 disabled:cursor-not-allowed disabled:opacity-50"
                    >
                      {if @enriching?, do: "Atualizando…", else: "Atualizar metadados"}
                    </button>
                    <.integration_gate key={:soundcharts} />
                  </div>
                </div>
                <dl class="mt-3 space-y-1.5">
                  <div
                    :for={{k, v} <- meta_rows(@track)}
                    class="flex justify-between gap-4 text-body-sm"
                  >
                    <dt class="text-ink-faint">{k}</dt>
                    <dd class={[
                      "min-w-0 break-words text-right text-ink-secondary [overflow-wrap:anywhere]",
                      k in ["Duração", "Bitrate", "ISRC", "Ano", "Compasso"] &&
                        "font-mono tabular-nums"
                    ]}>
                      {v}
                    </dd>
                  </div>
                  <div
                    :if={is_binary((@track.raw_tags || %{})["youtube_url"])}
                    class="flex justify-between gap-4 text-body-sm"
                  >
                    <dt class="text-ink-faint">YouTube</dt>
                    <dd class="truncate text-right">
                      <a
                        href={@track.raw_tags["youtube_url"]}
                        target="_blank"
                        rel="noopener"
                        class="text-primary hover:underline"
                      >
                        Abrir vídeo
                      </a>
                    </dd>
                  </div>
                  <div
                    :if={is_binary((@track.raw_tags || %{})["youtube_playlist_url"])}
                    class="flex justify-between gap-4 text-body-sm"
                  >
                    <dt class="text-ink-faint">Playlist</dt>
                    <dd class="truncate text-right">
                      <a
                        href={@track.raw_tags["youtube_playlist_url"]}
                        target="_blank"
                        rel="noopener"
                        class="text-primary hover:underline"
                      >
                        Abrir playlist
                      </a>
                    </dd>
                  </div>
                </dl>
                <.audio_profile :if={@track.soundcharts_song} song={@track.soundcharts_song} />
              </section>
            </div>

            <section
              id="track-versions"
              data-track-panel="true"
              aria-label="Outras versões"
              tabindex="-1"
              class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
            >
              <div class="flex items-center justify-between gap-3">
                <.section_label major>
                  Outras versões desta música
                  <span
                    :if={@versions != []}
                    class="font-mono text-body font-normal text-ink-muted"
                  >
                    ({length(@versions)})
                  </span>
                </.section_label>
              </div>
              <.version_comparison
                :if={@versions != []}
                track={@track}
                versions={@versions}
                origin_params={@origin.params}
              />
              <p :if={@versions == []} class="mt-3 text-body-sm text-ink-faint">
                Nenhuma outra versão encontrada.
              </p>
            </section>

            <div
              id="track-next"
              data-track-panel="true"
              role="region"
              aria-label="Combina com"
              tabindex="-1"
              class="min-w-0 scroll-mt-4 space-y-4 desk:hidden desk:space-y-3 desk:data-[current=true]:block"
            >
              <section
                aria-label="Próxima faixa compatível"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <.section_label major>Próxima faixa compatível (harmônica)</.section_label>
                <div :if={@next != []} class="mt-3 space-y-1">
                  <.link
                    :for={s <- @next}
                    navigate={~p"/track/#{s.track.id}?#{@origin.params}"}
                    class="flex items-center gap-3 rounded-lg px-2 py-2 hover:bg-surface-2"
                  >
                    <.cover src={cover_src(s.track)} artist={s.track.tag_artist} size={34} />
                    <div class="min-w-0 flex-1">
                      <p
                        class="line-clamp-2 break-words text-body font-medium [overflow-wrap:anywhere]"
                        title={title(s.track)}
                      >
                        {title(s.track)}
                      </p>
                      <p class="truncate text-caption text-ink-muted">
                        {s.track.tag_artist || "—"}
                      </p>
                    </div>
                    <.camelot_seal value={s.camelot} />
                    <span class="w-12 text-right font-mono text-body text-primary">{round(s.bpm)}</span>
                  </.link>
                </div>
                <p :if={@next == []} class="mt-3 text-body-sm text-ink-faint">
                  Sem sugestões harmônicas (faixa sem tom/BPM, ou nada compatível).
                </p>
              </section>
              <section
                id="track-matches"
                aria-label="Sugestões parecidas (IA)"
                class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4"
              >
                <div class="flex flex-wrap items-start justify-between gap-x-3 gap-y-2">
                  <div class="min-w-0 flex-1 basis-48">
                    <.section_label major>Sugestões parecidas (IA)</.section_label>
                    <p class="mt-1 text-caption text-ink-faint">
                      Faixas de outra origem que combinam com esta — mesmo clima, época e energia.
                    </p>
                  </div>
                  <button
                    type="button"
                    phx-click="fetch_matches"
                    disabled={@recommending?}
                    class="booth-feedback inline-flex shrink-0 items-center gap-2 rounded-md bg-primary-deep px-3 py-1.5 text-[12px] font-semibold text-white disabled:opacity-50"
                  >
                    <span
                      :if={@recommending?}
                      class="size-2 motion-safe:animate-pulse rounded-full bg-white/90"
                      aria-hidden="true"
                    ></span>
                    {if @recommending?, do: "Gerando…", else: "Buscar parecidas"}
                  </button>
                </div>

                <div :if={@pending_recs != []} id="track-matches-pending" class="mt-3 space-y-1.5">
                  <.rec_row :for={rec <- @pending_recs} rec={rec} />
                </div>

                <details
                  :if={@imported_recs != []}
                  id="track-matches-imported"
                  class="mt-4 border-t border-white/8 pt-3"
                >
                  <summary class="cursor-pointer rounded-md py-2 text-body-lg font-semibold text-ink-secondary hover:text-ink">
                    Já importadas
                    <span class="font-mono text-body font-normal text-ink-muted">({length(
                      @imported_recs
                    )})</span>
                  </summary>
                  <div class="booth-panel mt-2 space-y-1.5">
                    <.rec_row :for={rec <- @imported_recs} rec={rec} />
                  </div>
                </details>

                <div
                  :if={@recs == [] and @recommending?}
                  role="status"
                  class="mt-3 text-body-sm text-ink-secondary"
                >
                  Gerando sugestões com a IA… isso pode levar alguns segundos.
                </div>

                <p
                  :if={@recs == [] and not @recommending?}
                  class="mt-3 text-body-sm text-ink-faint"
                >
                  Nenhuma sugestão salva para esta faixa.
                </p>
              </section>
            </div>
          </div>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TrackPanelNavigation">
        export default {
          mounted() {
            this.endMotion = event => {
              if (event.animationName === "booth-context-in") event.target.classList.remove("booth-context");
            };
            this.el.addEventListener("animationend", this.endMotion);
            this.syncPanels = (moveFocus = false) => {
              const panels = [...this.el.querySelectorAll("[data-track-panel]")];
              if (!panels.length) return;
              const hash = window.location.hash.slice(1);
              // A panel answers to its own id and to the blocks inside it, so links
              // to #track-markers, #track-loudness or #track-edit keep working.
              const exact = hash && panels.find(panel => panel.id === hash || panel.querySelector("#" + CSS.escape(hash)));
              const current = exact || (hash && panels.find(panel => panel.id === this.currentPanel)) || panels[0];
              const changed = this.currentPanel && this.currentPanel !== current.id;
              this.currentPanel = current.id;
              for (const panel of panels) {
                if (changed) panel.classList.remove("booth-context");
                panel.dataset.current = String(panel === current);
              }
              for (const link of this.el.querySelectorAll("#track-sections-nav a")) {
                if (link.hash === "#" + current.id) link.setAttribute("aria-current", "location");
                else link.removeAttribute("aria-current");
              }
              // Reopen the same explicit section when comparing adjacent tracks.
              const sectionHash = exact ? "#" + hash : "";
              for (const link of this.el.querySelectorAll("#track-library-neighbors a")) {
                if (link.hash !== sectionHash) link.setAttribute("href", link.pathname + link.search + sectionHash);
              }
              // The set picker is a different page, so carry the section in its query.
              const planner = this.el.querySelector("#track-use-in-set");
              if (planner) {
                const url = new URL(planner.href);
                if (url.searchParams.get("section") !== (exact ? hash : null)) {
                  if (exact) url.searchParams.set("section", hash);
                  else url.searchParams.delete("section");
                  planner.setAttribute("href", url.pathname + url.search);
                }
              }
              const scroll = this.el.querySelector("#track-panel-scroll");
              // Mobile anchors use native document flow; the desktop pane alone
              // scrolls and receives focus after the requested section is visible.
              if (moveFocus && (!hash || exact) && getComputedStyle(scroll).overflowY === "auto") {
                scroll.scrollTop = 0;
                current.focus({preventScroll: true});
                if (exact && hash !== current.id) document.getElementById(hash)?.scrollIntoView({block: "nearest"});
                // A fragment switch changes task context; patches to the same
                // section and direct entry update quietly. Focus never waits.
                if (changed && !matchMedia("(prefers-reduced-motion: reduce)").matches) {
                  current.classList.add("booth-context");
                }
              }
            };
            this.onHashChange = () => this.syncPanels(true);
            window.addEventListener("hashchange", this.onHashChange);
            this.syncPanels(Boolean(window.location.hash));

            // The bench: the ruler follows this tab's player, and the keyboard marks.
            const audio = () => document.getElementById("player-audio");
            const marks = () => this.el.querySelector("#track-add-marker");
            const play = at_ms => audio()?.dispatchEvent(new CustomEvent("beatgrid:play", {
              detail: {src: this.el.dataset.audioSrc, id: this.el.dataset.trackId, at_ms}
            }));
            // Only a press or a click on this page ever starts playback.
            this.handleEvent("track:audition", ({at_ms}) => play(at_ms));
            this.onTime = () => {
              const a = audio(), ruler = this.el.querySelector("#track-ruler");
              // The marking controls are enabled only while this tab plays this track.
              const live = Boolean(a && marks() && !marks().disabled);
              const cursor = this.el.querySelector("#track-ruler-cursor");
              if (cursor && ruler) {
                cursor.hidden = !live;
                if (live) cursor.style.left = Math.min(100, a.currentTime * 100000 / ruler.dataset.durationMs) + "%";
              }
              const position = this.el.querySelector("#track-mark-position");
              if (position) {
                const s = live ? a.currentTime : null;
                position.textContent = s === null ? "—"
                  : Math.floor(s / 60) + ":" + String(Math.floor(s % 60)).padStart(2, "0") + "," + Math.floor(s * 10 % 10);
              }
            };
            this.player = audio();
            this.player?.addEventListener("timeupdate", this.onTime);
            const remember = type => {
              const a = audio();
              if (a) this.focusMarker = {type, ms: Math.round(a.currentTime * 1000), at: Date.now()};
            };
            this.onClick = event => {
              const mark = event.target.closest("[data-mark-type]");
              if (mark) return remember(mark.dataset.markType);
              const ruler = event.target.closest("#track-ruler");
              if (!ruler) return;
              const box = ruler.getBoundingClientRect();
              play(Math.round((event.clientX - box.left) / box.width * ruler.dataset.durationMs));
            };
            this.el.addEventListener("click", this.onClick);
            this.onKey = event => {
              if (event.metaKey || event.ctrlKey || event.altKey || event.defaultPrevented) return;
              const field = event.target.closest?.("input, textarea, select, [contenteditable]");
              if (this.el.dataset.reviewing) {
                if (!field && ["Enter", "Backspace", "ArrowLeft", "ArrowRight", "Escape"].includes(event.key)) {
                  event.preventDefault();
                  this.pushEvent("review_key", {key: event.key});
                }
                return;
              }
              if (field) return;
              if (event.key === "[" || event.key === "]") {
                this.el.querySelector(event.key === "[" ? "#track-library-previous" : "#track-library-next")?.click();
                return;
              }
              const type = {i: "intro", c: "cue", v: "vocal", o: "outro"}[event.key.toLowerCase()];
              const control = marks();
              if (!type || !control || control.disabled) return;
              event.preventDefault();
              remember(type);
              audio()?.dispatchEvent(new CustomEvent("beatgrid:add-marker", {
                detail: {track_id: control.dataset.trackId, type}
              }));
            };
            window.addEventListener("keydown", this.onKey);
          },
          updated() {
            this.syncPanels();
            // Keyboard-Leaves-a-Mark: the row just created takes the focus.
            const made = this.focusMarker;
            if (!made) return;
            if (Date.now() - made.at > 3000) { this.focusMarker = null; return; }
            const row = [...this.el.querySelectorAll(`[data-marker-type="${made.type}"]`)]
              .find(el => Math.abs(Number(el.dataset.markerMs) - made.ms) <= 100);
            if (row) {
              this.focusMarker = null;
              row.querySelector("input[name=position]")?.focus();
            }
          },
          destroyed() {
            window.removeEventListener("hashchange", this.onHashChange);
            window.removeEventListener("keydown", this.onKey);
            this.player?.removeEventListener("timeupdate", this.onTime);
            this.el.removeEventListener("click", this.onClick);
            this.el.removeEventListener("animationend", this.endMotion);
          }
        }
      </script>
    </.app_shell>
    """
  end

  attr :track, :map, required: true
  attr :versions, :list, required: true
  attr :origin_params, :map, required: true

  defp version_comparison(assigns) do
    recordings = [assigns.track | assigns.versions]
    names = Enum.frequencies_by(recordings, &{title(&1), &1.tag_artist})
    assigns = assign(assigns, recordings: recordings, names: names)

    ~H"""
    <table class="mt-3 w-full table-fixed text-left text-body-sm">
      <caption class="sr-only">Comparação da faixa aberta com outras gravações</caption>
      <thead class="border-b border-white/10 text-caption text-ink-muted">
        <tr>
          <th scope="col" class="py-2 pr-2 font-medium">Gravação</th>
          <th scope="col" class="w-12 text-right font-medium sm:w-16">Duração</th>
          <th scope="col" class="w-10 text-right font-medium sm:w-16">BPM</th>
          <th scope="col" class="w-12 text-right font-medium sm:w-16">Tom</th>
          <th scope="col" class="hidden w-24 pl-2 text-right font-medium sm:table-cell">Volume</th>
        </tr>
      </thead>
      <tbody class="divide-y divide-white/6">
        <tr
          :for={v <- @recordings}
          id={"track-version-#{v.id}"}
          class={v.id == @track.id && "bg-white/4"}
        >
          <th scope="row" class="py-2 pr-2 text-left font-normal">
            <div class="flex min-w-0 items-center gap-2 sm:gap-3">
              <button
                :if={!needs_recovery?(v)}
                type="button"
                phx-click={
                  JS.dispatch("beatgrid:play",
                    to: "#player-audio",
                    detail: %{src: ~p"/audio/#{v.id}", id: v.id, preview: true}
                  )
                }
                class="booth-feedback flex size-8 shrink-0 items-center justify-center rounded-full border border-primary/30 bg-primary/10 text-primary hover:bg-primary/20"
                title="Ouvir esta versão"
                aria-label={"Ouvir esta versão: #{title(v)} · #{if @names[{title(v), v.tag_artist}] > 1, do: v.rel_path, else: v.tag_artist || v.filename}"}
              >
                <span class="hero-play-mini size-4" aria-hidden="true" />
              </button>
              <div class="min-w-0">
                <span
                  :if={v.id == @track.id}
                  class="block text-caption font-semibold text-primary-soft"
                >Ficha aberta</span>
                <span
                  :if={v.id == @track.id}
                  class="block break-words text-body font-semibold text-ink [overflow-wrap:anywhere]"
                >{title(v)}</span>
                <.link
                  :if={v.id != @track.id}
                  navigate={~p"/track/#{v.id}?#{@origin_params}"}
                  class="block break-words text-body font-semibold text-ink [overflow-wrap:anywhere] hover:text-primary hover:underline"
                >{title(v)}</.link>
                <span class="block break-words text-caption text-ink-muted">
                  {v.tag_artist || "Artista não informado"}<span :if={ver_label(v)}> · {ver_label(v)}</span>
                </span>
                <span
                  :if={@names[{title(v), v.tag_artist}] > 1}
                  class="block break-words font-mono text-caption text-ink-secondary [overflow-wrap:anywhere]"
                >{v.rel_path}</span>
              </div>
            </div>
          </th>
          <td class="text-right font-mono text-ink-secondary tabular-nums">
            {if is_integer(v.duration_ms) and v.duration_ms > 0,
              do: format_ms(v.duration_ms),
              else: "—"}
          </td>
          <td class="text-right font-mono text-ink-secondary tabular-nums">{bpm(v)}</td>
          <td class="text-right"><.camelot_seal value={camelot(v)} /></td>
          <td class="hidden pl-2 text-right font-mono text-ink-secondary tabular-nums sm:table-cell">
            {format_lufs(v.loudness_lufs)}
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  attr :target, :string, required: true
  slot :inner_block, required: true

  defp track_section_link(assigns) do
    ~H"""
    <a
      href={"#" <> @target}
      aria-current={if @target == "track-prepare", do: "location"}
      class="booth-feedback booth-press rounded-md text-ink-secondary hover:text-ink hover:underline desk:px-2 desk:py-2 desk:hover:bg-white/5 desk:hover:no-underline desk:aria-[current=location]:bg-primary/15 desk:aria-[current=location]:font-semibold desk:aria-[current=location]:text-primary"
    >
      {render_slot(@inner_block)}
    </a>
    """
  end

  attr :track, :map, required: true

  defp track_gold_toggle(assigns) do
    {gold?, _reason} = Beatgrid.Gold.effective(assigns.track)
    assigns = assign(assigns, gold?: gold?)

    ~H"""
    <button
      type="button"
      phx-click="toggle_gold"
      aria-pressed={if @gold?, do: "true", else: "false"}
      class={[
        "inline-flex shrink-0 items-center gap-1.5 rounded-md border px-2 py-1 text-body-sm font-semibold focus-visible:outline-primary",
        @gold? && "border-amber/40 text-amber",
        not @gold? && "border-white/10 bg-input text-ink-secondary hover:text-ink"
      ]}
    >
      <span aria-hidden="true">
        <.ouro_badge :if={@gold?} track={@track} />
        <span :if={not @gold?} class="hero-star size-3.5" />
      </span>
      Ouro
    </button>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :class, :string, default: ""

  defp stat(assigns) do
    ~H"""
    <div class="space-y-1">
      <dt class="text-caption font-semibold uppercase tracking-wider text-ink-faint">{@label}</dt>
      <dd class={["flex min-h-8 items-center font-mono text-body-lg font-semibold", @class]}>
        {@value}
      </dd>
    </div>
    """
  end

  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :display, :any, default: nil
  attr :editing, :atom, default: nil
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: ""
  attr :edited?, :boolean, default: false

  defp editable_row(assigns) do
    ~H"""
    <div class="grid grid-cols-[5rem_minmax(0,1fr)] items-center gap-x-2 gap-y-1.5 py-1.5 desk:py-1">
      <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
        {@label}
      </span>
      <.edit_form
        :if={@editing == @field}
        field={@field}
        label={@label}
        value={@value}
        type={@type}
        placeholder={@placeholder}
      />
      <span :if={@editing != @field} class="flex min-w-0 items-center gap-1.5">
        <span class={[
          "min-w-0 break-words text-body-sm [overflow-wrap:anywhere]",
          @field in [:year, :bpm, :key] && "font-mono tabular-nums",
          @display in [nil, ""] && "text-ink-faint"
        ]}>
          {(@display in [nil, ""] && "—") || @display}
        </span>
        <span :if={@edited?} class="shrink-0 text-[11px] text-primary" title="editado manualmente">
          •
        </span>
        <.edit_trigger field={@field} label={@label} class="ml-auto" />
      </span>
    </div>
    """
  end

  attr :track, :map, required: true
  attr :field, :atom, required: true

  # The header shows title, artist, BPM and key; their pencils open this one form.
  defp header_edit(assigns) do
    {label, value, type, placeholder} =
      case assigns.field do
        :title -> {"Título", assigns.track.tag_title, "text", assigns.track.filename}
        :artist -> {"Artista", assigns.track.tag_artist, "text", ""}
        :bpm -> {"BPM", assigns.track.bpm_manual, "number", "auto"}
        :key -> {"Tom", assigns.track.camelot_manual, "text", "ex. 8A"}
      end

    assigns = assign(assigns, label: label, value: value, type: type, placeholder: placeholder)

    ~H"""
    <div class="grid grid-cols-[5rem_minmax(0,1fr)] items-center gap-x-2 gap-y-1.5">
      <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
        {@label}
      </span>
      <.edit_form
        field={@field}
        label={@label}
        value={@value}
        type={@type}
        placeholder={@placeholder}
      />
    </div>
    """
  end

  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: ""

  defp edit_form(assigns) do
    ~H"""
    <form
      id={"track-edit-field-#{@field}"}
      phx-submit="save_field"
      phx-remove={
        JS.focus(
          to:
            "#track-workspace:has(#track-edit-field-#{@field}:focus-within) #track-edit-trigger-#{@field}"
        )
      }
      class="booth-disclosure col-span-2 flex min-w-0 items-center gap-1.5 sm:col-span-1"
    >
      <input type="hidden" name="field" value={@field} />
      <input
        type={@type}
        name="value"
        value={@value}
        step={@type == "number" && "any"}
        aria-label={@label}
        placeholder={@placeholder}
        phx-mounted={JS.focus()}
        phx-keydown="cancel_edit"
        phx-key="Escape"
        class={[
          "min-w-0 flex-1 rounded-md border border-primary/50 bg-input px-2 py-1 text-body-sm",
          @field in [:year, :bpm, :key] && "font-mono tabular-nums"
        ]}
      />
      <button
        type="submit"
        class="booth-feedback booth-press rounded-md px-2 py-1 text-body-sm font-semibold text-green hover:bg-green/10"
        aria-label={"Salvar #{@label}"}
      >Salvar</button>
      <button
        type="button"
        phx-click={JS.focus() |> JS.push("cancel_edit")}
        class="booth-feedback booth-press rounded-md px-2 py-1 text-body-sm text-ink-muted hover:text-ink"
        aria-label={"Cancelar #{@label}"}
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </form>
    """
  end

  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :class, :string, default: nil

  defp edit_trigger(assigns) do
    ~H"""
    <button
      type="button"
      id={"track-edit-trigger-#{@field}"}
      phx-click="edit_field"
      phx-value-field={@field}
      class={[
        "booth-feedback booth-press inline-flex size-8 shrink-0 items-center justify-center rounded-md text-ink-muted hover:bg-surface-2 hover:text-ink focus-visible:outline-primary",
        @class
      ]}
      aria-label={"Editar #{@label}"}
      title={"Editar #{@label}"}
    >
      <span class="hero-pencil-square size-4" aria-hidden="true" />
    </button>
    """
  end

  defp header_fields, do: @header_fields

  defp mark_buttons,
    do: [
      {"intro", "Entrada", "I"},
      {"cue", "Cue", "C"},
      {"vocal", "Voz", "V"},
      {"outro", "Saída", "O"}
    ]

  attr :track, :map, required: true
  attr :lines, :list, required: true

  # The whole recording at a glance: its real waveform, markers in their type color and
  # the stretches with transcribed voice as bars. Positions only; the words stay in the Letra tab.
  defp ruler(assigns) do
    track = assigns.track
    opening = if MusicalOpening.youtube?(track), do: MusicalOpening.info(track)
    assigns = assign(assigns, :opening, opening)

    ~H"""
    <div class="mt-3">
      <div
        id="track-ruler"
        aria-hidden="true"
        data-duration-ms={@track.duration_ms}
        title="Clique para ouvir a partir deste ponto"
        class="relative h-14 cursor-pointer overflow-hidden rounded-sm border border-white/8 bg-input"
      >
        <canvas
          id={"track-wave-#{@track.id}"}
          phx-hook=".TrackWave"
          phx-update="ignore"
          data-src={~p"/audio/#{@track.id}/waveform?v=#{DateTime.to_unix(@track.updated_at)}"}
          class="absolute inset-x-0 inset-y-1 h-12 w-full text-ink-faint/60"
        />
        <span
          :if={@opening && @opening.start_ms > 0}
          id="track-opening-region"
          data-start-ms={@opening.start_ms}
          class="dj-opening-region absolute inset-y-0 left-0"
          style={"width:#{percent(@opening.start_ms, @track)}%"}
        />
        <span
          :if={@opening && @opening.confidence == :review}
          id="track-opening-review"
          data-ms={@opening.suggested_ms}
          class="absolute inset-y-0 border-l-2 border-dashed border-amber"
          style={"left:#{percent(@opening.suggested_ms, @track)}%"}
        />
        <span
          :for={%{"ms" => ms} = line <- @lines}
          :if={ms < @track.duration_ms}
          class="absolute bottom-1.5 h-1 rounded-full bg-primary/50"
          style={"left:#{percent(ms, @track)}%;width:#{percent(line_length(line), @track)}%"}
        />
        <span
          :for={m <- @track.cue_points || []}
          :if={
            is_integer(m["ms"]) and m["ms"] < @track.duration_ms and
              not (@opening != nil and Marker.type(m) == "intro" and Marker.auto?(m))
          }
          class="absolute inset-y-0 w-0.5"
          style={"left:#{percent(m["ms"], @track)}%;background:#{Marker.color(m)}"}
        />
        <span
          id="track-ruler-cursor"
          phx-update="ignore"
          hidden
          class="absolute inset-y-0 w-px bg-ink"
        />
      </div>
      <div class="mt-0.5 flex justify-between font-mono text-caption text-ink-faint">
        <span>0:00</span>
        <span>{format_ms(@track.duration_ms)}</span>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TrackWave">
        import {mountTrackWave} from "@/js/track_wave.js"
        export default {
          mounted() {
            this.wave = mountTrackWave(this.el);
            this.wave.show(this.el.dataset.src);
          },
          destroyed() { this.wave.destroy(); },
        };
      </script>
    </div>
    """
  end

  defp percent(ms, %{duration_ms: duration}), do: Float.round(ms / duration * 100, 2)

  defp line_length(%{"ms" => ms, "end_ms" => stop}) when is_integer(stop) and stop > ms,
    do: stop - ms

  defp line_length(_line), do: 1_500

  attr :verdict, :any, required: true
  attr :track, :map, required: true

  defp exit_verdict(assigns) do
    {kind, details} = assigns.verdict
    {tone, headline, sentence} = verdict_copy(kind, details)

    assigns =
      assign(assigns,
        kind: kind,
        details: details,
        tone: tone,
        headline: headline,
        sentence: sentence
      )

    ~H"""
    <section
      id="track-exit"
      aria-label="Saída"
      data-verdict={@kind}
      class="mt-3 rounded-md border border-white/8 bg-white/3 px-3 py-2"
    >
      <p class="flex items-baseline gap-2 text-body text-ink-secondary">
        <span
          class="size-1.5 shrink-0 self-center rounded-full"
          style={"background:#{tone_color(@tone)}"}
          aria-hidden="true"
        />
        <span><strong class="font-semibold text-ink">{@headline}</strong> {@sentence}</span>
      </p>
      <p :if={@details[:outro_ms]} class="mt-1 font-mono text-caption text-ink-muted">
        saída {timecode(@details.outro_ms)}
        <span :if={is_number(@details.drop_db)}>· queda {decimal(@details.drop_db)} dB</span>
        · restam {decimal(@details.remaining_ms / 1000)} s · origem {if @details.source == "auto",
          do: "auto",
          else: "sua"}
      </p>
      <div
        :if={@kind in [:cuts_phrase, :clear, :no_drop, :no_outro]}
        class="mt-2 flex flex-wrap items-center gap-2"
      >
        <button
          :if={is_integer(@details[:suggested_ms])}
          id="track-exit-move"
          type="button"
          phx-click="move_exit_past_voice"
          class="min-h-7 rounded-md bg-primary-deep px-2.5 text-body font-semibold text-white"
        >
          Mover saída para {timecode(@details.suggested_ms)}
        </button>
        <button
          :if={@details[:outro_ms] && @track.status == :present}
          id="track-exit-listen"
          type="button"
          phx-click={
            JS.dispatch("beatgrid:play",
              to: "#player-audio",
              detail: %{
                src: ~p"/audio/#{@track.id}",
                id: @track.id,
                at_ms: max(@details.outro_ms - 4_000, 0)
              }
            )
          }
          class="min-h-7 rounded-md border border-white/10 bg-input px-2.5 text-body text-ink-secondary hover:text-ink"
        >
          Ouvir a saída
        </button>
        <button
          :if={@kind in [:no_drop, :no_outro]}
          type="button"
          phx-click="detect_markers"
          class="min-h-7 rounded-md border border-white/10 bg-input px-2.5 text-body text-ink-secondary hover:text-ink"
        >
          Detectar
        </button>
        <span :if={@kind == :no_outro} class="text-body-sm text-ink-muted">
          Ou marque com Saída na posição do player.
        </span>
      </div>
    </section>
    """
  end

  defp verdict_copy(:sacred, _details),
    do: {:idle, "Final sagrado.", "A saída é ignorada: a próxima faixa espera o último som."}

  defp verdict_copy(:no_outro, _details),
    do: {:idle, "Sem saída marcada.", "O Auto espera o último som."}

  defp verdict_copy(:no_drop, _details),
    do: {:idle, "Sem queda medida.", "O Auto espera o último som."}

  defp verdict_copy(:cuts_phrase, details) do
    after_cut =
      if details.source == "auto",
        do: "Enquanto isso, o Auto espera o último som.",
        else: "A marca é sua: o Auto sai nela mesmo assim."

    {:warn, "Corta frase.",
     "Há voz até #{timecode(details.voice_end_ms)} e a saída está em #{timecode(details.outro_ms)}. #{after_cut}"}
  end

  defp verdict_copy(:clear, %{heard?: false}),
    do:
      {:idle, "Sem letra para conferir.", "A saída é sua; transcreva a faixa para checar a voz."}

  defp verdict_copy(:clear, details) do
    voice =
      case details.voice_end_ms do
        nil ->
          "Nenhuma frase soa depois da marca."

        stop ->
          gap = max(details.outro_ms - stop, 0)
          "A última frase termina em #{timecode(stop)}, #{round(gap / 1000)} s antes da saída."
      end

    auto =
      if details.source == "auto",
        do: "O Auto pode abrir a passagem aqui quando o par encaixa.",
        else: "A marca é sua: o Auto sai nela."

    {:ok, "Livre.", "#{voice} #{auto}"}
  end

  defp tone_color(:ok), do: "var(--color-green)"
  defp tone_color(:warn), do: "var(--color-amber)"
  defp tone_color(:bad), do: "var(--color-coral)"
  defp tone_color(:idle), do: "var(--color-ink-muted)"

  defp decimal(number),
    do: (number * 1.0) |> Float.round(1) |> to_string() |> String.replace(".", ",")

  attr :items, :list, required: true
  attr :queued, :any, required: true

  # Is this recording ready for the floor: one line, five answers, each with the
  # one thing to do about it. State is text; the dot only repeats it.
  defp health_strip(assigns) do
    ~H"""
    <dl
      id="track-health"
      aria-label="Saúde da faixa"
      class="mt-3 grid grid-cols-2 gap-x-4 gap-y-3 border-t border-white/6 pt-3 sm:grid-cols-3 lg:grid-cols-5"
    >
      <div :for={item <- @items} id={"track-health-#{item.id}"} class="min-w-0">
        <dt class="text-caption font-semibold uppercase tracking-wider text-ink-faint">
          {item.label}
        </dt>
        <dd class="mt-1 min-w-0">
          <.link
            href={item.href}
            class="flex min-w-0 items-baseline gap-1.5 text-body font-semibold text-ink hover:underline"
          >
            <span
              class="size-1.5 shrink-0 self-center rounded-full"
              style={"background:#{tone_color(item.tone)}"}
              aria-hidden="true"
            />
            <span class="min-w-0 break-words">{item.state}</span>
          </.link>
          <p :if={item[:detail]} class="font-mono text-caption text-ink-muted">{item.detail}</p>
          <p
            :if={item[:step] in @queued}
            role="status"
            class="text-body-sm text-ink-secondary"
          >
            Na fila.
          </p>
          <button
            :if={item[:step] && item.step not in @queued}
            type="button"
            phx-click="health_action"
            phx-value-step={item.step}
            data-confirm={item[:confirm]}
            class="min-h-7 text-body-sm font-semibold text-primary hover:underline"
          >
            {item.action}
          </button>
          <.link
            :if={item[:recovery]}
            navigate={item.recovery}
            class="mt-1 block text-body-sm font-semibold text-primary hover:underline"
          >
            Ver recuperação do arquivo
          </.link>
        </dd>
      </div>
    </dl>
    """
  end

  defp health_items(%{track: track, health: health} = assigns) do
    [
      file_health(track, health),
      quality_health(track, health),
      volume_health(track, health, assigns.gain_backup),
      lyrics_health(health, assigns.lines),
      markers_health(track, health)
    ]
  end

  # The DJ may have repaired the file, or put it back, outside the app.
  @check_file %{step: "integrity", action: "Verificar agora"}

  defp file_health(track, health) do
    item = %{id: "file", label: "Arquivo", href: "#track-file", detail: file_facts(track)}

    cond do
      Enum.any?(health, &(&1 in [:not_in_library, :missing_file, :corrupt])) ->
        item
        |> Map.merge(if track.status == :present, do: @check_file, else: %{})
        |> Map.merge(%{
          tone: :bad,
          state: file_status(track),
          recovery: ~p"/resgate" <> "#arquivo-#{track.id}"
        })

      track.integrity_status == :ok ->
        Map.merge(item, %{tone: :ok, state: "Íntegro"})

      true ->
        item |> Map.merge(@check_file) |> Map.merge(%{tone: :idle, state: "Não verificado"})
    end
  end

  defp file_facts(track) do
    [
      track.format,
      track.bitrate_kbps && "#{track.bitrate_kbps} kbps"
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  @quality_notes [
    low_bitrate: {"Bitrate baixo", "#track-versions"},
    too_short: {"Curta demais", "#track-versions"},
    silent: {"Silenciosa", "#track-versions"},
    not_audio: {"Não é áudio", "#track-file"},
    missing_tags: {"Sem tags", "#track-file"}
  ]

  # The shared health module leaves low bitrate and missing tags out on purpose;
  # this page is where the DJ fixes them, so it reads `quality_issues` too.
  defp quality_health(track, health) do
    notes = [{:truncated, {health_label(:truncated), "#track-versions"}} | @quality_notes]
    issues = for {issue, note} <- notes, issue in (track.quality_issues || []), do: note

    waiting =
      for problem <- health,
          problem in [:defective, :no_bpm, :move_pending, :rename_pending, :duplicate_suspect],
          do: {health_label(problem), "#track-file"}

    item = %{id: "quality", label: "Qualidade"}

    case issues ++ waiting do
      [] ->
        Map.merge(item, %{tone: :ok, state: "Sem pendências", href: "#track-file"})

      [{_first, href} | _] = notes ->
        Map.merge(item, %{
          tone: :warn,
          state: Enum.map_join(notes, " · ", &elem(&1, 0)),
          href: href
        })
    end
  end

  defp volume_health(track, health, backup) do
    item = %{id: "volume", label: "Volume", href: "#track-loudness"}

    cond do
      is_nil(track.loudness_lufs) ->
        Map.merge(item, %{tone: :idle, state: "Não medido", step: "loudness", action: "Medir"})

      :gain_pending in health ->
        gain = Loudness.gain_db(track.loudness_lufs, track.true_peak_dbtp)

        Map.merge(item, %{
          tone: :warn,
          state: "Falta #{format_gain(gain)}",
          detail: format_lufs(track.loudness_lufs),
          step: "gain",
          action: "Aplicar ganho",
          confirm:
            "Aplicar o ganho a esta faixa? O original é guardado antes da alteração. " <>
              "#{if track.format == :mp3, do: Loudness.mp3_loss_warning()}"
        })

      track.gain_applied_at ->
        Map.merge(item, %{
          tone: :ok,
          state: "No alvo",
          detail:
            "#{format_lufs(track.loudness_lufs)} · #{format_gain(track.gain_applied_db)} aplicado" <>
              if(backup, do: " · backup", else: "")
        })

      true ->
        Map.merge(item, %{tone: :ok, state: "No alvo", detail: format_lufs(track.loudness_lufs)})
    end
  end

  defp lyrics_health(health, lines) do
    item = %{id: "lyrics", label: "Letra", href: "#track-markers"}

    cond do
      :no_lyrics in health ->
        Map.merge(item, %{
          tone: :warn,
          state: "Sem transcrição",
          step: "lyrics",
          action: "Transcrever"
        })

      lines == [] ->
        Map.merge(item, %{tone: :idle, state: "Sem voz transcrita"})

      true ->
        Map.merge(item, %{tone: :ok, state: counted(length(lines), "linha", "linhas")})
    end
  end

  defp markers_health(track, health) do
    cues = track.cue_points || []
    pending = Enum.count(cues, &Marker.auto?/1)

    item = %{
      id: "markers",
      label: "Marcadores",
      href: "#track-markers",
      detail: marker_summary(cues)
    }

    cond do
      :no_exit in health -> Map.merge(item, %{tone: :warn, state: "Sem saída"})
      pending > 0 -> Map.merge(item, %{tone: :warn, state: "#{pending} por conferir"})
      true -> Map.merge(item, %{tone: :ok, state: "Conferidos"})
    end
  end

  defp marker_summary([]), do: nil

  defp marker_summary(cues) do
    counts = Enum.frequencies_by(cues, &Marker.type/1)

    for {type, one, many} <- [
          {"intro", "entrada", "entradas"},
          {"outro", "saída", "saídas"},
          {"cue", "cue", "cues"},
          {"vocal", "voz", "vozes"}
        ],
        n = counts[type] do
      if n == 1, do: one, else: "#{n} #{many}"
    end
    |> Enum.join(" · ")
  end

  attr :major, :boolean, default: false
  slot :inner_block, required: true

  defp section_label(assigns) do
    ~H"""
    <h2 :if={@major} class="text-[18px] font-semibold leading-tight text-ink">
      {render_slot(@inner_block)}
    </h2>
    <h3 :if={!@major} class="text-caption font-semibold uppercase tracking-wider text-ink-muted">
      {render_slot(@inner_block)}
    </h3>
    """
  end

  attr :song, :any, required: true

  defp audio_profile(assigns) do
    ~H"""
    <div class="mt-4 space-y-2">
      <.section_label>Perfil de áudio</.section_label>
      <.feature_bar :for={{label, value} <- audio_features(@song)} label={label} value={value} />
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :float, required: true

  defp feature_bar(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <span class="w-24 text-[11px] text-ink-muted">{@label}</span>
      <div class="h-[6px] flex-1 rounded-full bg-white/5">
        <div class="h-full rounded-full bg-green" style={"width:#{round(@value * 100)}%"} />
      </div>
      <span class="w-8 text-right font-mono text-[11px] text-ink-secondary">{round(@value * 100)}</span>
    </div>
    """
  end

  defp audio_features(song) do
    [
      {"Energia", song.energy},
      {"Valência", song.valence},
      {"Dançabilidade", song.danceability},
      {"Acústico", song.acousticness}
    ]
    |> Enum.filter(fn {_l, v} -> is_number(v) end)
  end

  defp meta_rows(track) do
    (base_rows(track) ++ song_rows(track.soundcharts_song))
    |> Enum.reject(fn {_k, v} -> v in [nil, "", false] end)
  end

  defp base_rows(track) do
    [
      {"Pasta", folder_label(track.genre_folder)},
      {"Duração", track.duration_ms && format_secs(div(track.duration_ms, 1000))},
      {"Formato", track.format},
      {"Bitrate", track.bitrate_kbps && "#{track.bitrate_kbps} kbps"},
      {"Arquivo", track.rel_path}
    ]
  end

  defp song_rows(nil), do: []

  defp song_rows(song) do
    [
      {"Artista (nuvem)", song.credit_name},
      {"ISRC", song.isrc},
      {"Ano", song.release_date && song.release_date.year},
      {"Gravadora", song.label},
      {"Gêneros", genres(song)},
      {"Compasso", song.time_signature && "#{song.time_signature}/4"},
      {"Idioma", song.language_code}
    ]
  end

  defp genres(song) do
    case Enum.uniq((song.subgenres || []) ++ (song.genres || [])) do
      [] -> nil
      list -> Enum.join(list, ", ")
    end
  end

  defp format_secs(s), do: "#{div(s, 60)}:#{String.pad_leading(to_string(rem(s, 60)), 2, "0")}"

  defp title(track), do: track.tag_title || track.filename

  defp ver_label(track), do: Beatgrid.Library.Version.label(track.tag_title || track.filename)

  defp bpm(track), do: effective_bpm(track)
  defp camelot(track), do: effective_camelot(track)

  # Source-specific values for the analysis breakdown.
  defp sc_bpm(%{soundcharts_song: %{tempo_bpm: b}}) when is_number(b), do: round(b)
  defp sc_bpm(_track), do: nil

  defp sc_camelot(%{soundcharts_song: %{camelot: c}}) when is_binary(c), do: c
  defp sc_camelot(_track), do: nil

  # Flag when Soundcharts and local BPM disagree by more than 10% (incl. half/double).
  defp bpm_discrepancy?(%{soundcharts_song: %{tempo_bpm: a}, bpm_detected: b})
       when is_number(a) and is_number(b) and a > 0 and b > 0,
       do: abs(a - b) / max(a, b) > 0.1

  defp bpm_discrepancy?(_track), do: false

  attr :toast, :any, required: true

  defp enrich_toast(assigns) do
    ~H"""
    <div
      id="track-notice"
      class={[
        "mb-4 flex items-center justify-between gap-4 rounded-lg border px-4 py-2.5",
        if(match?({:error, _}, @toast),
          do: "border-coral/30 bg-coral/10",
          else: "border-green/30 bg-green/10"
        )
      ]}
    >
      <p class="text-body-sm text-ink">{enrich_toast_message(@toast)}</p>
      <button
        phx-click="dismiss_toast"
        aria-label="Fechar aviso"
        class="text-ink-muted hover:text-ink text-body-sm"
      >
        <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
      </button>
    </div>
    """
  end

  defp enrich_toast_message({:ok, msg}), do: msg
  defp enrich_toast_message({:error, msg}), do: msg
end
