# Read only COPY data. No SQL interpreter, network, temporary export or running Repo.
# Match the runtime-specific build path in mix.exs. Prefer the installed
# application's modules. A disposable test checkout only has a test build.
runtime = "elixir-#{System.version()}-otp-#{System.otp_release()}"
build = Path.expand("../../_build/" <> runtime, __DIR__)

lib =
  Enum.find([Path.join(build, "dev/lib"), Path.join(build, "test/lib")], fn path ->
    File.regular?(Path.join(path, "beatgrid/ebin/Elixir.Beatgrid.Mixing.beam"))
  end)

lib |> Path.join("*/ebin") |> Path.wildcard() |> Code.prepend_paths()

unless Code.ensure_loaded?(Beatgrid.NextChoice) do
  Code.require_file("../../test/support/next_choice.ex", __DIR__)
end

defmodule ChoiceArchive do
  alias Beatgrid.{Cli, Mixing, NextChoice}
  alias Beatgrid.Library.Track
  alias Beatgrid.Soundcharts.Song

  @columns %{
    "tracks" => ~w(id status integrity_status quality_issues content_sha256 genre_folder rating
                  bpm_manual bpm_detected camelot_manual camelot_detected soundcharts_song_id),
    "soundcharts_songs" => ~w(id camelot tempo_bpm energy),
    "rec_sets" => ~w(id target_style),
    "rec_set_tracks" => ~w(rec_set_id track_id position),
    "playlist_imports" => ~w(set_id)
  }

  def read(path) do
    true = File.regular?(path)

    args =
      ~w(--data-only --schema=public --file=-) ++
        Enum.map(Map.keys(@columns), &("--table=" <> &1)) ++ ["--", Path.expand(path)]

    {:ok, {{"", nil, tables}, 0}} =
      Cli.reduce_command("pg_restore", args, 600_000, {"", nil, %{}}, &chunk/2,
        stderr_to_stdout: true
      )

    true = Map.keys(tables) |> Enum.sort() == Enum.sort(Map.keys(@columns))
    tables
  end

  defp chunk(bytes, {tail, copy, tables}) do
    [tail | lines] = (tail <> bytes) |> :binary.split("\n", [:global]) |> Enum.reverse()
    {copy, tables} = Enum.reduce(Enum.reverse(lines), {copy, tables}, &line/2)
    {tail, copy, tables}
  end

  defp line("COPY public." <> header, {nil, tables}) do
    [name, rest] = String.split(header, " (", parts: 2)
    true = String.ends_with?(rest, ") FROM stdin;")
    false = Map.has_key?(tables, name)
    cols = rest |> String.trim_trailing(") FROM stdin;") |> String.split(", ")
    cols = Enum.map(cols, &String.trim(&1, "\""))
    wanted = Map.fetch!(@columns, name)
    indexes = Enum.map(wanted, fn field -> {field, Enum.find_index(cols, &(&1 == field))} end)
    {{name, indexes, length(cols)}, Map.put(tables, name, [])}
  end

  defp line(_, {nil, tables}), do: {nil, tables}
  defp line("\\.", {_, tables}), do: {nil, tables}

  defp line(row, {{name, indexes, size} = copy, tables}) do
    values = row |> :binary.split("\t", [:global]) |> List.to_tuple()
    ^size = tuple_size(values)

    data =
      Map.new(indexes, fn {field, i} ->
        value = elem(values, i)
        {field, if(value != "\\N", do: :binary.copy(value))}
      end)

    {copy, Map.update!(tables, name, &[data | &1])}
  end

  defp number(nil), do: nil

  defp number(text) do
    {value, ""} = Float.parse(text)
    value
  end

  defp catalogue(tables) do
    songs =
      Map.new(tables["soundcharts_songs"], fn row ->
        {row["id"],
         %Song{
           camelot: row["camelot"],
           tempo_bpm: number(row["tempo_bpm"]),
           energy: number(row["energy"])
         }}
      end)

    # Same default eligibility as TrackQuery.mixing_candidates/2. Keep unavailable
    # recordings as possible historical answers, never as candidates.
    Enum.reduce(tables["tracks"], {%{}, []}, fn row, {tracks, pool} ->
      song = row["soundcharts_song_id"] && Map.fetch!(songs, row["soundcharts_song_id"])

      track = %Track{
        id: row["id"],
        content_sha256: row["content_sha256"],
        genre_folder: row["genre_folder"],
        rating: row["rating"] && String.to_integer(row["rating"]),
        soundcharts_song: song,
        bpm_manual: number(row["bpm_manual"]),
        bpm_detected: number(row["bpm_detected"]),
        camelot_manual: row["camelot_manual"],
        camelot_detected: row["camelot_detected"]
      }

      eligible =
        row["status"] == "present" and
          row["integrity_status"] not in [nil, "missing_file", "corrupt"] and
          is_binary(row["quality_issues"]) and
          not String.contains?(row["quality_issues"], "corrupt") and
          Enum.any?([
            song,
            track.bpm_manual,
            track.bpm_detected,
            track.camelot_manual,
            track.camelot_detected
          ])

      {Map.put(tracks, track.id, track), if(eligible, do: [track | pool], else: pool)}
    end)
  end

  defp replay([first | rest], pool, style) do
    {rows, _} =
      Enum.map_reduce(rest, {first, []}, fn answer, {prev, seen} ->
        prefix = [prev.id | seen]

        ranking =
          Mixing.rank_recordings(pool,
            prev: prev,
            target_style: style,
            exclude: prefix,
            limit: length(pool)
          )

        {NextChoice.credit(ranking, answer), {answer, prefix}}
      end)

    {length(rows), NextChoice.mean(rows)}
  end

  defp select(sets, []), do: sets

  defp select(sets, addresses) do
    selected =
      Enum.map(addresses, fn address ->
        [_, id] = Regex.run(~r{^(?:https?://[^/]+)?/set/([a-f0-9-]+)/*$}, address)
        id
      end)
      |> MapSet.new()

    matches = Enum.filter(sets, &MapSet.member?(selected, &1["id"]))
    true = length(matches) == MapSet.size(selected)
    matches
  end

  def measure(tables, addresses) do
    {tracks, pool} = catalogue(tables)
    imported = MapSet.new(tables["playlist_imports"], & &1["set_id"])
    entries = Enum.group_by(tables["rec_set_tracks"], & &1["rec_set_id"])

    sets =
      tables["rec_sets"] |> Enum.reject(&MapSet.member?(imported, &1["id"])) |> select(addresses)

    results =
      for set <- sets, members = Map.get(entries, set["id"], []), length(members) > 1 do
        order =
          members
          |> Enum.sort_by(&String.to_integer(&1["position"]))
          |> Enum.map(&Map.fetch!(tracks, &1["track_id"]))

        replay(order, pool, set["target_style"])
      end

    true = addresses == [] or length(results) == length(sets)
    avg = NextChoice.mean(Enum.map(results, &elem(&1, 1)))

    [
      length(results),
      Enum.sum_by(results, &elem(&1, 0)),
      Float.round(avg.hit3 * 100, 2),
      Float.round(avg.mrr12, 4)
    ]
  end
end

[path | addresses] = System.argv()
values = path |> ChoiceArchive.read() |> ChoiceArchive.measure(addresses)
IO.puts(Enum.join(values, " "))
