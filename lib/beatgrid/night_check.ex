defmodule Beatgrid.NightCheck do
  @moduledoc """
  The check a DJ runs in about a minute before a party. Each `run/3` answers one
  question about the night and says what it found; `verdict/1` sums them up.

  The DJ trusts the answer blindly, so there is one rule: what was not checked is
  `:unknown`, never `:ok`. A file nobody could decode, a check that crashed and a
  sound nobody confirmed all stay in sight in the verdict.

    * `:blocking` - do not start the night like this
    * `:warning` - the night can be played, but something will be missed
    * `:unknown` - nobody could tell
    * `:ok` - checked and fine

  `action` names the one step that settles the check; the screen turns it into a
  link or a button.
  """
  require Logger

  alias Beatgrid.{Backup, Cli, Jobs, Library, Rescue, Sets}
  alias Beatgrid.Library.{Health, Track}

  @type id :: :files | :set | :disk | :requests | :backup | :sound
  @type state :: :blocking | :warning | :unknown | :ok
  @type action :: :rescue | :set | :loudness | :jobs | :backup | :sound | :rerun
  @type concern :: %{
          id: Ecto.UUID.t(),
          position: pos_integer(),
          title: String.t(),
          problems: [Health.problem() | :unchecked]
        }
  @type t :: %{
          id: id(),
          state: state(),
          title: String.t(),
          message: String.t(),
          action: action() | nil,
          tracks: [concern()]
        }
  @type verdict :: %{state: :safe | :playable | :stop, message: String.t()}

  @titles [
    files: "Arquivos do set",
    set: "Preparo do set",
    disk: "Disco da biblioteca",
    requests: "Pedidos da pista",
    backup: "Backup da curadoria",
    sound: "Saída de som"
  ]
  @ids Keyword.keys(@titles)

  # Decoding is the slow part. Four at once keep a set of forty under a minute
  # and leave cores for the decks when the DJ runs this with music playing.
  @decoders 4

  # A night of requests: about thirty songs, each with its MP3, the source yt-dlp
  # converts it from and the copy kept before a gain write (near 40 MB together),
  # plus a database dump. That is a little over 1 GB, so 2 GB leaves room to spare.
  @low_disk_bytes 2_000_000_000
  # Under this a single dump or a couple of requests can fill the disk, and a write
  # that dies halfway is how a broken file is born.
  @full_disk_bytes 300_000_000

  # yt-dlp is a Python program that unpacks itself: a cold start takes seconds.
  @tool_timeout_ms 20_000
  @df_timeout_ms 15_000

  @backup_max_age_h 24

  @no_internet "A internet não foi testada."
  @no_root "A pasta da biblioteca não foi encontrada. Se ela fica num disco externo, ligue o disco e vistorie de novo."

  @doc "Every check, in reading order."
  @spec ids() :: [id()]
  def ids, do: @ids

  @doc "The pt-BR name of a check."
  @spec title(id()) :: String.t()
  def title(id), do: Keyword.fetch!(@titles, id)

  @doc """
  Runs one check over the entries of a set or of a group's queue
  (`Beatgrid.BoothQueue.entries/1`). `:files` calls `progress` with
  `(done, total)` after each recording. `:sound` belongs to the browser and the
  DJ's ear: see `sound/1`.
  """
  @spec run(id(), [Sets.entry()], (non_neg_integer(), non_neg_integer() -> any())) :: t()
  def run(id, entries, progress \\ fn _done, _total -> :ok end)

  # ── files ───────────────────────────────────────────────────────────────────

  def run(:files, [], _progress),
    do: result(:files, :unknown, "Sem faixas no set, não há arquivo para conferir.", :set)

  def run(:files, entries, progress) do
    if File.dir?(Library.library_root()),
      do: entries |> recordings() |> judge_all(progress),
      # Checking each file now would mark the whole set as missing over a loose cable.
      else: result(:files, :blocking, "Nenhum arquivo foi conferido. #{@no_root}", :rerun)
  end

  # ── set ─────────────────────────────────────────────────────────────────────

  def run(:set, [], _progress),
    do: result(:set, :blocking, "Este set não tem nenhuma faixa.", :set)

  def run(:set, entries, _progress) do
    readiness = Sets.readiness(entries)
    recordings = recordings(entries)
    total = length(recordings)

    concerns =
      for %{track: track} = entry <- recordings,
          problems = readiness |> Map.fetch!(track.id) |> floor_problems(track),
          problems != [],
          do: concern(entry, problems)

    dead = Enum.count(concerns, &(Health.severity(hd(&1.problems)) == :blocking))
    # `Health` judges the gain of a measured recording and says nothing of the others.
    unmeasured = Enum.count(recordings, &is_nil(&1.track.loudness_lufs))

    set_result(dead, concerns, unmeasured, total)
  end

  # ── disk ────────────────────────────────────────────────────────────────────

  def run(:disk, _entries, _progress) do
    root = Library.library_root()

    with {:dir, true} <- {:dir, File.dir?(root)},
         :ok <- probe_write(root),
         {:ok, free} <- free_bytes(root) do
      room(free)
    else
      {:dir, false} ->
        result(:disk, :blocking, @no_root, :rerun)

      {:error, reason} ->
        message =
          "A pasta da biblioteca não aceita gravação (#{reason}): pedidos, backups e ganho não teriam onde ser salvos."

        result(:disk, :blocking, message, :rerun)

      :unmeasured ->
        message = "A pasta aceita gravação, mas não deu para medir o espaço livre."
        result(:disk, :unknown, message, :rerun)
    end
  end

  # ── song requests ───────────────────────────────────────────────────────────

  def run(:requests, _entries, _progress) do
    answers = [
      {"yt-dlp", version(config(:yt_dlp) || Cli.yt_dlp(), "--version")},
      {"ffmpeg", version(config(:ffmpeg) || "ffmpeg", "-version")},
      {"ffprobe", version(config(:ffprobe) || "ffprobe", "-version")}
    ]

    silent = for {name, :error} <- answers, do: name

    case {silent, Jobs.queue_state("youtube")} do
      {[], :running} ->
        [{"yt-dlp", {:ok, version}} | _] = answers

        result(
          :requests,
          :ok,
          "yt-dlp #{version}, ffmpeg e ffprobe respondem e a fila de downloads está ligada. #{@no_internet}"
        )

      {[], queue} ->
        state = if queue == :paused, do: "pausada", else: "desligada"
        message = "Pedidos novos não baixam: a fila de downloads está #{state}. #{@no_internet}"
        result(:requests, :warning, message, :jobs)

      {silent, _queue} ->
        message =
          "Pedidos novos não baixam: #{join(silent)} #{plural(length(silent), "não respondeu", "não responderam")}. #{@no_internet}"

        result(:requests, :warning, message, :rerun)
    end
  end

  # ── backup ──────────────────────────────────────────────────────────────────

  def run(:backup, _entries, _progress) do
    case Backup.latest() do
      nil ->
        message = "Não há backup: sets, marcadores e notas só existem no banco deste computador."
        result(:backup, :warning, message, :backup)

      %{at: at} ->
        hours = DateTime.diff(DateTime.utc_now(), at, :hour)

        if hours < @backup_max_age_h,
          do: result(:backup, :ok, "O último backup tem menos de um dia."),
          else:
            result(
              :backup,
              :warning,
              "O último backup tem #{age(hours)}. O que mudou depois só existe no banco.",
              :backup
            )
    end
  end

  # ── sound ───────────────────────────────────────────────────────────────────

  @doc "The sound check from the DJ's answer: heard on both sides, not heard, or nobody asked (`nil`)."
  @spec sound(boolean() | nil) :: t()
  def sound(nil) do
    message =
      "Só o seu ouvido confere. Toque o teste e responda. Ele usa a saída padrão do sistema."

    result(:sound, :unknown, message, :sound)
  end

  def sound(true), do: result(:sound, :ok, "Você ouviu o teste dos dois lados.")

  def sound(false) do
    message =
      "O teste não saiu dos dois lados. Confira o cabo, a mesa e a saída de som do sistema e teste de novo."

    result(:sound, :blocking, message, :sound)
  end

  # ── verdict ─────────────────────────────────────────────────────────────────

  @doc "A check that crashed, from its exit reason: nobody can tell, and the DJ reads why."
  @spec crashed(id(), term()) :: t()
  def crashed(id, reason) do
    Logger.error("night check #{id} crashed: #{inspect(reason)}")
    result(id, :unknown, "Esta conferência falhou no meio. Motivo: #{brief(reason)}", :rerun)
  end

  @doc """
  The night in one sentence. A check absent from `checks` counts as unknown, and
  one unknown is enough to never call the night safe.
  """
  @spec verdict([t()]) :: verdict()
  def verdict(checks) do
    states = Map.new(checks, &{&1.id, &1.state})
    ids = Enum.group_by(@ids, &Map.get(states, &1, :unknown))
    count = fn state -> ids |> Map.get(state, []) |> length() end

    sum_up(
      count.(:blocking),
      count.(:warning),
      ids |> Map.get(:unknown, []) |> Enum.map(&title/1)
    )
  end

  defp sum_up(0, 0, []),
    do: %{state: :safe, message: "A noite está segura: tudo o que foi conferido está em ordem."}

  defp sum_up(0, warnings, []),
    do: %{state: :playable, message: "Dá para tocar, com #{points(warnings)} para olhar."}

  # Nobody can promise a night with something unchecked, only that nothing bad was found.
  defp sum_up(0, warnings, unknown) do
    look = if warnings > 0, do: " Há #{points(warnings)} para olhar.", else: ""
    message = "Nenhum impedimento no que foi conferido." <> missing(unknown) <> look
    %{state: :playable, message: message}
  end

  defp sum_up(blocking, _warnings, unknown) do
    count = "#{blocking} #{plural(blocking, "impedimento", "impedimentos")}"
    %{state: :stop, message: "Não comece ainda: há #{count}." <> missing(unknown)}
  end

  defp missing([]), do: ""
  defp missing(titles), do: " Falta conferir: #{join(titles)}."

  defp points(1), do: "1 ponto"
  defp points(n), do: "#{n} pontos"

  # ── reading the set ─────────────────────────────────────────────────────────

  defp set_result(0, [], 0, total) do
    message = "#{total} #{plural(total, "faixa", "faixas")} sem pendência de preparo."
    result(:set, :ok, message)
  end

  defp set_result(0, [], unmeasured, total) do
    message = "Nenhuma pendência conhecida." <> unmeasured(unmeasured, total)
    result(:set, :unknown, message, :loudness)
  end

  defp set_result(0, concerns, unmeasured, total) do
    count = length(concerns)
    asks = plural(count, "toca, mas pede", "tocam, mas pedem")
    message = "#{of(count, total)} #{asks} preparo."
    result(:set, :warning, message <> unmeasured(unmeasured, total), :set, concerns)
  end

  defp set_result(dead, concerns, unmeasured, total) do
    left = plural(dead, "não toca na cabine: saiu", "não tocam na cabine: saíram")
    marked = plural(dead, "está marcada como corrompida", "estão marcadas como corrompidas")
    message = "#{of(dead, total)} #{left} da biblioteca ou #{marked}."
    result(:set, :blocking, message <> unmeasured(unmeasured, total), :set, concerns)
  end

  defp unmeasured(0, _total), do: ""

  defp unmeasured(count, total) do
    " #{of(count, total)} #{plural(count, "nunca teve", "nunca tiveram")} o volume medido."
  end

  # ── judging the files ───────────────────────────────────────────────────────

  # One row per recording: a group's queue may play the same file twice.
  defp recordings(entries) do
    entries
    |> Enum.with_index(1)
    |> Enum.map(fn {entry, position} -> %{track: entry.track, position: position} end)
    |> Enum.uniq_by(& &1.track.id)
  end

  defp judge_all(recordings, progress) do
    total = length(recordings)

    judged =
      recordings
      |> Task.async_stream(&{&1, judge(&1.track)},
        max_concurrency: @decoders,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.with_index(1)
      |> Enum.map(fn {{:ok, judged}, done} ->
        progress.(done, total)
        judged
      end)
      |> Enum.sort_by(fn {recording, _verdict} -> recording.position end)

    dead =
      for {entry, problem} when is_atom(problem) and problem != nil <- judged,
          do: concern(entry, [problem])

    unjudged = for {entry, {:unchecked, _}} <- judged, do: concern(entry, [:unchecked])
    reasons = for {_entry, {:unchecked, reason}} <- judged, uniq: true, do: brief(reason)

    files_result(length(dead), length(unjudged), total, reasons, dead ++ unjudged)
  end

  defp files_result(0, 0, 1, _reasons, _concerns),
    do: result(:files, :ok, "A única faixa está no disco e decodifica até o fim.")

  defp files_result(0, 0, total, _reasons, _concerns),
    do: result(:files, :ok, "As #{total} faixas estão no disco e decodificam até o fim.")

  defp files_result(0, unjudged, total, reasons, concerns),
    do: result(:files, :unknown, unjudged(unjudged, total, reasons), :rerun, concerns)

  defp files_result(dead, unjudged, total, reasons, concerns) do
    message =
      "#{of(dead, total)} #{plural(dead, "não toca", "não tocam")} até o fim: o arquivo sumiu ou está corrompido."

    rest = if unjudged > 0, do: " " <> unjudged(unjudged, total, reasons), else: ""
    result(:files, :blocking, message <> rest, :rescue, concerns)
  end

  defp unjudged(count, total, reasons) do
    "#{of(count, total)} #{plural(count, "não pôde ser conferida", "não puderam ser conferidas")}. Motivo: #{Enum.join(reasons, "; ")}"
  end

  # `nil` for a whole file, the problem, or `{:unchecked, reason}`. A crash here
  # must stay with its own recording: the stream is linked to the screen.
  defp judge(%Track{} = track) do
    case File.stat(Path.join(Library.library_root(), track.rel_path), time: :posix) do
      {:ok, %{type: :regular, size: size} = stat} when size > 0 ->
        if current_verdict?(track, stat), do: stored(track.integrity_status), else: decode(track)

      {:ok, %{type: :regular}} ->
        # Decoded all the same, so the rescue page learns about it.
        decode(track)
        :corrupt

      {:error, reason} when reason not in [:enoent, :enotdir] ->
        {:unchecked, reason}

      _absent ->
        decode(track)
        :missing_file
    end
  rescue
    error -> {:unchecked, error}
  catch
    _kind, reason -> {:unchecked, reason}
  end

  # The change time catches what the modification time cannot: a copy that kept the
  # dates of the original, or another file renamed over this one.
  defp current_verdict?(
         %Track{integrity_status: status, integrity_checked_at: %DateTime{} = at},
         stat
       )
       when status in [:ok, :corrupt],
       do: DateTime.to_unix(at) > max(stat.mtime, stat.ctime)

  defp current_verdict?(_track, _stat), do: false

  defp stored(:ok), do: nil
  defp stored(problem), do: problem

  defp decode(track) do
    case Rescue.check(track) do
      {:ok, %Track{integrity_status: status}} -> stored(status)
      {:error, {:unchecked, reason}} -> {:unchecked, reason}
      {:error, reason} -> {:unchecked, reason}
    end
  end

  # ── small parts ─────────────────────────────────────────────────────────────

  # `:files` reads the disk itself and may be writing the census right now, so a
  # stored missing or corrupt verdict is its to report. What the scanner flagged
  # stays: the booth refuses that recording even when it decodes.
  defp floor_problems(problems, track) do
    Enum.reject(problems, fn problem ->
      Health.severity(problem) == :curation or problem == :missing_file or
        (problem == :corrupt and :corrupt not in track.quality_issues)
    end)
  end

  defp concern(%{track: track, position: position}, problems) do
    title = if track.tag_title in [nil, ""], do: track.filename, else: track.tag_title
    %{id: track.id, position: position, title: title, problems: problems}
  end

  # Permissions lie (read-only volumes, macOS privacy), a write does not.
  defp probe_write(root) do
    path = Path.join(root, ".vistoria-#{System.unique_integer([:positive])}")

    with :ok <- File.write(path, "beatgrid"), do: File.rm(path)
  end

  defp free_bytes(root) do
    with {:ok, {output, 0}} <- Cli.command(config(:df) || "df", ["-Pk", root], @df_timeout_ms),
         # Total, used, available and a percentage; the volume's name may hold spaces.
         [_, kib] <- Regex.run(~r/\s\d+\s+\d+\s+(\d+)\s+\d+%\s/, output) do
      {:ok, String.to_integer(kib) * 1024}
    else
      _ -> :unmeasured
    end
  end

  defp room(free) when free < @full_disk_bytes do
    message =
      "Só há #{size(free)} livres: um pedido ou um backup pode parar no meio. Libere espaço."

    result(:disk, :blocking, message, :rerun)
  end

  defp room(free) when free < @low_disk_bytes do
    message = "Há #{size(free)} livres, pouco para uma noite de pedidos e backups. Libere espaço."
    result(:disk, :warning, message, :rerun)
  end

  defp room(free),
    do: result(:disk, :ok, "Há #{size(free)} livres e a pasta aceita gravação.")

  # Decimal units, as the Finder shows them.
  defp size(bytes) when bytes >= 1_000_000_000,
    do:
      "#{(bytes / 1_000_000_000) |> Float.round(1) |> to_string() |> String.replace(".", ",")} GB"

  defp size(bytes), do: "#{div(bytes, 1_000_000)} MB"

  defp version(executable, flag) do
    case Cli.command(executable, [flag], @tool_timeout_ms, stderr_to_stdout: true) do
      {:ok, {output, 0}} -> {:ok, output |> String.split("\n") |> hd() |> String.slice(0, 40)}
      _ -> :error
    end
  end

  defp age(hours) when hours < 48, do: "#{hours} horas"
  defp age(hours), do: "#{div(hours, 24)} dias"

  defp brief(:tool_missing), do: "o ffmpeg não foi encontrado."
  defp brief(:timeout), do: "a leitura demorou demais."
  defp brief({%{__exception__: true} = error, _stack}), do: brief(error)
  defp brief(%{__exception__: true} = error), do: brief(Exception.message(error))
  defp brief(reason) when is_binary(reason), do: String.slice(reason, 0, 160)
  defp brief(reason), do: reason |> inspect() |> String.slice(0, 160)

  defp of(count, total), do: "#{count} de #{total} #{plural(total, "faixa", "faixas")}"

  defp plural(1, one, _many), do: one
  defp plural(_count, _one, many), do: many

  defp join([one]), do: one
  defp join(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " e " <> List.last(names)

  defp result(id, state, message, action \\ nil, tracks \\ []) do
    %{id: id, state: state, title: title(id), message: message, action: action, tracks: tracks}
  end

  defp config(key), do: Application.get_env(:beatgrid, __MODULE__, [])[key]
end
