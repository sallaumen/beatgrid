defmodule Beatgrid.Sets.TransitionChooser do
  @moduledoc """
  Picks the DJ transition to mix one track into the next, from three signals — the
  BPM jump (with direction), Camelot harmony, and the energy change — so the set
  varies across the seven transitions instead of always defaulting to echo.

  Pure calculation over already-resolved effective values (`%{bpm, camelot,
  energy}`) plus the outro/intro markers. Returns `{type, reason}`, the reason a
  human-readable sentence shown in the UI to demystify the automatic choice.

  Order matters: the dramatic tempo cases come first (the vinyl brake stays RARE,
  only on big jumps, as every DJ recommends); close-BPM pairs fall into the matched
  family, decided by energy then harmony.
  """

  alias Beatgrid.Mixing
  alias Beatgrid.Soundcharts.Camelot

  @type eff :: %{bpm: number() | nil, camelot: String.t() | nil, energy: number() | nil}

  @doc """
  Chooses `{type, reason}` for mixing `a` into `b`. With either marker missing
  there is nothing to beat-match on, so it degrades to a plain `cut`.
  """
  @spec choose(eff(), eff(), map() | nil, map() | nil) :: {String.t(), String.t()}
  def choose(a, b, out, intro) do
    {_rule, type, reason} = decision(a, b, out, intro)
    {type, reason}
  end

  @doc "Whether tempo, energy or harmony supports a marked change between trios."
  @spec musical_turn?(eff(), eff()) :: boolean()
  def musical_turn?(a, b) do
    {rule, _type, _reason} = choose_by_signal(a, b)
    rule in [:tempo_up, :energy_up, :key_clash]
  end

  defp decision(_a, _b, out, intro) when is_nil(out) or is_nil(intro) do
    {:missing_marks, "cut", "Sem marcadores de saída/entrada — corte seco no tempo."}
  end

  defp decision(a, b, _out, _intro), do: choose_by_signal(a, b)

  @automatic ~w(cut fade crossfade echo filter bass_swap brake lowpass)
  @tempo_rules [:tempo_up, :tempo_down, :tempo_gap]
  @tempo_conditions %{
    "brake" => "O freio entra em subidas acima de 13%.",
    "lowpass" => "O filtro descendente entra em quedas acima de 13%.",
    "echo" => "O eco cobre diferenças acima de 8% e de até 13%."
  }

  @doc "The winning rule and the reasons other automatic techniques lost, grouped for the booth."
  @spec options(eff(), eff(), map() | nil, map() | nil) :: map()
  def options(a, b, outro, intro) do
    {rule, type, reason} = decision(a, b, outro, intro)

    alternatives =
      @automatic
      |> List.delete(type)
      |> Enum.map(fn kind -> {kind, rejected(kind, rule, a, b)} end)

    groups =
      for why <- alternatives |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
        %{types: for({kind, ^why} <- alternatives, do: kind), reason: why}
      end

    %{type: type, reason: reason, groups: groups}
  end

  defp rejected(_kind, :missing_marks, _a, _b),
    do: "Faltam marcas de saída ou entrada para posicionar a mistura."

  defp rejected(_kind, :double_tempo, _a, _b),
    do: "Os andamentos estão perto de meio tempo ou tempo dobrado. O Auto priorizou o corte."

  defp rejected("cut", _rule, _a, _b),
    do:
      "Há marcas de entrada e saída. A regra do corte por meio tempo ou tempo dobrado não foi acionada."

  defp rejected(_kind, :unknown_tempo, _a, _b),
    do: "Falta BPM medido em pelo menos uma faixa. O Auto escolheu o fade sem casar o andamento."

  defp rejected(kind, _rule, a, b) when is_map_key(@tempo_conditions, kind) do
    "O BPM varia #{pct(bpm_delta(a.bpm, b.bpm))} neste par. #{@tempo_conditions[kind]}"
  end

  defp rejected(_kind, rule, a, b) when rule in @tempo_rules do
    "A variação de #{pct(bpm_delta(a.bpm, b.bpm))} passou dos 8%. O andamento decidiu antes da energia e da harmonia."
  end

  defp rejected(kind, _rule, a, b) when kind in ["filter", "fade"] do
    case energy_delta(a.energy, b.energy) do
      nil ->
        "Sem as duas medidas de energia, o Auto não escolhe uma subida ou descida por energia."

      delta ->
        direction = if kind == "filter", do: "subida", else: "queda"

        "A energia mudou #{pct(delta)} da escala. Esta técnica pede #{direction} acima de 12 pontos em 100."
    end
  end

  defp rejected(_kind, rule, _a, _b) when rule in [:energy_up, :energy_down],
    do: "Com andamento próximo, a mudança medida de energia decidiu antes da harmonia."

  defp rejected("bass_swap", :unknown_key, _a, _b),
    do:
      "Falta tonalidade válida em uma das faixas. Sem choque harmônico verificado, a troca de graves ficou de fora."

  defp rejected("bass_swap", :harmonic, a, b),
    do:
      "Os tons #{a.camelot} e #{b.camelot} são compatíveis. A troca de graves é reservada ao choque de tons."

  defp rejected("crossfade", :key_clash, a, b),
    do:
      "Os tons #{a.camelot} e #{b.camelot} entram em conflito. A troca de graves teve prioridade."

  @doc "Describes replacing the marked phrase onset on one recording with the onset on the other."
  @spec vocal_reason(String.t()) :: String.t()
  def vocal_reason(phrase), do: "Corte em «#{phrase}» na saída e na entrada."

  defp choose_by_signal(a, b) do
    delta = bpm_delta(a.bpm, b.bpm)

    cond do
      is_nil(delta) ->
        {:unknown_tempo, "fade", "BPM desconhecido — fade entre as faixas."}

      abs(max(a.bpm, b.bpm) / min(a.bpm, b.bpm) - 2) <= 0.06 ->
        {:double_tempo, "cut",
         "Um BPM está perto do dobro do outro. Corte sem sincronizar os andamentos."}

      delta > 0.13 ->
        {:tempo_up, "brake",
         "Salto forte de BPM (#{pct(delta)}) — o freio de vinil marca a virada."}

      delta < -0.13 ->
        {:tempo_down, "lowpass", "Queda forte de BPM (#{pct(delta)}) — afunda a faixa que sai."}

      abs(delta) > 0.08 ->
        {:tempo_gap, "echo", "BPMs diferentes (#{pct(delta)}) — a cauda de eco disfarça o salto."}

      true ->
        choose_close(a, b)
    end
  end

  # BPMs próximos: energia (só quando ambas conhecidas) manda no filtro/fade,
  # senão a harmonia decide entre mix casado e troca de grave.
  defp choose_close(a, b) do
    harm = Mixing.harmony(a.camelot, b.camelot)
    d_energy = energy_delta(a.energy, b.energy)

    cond do
      is_number(d_energy) and d_energy > 0.12 ->
        {:energy_up, "filter", "Subindo a energia com BPM próximo — o filtro abre a entrada."}

      is_number(d_energy) and d_energy < -0.12 ->
        {:energy_down, "fade", "Baixando a energia — fade suave entre as faixas."}

      is_nil(Camelot.wheel_distance(a.camelot, b.camelot)) ->
        {:unknown_key, "crossfade", "Mix casado pelo BPM. Tom desconhecido em uma das faixas."}

      harm >= 0.5 ->
        {:harmonic, "crossfade", "BPMs próximos e tons compatíveis — mix casado no overlap."}

      # Choque de tom detectado (vizinhos distantes na roda Camelot).
      true ->
        {:key_clash, "bass_swap",
         "BPMs próximos, mas tons que brigam — troca de grave evita o choque."}
    end
  end

  # Variação relativa de BPM com sinal: >0 acelera, <0 desacelera.
  defp bpm_delta(a, b) when is_number(a) and is_number(b) and a > 0 and b > 0, do: (b - a) / a
  defp bpm_delta(_a, _b), do: nil

  # Só compara energia quando AMBAS têm o valor real do Soundcharts (mesma escala
  # 0–1, clampeado contra imports fora do intervalo); nil = pular.
  defp energy_delta(a, b) when is_number(a) and is_number(b), do: clamp01(b) - clamp01(a)
  defp energy_delta(_a, _b), do: nil

  defp clamp01(v), do: v |> max(0.0) |> min(1.0)

  defp pct(delta), do: "#{if delta > 0, do: "+", else: ""}#{round(delta * 100)}%"
end
