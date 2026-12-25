defmodule BeatgridWeb.ArrivalLive do
  @moduledoc """
  The sticky request at the foot of the menu. Oban owns download progress and
  recovery. A result names a download, a measurement names a recording, and
  dismissing a notification never touches either. The card stays under the DJ's
  hand until it is dismissed; newer requests wait behind it.
  """
  use BeatgridWeb, :live_view

  alias Beatgrid.Analysis
  alias Beatgrid.Imports.PlaylistMatches
  alias Beatgrid.Library
  alias Beatgrid.Library.{Health, Tracks}
  alias Beatgrid.Playback
  alias Beatgrid.Rescue
  alias Beatgrid.Sets.Fit
  alias Beatgrid.YouTube
  alias BeatgridWeb.UI
  alias BeatgridWeb.UI.Format

  @empty_batch %{success: 0, failed: 0, pending: MapSet.new()}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        card: nil,
        waiting: [],
        failure: nil,
        seen: [],
        pending: nil,
        batch: @empty_batch,
        refresh: nil,
        expiry: nil
      )

    if connected?(socket) do
      YouTube.subscribe_arrivals()
      YouTube.subscribe()
      Playback.subscribe()
      Rescue.subscribe()
      {:ok, pending(socket), layout: false}
    else
      {:ok, socket, layout: false}
    end
  end

  @impl true
  def handle_event("dismiss", %{"job" => id}, socket) when is_integer(id) or is_binary(id) do
    %{card: card, failure: failure} = socket.assigns

    cond do
      card && to_string(card.job_id) == to_string(id) ->
        {:noreply, next_card(socket)}

      failure && to_string(failure.job_id) == to_string(id) ->
        {:noreply, assign(socket, failure: nil)}

      true ->
        {:noreply, socket}
    end
  end

  # Modo viagem shows no card, so C has to mean the request it announced last. The one
  # nobody answered waits behind it instead of being dismissed.
  def handle_event("newest", %{"job" => id}, socket) do
    case socket.assigns do
      %{card: %{job_id: job} = card, waiting: [_ | _] = waiting} ->
        if to_string(job) == id do
          {newest, older} = List.pop_at(waiting, -1)
          socket = assign(socket, card: newest, waiting: [card | older])
          {:noreply, refresh_card(socket, newest.outcome)}
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # The reply tells the browser it can forget what it was keeping for us.
  def handle_event("recover", %{"since" => ms} = params, socket) when is_integer(ms) do
    # A request can predate the outage. Recover just the ones the browser still holds,
    # never widen the window to unrelated, already dismissed downloads.
    jobs =
      for id <- List.wrap(params["jobs"]),
          is_integer(id) and id in 1..9_007_199_254_740_991,
          do: id

    case DateTime.from_unix(ms, :millisecond) do
      {:ok, since} ->
        # Replaying the tail cannot dislodge a newer live result.
        messages =
          since
          |> YouTube.recent_arrivals(jobs)
          |> Enum.reverse()
          |> Enum.take_while(&(key(&1) not in socket.assigns.seen))

        {:reply, %{}, Enum.reduce(Enum.reverse(messages), socket, &receive_result/2)}

      {:error, _} ->
        {:reply, %{}, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({kind, _data} = message, socket)
      when kind in [:track_arrived, :download_failed],
      do: {:noreply, receive_result(message, socket)}

  def handle_info({:youtube_tick}, socket), do: {:noreply, pending(socket)}
  def handle_info(:refresh, socket), do: {:noreply, pending(assign(socket, :refresh, nil))}

  def handle_info({:end_batch, ref}, %{assigns: %{expiry: ref}} = socket),
    do: {:noreply, assign(socket, batch: @empty_batch, expiry: nil)}

  def handle_info({:analysis_finished, id, _job, outcome}, socket) do
    %{card: card, waiting: waiting} = socket.assigns
    measured = &if(&1.track_id == id, do: %{&1 | outcome: outcome}, else: &1)
    socket = assign(socket, :waiting, Enum.map(waiting, measured))
    {:noreply, if(card && card.track_id == id, do: refresh_card(socket, outcome), else: socket)}
  end

  def handle_info({:integrity_checked, id}, %{assigns: %{card: %{track_id: id} = card}} = socket),
    do: {:noreply, refresh_card(socket, card.outcome)}

  def handle_info({:now_playing, _}, %{assigns: %{card: %{} = card}} = socket),
    do: {:noreply, assign(socket, :card, %{card | relation: relation(card)})}

  def handle_info(_event, socket), do: {:noreply, socket}

  defp key({kind, data}), do: {kind, data.job_id}

  defp receive_result(message, socket) do
    seen = socket.assigns.seen

    if key(message) in seen do
      socket
    else
      socket
      |> assign(:seen, [key(message) | Enum.take(seen, 127)])
      |> show_result(message)
    end
  end

  defp show_result(socket, {kind, %{alone?: false, job_id: id}}) do
    batch = socket.assigns.batch
    field = if kind == :track_arrived, do: :success, else: :failed
    batch = Map.update!(batch, field, &(&1 + 1))
    update_batch(socket, %{batch | pending: MapSet.delete(batch.pending, id)})
  end

  defp show_result(socket, {:download_failed, failure}),
    do: socket |> clear_pending(failure.job_id) |> assign(:failure, failure)

  defp show_result(socket, {:track_arrived, data}) do
    %{card: card, waiting: waiting, failure: failure} = socket.assigns
    if not held?([card | waiting], data.track_id), do: Analysis.subscribe_track(data.track_id)

    socket =
      socket
      |> clear_pending(data.job_id)
      |> assign(
        waiting: waiting ++ [Map.merge(data, %{outcome: nil, title: title(data.track_id)})],
        failure: if(failure && failure.job_id != data.job_id, do: failure)
      )

    if card, do: socket, else: next_card(socket)
  end

  # Only the DJ's answer, or its receipt running out, gives the card to the next request.
  defp next_card(%{assigns: %{card: card, waiting: waiting}} = socket) do
    if card && not held?(waiting, card.track_id), do: Analysis.unsubscribe_track(card.track_id)

    case waiting do
      [] -> assign(socket, :card, nil)
      [next | rest] -> socket |> assign(card: next, waiting: rest) |> refresh_card(next.outcome)
    end
  end

  defp title(track_id) do
    with %{tag_title: title, filename: name} <- Tracks.get(track_id), do: title || name
  end

  defp held?(cards, track_id), do: Enum.any?(cards, &(&1 && &1.track_id == track_id))

  defp clear_pending(%{assigns: %{pending: %{id: id}}} = socket, id),
    do: assign(socket, :pending, nil)

  defp clear_pending(socket, _id), do: socket

  # Enqueue and completion have ticks. Oban can start, retry or cancel a job
  # between those two, so check again only while something is still pending.
  defp pending(socket) do
    jobs = YouTube.pending_downloads()
    {singles, bulk} = Enum.split_with(jobs, & &1.alone?)

    refresh =
      socket.assigns.refresh || if(jobs != [], do: Process.send_after(self(), :refresh, 2_000))

    socket
    |> assign(pending: List.first(singles), refresh: refresh)
    |> update_batch(%{socket.assigns.batch | pending: MapSet.new(bulk, & &1.id)})
  end

  # A later single request must not extend the completed batch's three seconds.
  defp update_batch(%{assigns: %{batch: batch}} = socket, batch), do: socket

  defp update_batch(socket, batch) do
    expiry =
      if MapSet.size(batch.pending) == 0 and batch != @empty_batch do
        ref = make_ref()
        Process.send_after(self(), {:end_batch, ref}, 3_000)
        ref
      end

    assign(socket, batch: batch, expiry: expiry)
  end

  defp refresh_card(socket, outcome) do
    card = socket.assigns.card

    case Tracks.get_with_song(card.track_id) do
      nil ->
        next_card(socket)

      track ->
        reading = Library.effective(track)
        problem = blocking_problem(track, outcome)
        missing = problem != nil

        card =
          Map.merge(card, %{
            title: track.tag_title || track.filename,
            artist: track.tag_artist,
            duration: track.duration_ms,
            wave: if(not missing, do: UI.wave_path(track)),
            missing: missing,
            problem: problem,
            measuring: measuring?(missing, card, outcome, track, reading),
            outcome: outcome,
            reading: reading
          })

        assign(socket, :card, Map.put(card, :relation, relation(card)))
    end
  end

  defp measuring?(false, %{reused?: false}, nil, %{analyzed_at: nil}, reading),
    do: is_nil(reading.bpm) or is_nil(reading.camelot)

  defp measuring?(_, _, _, _, _), do: false

  defp blocking_problem(_track, :file_missing), do: :missing_file

  defp blocking_problem(track, _outcome) do
    Health.blocking_problem(track) ||
      if(not PlaylistMatches.audio_present?(track), do: :missing_file)
  end

  defp relation(%{missing: true}), do: nil

  defp relation(%{track_id: track_id, reading: reading}) do
    with {:ok, id} when id != track_id <- Ecto.UUID.cast(Playback.now_playing().track_id),
         %{} = track <- Tracks.get_with_song(id),
         %{bpm: from, camelot: key} when is_number(from) and is_number(reading.bpm) <-
           Library.effective(track) do
      %{
        tempo: Format.signed_tempo(round(reading.bpm - from)),
        jump: Fit.tempo_jump?(from, reading.bpm),
        key: key_label(Format.key_relation(key, reading.camelot))
      }
    else
      _ -> nil
    end
  end

  defp key_label(label) when label in ["vizinho", "relativo"], do: "tom " <> label
  defp key_label(label), do: label

  defp failure_message(:video_unavailable), do: "O vídeo saiu do ar."
  defp failure_message(:verification_required), do: "O YouTube pediu verificação."
  defp failure_message(:invalid_link), do: "O link não abre."
  defp failure_message(:exhausted), do: "Tentei várias vezes."

  @impl true
  def render(assigns) do
    batch = assigns.batch
    assigns = assign(assigns, :total, batch.success + batch.failed + MapSet.size(batch.pending))

    ~H"""
    <div
      id="arrival"
      phx-hook="Arrival"
      data-track={@card && @card.track_id}
      data-job={@card && @card.job_id}
      data-jobs={@card && Enum.map_join([@card | @waiting], " ", & &1.job_id)}
      data-title={@card && @card.title}
      data-wave={@card && @card.wave}
      data-missing={@card && to_string(@card.missing)}
      data-waiting={@waiting != [] && List.last(@waiting).title}
    >
      <span :if={@card} class="sr-only" role="status" aria-atomic="true">
        Chegou {@card.title}
      </span>
      <div :if={@pending} class="arrival-pending" role="status">
        {if @pending.started_at, do: "Baixando", else: "Na fila"}
        <strong title={@pending.title}>{@pending.title}</strong>
        <time
          :if={@pending.started_at}
          data-started-at={DateTime.to_unix(@pending.started_at, :millisecond)}
          class="font-mono tabular-nums"
          aria-hidden="true"
        ></time>
      </div>
      <p :if={@total > 0} class="arrival-batch" role="status">
        Lote · <span class="font-mono tabular-nums">{@batch.success} de {@total}</span>
        {if @batch.success == 1, do: "chegou", else: "chegaram"}
        <.link :if={@batch.failed > 0} navigate={~p"/jobs?state=failed&worker=DownloadWorker"}>
          {Format.counted(@batch.failed, "falha", "falhas")}
        </.link>
      </p>
      <div :if={@failure} class="arrival-failure" role="status">
        <p>
          Não baixou <strong>{@failure.title}</strong>. {failure_message(@failure.code)}
          <.link
            :if={@failure.code == :exhausted}
            navigate={~p"/jobs?state=failed&worker=DownloadWorker"}
          >
            Ver fila de tarefas
          </.link>
        </p>
        <button
          type="button"
          phx-click="dismiss"
          phx-value-job={@failure.job_id}
          aria-label="Fechar aviso de falha"
        >
          <span class="hero-x-mark size-4" aria-hidden="true"></span>
        </button>
      </div>
      <article
        :if={@card}
        id={"arrival-card-#{@card.job_id}"}
        class="arrival-card"
        aria-label={@card.title}
      >
        <header>
          <strong>{if @card.reused?, do: "Já estava na biblioteca", else: "Chegou agora"}</strong>
          <button
            type="button"
            class="arrival-dismiss"
            phx-click="dismiss"
            phx-value-job={@card.job_id}
          >Depois</button>
        </header>
        <h3 class="arrival-title" title={@card.title}>{@card.title}</h3>
        <p :if={@card.artist} class="arrival-artist" title={@card.artist}>{@card.artist}</p>
        <canvas :if={@card.wave} id="arrival-wave" data-wave={@card.wave} aria-hidden="true"></canvas>
        <p class="arrival-facts font-mono tabular-nums">
          <span :if={@card.reading.bpm}>{round(@card.reading.bpm)} <span>BPM</span></span>
          <span :if={@card.reading.camelot}>{@card.reading.camelot}</span>
          <span :if={@card.duration} class="arrival-duration">{Format.format_ms(@card.duration)}</span>
        </p>
        <p :if={@card.problem} class="arrival-status text-coral">{UI.health_label(@card.problem)}</p>
        <p :if={@card.measuring} class="arrival-status">Medindo BPM e tom. Já pode tocar.</p>
        <p :if={!@card.measuring and !@card.missing and !@card.reading.bpm} class="arrival-status">
          Sem BPM
        </p>
        <p :if={@card.relation} class="arrival-relation">
          <span class="font-mono tabular-nums" data-jump={to_string(@card.relation.jump)}>{@card.relation.tempo} BPM</span>
          da que toca{if @card.relation.key, do: ", " <> @card.relation.key}
        </p>
        <p :if={!@card.missing} class="arrival-no-set">Abra um set para tocar em seguida.</p>
        <div :if={!@card.missing} class="arrival-actions">
          <button
            type="button"
            data-action="next"
            aria-keyshortcuts="C"
            aria-label={"Tocar em seguida, #{@card.title}"}
          >
            <kbd>C</kbd><span>Tocar em seguida</span>
          </button>
          <button
            type="button"
            data-action="set"
            aria-keyshortcuts="L"
            aria-label={"Pôr num set, #{@card.title}"}
          >
            <kbd>L</kbd><span>Pôr num set</span>
          </button>
          <button
            type="button"
            data-action="preview"
            aria-keyshortcuts="F"
            aria-label={"Ouvir #{@card.title}"}
          >
            <kbd>F</kbd><span>Ouvir</span>
          </button>
        </div>
        <p :if={@waiting != []} class="arrival-more" role="status">
          Mais {length(@waiting)}<span> depois desta: {Enum.map_join(@waiting, ", ", & &1.title)}</span>
        </p>
        <div id="arrival-confirmation" phx-update="ignore" role="status"></div>
      </article>
    </div>
    """
  end
end
