defmodule Beatgrid.Sets.AutomaticEnding do
  @moduledoc "Decides whether a suggested mix has enough evidence to interrupt the natural ending."

  alias Beatgrid.Library
  alias Beatgrid.Library.Marker
  alias Beatgrid.Sets.TransitionTiming

  @rest_ms 500
  @phrase_beats 16
  @max_mix_window_ms 8_000

  @spec resolve(map(), Library.Track.t(), Library.Track.t()) :: map()
  def resolve(%{"finish_at_end" => true} = decision, _from, _into) do
    Map.merge(decision, %{
      "ending_gap_ms" => @rest_ms,
      "timing_reason" =>
        "O trio fecha no fim real da gravação. O espaço breve inclui o silêncio já gravado."
    })
  end

  def resolve(%{"enabled" => true, "reason" => reason} = decision, from, into)
      when is_binary(reason) do
    exit = TransitionTiming.exit_point(from, decision)
    ms = from.duration_ms

    cond do
      pinned?(decision, from, exit) ->
        decision

      not is_integer(ms) or ms <= 0 ->
        decision

      from.sacred_ending ->
        finish(decision, "O DJ protegeu este final. A próxima faixa espera o fim da gravação.")

      short_mix?(exit, from, into) ->
        Map.put(
          decision,
          "timing_reason",
          "A saída está nos últimos 16 tempos, a até 8 s do fim, e a próxima gravação tem entrada marcada. O Auto usa esse trecho curto para fazer a passagem."
        )

      true ->
        finish(decision, later_reason(from))
    end
  end

  def resolve(decision, _from, _into), do: decision

  defp pinned?(decision, from, exit) do
    match?({_, :learned}, exit) or not is_nil(Marker.manual(from, "outro")) or
      decision["vocal_from_track_id"] == from.id or
      decision["repeated_entry_from_track_id"] == from.id
  end

  defp short_mix?({exit, :marker}, from, into) when is_integer(exit) do
    with bpm when is_number(bpm) and bpm > 0 <- Library.effective(from).bpm,
         %{"ms" => intro} when is_integer(intro) and intro >= 0 and intro <= 10_000 <-
           Marker.intro(into) do
      from.duration_ms - exit <= min(@phrase_beats * 60_000 / bpm, @max_mix_window_ms)
    else
      _missing -> false
    end
  end

  defp short_mix?(_exit, _from, _into), do: false

  defp later_reason(from) do
    case Marker.outro(from) do
      %{"ms" => ms} when is_integer(ms) and ms >= 0 and ms < from.duration_ms ->
        seconds = Float.round((from.duration_ms - ms) / 1000, 1)
        time = if seconds == trunc(seconds), do: trunc(seconds), else: seconds

        "O marcador de saída fica a #{time} s do fim. O par não reúne saída e entrada para um encaixe de até 16 tempos nos últimos 8 s. A próxima faixa espera o fim."

      _ ->
        "Sem uma saída detectada utilizável, o Auto espera o fim da gravação."
    end
  end

  defp finish(decision, reason) do
    Map.merge(decision, %{
      "type" => "cut",
      "alternative_type" => decision["type"],
      "finish_at_end" => true,
      "ending_gap_ms" => @rest_ms,
      "reason" => "A faixa toca inteira. A próxima entra depois de um breve silêncio.",
      "timing_reason" => reason
    })
  end
end
