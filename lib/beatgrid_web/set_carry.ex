defmodule BeatgridWeb.SetCarry do
  @moduledoc "A reading of the two passages the DJ would make by dropping a record or a selection."

  alias Beatgrid.Library
  alias Beatgrid.Sets
  alias BeatgridWeb.UI.Format

  @spec preview(nonempty_list(Sets.entry()), [Sets.Fit.destination()]) :: map()
  def preview([first | _] = block, places) do
    edges = Enum.map([first, List.last(block)], &Library.effective(&1.track))
    missing = missing_reading(edges)

    %{
      ids: Enum.map(block, & &1.track.id),
      title: title(block),
      bpm: if(is_nil(missing), do: hd(edges).bpm),
      summary: missing || summary(places),
      places: Enum.map(places, &reading/1)
    }
  end

  @spec moved(nonempty_list(Sets.entry()), pos_integer()) :: String.t()
  def moved([entry] = block, position),
    do: "#{title(block)} foi da #{entry.position} para a #{position}."

  def moved(block, position), do: "#{title(block)} movidas a partir da posição #{position}."

  defp title([%{track: track}]), do: track.tag_title || track.filename
  defp title(block), do: Format.track_count(length(block))

  defp missing_reading(edges) do
    cond do
      Enum.any?(edges, &(not is_number(&1.bpm) or &1.bpm <= 0)) ->
        "Sem BPM não dá para avaliar o encaixe."

      Enum.any?(edges, &is_nil(&1.camelot)) ->
        "Sem tom não dá para avaliar o encaixe."

      true ->
        nil
    end
  end

  defp reading(%{enters: enters, leaves: leaves} = place) do
    %{
      position: place.position,
      fit: place.fit,
      best: place.best,
      reason: label(place),
      detail: passage("entra", enters) <> " · " <> passage("sai", leaves),
      from_bpm: enters.from.bpm,
      to_bpm: leaves && leaves.into.bpm,
      enters: seam(enters),
      leaves: seam(leaves)
    }
  end

  defp seam(nil), do: nil
  defp seam(%{breather: true}), do: :rest
  defp seam(%{jump: true}), do: :jump
  defp seam(%{from: %{bpm: a}, into: %{bpm: b}}) when is_number(a) and is_number(b), do: :calm
  defp seam(_missing), do: nil

  defp label(place) do
    best = if place.best, do: "melhor da noite"
    [reason(place), best] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  defp reason(%{fit: :good, leaves: nil}), do: "casa na entrada"
  defp reason(%{fit: :good}), do: "casa dos dois lados"

  defp reason(%{fit: :near, eases: delta}) when is_number(delta),
    do: "alivia o salto de #{Format.signed_tempo(round(delta))} BPM"

  defp reason(%{fit: :near}), do: "sem salto, fora do tom"
  defp reason(_place), do: nil

  defp passage("sai", nil), do: "fecha a noite"
  defp passage("entra", %{breather: true}), do: "entra depois do respiro"

  defp passage("sai", %{breather: true, into: %{bpm: bpm}}) when is_number(bpm),
    do: "depois do respiro, #{round(bpm)} BPM"

  defp passage("sai", %{breather: true}), do: "sai para o respiro"

  defp passage(verb, %{from: from, into: into, jump: jump}) do
    relation = Format.key_relation(from.camelot, into.camelot) || "sem tom"
    "#{verb} #{tempo(from.bpm, into.bpm, jump)}, #{relation}"
  end

  defp tempo(from, into, jump) when is_number(from) and is_number(into) do
    delta = round(into - from)

    cond do
      jump -> "com salto de #{Format.signed_tempo(delta)} BPM"
      delta == 0 -> "no mesmo BPM"
      true -> "#{Format.signed_tempo(delta)} BPM"
    end
  end

  defp tempo(_from, _into, _jump), do: "sem BPM"

  defp summary(places) do
    good = Enum.count(places, &(&1.fit == :good))
    near = Enum.count(places, &(&1.fit == :near))
    ending = Enum.any?(places, &(&1.fit == :good and is_nil(&1.leaves)))
    matches = Format.counted(good, "lugar casa", "lugares casam")
    caution = Format.counted(near, "serve", "servem") <> " com ressalva"

    cond do
      good == 0 and near == 0 ->
        "Nenhum lugar casa com ela."

      good == 0 ->
        "Nenhum lugar casa dos dois lados, #{caution}."

      true ->
        how = if ending, do: "sem salto", else: "dos dois lados"
        "#{matches} #{how}" <> if(near > 0, do: ", #{caution}.", else: ".")
    end
  end
end
