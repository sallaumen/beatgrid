defmodule BeatgridWeb.UI.Format do
  @moduledoc """
  Pure display formatters: token colors, labels and value formatting shared by
  every screen. No markup here — function components live in `BeatgridWeb.UI`.
  Colors come from the Claude Design handoff (DESIGN_TOKENS.md).
  """

  alias Beatgrid.Library.GenreFolders
  alias Beatgrid.Soundcharts.Camelot

  @folder_colors %{
    "mpb" => "#8b7bf0",
    "forro" => "#ffb020",
    "forro_classico" => "#e08e00",
    "forro_roots" => "#ff8d97",
    "forro_in_the_light" => "#2d9cff",
    "forro_psicodelico" => "#5ad1a0",
    "forro_mpb" => "#c08bf0"
  }

  @folder_labels %{
    "mpb" => "MPB",
    "forro" => "Forró",
    "forro_classico" => "Forró Clássico",
    "forro_roots" => "Forró Roots",
    "forro_in_the_light" => "Forró In The Light",
    "forro_psicodelico" => "Forró Psicodélico",
    "forro_mpb" => "Forró MPB"
  }

  @cover_palette ~w(#6c5ce7 #8b7bf0 #ffb020 #e08e00 #5ad1a0 #2d9cff #ff8d97 #c08bf0)

  @doc """
  Hex color for a genre folder key or a folder already loaded by the caller.
  Loaded folders use their own color without reading the global cache; seeded
  colors and neutral gray remain the defaults. Keys keep the cached hot path.
  """
  def folder_color(%{color: color}) when is_binary(color) and color != "", do: color
  def folder_color(%{key: key}), do: @folder_colors[key] || "#9498a6"
  def folder_color(key), do: @folder_colors[key] || db_color(key)

  @doc """
  Human label for a genre folder key. Seeded keys hit the hardcoded fast path;
  dynamic folders fall back to their `display_name` (the key itself if not found).
  """
  def folder_label(nil), do: "—"
  def folder_label(key), do: @folder_labels[key] || db_label(key)

  # Per-row hot path (badges in the library / rec-set / console lists): reads the
  # cached folder map, never the DB.
  defp db_color(key) do
    case GenreFolders.by_key()[key] do
      %{color: color} when is_binary(color) and color != "" -> color
      _ -> "#9498a6"
    end
  end

  defp db_label(key) do
    case GenreFolders.by_key()[key] do
      %{display_name: name} when is_binary(name) and name != "" -> name
      _ -> key
    end
  end

  @doc "Album-art URL for a track — only when the match is trusted (art) and not low-confidence."
  def cover_src(%{
        soundcharts_song: %{image_url: url},
        sc_art_trusted: trusted,
        sc_match_confidence: conf
      })
      when is_binary(url) and url != "" and trusted != false and conf != :low,
      do: url

  def cover_src(_track), do: nil

  @doc "Hex color for a rating 0–10."
  def rating_color(n) when is_integer(n) and n >= 9, do: "#8b7bf0"
  def rating_color(n) when is_integer(n) and n >= 7, do: "#5ad1a0"
  def rating_color(n) when is_integer(n) and n >= 5, do: "#ffb020"
  def rating_color(n) when is_integer(n) and n >= 0, do: "#ff5d6c"
  def rating_color(_), do: "#7d818c"

  @doc "Hex color for a Camelot code (major B = amber, minor A = amber-deep)."
  def camelot_color(code) when is_binary(code) do
    if String.ends_with?(code, "B"), do: "#ffb020", else: "#e08e00"
  end

  def camelot_color(_), do: "#7d818c"

  @doc "Hex color for a match-confidence level."
  def confidence_color(:high), do: "#5ad1a0"
  def confidence_color(:medium), do: "#ffb020"
  def confidence_color(:low), do: "#ff5d6c"
  def confidence_color(_), do: "#7d818c"

  def confidence_label(:high), do: "ALTA"
  def confidence_label(:medium), do: "MÉDIA"
  def confidence_label(:low), do: "BAIXA"
  def confidence_label(_), do: "SEM MATCH"

  @doc "Short transition name used by the set editor and DJ console."
  @spec transition_label(String.t() | nil) :: String.t()
  def transition_label(nil), do: "SEQ"
  def transition_label("cut"), do: "CORTE"
  def transition_label("fade"), do: "FADE"
  def transition_label("crossfade"), do: "XFADE"
  def transition_label("echo"), do: "ECO"
  def transition_label("filter"), do: "FILTRO"
  def transition_label("bass_swap"), do: "GRAVE"
  def transition_label("brake"), do: "FREIO"
  def transition_label("lowpass"), do: "AFUNDA"
  def transition_label("scratch_cut"), do: "RASGO"
  def transition_label("chirp"), do: "CHIRP"
  def transition_label("transform"), do: "TRANSF"
  def transition_label("scribble"), do: "RISCA"
  def transition_label("spinback"), do: "REBOBINA"
  def transition_label(_type), do: "SEQ"

  @doc """
  A measure with the decimal comma, as Ajustes shows and reads it: `-14,2`, or
  `0,90` with two places (em dash when unmeasured).
  """
  @spec format_decimal(number() | nil, 0..15) :: String.t()
  def format_decimal(value, places \\ 1)
  def format_decimal(nil, _places), do: "—"

  def format_decimal(value, places) do
    (value * 1.0)
    |> Float.round(places)
    |> :erlang.float_to_binary(decimals: places)
    |> String.replace(".", ",")
  end

  @doc "Integrated loudness for display, e.g. -14,2 LUFS (an em dash when unmeasured)."
  def format_lufs(nil), do: "—"
  def format_lufs(lufs), do: "#{format_decimal(lufs)} LUFS"

  @doc "Suggested gain with an explicit sign, e.g. +2,1 dB or -3,0 dB (em dash when unmeasured)."
  def format_gain(nil), do: "—"

  def format_gain(gain) do
    case Float.round(gain, 1) do
      r when r > 0 -> "+#{format_decimal(r)} dB"
      r when r == 0.0 -> "0,0 dB"
      r -> "#{format_decimal(r)} dB"
    end
  end

  @doc "Contagem de views pra exibição (pt-BR): 2,3 mi · 12 mil · 950 · — quando nil."
  def format_views(nil), do: "—"
  def format_views(v) when v >= 1_000_000, do: "#{format_decimal(v / 1_000_000)} mi"
  def format_views(v) when v >= 1_000, do: "#{div(v, 1_000)} mil"
  def format_views(v), do: Integer.to_string(v)

  @doc "Idade da publicação no YouTube em texto (há N anos · este ano · — quando nil)."
  def format_age(nil), do: "—"

  def format_age(%Date{} = date) do
    case div(Date.diff(Date.utc_today(), date), 365) do
      y when y >= 1 -> "há #{y} #{if y == 1, do: "ano", else: "anos"}"
      _ -> "este ano"
    end
  end

  @doc "A count with its noun in the right number: `1 faixa`, `2 faixas`."
  @spec counted(integer(), String.t(), String.t()) :: String.t()
  def counted(1, one, _many), do: "1 #{one}"
  def counted(count, _one, many), do: "#{count} #{many}"

  @doc "A count of tracks: `1 faixa`, `2 faixas`."
  @spec track_count(integer()) :: String.t()
  def track_count(count), do: counted(count, "faixa", "faixas")

  @doc """
  The outcome of a batch move: `3 faixas movidas. 2 ficaram onde estavam.` "Failed"
  covers a track already in the folder as well as a real disk error, so the text
  states what happened without guessing why.
  """
  @spec moved_label(non_neg_integer(), non_neg_integer()) :: String.t()
  def moved_label(moved, failed), do: moved(moved) <> left_behind(failed)

  defp moved(0), do: "Nada foi movido."
  defp moved(1), do: "1 faixa movida."
  defp moved(n), do: "#{n} faixas movidas."

  defp left_behind(0), do: ""
  defp left_behind(1), do: " 1 ficou onde estava."
  defp left_behind(n), do: " #{n} ficaram onde estavam."

  @doc """
  A stored UTC instant on the wall clock of the machine running Beatgrid, which
  is the DJ's own. Every screen stamps time through this, never with "UTC".
  """
  # shortcut: reads the operating system's zone, so it follows the server, not
  # the browser; move to a tz database if another machine ever opens the app.
  @spec local_time(DateTime.t() | NaiveDateTime.t(), String.t()) :: String.t()
  def local_time(at, format \\ "%d/%m %H:%M") do
    at
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
    |> Calendar.strftime(format)
  end

  @doc "Formats milliseconds as `m:ss` (cue-point display)."
  @spec format_ms(integer() | any()) :: String.t()
  def format_ms(ms) when is_integer(ms) do
    total = div(ms, 1000)
    "#{div(total, 60)}:#{String.pad_leading(Integer.to_string(rem(total, 60)), 2, "0")}"
  end

  def format_ms(_ms), do: "0:00"

  @doc "Formats an editable position without discarding source milliseconds."
  @spec timecode(non_neg_integer()) :: String.t()
  def timecode(ms) do
    fraction = ms |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    "#{format_ms(ms)},#{fraction}"
  end

  @doc "Reads a typed position such as `0:37,250` (the inverse of `timecode/1`); `nil` when malformed."
  @spec parse_timecode(term()) :: non_neg_integer() | nil
  def parse_timecode(text) when is_binary(text) and byte_size(text) <= 12 do
    case Regex.run(~r/\A(\d{1,3}):([0-5]\d)(?:[,.](\d{1,3}))?\z/, String.trim(text),
           capture: :all_but_first
         ) do
      [min, sec | rest] ->
        frac = rest |> List.first("") |> String.pad_trailing(3, "0")
        (String.to_integer(min) * 60 + String.to_integer(sec)) * 1000 + String.to_integer(frac)

      _ ->
        nil
    end
  end

  def parse_timecode(_text), do: nil

  @doc """
  Effective BPM for display — manual override, then Soundcharts, then detected
  (the `Library.effective/1` precedence; requires `:soundcharts_song` preloaded).
  Every screen must render THIS, never a hand-rolled fallback chain: the REC SET
  once skipped the manual clause and showed stale values for corrected tracks.
  """
  @spec effective_bpm(Beatgrid.Library.Track.t() | any()) :: integer() | String.t()
  def effective_bpm(%Beatgrid.Library.Track{} = track) do
    case Beatgrid.Library.effective(track).bpm do
      bpm when is_number(bpm) -> round(bpm)
      _missing -> "—"
    end
  end

  def effective_bpm(_track), do: "—"

  @doc "Effective Camelot key for display — same precedence as `effective_bpm/1`."
  @spec effective_camelot(Beatgrid.Library.Track.t() | any()) :: String.t() | nil
  def effective_camelot(%Beatgrid.Library.Track{} = track),
    do: Beatgrid.Library.effective(track).camelot

  def effective_camelot(_track), do: nil

  @doc "Whole BPM relative to another recording, with the direction of change."
  @spec signed_tempo(integer()) :: String.t()
  def signed_tempo(0), do: "0"
  def signed_tempo(n) when n > 0, do: "+#{n}"
  def signed_tempo(n), do: "−#{abs(n)}"

  @doc "The Camelot relationship as it appears in Mixagem and the running order."
  @spec key_relation(String.t() | nil, String.t() | nil) :: String.t() | nil
  def key_relation(nil, _key), do: nil
  def key_relation(_reference, nil), do: "sem tom"
  def key_relation(key, key), do: "mesmo tom"

  def key_relation(reference, key) do
    cond do
      not Camelot.compatible?(reference, key) -> "fora do tom"
      Camelot.wheel_distance(reference, key) == 0 -> "relativo"
      true -> "vizinho"
    end
  end

  @doc "1–2 uppercase initials from an artist name (♪ when blank) — the cover placeholder text."
  def initials(nil), do: "♪"
  def initials(""), do: "♪"

  def initials(artist) do
    artist
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join("", &String.first/1)
    |> String.upcase()
  end

  @doc "A stable two-color gradient `{a, b}` for a seed (artist) — the cover placeholder background."
  def cover_gradient(seed) do
    hash = :erlang.phash2(seed || "♪", length(@cover_palette))
    a = Enum.at(@cover_palette, hash)
    b = Enum.at(@cover_palette, rem(hash + 3, length(@cover_palette)))
    {a, b}
  end
end
