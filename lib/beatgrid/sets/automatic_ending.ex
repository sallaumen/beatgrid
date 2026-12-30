defmodule Beatgrid.Sets.AutomaticEnding do
  @moduledoc "Decides whether a suggested mix has enough evidence to interrupt the natural ending."

  alias Beatgrid.Library
  alias Beatgrid.Library.{EndingVoice, Marker}
  alias Beatgrid.Lyrics
  alias Beatgrid.Sets.TransitionTiming

  @rest_ms 500
  @phrase_beats 16
  @max_mix_window_ms 8_000

  @spec resolve(map(), Library.Track.t(), Library.Track.t(), list() | nil) :: map()
  def resolve(decision, from, into, lines \\ nil)

  def resolve(%{"finish_at_end" => true} = decision, _from, _into, _lines) do
    Map.merge(decision, %{
      "ending_gap_ms" => @rest_ms,
      "timing_reason" =>
        "O trio espera o último som. O meio segundo de respiro inclui o silêncio já gravado."
    })
  end

  def resolve(%{"enabled" => true, "reason" => reason} = decision, from, into, lines)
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

      short_mix?(exit, from, into, decision) ->
        verify_ending(decision, from, exit, lines)

      true ->
        finish(decision, later_reason(from))
    end
  end

  def resolve(decision, _from, _into, _lines), do: decision

  @doc "Only a suggested natural cut into an unmarked opening may count silence on both records."
  @spec pair_rest?(map(), map(), Library.Track.t(), Library.Track.t()) :: boolean()
  def pair_rest?(
        %{"type" => "cut", "finish_at_end" => true, "alternative_type" => kind} = decision,
        %{source: :record_end, to_ms: 0},
        from,
        into
      )
      when is_binary(kind) do
    from.sacred_ending != true and is_nil(decision["finish_from_track_id"]) and
      is_nil(decision["breather"]) and is_nil(Marker.manual(into, "intro"))
  end

  def pair_rest?(_decision, _timing, _from, _into), do: false

  @doc "Permit an armed pair to blend only if the last five seconds have no marked voice."
  @spec allow_tail_blend(map() | nil, Library.Track.t()) :: map() | nil
  def allow_tail_blend(%{"pair_rest" => true} = hint, %{duration_ms: ms} = from)
      when is_integer(ms) and ms >= 16_000 do
    if Marker.manual(from, "outro") ||
         EndingVoice.protected?(from, Lyrics.lines(from.id), ms - 5_000) do
      hint
    else
      Map.merge(hint, %{
        "blend_tail" => true,
        "timing_reason" =>
          "Se o volume cair e continuar baixo, o Auto pode misturar os últimos 5 s. Caso contrário, espera o fim."
      })
    end
  end

  def allow_tail_blend(hint, _from), do: hint

  defp pinned?(decision, from, exit) do
    match?({_, :learned}, exit) or not is_nil(TransitionTiming.authored_exit(from)) or
      decision["vocal_from_track_id"] == from.id
  end

  defp short_mix?({exit, :marker}, from, into, decision) when is_integer(exit) do
    intro = Marker.intro(into)

    opening? =
      decision["repeated_entry_from_track_id"] == from.id or
        match?(%{"ms" => ms} when is_integer(ms) and ms >= 0 and ms <= 10_000, intro)

    bpm = Library.effective(from).bpm

    opening? and is_number(bpm) and bpm > 0 and
      from.duration_ms - exit <= min(@phrase_beats * 60_000 / bpm, @max_mix_window_ms)
  end

  defp short_mix?(_exit, _from, _into, _decision), do: false

  defp verify_ending(decision, from, {ms, :marker}, lines) do
    case EndingVoice.verdict(from, lines || Lyrics.lines(from.id)) do
      {:clear, %{outro_ms: ^ms, drop_db: drop}} when is_number(drop) ->
        Map.put(
          decision,
          "timing_reason",
          "A onda já caiu #{String.replace(to_string(drop), ".", ",")} dB e segue baixa até o fim. O Auto conferiu as frases marcadas antes de abrir a passagem."
        )

      {:cuts_phrase, %{outro_ms: ^ms, drop_db: drop}} when is_number(drop) ->
        finish(decision, "Ainda há uma frase marcada neste final. A próxima espera o último som.")

      _ ->
        finish(
          decision,
          "A marca de saída não tem uma queda de volume medida. A próxima espera o último som."
        )
    end
  end

  defp later_reason(from) do
    case Marker.outro(from) do
      %{"ms" => ms} when is_integer(ms) and ms >= 0 and ms < from.duration_ms ->
        seconds = Float.round((from.duration_ms - ms) / 1000, 1)
        time = seconds |> to_string() |> String.trim_trailing(".0") |> String.replace(".", ",")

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
