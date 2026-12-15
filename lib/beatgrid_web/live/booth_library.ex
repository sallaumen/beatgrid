defmodule BeatgridWeb.BoothLibrary do
  @moduledoc """
  Library browser for the booth. Only the server chooses offsets. Page buttons
  replace the window, scrolling retains up to three pages around the DJ.
  """
  alias Beatgrid.Library.Tracks

  @size 50
  @sorts [
    artist: "Artista",
    title: "Título",
    bpm: "BPM",
    key: "Tom",
    rating: "Nota",
    duration: "Duração",
    added: "Inclusão"
  ]
  @fields ~w(genre_folder bpm_min bpm_max rating_min camelot)a
  defstruct tracks: [],
            query: "",
            filters: %{},
            sort: :artist,
            dir: :asc,
            total: 0,
            start: 0,
            offset: 0,
            revision: 0,
            action: "replace"

  def sorts, do: @sorts
  def page(state), do: div(state.offset, @size) + 1
  def pages(state), do: max(1, div(state.total + @size - 1, @size))

  def search(state, params) do
    sort = Enum.find(Keyword.keys(@sorts), :artist, &(to_string(&1) == params["sort"]))

    filters =
      for key <- @fields, value = valid(key, params[to_string(key)]), into: %{}, do: {key, value}

    query = if is_binary(params["q"]), do: params["q"], else: ""
    replace(%{state | query: query, sort: sort, filters: filters})
  end

  def active_filters(state) do
    for field <- @fields, value = state.filters[field], do: {field, value}
  end

  # A delayed click must not remove a newly selected value for the same field.
  def remove_filter(state, %{"field" => field, "current" => current}) do
    key =
      Enum.find_value(active_filters(state), fn {key, value} ->
        if to_string(key) == field and to_string(value) == current, do: key
      end)

    if key, do: replace(%{state | filters: Map.delete(state.filters, key)})
  end

  def remove_filter(_, _), do: nil

  def clear(state), do: replace(%{state | query: ""})
  def reset(state), do: replace(%{state | filters: %{}})
  def reverse(state), do: replace(%{state | dir: if(state.dir == :asc, do: :desc, else: :asc)})

  def inverted?(%{filters: %{bpm_min: lo, bpm_max: hi}}), do: lo > hi
  def inverted?(_), do: false

  def swap_bpm(state) do
    if inverted?(state) do
      filters = state.filters
      replace(%{state | filters: %{filters | bpm_min: filters.bpm_max, bpm_max: filters.bpm_min}})
    end
  end

  defp valid(:genre_folder, key) when is_binary(key) and byte_size(key) in 1..256, do: key

  defp valid(:camelot, key) when is_binary(key),
    do: if(key =~ ~r/\A(?:[1-9]|1[0-2])[AB]\z/, do: key)

  defp valid(field, value)
       when field in [:bpm_min, :bpm_max, :rating_min] and is_binary(value) and
              byte_size(value) in 1..3 do
    max = if field == :rating_min, do: 10, else: 999

    case Integer.parse(value) do
      {n, ""} when n >= 1 and n <= max -> n
      _ -> nil
    end
  end

  defp valid(_, _), do: nil

  defp replace(state), do: fetch(state, 0, "replace")

  def navigate(state, %{"action" => action, "revision" => revision}) do
    offset =
      case action do
        "prev" -> state.offset - @size
        "next" -> state.offset + @size
        "up" -> state.start - @size
        "down" -> state.start + length(state.tracks)
        _ -> -1
      end

    if revision == to_string(state.revision) and offset >= 0 and offset < state.total do
      fetch(state, offset, action)
    end
  end

  def navigate(_, _), do: nil

  defp fetch(state, offset, action) do
    filters =
      Map.merge(state.filters, %{
        search: state.query,
        lyrics: state.query != "",
        sort: {state.sort, state.dir},
        limit: @size,
        offset: offset
      })

    %{tracks: rows, total: total} =
      if inverted?(state), do: %{tracks: [], total: 0}, else: Tracks.library_page(filters)

    # If a recording disappeared or moved across the boundary, a fresh page
    # avoids duplicate DOM ids and a permanently unreachable last page.
    cond do
      rows == [] and offset > 0 ->
        replace(state)

      action in ["up", "down"] and (total != state.total or overlap?(state.tracks, rows)) ->
        fetch(state, offset, "replace")

      true ->
        {start, tracks} = window(state, rows, offset, action)

        %{
          state
          | tracks: tracks,
            offset: offset,
            start: start,
            total: total,
            revision: state.revision + 1,
            action: action
        }
    end
  end

  defp overlap?(old, rows),
    do: not MapSet.disjoint?(MapSet.new(old, & &1.id), MapSet.new(rows, & &1.id))

  defp window(state, rows, offset, "down") do
    kept = Enum.take(state.tracks, -2 * @size)
    {offset - length(kept), kept ++ rows}
  end

  defp window(state, rows, offset, "up"), do: {offset, rows ++ Enum.take(state.tracks, 2 * @size)}
  defp window(_, rows, offset, _), do: {offset, rows}
end
