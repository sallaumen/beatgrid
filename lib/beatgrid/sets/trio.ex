defmodule Beatgrid.Sets.Trio do
  @moduledoc """
  Phrases the set arc in threes. The contour guides two modest changes of
  pace, while the main arc still chooses each record's intensity. Actual
  tempo and measured energy describe the finished group independently.
  """
  alias Beatgrid.Library
  alias Beatgrid.Library.{Marker, Normalize}
  alias Beatgrid.Sets.{EntryCue, TransitionChooser, TransitionTiming}

  @intents %{
    "rise" => "Subida",
    "fall" => "Descida",
    "arch" => "Sobe e volta",
    "valley" => "Desce e volta",
    "high" => "Sustenta o alto",
    "low" => "Segura no baixo",
    "steady" => "Sustenta o andamento"
  }

  @doc "Slots for the whole set, including the retained prefix of an append plan."
  def slots(arc, shape) do
    arc |> Enum.chunk_every(3) |> Enum.flat_map(&phrase(&1, shape))
  end

  defp phrase([_, _, _] = slots, shape) do
    targets = Enum.map(slots, & &1.target_intensity)

    intent = intended_contour(slots, targets, shape)
    steps = %{rise: [0, 1, 1], fall: [0, -1, -1], arch: [0, 1, -1], valley: [0, -1, 1]}

    level =
      case intent do
        :high -> Enum.max(targets)
        :low -> Enum.min(targets)
        _ -> nil
      end

    Enum.zip_with(slots, Map.get(steps, intent, [0, 0, 0]), fn slot, step ->
      Map.merge(slot, %{
        step: step,
        intent: intent,
        target_intensity: level || slot.target_intensity
      })
    end)
  end

  defp phrase(partial, _shape), do: Enum.map(partial, &Map.merge(&1, %{step: 0, intent: nil}))

  defp intended_contour(slots, targets, shape) do
    {low, high} = Enum.min_max(targets)

    cond do
      shape == :wave and Enum.all?(slots, &(&1.role == "respiro")) -> :low
      low >= 0.80 and high - low <= 0.12 -> :high
      high <= 0.60 and high - low <= 0.08 -> :low
      true -> contour(targets, 0.015)
    end
  end

  @doc "Measured tempos in order, prepared once for the whole candidate pool."
  def tempos(pool) do
    for track <- pool, bpm = Library.effective(track).bpm, is_number(bpm) and bpm > 0 do
      {bpm, track.id}
    end
    |> Enum.sort()
  end

  @doc "Records with two other unused recordings within an eight-percent tempo band."
  def viable_starts(tempos, used) do
    tempos
    |> Enum.reject(fn {_bpm, id} -> MapSet.member?(used, id) end)
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.reduce(MapSet.new(), fn
      [{low, a}, {_, b}, {high, c}], ids when high <= low * 1.08 ->
        ids |> MapSet.put(a) |> MapSet.put(b) |> MapSet.put(c)

      _, ids ->
        ids
    end)
  end

  @tempo_limit 1.12
  @doc "Largest adjacent BPM ratio considered a smooth tempo change during planning."
  def tempo_limit, do: @tempo_limit

  @doc """
  Starts that leave a route through all remaining measured tempos. A record
  whose two neighbors cannot connect must stay between them. Outside the first
  and last such bridge, every second record is within reach: the DJ can turn
  toward the end of that range and return along the records left in between.
  When the catalogue is dense, every opening remains eligible.
  """
  def reachable_starts(tempos, used) do
    remaining = Enum.reject(tempos, fn {_bpm, id} -> MapSet.member?(used, id) end)
    windows = remaining |> Enum.chunk_every(3, 1, :discard) |> Enum.with_index(1)

    bridges =
      for {[{low, _}, _, {high, _}], index} <- windows, high > low * @tempo_limit, do: index

    starts =
      case bridges do
        [] -> remaining
        [first | _] -> Enum.take(remaining, first) ++ Enum.drop(remaining, List.last(bridges) + 1)
      end

    MapSet.new(starts, &elem(&1, 1))
  end

  @doc "BPM score for the requested pace change within the group."
  def tempo_adjustment(%{step: step}, previous, candidate, weight)
      when step != 0 and is_number(previous) and previous > 0 and is_number(candidate.bpm) do
    target = previous * (1 + step * 0.033)
    fit = max(0.0, 1.0 - abs(target - candidate.bpm) / 16)
    weight * (fit - candidate.breakdown.bpm)
  end

  def tempo_adjustment(_, _, _, _), do: 0

  @doc "The receiving position immediately after a completed trio."
  def boundary?(position) when is_integer(position) and position > 1,
    do: rem(position - 1, 3) == 0

  def boundary?(_), do: false

  @doc "Allows a full record ending or a marked entrance when the pair supports it."
  def closing(prev, incoming, ordinary) do
    outgoing = Library.effective(prev)
    next = Library.effective(incoming)

    cond do
      full_end?(prev, outgoing, next) ->
        reason =
          if prev.sacred_ending do
            "O trio fecha com o final protegido inteiro. A próxima faixa entra quando a gravação termina."
          else
            "O trio deixa a última faixa tocar até o fim antes da próxima entrada."
          end

        %{
          "enabled" => true,
          "type" => "cut",
          "reason" => reason,
          "finish_from_track_id" => prev.id
        }

      ordinary["type"] in ["filter", "brake", "bass_swap"] and
        match?({_, :marker}, TransitionTiming.exit_point(prev, nil)) and
          is_integer(EntryCue.repeated_opening(incoming)) ->
        %{
          "enabled" => true,
          "type" => "cut",
          "repeated_entry_from_track_id" => prev.id,
          "reason" => "O trio fecha com um corte na passagem marcada da próxima faixa."
        }

      natural_chorus?(prev, incoming, outgoing, next) ->
        %{
          "enabled" => true,
          "type" => "cut",
          "reason" => "O trio espera o fim da gravação e entra no refrão marcado pelo DJ.",
          "finish_from_track_id" => prev.id,
          "repeated_entry_from_track_id" => prev.id
        }

      true ->
        ordinary
    end
  end

  defp natural_chorus?(prev, incoming, outgoing, next) do
    is_integer(prev.duration_ms) and prev.duration_ms > 0 and not is_nil(Marker.outro(prev)) and
      TransitionChooser.musical_turn?(outgoing, next) and
      match?(%{entry_source: :chorus}, EntryCue.direct_opening(incoming))
  end

  defp full_end?(prev, a, b) do
    is_integer(prev.duration_ms) and prev.duration_ms > 0 and is_nil(Marker.manual(prev, "outro")) and
      (prev.sacred_ending == true or ending_tag?(prev) or release?(a, b))
  end

  defp ending_tag?(track),
    do: Enum.any?(track.tags || [], &(Normalize.normalize(&1) == "encerramento"))

  # A large drop in real tempo/energy can close a phrase. Half-time readings
  # alone do not establish a dramatic change in pace.
  defp release?(a, b) do
    (is_number(a.energy) and is_number(b.energy) and a.energy - b.energy >= 0.20) or
      (is_number(a.bpm) and is_number(b.bpm) and a.bpm > 0 and b.bpm > 0 and
         b.bpm < a.bpm * 0.90 and abs(a.bpm / b.bpm - 2) > 0.06)
  end

  @doc "Binds the intended shape of a completed group to its ordered predecessors."
  def decision(intent, [first, second], position)
      when not is_nil(intent) and rem(position, 3) == 0 do
    %{"intent" => Atom.to_string(intent), "from" => [first.id, second.id]}
  end

  def decision(_, _, _), do: nil

  @doc "Summarizes the audible order, including the final partial group."
  def summaries(entries) do
    entries
    |> Enum.chunk_every(3)
    |> Enum.with_index(1)
    |> Enum.map(fn {group, number} ->
      %{
        number: number,
        positions: Enum.map(group, & &1.position),
        contour: actual(group),
        intent: saved_intent(group)
      }
    end)
  end

  defp saved_intent([a, b, c]) do
    previous = [a.track.id, b.track.id]

    case (c.transition || %{})["trio"] do
      %{"from" => ^previous, "intent" => key} ->
        Map.get(@intents, key)

      _ ->
        nil
    end
  end

  defp saved_intent(_), do: nil

  defp actual([_, _, _] = group) do
    values = Enum.map(group, &Library.effective(&1.track))
    bpms = Enum.map(values, & &1.bpm)
    energies = Enum.map(values, & &1.energy)

    tempo =
      if Enum.all?(bpms, &(is_number(&1) and &1 > 0)), do: contour(bpms, Enum.min(bpms) * 0.018)

    energy =
      if Enum.all?(energies, &is_number/1),
        do: level(contour(energies, 0.07), energies, 0.75, 0.45)

    cond do
      tempo in [:rise, :fall, :arch, :valley] -> describe_tempo(tempo)
      energy -> describe_energy(energy)
      tempo == :steady -> "Andamento estável"
      true -> "Sem leitura completa de andamento ou energia"
    end
  end

  defp actual(_), do: "Trio incompleto"

  defp describe_tempo(:rise), do: "Andamento em subida"
  defp describe_tempo(:fall), do: "Andamento em descida"
  defp describe_tempo(:arch), do: "Acelera e volta"
  defp describe_tempo(:valley), do: "Desacelera e volta"

  defp describe_energy(:high), do: "Três faixas de energia alta"
  defp describe_energy(:low), do: "Três faixas de energia baixa"
  defp describe_energy(:steady), do: "Energia estável"
  defp describe_energy(:rise), do: "Energia em subida"
  defp describe_energy(:fall), do: "Energia em descida"
  defp describe_energy(:arch), do: "Pico na segunda faixa"
  defp describe_energy(:valley), do: "Alívio na segunda faixa"

  defp level(:steady, values, high, low) do
    cond do
      Enum.min(values) >= high -> :high
      Enum.max(values) <= low -> :low
      true -> :steady
    end
  end

  defp level(contour, _, _, _), do: contour

  defp contour([a, b, c], tolerance) do
    cond do
      b > a + tolerance and b > c + tolerance -> :arch
      b < a - tolerance and b < c - tolerance -> :valley
      c > a + tolerance -> :rise
      c < a - tolerance -> :fall
      true -> :steady
    end
  end
end
