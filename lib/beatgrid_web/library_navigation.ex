defmodule BeatgridWeb.LibraryNavigation do
  @moduledoc "Canonical, shareable Biblioteca filters and safe return paths for track details."

  alias Beatgrid.Library.Health
  alias Beatgrid.Soundcharts.Camelot

  @text_filters ~w(search artist genre_folder tag)a
  @flag_filters ~w(unclassified gold camelot_compatible any_key)a
  @integer_filters ~w(rating_min rating_max)a
  @number_filters ~w(bpm_min bpm_max energy_min energy_max)a
  @filter_keys @text_filters ++
                 @flag_filters ++
                 @integer_filters ++
                 @number_filters ++ ~w(confidence camelot gain quality_issue problema ref span)a
  @sort_fields ~w(artist folder duration bpm key energy rating loudness confidence state)a
  # `:not_in_library` cannot happen to a row of the Library, which lists present tracks.
  @problems Map.new(Health.problems() -- [:not_in_library], &{Atom.to_string(&1), &1})
  @default_sort {:artist, :asc}

  @doc "Extracts only recognized filters from a URL or current view state."
  def filters(params) do
    for key <- @filter_keys,
        value = normalize(key, Map.get(params, key) || Map.get(params, Atom.to_string(key))),
        not is_nil(value),
        into: %{} do
      {key, value}
    end
    |> canonical_truncated()
    |> canonical_reference()
  end

  # Without a reference its reach means nothing and must not linger in the address.
  defp canonical_reference(%{ref: _id} = filters), do: filters
  defp canonical_reference(filters), do: Map.drop(filters, [:span, :any_key])

  # `quality_issue=truncated` and `problema=truncated` list the same tracks. Pendências
  # is the filter the screens link to; a saved link with the old name still opens.
  defp canonical_truncated(%{quality_issue: "truncated"} = filters)
       when not is_map_key(filters, :problema),
       do: filters |> Map.delete(:quality_issue) |> Map.put(:problema, "truncated")

  defp canonical_truncated(filters), do: filters

  defp normalize(key, value) when key in @text_filters and is_binary(value) do
    if String.trim(value) != "", do: value
  end

  defp normalize(key, value) when key in @flag_filters and value in [true, "true"], do: true
  defp normalize(:confidence, value) when value in ~w(high medium low), do: value
  defp normalize(:gain, "below_target"), do: "below_target"
  defp normalize(:ref, value), do: focus(%{"focus" => value})
  defp normalize(:span, value) when value in ~w(10 16), do: value

  defp normalize(:problema, value) when is_map_key(@problems, value), do: value
  defp normalize(:quality_issue, value) when value in ~w(truncated low_bitrate), do: value

  defp normalize(:camelot, value) when is_binary(value) do
    if Camelot.neighbors(value) != [], do: value
  end

  defp normalize(key, value) when key in @integer_filters and is_integer(value),
    do: normalize(key, Integer.to_string(value))

  defp normalize(key, value) when key in @integer_filters and is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 0..10 -> value
      _ -> nil
    end
  end

  defp normalize(key, value) when key in @number_filters and is_number(value),
    do: normalize(key, to_string(value))

  defp normalize(key, value) when key in @number_filters and is_binary(value) do
    case Float.parse(value) do
      {_n, ""} -> value
      _ -> nil
    end
  end

  defp normalize(_key, _value), do: nil

  @doc """
  The `Beatgrid.Library.Health` problems the `problema` URL parameter accepts, gravest
  first: `/?problema=missing_file` lists the tracks with that problem.
  """
  @spec problems() :: [Health.problem()]
  def problems, do: Health.problems() -- [:not_in_library]

  @doc "The problem a `problema` filter value names, or nil."
  @spec problem(term()) :: Health.problem() | nil
  def problem(value), do: Map.get(@problems, value)

  @doc "Maps a displayed sort field to its whitelisted atom."
  def sort_field(value), do: Enum.find(@sort_fields, &(Atom.to_string(&1) == value))

  def sort(params) do
    case sort_field(params["sort"]) do
      nil -> @default_sort
      field -> {field, if(params["dir"] == "desc", do: :desc, else: :asc)}
    end
  end

  @doc "Presentation mode from route params or a canonical return path."
  def view(%{"view" => "mix"}), do: "mix"
  def view("/?" <> query), do: view(URI.decode_query(query))
  def view(_), do: "collection"

  @doc "A canonical library path carrying all active filters and non-default sorting."
  def path(filters, sort, focus \\ nil, view \\ "collection") do
    entries = filters(filters)

    entries =
      if sort == @default_sort,
        do: entries,
        else: Map.merge(entries, %{sort: elem(sort, 0), dir: elem(sort, 1)})

    entries = if view == "mix", do: Map.put(entries, :view, "mix"), else: entries

    base =
      case Enum.sort(entries) do
        [] -> "/"
        entries -> "/?" <> URI.encode_query(entries)
      end

    if focus, do: focus_path(base, focus), else: base
  end

  @doc "Accepts only the local Library route; strips all unknown and unsafe URL parameters."
  def return_path("/?" <> query) do
    with true <- valid_query?(query),
         params = URI.decode_query(query),
         true <- Enum.all?(params, fn {key, value} -> valid_text?(key) and valid_text?(value) end) do
      path(filters(params), sort(params), focus(params), view(params))
    else
      _ -> "/"
    end
  rescue
    ArgumentError -> "/"
  end

  def return_path(_), do: "/"

  @doc "Accepts only a printed track UUID as a return position (never an offset)."
  def focus(%{"focus" => id}) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  def focus(_params), do: nil

  @doc "Filters and order for a detail opened from this exact row of a canonical Library path."
  def row_filters("/?" <> query, track_id) when is_binary(track_id) do
    params = URI.decode_query(query)
    if focus(params) == track_id, do: Map.put(filters(params), :sort, sort(params))
  end

  def row_filters(_path, _track_id), do: nil

  @doc "Appends a track UUID to an internal, already canonical filter/sort path from path/2."
  def focus_path(base, track_id) do
    # This runs per visible row; external URL validation stays in return_path/1
    # and focus/1 rather than repeatedly parsing the same trusted filter path.
    separator = if base == "/", do: "?", else: "&"
    base <> separator <> URI.encode_query(focus: track_id)
  end

  # The only accepted outer route is the literal `/?`. Raw fragments and
  # invalid query escapes must not become filter values after reconstruction.
  defp valid_query?(query) do
    String.valid?(query) and not Regex.match?(~r/[#\x00-\x20\x7F]|%(?![0-9a-fA-F]{2})/, query)
  end

  defp valid_text?(text), do: String.valid?(text) and not Regex.match?(~r/[\x00-\x1F\x7F]/, text)
end
