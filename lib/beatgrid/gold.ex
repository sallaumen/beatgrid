defmodule Beatgrid.Gold do
  @moduledoc """
  Regra única da marca **Ouro** — a música "foda" por dois eixos opostos:
  *rara* (gema fora do streaming) e *popular* (clássico com muita visualização).

  Eixos:
    * **raro** — estado persistido `gold_status` (`:candidate` no import por
      heurística offline; `:confirmed` quando o Soundcharts não acha; rebaixado a
      `nil` quando acha).
    * **popular** — overlay vivo: `youtube_views >= view_threshold()`, derivado na
      leitura pra que mexer no limiar reavalie tudo sem migração.
    * **manual** — `gold_manual` (true/false) vence os dois.

  Não conhece UI, HTTP nem persistência de faixas: devolve estado e decisões.
  """
  alias Beatgrid.Library.Track
  alias Beatgrid.Settings

  @view_threshold Application.compile_env(:beatgrid, [__MODULE__, :view_threshold], 1_000_000)

  @doc "Limiar de views pra contar como popular (Settings em runtime; default da config)."
  @spec view_threshold() :: integer()
  def view_threshold, do: Settings.get(:gold_view_threshold, @view_threshold)

  @doc "Heurística offline do import: gema rara candidata? (youtube + sem ISRC)."
  @spec candidate?(map() | Track.t()) :: boolean()
  def candidate?(%{source_playlist: "youtube"} = attrs), do: blank?(Map.get(attrs, :tag_isrc))
  def candidate?(_), do: false

  @doc "View count já passa do limiar? (overlay vivo; mesmo limiar do filtro SQL)."
  @spec popular?(Track.t()) :: boolean()
  def popular?(%{youtube_views: v}) when is_integer(v), do: v >= view_threshold()
  def popular?(_), do: false

  @doc "Estado efetivo como booleano — pra quem só precisa saber se é Ouro."
  @spec gold?(Track.t()) :: boolean()
  def gold?(track), do: track |> effective() |> elem(0)

  @doc """
  Estado efetivo + motivo, pra UI. Manual vence; depois popular; depois o eixo raro.
  """
  @spec effective(Track.t()) ::
          {boolean(), :manual | :popular | :raro_confirmado | :raro_candidato | nil}
  def effective(track) do
    cond do
      track.gold_manual == true -> {true, :manual}
      track.gold_manual == false -> {false, nil}
      popular?(track) -> {true, :popular}
      track.gold_status == :confirmed -> {true, :raro_confirmado}
      track.gold_status == :candidate -> {true, :raro_candidato}
      true -> {false, nil}
    end
  end

  @doc """
  Decides the rare-axis transition from a Soundcharts resolution result.
  An existing link stays unchanged; unrelated failures are ignored.
  """
  @spec resolve_transition(term()) :: {:set, nil | :confirmed} | :keep | :ignore
  def resolve_transition({:ok, :already_linked}), do: :keep
  def resolve_transition({:ok, _song}), do: {:set, nil}
  def resolve_transition({:error, :no_match}), do: {:set, :confirmed}
  def resolve_transition(_other), do: :ignore

  @doc "Decides whether to mark a rare candidate when automatic status and manual override are unset."
  @spec candidate_transition(Track.t()) :: {:set, :candidate} | :keep
  def candidate_transition(%Track{gold_status: nil, gold_manual: nil} = track) do
    if candidate?(track), do: {:set, :candidate}, else: :keep
  end

  def candidate_transition(%Track{}), do: :keep

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""
  defp blank?(_), do: false
end
