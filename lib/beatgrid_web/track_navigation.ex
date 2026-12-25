defmodule BeatgridWeb.TrackNavigation do
  @moduledoc "Shareable task context for track details, limited to known application routes."
  use BeatgridWeb, :verified_routes

  alias BeatgridWeb.LibraryNavigation

  @review_tabs ~w(renames classifications auditoria)
  @dedup_types ~w(exact_hash fuzzy_meta near_meta title_duration import_meta tagged obvious)a
  @availability ~w(all decide only fixes duplicate unknown ready missing)
  @sections ~w(track-prepare track-file track-edit track-curation track-markers track-loudness track-analysis track-origin track-versions track-next track-matches)

  def from_review(track_id, tab),
    do: ~p"/track/#{track_id}?#{%{"from" => "review", "aba" => to_string(tab)}}"

  def from_imports(track_id, source, batch \\ nil) do
    query = import_query(if(source == :local, do: "local"), batch)
    ~p"/track/#{track_id}?#{Map.put(query, "from", "imports")}"
  end

  def from_rescue(track_id, query, availability, damaged \\ "") do
    params = rescue_query(query, availability, damaged) |> Map.put("from", "rescue")
    ~p"/track/#{track_id}?#{params}"
  end

  def from_genres(track_id), do: ~p"/track/#{track_id}?from=genres"

  def from_dedup(track_id, query \\ "", filter \\ nil) do
    params = Map.put(dedup_query(query, filter), "from", "dedup")
    ~p"/track/#{track_id}?#{params}"
  end

  def from_recording(track_id, mix_id),
    do: ~p"/track/#{track_id}?from=recording&mix_id=#{mix_id}"

  @doc "Only recognized, local task origins can supply a return destination."
  def origin(%{"from" => "review", "aba" => tab}) when tab in @review_tabs do
    context(~p"/revisao?aba=#{tab}", "Voltar à revisão", :revisao, %{
      "from" => "review",
      "aba" => tab
    })
  end

  def origin(%{"from" => "imports"} = params) do
    query = import_query(params["origem"], params["lote"])

    context(
      ~p"/importados?#{query}",
      "Voltar às importações",
      :importados,
      Map.put(query, "from", "imports")
    )
  end

  def origin(%{"from" => "rescue"} = params) do
    %{query: query, availability: availability, damaged_query: damaged} = rescue_filters(params)

    context(
      rescue_path(query, availability, damaged),
      "Voltar à recuperação",
      :resgate,
      Map.put(rescue_query(query, availability, damaged), "from", "rescue")
    )
  end

  def origin(%{"from" => "genres"} = params) do
    path =
      case Ecto.UUID.cast(params["id"]) do
        {:ok, id} -> ~p"/generos?pasta=_inbox&faixa=#{id}"
        :error -> ~p"/generos?pasta=_inbox"
      end

    context(path, "Voltar às faixas sem gênero", :generos, %{"from" => "genres"})
  end

  def origin(%{"from" => "dedup"} = params) do
    %{query: query, filter: filter} = dedup_filters(params)

    context(
      dedup_path(query, filter),
      "Voltar às duplicatas",
      :dedup,
      Map.put(dedup_query(query, filter), "from", "dedup")
    )
  end

  def origin(%{"from" => "recording", "mix_id" => mix_id}) do
    case Ecto.UUID.cast(mix_id) do
      {:ok, id} ->
        context(~p"/sets-online/#{id}", "Voltar à gravação", :mixes, %{
          "from" => "recording",
          "mix_id" => id
        })

      :error ->
        nil
    end
  end

  def origin(_params), do: nil

  @doc "Rebuilds a set proposal from the recording and a known detail context."
  def proposal_query(track_id, params) do
    context =
      case {Ecto.UUID.cast(params["set_id"]), origin(params)} do
        {{:ok, id}, _} -> %{"set_id" => id}
        {_, %{params: context}} -> context
        _ -> library_query(params["library"])
      end

    query = Map.put(context, "track_id", track_id)

    case params["section"] do
      section when section in @sections -> Map.put(query, "section", section)
      _ -> query
    end
  end

  # An explicit root is the origin of a bookmarked sheet. An absent library
  # parameter keeps legacy set proposals pointing back to the chosen set.
  defp library_query("/"), do: %{"library" => "/"}

  defp library_query(raw) do
    case LibraryNavigation.return_path(raw) do
      "/" -> %{}
      path -> %{"library" => path}
    end
  end

  @doc "Returns to the recording that started the proposal, or the chosen set for a plain link."
  def proposal_detail_path(%{"track_id" => id} = query, set) do
    context = Map.drop(query, ["track_id", "section"])

    path =
      cond do
        context == %{"library" => "/"} -> ~p"/track/#{id}"
        map_size(context) > 0 -> ~p"/track/#{id}?#{context}"
        set -> ~p"/track/#{id}?set_id=#{set.id}"
        true -> ~p"/track/#{id}"
      end

    if section = query["section"], do: path <> "#" <> section, else: path
  end

  def dedup_filters(params) do
    %{
      query: params["q"] |> normalize_query() |> String.slice(0, 180),
      filter: Enum.find(@dedup_types, &(Atom.to_string(&1) == params["tipo"]))
    }
  end

  def dedup_path(query, filter), do: ~p"/dedup?#{dedup_query(query, filter)}"

  defp dedup_query(query, filter) do
    params = if query == "", do: %{}, else: %{"q" => query}
    if filter in @dedup_types, do: Map.put(params, "tipo", Atom.to_string(filter)), else: params
  end

  def rescue_filters(params) do
    %{
      query: normalize_query(params["query"]),
      availability: normalize_availability(params["availability"]),
      damaged_query: normalize_query(params["damaged"])
    }
  end

  def rescue_path(query, availability, damaged \\ ""),
    do: ~p"/resgate?#{rescue_query(query, availability, damaged)}"

  defp rescue_query(query, availability, damaged) do
    query = normalize_query(query)
    availability = normalize_availability(availability)
    params = if query == "", do: %{}, else: %{"query" => query}

    params =
      if availability == "all", do: params, else: Map.put(params, "availability", availability)

    case normalize_query(damaged) do
      "" -> params
      value -> Map.put(params, "damaged", value)
    end
  end

  defp normalize_query(value) when is_binary(value) do
    if String.valid?(value) and String.trim(value) != "", do: value, else: ""
  end

  defp normalize_query(_value), do: ""

  defp normalize_availability(value) when value in @availability, do: value
  defp normalize_availability(_value), do: "all"

  defp import_query(source, batch) do
    params = if source == "local", do: %{"origem" => "local"}, else: %{}

    case Ecto.UUID.cast(batch) do
      {:ok, id} -> Map.put(params, "lote", id)
      :error -> params
    end
  end

  defp context(path, label, active, params),
    do: %{path: path, label: label, active: active, set: nil, params: params}
end
