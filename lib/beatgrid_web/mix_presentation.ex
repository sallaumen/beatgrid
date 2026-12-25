defmodule BeatgridWeb.MixPresentation do
  @moduledoc "Shared display contract for the recording index and detail."

  use BeatgridWeb, :verified_routes

  alias Beatgrid.Mixes.{Mix, Segment}

  @doc "Whether the recording has a local player and can supply a cut."
  @spec playable?(Mix.t()) :: boolean()
  def playable?(mix), do: is_nil(mix.audio_deleted_at) and is_binary(mix.audio_path)

  @spec recording_query(map()) :: String.t()
  def recording_query(%{"busca" => q}) when is_binary(q), do: String.slice(q, 0, 180)
  def recording_query(_), do: ""

  @spec recording_params(String.t(), boolean()) :: map()
  def recording_params(query, review?) do
    params = if query == "", do: %{}, else: %{busca: query}
    if review?, do: Map.put(params, :revisao, "sem_titulo"), else: params
  end

  @doc "The list filter travels separately from the command to focus an untitled segment."
  @spec detail_params(map()) :: map()
  def detail_params(%{revisao: "sem_titulo"} = origin),
    do: origin |> Map.delete(:revisao) |> Map.put(:lista, "sem_titulo")

  def detail_params(origin), do: origin

  @doc "Only a text query travels between the wanted list and a recording."
  @spec wanted_query(map()) :: String.t()
  def wanted_query(%{"q" => q}) when is_binary(q), do: q
  def wanted_query(_), do: ""

  @spec wanted_path(String.t()) :: String.t()
  def wanted_path(""), do: ~p"/sets-online?aba=buscar"
  def wanted_path(q), do: ~p"/sets-online?aba=buscar&q=#{q}"

  @doc "Recording status copy used by both screens."
  @spec status_label(:downloading | :analyzing | :ready | :failed) :: String.t()
  def status_label(:downloading), do: "Baixando…"
  def status_label(:analyzing), do: "Analisando…"
  def status_label(:ready), do: "Pronto"
  def status_label(:failed), do: "Falhou"

  @doc "Semantic tone for the recording's status badge."
  @spec status_tone(term()) :: String.t()
  def status_tone(:ready), do: "bg-green/10 text-green"
  def status_tone(:failed), do: "bg-coral/10 text-coral"
  def status_tone(_), do: "bg-primary/10 text-primary"

  @doc "Link label for the original recording's source."
  @spec source_link_label(String.t() | nil) :: String.t()
  def source_link_label("youtube"), do: "Abrir no YouTube"
  def source_link_label("soundcloud"), do: "Abrir no SoundCloud"
  def source_link_label(_), do: "Abrir gravação original"

  @doc "Recording time in MM:SS or H:MM:SS; unlike cue times, hours are preserved."
  @spec format_clock(integer() | nil) :: String.t()
  def format_clock(nil), do: "—"

  def format_clock(ms) do
    total = div(ms, 1000)
    h = div(total, 3600)
    m = total |> div(60) |> rem(60)
    s = rem(total, 60)
    if h > 0, do: "#{h}:#{pad(m)}:#{pad(s)}", else: "#{pad(m)}:#{pad(s)}"
  end

  @doc "Whether the DJ still needs to give this segment a title."
  @spec untitled?(Segment.t()) :: boolean()
  def untitled?(%Segment{title: title}), do: is_nil(title) or String.trim(title) == ""

  @typedoc "What the DJ still has to do with a segment. The index and the detail share it."
  @type segment_state :: :untitled | :missing | :in_library

  @states [:untitled, :missing, :in_library]

  @doc "The three situations, in the order both screens list them."
  @spec states() :: [segment_state()]
  def states, do: @states

  @spec segment_state(Segment.t()) :: segment_state()
  def segment_state(%Segment{} = segment) do
    cond do
      segment.matched_track_id -> :in_library
      untitled?(segment) -> :untitled
      true -> :missing
    end
  end

  @spec state_label(segment_state()) :: String.t()
  def state_label(:untitled), do: "Sem título"
  def state_label(:missing), do: "Fora da biblioteca"
  def state_label(:in_library), do: "Na biblioteca"

  @doc "Text tone of a situation: the same three colours as the timeline and the index bar."
  @spec state_tone(segment_state()) :: String.t()
  def state_tone(:untitled), do: "text-amber"
  def state_tone(:missing), do: "text-primary"
  def state_tone(:in_library), do: "text-green"

  @doc "Fill of a situation in the timeline, the filter swatch and the index bar."
  @spec state_fill(segment_state()) :: String.t()
  def state_fill(:untitled), do: "bg-amber/80"
  def state_fill(:missing), do: "bg-primary/50"
  def state_fill(:in_library), do: "bg-green/70"

  @doc "Glyph of a situation, so colour is never the only cue."
  @spec state_glyph(segment_state()) :: String.t()
  def state_glyph(:untitled), do: "hero-minus-circle-mini"
  def state_glyph(:missing), do: "hero-arrow-down-tray-mini"
  def state_glyph(:in_library), do: "hero-check-circle-mini"

  @doc "The `?situacao=` value of a situation, and back. Unknown values are no filter."
  @spec state_param(segment_state()) :: String.t()
  def state_param(:untitled), do: "sem_titulo"
  def state_param(:missing), do: "fora"
  def state_param(:in_library), do: "biblioteca"

  @spec state_from_param(term()) :: segment_state() | nil
  def state_from_param(param), do: Enum.find(@states, &(state_param(&1) == param))

  @spec state_counts([Segment.t()]) :: %{segment_state() => non_neg_integer()}
  def state_counts(segments) do
    Map.merge(Map.new(@states, &{&1, 0}), Enum.frequencies_by(segments, &segment_state/1))
  end

  @doc """
  AudD spend for a recording. `fresh` and `repeat` are exactly the segments a
  batch click queries: unnamed and never queried, unnamed and already paid for.
  """
  @spec audd_counts([Segment.t()]) :: %{
          consulted: non_neg_integer(),
          named: non_neg_integer(),
          no_result: non_neg_integer(),
          fresh: non_neg_integer(),
          repeat: non_neg_integer()
        }
  def audd_counts(segments) do
    consulted = Enum.filter(segments, & &1.audd_attempted_at)
    named = Enum.count(consulted, &(&1.name_source == :fingerprint))
    unnamed = Enum.reject(segments, &Segment.named?/1)
    repeat = Enum.count(unnamed, & &1.audd_attempted_at)

    %{
      consulted: length(consulted),
      named: named,
      no_result: length(consulted) - named,
      fresh: length(unnamed) - repeat,
      repeat: repeat
    }
  end

  @doc "A signed BPM change as a pt-BR measurement (`−30,8`), or nil when there is none."
  @spec bpm_delta_label(float() | nil) :: String.t() | nil
  def bpm_delta_label(delta) when is_nil(delta) or delta == 0, do: nil

  def bpm_delta_label(delta) do
    sign = if delta > 0, do: "+", else: "−"
    sign <> (delta |> abs() |> :erlang.float_to_binary(decimals: 1) |> String.replace(".", ","))
  end

  @doc "Rounded percentage of matched segments, or nil when the recording has no segments."
  @spec coverage_percent([Segment.t()]) :: 0..100 | nil
  def coverage_percent([]), do: nil

  def coverage_percent(segments),
    do: round(Enum.count(segments, & &1.matched_track_id) / length(segments) * 100)

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
