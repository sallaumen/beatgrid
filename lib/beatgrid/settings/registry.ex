defmodule Beatgrid.Settings.Registry do
  @moduledoc """
  The declarative catalog of runtime tunables — the single source the Ajustes
  panel renders: key, pt-BR copy, numeric type, valid range and the default
  each owning module falls back to.

  The owners supply the runtime fallbacks. `RegistryTest` pins
  every `default` here against the owner's effective value with no override
  set — the one guard against the two drifting apart.

  The DJ reads and types values the way he says them (`display/2`, `parse/2`):
  a percentage for the 0–1 fractions, a decimal comma, a dotted thousand. The
  stored value keeps its original scale. `impact/2` says what a value catches
  in the library today and `consequence/3` names what saving it changes
  outside the screen; both only read.
  """

  alias Beatgrid.Backup
  alias Beatgrid.Gold
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Loudness
  alias Beatgrid.Organization
  alias Beatgrid.Organization.ClassificationAI
  alias Beatgrid.Sets
  alias Beatgrid.Settings

  @type entry :: %{
          key: atom(),
          label: String.t(),
          description: String.t(),
          type: :integer | :float,
          display: :count | :decimal | :percent,
          min: number(),
          max: number() | nil,
          default: number(),
          unit: String.t() | nil,
          effective: (-> number())
        }

  # The set length the silence example is worked out for.
  @example_set 40

  @doc "Every tunable, in display order."
  @spec all() :: [entry()]
  def all do
    [
      %{
        key: :breather_gap_s,
        label: "Respiro: silêncio entre as músicas",
        description:
          "Silêncio real entre o fim de uma música e o começo da próxima: o momento do abraço e da troca de par.",
        type: :float,
        display: :decimal,
        min: 1.0,
        max: 20.0,
        default: Sets.Breather.default_gap_s(),
        unit: "s",
        effective: &Sets.breather_gap_s/0
      },
      %{
        key: :breather_every,
        label: "Respiro: cadência",
        description:
          "Um respiro a cada N músicas. Vale para todos os sets, na hora. Respiro marcado à mão numa fronteira não muda.",
        type: :integer,
        display: :count,
        min: 2,
        max: 10,
        default: Sets.Breather.default_every(),
        unit: "músicas",
        effective: &Sets.breather_every/0
      },
      %{
        key: :backup_keep,
        label: "Cópias diárias do banco",
        description:
          "Quantas cópias ficam em _Backups/DB. A cada backup, as mais antigas além desse número são apagadas.",
        type: :integer,
        display: :count,
        min: 3,
        max: 60,
        default: 14,
        unit: "cópias",
        effective: &Backup.keep/0
      },
      %{
        key: :target_lufs,
        label: "Alvo de loudness",
        description:
          "Nível que o “Aplicar ganho” busca. Vale para faixas que ainda não receberam ganho. As já ajustadas ficam no nível em que foram gravadas.",
        type: :float,
        display: :decimal,
        min: -18.0,
        max: -8.0,
        default: -14.0,
        unit: "LUFS",
        effective: &Loudness.target_lufs/0
      },
      %{
        key: :gain_tolerance_db,
        label: "Ganho: ignorar diferença menor que",
        description: "Faixa a menos que isso do alvo fica fora da fila do “Aplicar ganho”.",
        type: :float,
        display: :decimal,
        min: Loudness.minimum_gain_tolerance_db(),
        max: 3.0,
        default: 1.0,
        unit: "dB",
        effective: &Loudness.gain_tolerance_db/0
      },
      %{
        key: :gold_view_threshold,
        label: "Selo Ouro: faixa popular a partir de",
        description: "Views no YouTube para a faixa contar como popular no Selo Ouro.",
        type: :integer,
        display: :count,
        min: 0,
        max: nil,
        default: 1_000_000,
        unit: "views",
        effective: &Gold.view_threshold/0
      },
      %{
        key: :instrumental_min,
        label: "Filtro “Menos vozes”: quanto de instrumental",
        description:
          "Mínimo de instrumental para a faixa entrar no filtro “Menos vozes” ao montar um set.",
        type: :float,
        display: :percent,
        min: 0.0,
        max: 1.0,
        default: 0.1,
        unit: "%",
        effective: &Tracks.instrumental_min/0
      },
      %{
        key: :auto_file_confidence,
        label: "Arquivar sem revisão a partir de",
        description:
          "Com essa confiança ou mais, a IA move o arquivo para a pasta sem passar pela Revisão.",
        type: :float,
        display: :percent,
        min: 0.5,
        max: 1.0,
        default: 0.80,
        unit: "% de confiança",
        effective: &ClassificationAI.auto_file_confidence/0
      }
    ]
  end

  @doc "The entry for a CLIENT-supplied key string — nil for anything unknown (no atom conversion)."
  @spec by_param(String.t()) :: entry() | nil
  def by_param(param) when is_binary(param),
    do: Enum.find(all(), &(Atom.to_string(&1.key) == param))

  @doc "True when an override is stored for the key."
  @spec override?(atom()) :: boolean()
  def override?(key), do: Settings.get(key, :__default__) != :__default__

  @doc """
  Parses and validates a user-typed value against the entry's display, type and
  range. Accepts a decimal comma or point; a `:percent` entry is typed as a
  percentage and returned as the stored fraction; a `:count` may carry dotted
  thousands. `:error` for unknown keys, malformed text, or out-of-range values.
  """
  @spec parse(atom(), String.t()) :: {:ok, number()} | :error
  def parse(key, raw) when is_atom(key) and is_binary(raw) do
    with %{} = entry <- Enum.find(all(), &(&1.key == key)),
         {:ok, value} <- parse_number(entry.display, String.trim(raw)),
         true <- in_range?(entry, value) do
      {:ok, value}
    else
      _ -> :error
    end
  end

  defp parse_number(:count, raw) do
    digits =
      if Regex.match?(~r/^\d{1,3}(\.\d{3})+$/, raw), do: String.replace(raw, ".", ""), else: raw

    case Integer.parse(digits) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_number(:decimal, raw) do
    case Float.parse(String.replace(raw, ",", ".")) do
      {f, ""} -> {:ok, f}
      _ -> :error
    end
  end

  defp parse_number(:percent, raw) do
    with {:ok, percent} <- parse_number(:decimal, raw), do: {:ok, percent / 100}
  end

  defp in_range?(%{min: min, max: max}, value),
    do: value >= min and (is_nil(max) or value <= max)

  @doc """
  The value as the DJ reads it and as `parse/2` takes it back unchanged:
  `1.000.000`, `-10,0`, `60` (for the stored fraction 0.6).
  """
  @spec display(
          %{required(:display) => :count | :decimal | :percent, optional(atom()) => any()},
          number()
        ) :: String.t()
  def display(%{display: :count}, value) when is_integer(value), do: thousands(value)

  def display(%{display: :percent}, value) when is_number(value) do
    percent = Float.round(value * 100.0, 6)
    if percent == trunc(percent), do: Integer.to_string(trunc(percent)), else: decimal(percent)
  end

  def display(_entry, value) when is_float(value), do: decimal(value)
  def display(_entry, value), do: to_string(value)

  defp decimal(float), do: float |> Float.to_string() |> String.replace(".", ",")

  defp thousands(int) do
    int
    |> Integer.to_string()
    |> String.replace(~r/\B(?=(\d{3})+$)/, ".")
  end

  @doc "The valid range in display form, for the message an invalid value gets."
  @spec range(entry()) :: String.t()
  def range(%{max: nil} = entry), do: "#{display(entry, entry.min)} ou mais"
  def range(entry), do: "de #{display(entry, entry.min)} a #{display(entry, entry.max)}"

  @doc """
  What `value` catches in the library today, as `{count, sentence}`: the count
  lets the screen compare a draft with the value in effect (nil when the
  sentence does not depend on the value). `nil` for an entry with no such
  reading. Read-only.
  """
  @spec impact(atom(), number()) :: {integer() | nil, String.t()} | nil
  def impact(:instrumental_min, min) do
    %{present: present, analyzed: analyzed, pass: pass} = Tracks.instrumental_counts(min)

    {pass,
     "#{thousands(pass)} de #{thousands(analyzed)} #{plural(analyzed, "faixa", "faixas")} com análise #{plural(pass, "passa", "passam")}; " <>
       "#{thousands(present - analyzed)} sem análise #{plural(present - analyzed, "fica", "ficam")} de fora"}
  end

  def impact(:gold_view_threshold, threshold) do
    %{present: present, with_views: with_views, popular: popular} = Tracks.view_counts(threshold)

    {popular,
     "#{thousands(popular)} #{plural(popular, "faixa popular", "faixas populares")}; " <>
       "#{thousands(present - with_views)} sem contagem de views"}
  end

  def impact(:gain_tolerance_db, tolerance) do
    queued = Loudness.target_reach(Loudness.target_lufs(), tolerance).queued
    {queued, "#{thousands(queued)} #{plural(queued, "faixa", "faixas")} na fila do ganho"}
  end

  def impact(:auto_file_confidence, confidence) do
    pending = Organization.count(status: :pending)
    confident = Organization.count(status: :pending, confidence_min: confidence)

    {confident,
     "#{thousands(confident)} de #{thousands(pending)} #{plural(pending, "sugestão pendente", "sugestões pendentes")} " <>
       "#{plural(confident, "tem", "têm")} essa confiança ou mais"}
  end

  def impact(:backup_keep, _keep) do
    dumps = Backup.list()
    megabytes = round(Enum.sum_by(dumps, & &1.size) / 1_048_576)

    {nil,
     "#{length(dumps)} #{plural(length(dumps), "cópia", "cópias")} em disco, #{thousands(megabytes)} MB"}
  end

  def impact(:breather_every, every) when is_integer(every) and every > 0 do
    %{sets: sets, breathers: breathers} = Sets.breather_census(every)

    {breathers,
     "#{thousands(breathers)} #{plural(breathers, "respiro", "respiros")} em #{thousands(sets)} #{plural(sets, "set", "sets")}"}
  end

  def impact(:breather_gap_s, gap) do
    breathers = div(@example_set - 1, Sets.breather_every())
    silence = display(%{display: :decimal}, Float.round(breathers * gap * 1.0, 1))

    {nil,
     "Num set de #{@example_set} músicas: #{breathers} #{plural(breathers, "respiro", "respiros")}, #{silence} s de silêncio"}
  end

  def impact(_key, _value), do: nil

  @doc """
  What saving `new` over `old` changes outside this screen — sets, files, the
  next gain run — as the sentence the DJ confirms. `nil` when the change stays
  on the screen. Read-only.
  """
  @spec consequence(atom(), number(), number()) :: String.t() | nil
  def consequence(_key, same, same), do: nil

  def consequence(:breather_every, _old, new) do
    case Sets.breather_census(new).sets do
      0 ->
        nil

      sets ->
        "Move os respiros de #{thousands(sets)} #{plural(sets, "set salvo", "sets salvos")}, " <>
          "incluindo o que estiver na cabine. Respiros marcados à mão não mudam."
    end
  end

  def consequence(:backup_keep, _old, new) do
    case length(Backup.list()) - new do
      extra when extra > 0 ->
        "Apaga #{extra} #{plural(extra, "cópia", "cópias")} do banco no próximo backup. " <>
          "#{plural(new, "Fica a", "Ficam as")} #{new} mais #{plural(new, "recente", "recentes")}."

      _ ->
        nil
    end
  end

  def consequence(:auto_file_confidence, old, new) when new < old do
    "Sugestões da IA com #{display(%{display: :percent}, new)} % de confiança ou mais passam a mover " <>
      "arquivos sem passar pela Revisão. Cada lote pode ser desfeito em Revisão."
  end

  def consequence(:target_lufs, _old, new),
    do: gain_run_consequence(Loudness.target_reach(new, Loudness.gain_tolerance_db()).queued)

  def consequence(:gain_tolerance_db, _old, new),
    do: gain_run_consequence(Loudness.target_reach(Loudness.target_lufs(), new).queued)

  def consequence(_key, _old, _new), do: nil

  defp gain_run_consequence(queued) do
    case Loudness.gain_pending_count() do
      ^queued ->
        nil

      current ->
        "O próximo “Aplicar ganho” passa a reescrever #{thousands(queued)} " <>
          "#{plural(queued, "arquivo", "arquivos")} de áudio (hoje #{thousands(current)}). " <>
          "Os originais ficam em _Backups/Gain."
    end
  end

  defp plural(1, one, _many), do: one
  defp plural(_n, _one, many), do: many
end
