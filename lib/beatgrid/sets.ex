defmodule Beatgrid.Sets do
  @moduledoc """
  Scored set-builder. A `RecSet` is a named, ordered chain of tracks the user
  assembles for a gig, anchored on a `target_style`. Tracks are appended from the
  scored candidates (`Mixing.rank`, excluding members), section by section
  (`fill_section/3`) or greedily (`auto_fill/2`). A finished set exports to an
  `.m3u` playlist under `<library_root>/_Sets` that Serato/VLC read directly.
  """
  # `where` only — reads live in the query modules; the import serves the
  # membership delete mutation below.
  import Ecto.Query, only: [where: 3]

  alias Beatgrid.Error
  alias Beatgrid.GroupSessions
  alias Beatgrid.Library
  alias Beatgrid.Library.{Health, Marker, Track}
  alias Beatgrid.Lyrics
  alias Beatgrid.Mixing
  alias Beatgrid.Repo
  alias Beatgrid.SetGroups
  alias Beatgrid.Settings

  alias Beatgrid.Sets.{
    AutomaticEnding,
    Breather,
    Fit,
    M3u,
    PlanConfig,
    Planner,
    Presets,
    RecSet,
    RecSetQuery,
    SetTrack,
    TrackConnection,
    TransitionChooser,
    TransitionTiming,
    Trio,
    VoiceClash
  }

  @fx_profiles ~w(classic roots voice pulse space psy)
  @transition_types ~w(cut fade crossfade echo filter bass_swap brake lowpass scratch_cut spinback chirp transform scribble)

  @doc "The transition-type vocabulary, in UI order — screens mirror the engine."
  @spec transition_types() :: [String.t()]
  def transition_types, do: @transition_types

  # Respiro do salão (a regra do forró, não do rádio): a cada N músicas a
  # fronteira NÃO emenda — a que sai toca até o fim de verdade, o tratamento
  # (eco na voz) abre na última frase, e o console segura um silêncio para o
  # casal agradecer e trocar antes da próxima.
  @doc "Seconds of true silence a breather leaves — the hug-and-switch moment (Ajustes)."
  @spec breather_gap_s() :: float()
  def breather_gap_s, do: Settings.get(:breather_gap_s, Breather.default_gap_s())

  @doc "A breather lands every N boundaries by POSITION (Ajustes)."
  @spec breather_every() :: pos_integer()
  defdelegate breather_every(), to: Breather, as: :every

  @doc """
  Whether this boundary breathes. A hand override stored on the pair
  (`"breather"` true/false) wins; without one, the salão cadence decides BY
  POSITION — every Nth boundary — so reordering the set never drags a pause
  around with a track. Disabled pairs (plain sequential) never breathe.
  """
  @spec breather?(%{
          required(:position) => pos_integer(),
          required(:transition) => map() | nil,
          optional(any()) => any()
        }) :: boolean()
  def breather?(entry), do: breather?(entry, breather_every())

  defp breather?(%{position: 1}, _every), do: false
  defp breather?(%{transition: %{"enabled" => false}}, _every), do: false

  defp breather?(%{position: pos, transition: transition}, every) do
    t = transition || %{}

    case t["breather"] do
      value when is_boolean(value) ->
        value

      _cadence ->
        # The first entry has no incoming boundary (its stale transition row can
        # survive a reorder) — only positions 2+ can breathe by cadence.
        t["enabled"] == true and Breather.at_position?(pos, every)
    end
  end

  @doc "How many boundaries breathe across the saved sets at a cadence (Ajustes preview; read-only)."
  @spec breather_census(pos_integer()) :: %{
          sets: non_neg_integer(),
          breathers: non_neg_integer()
        }
  def breather_census(every \\ breather_every()) do
    by_set = RecSetQuery.transitions_by_set()

    breathers =
      for {_set_id, transitions} <- by_set,
          {transition, position} <- Enum.with_index(transitions, 1),
          breather?(%{position: position, transition: transition}, every),
          reduce: 0,
          do: (count -> count + 1)

    %{sets: map_size(by_set), breathers: breathers}
  end

  @doc "Subscribes to one set's queue and target style changes."
  @spec subscribe_set(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe_set(set_id), do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "sets:#{set_id}")

  @doc "Subscribes to saved set names and changes to the list of sets."
  @spec subscribe_names() :: :ok | {:error, term()}
  def subscribe_names, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "sets:names")

  # Every mutation of a set's structure notifies live listeners (the Discotecagem
  # console re-pulls its next-track hint), keeping lookahead revocable.
  @doc "Notify the booth after committing a change to set membership."
  @spec broadcast_set_changed(Ecto.UUID.t()) :: :ok
  def broadcast_set_changed(set_id),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, "sets:#{set_id}", {:set_changed, set_id})

  @spec list() :: [RecSet.t()]
  defdelegate list, to: RecSetQuery

  @spec last_changed() :: RecSet.t() | nil
  defdelegate last_changed, to: RecSetQuery

  @spec opening_titles([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  defdelegate opening_titles(ids), to: RecSetQuery

  @doc """
  Light health for set LISTS (no file I/O): how many seats of each set point at
  a track that left the library — the silent party-breaker class. The full
  pre-trip check (files, markers, BPM) stays in `preflight/1`.
  """
  @spec set_health() :: %{Ecto.UUID.t() => non_neg_integer()}
  defdelegate set_health, to: RecSetQuery, as: :broken_seat_counts

  @type summary :: %{
          count: non_neg_integer(),
          duration_ms: non_neg_integer(),
          blocking: non_neg_integer(),
          preparation: non_neg_integer()
        }

  @doc """
  Size, audio length and how many seats block or need preparation, for every
  set with tracks. No file I/O: `Beatgrid.Library.Health` only, so the exit is
  judged per track (the pair-aware verdict needs the set open, `readiness/1`).
  """
  @spec summaries() :: %{Ecto.UUID.t() => summary()}
  def summaries do
    seats = RecSetQuery.seats()
    health = seats |> Enum.map(& &1.track_id) |> Enum.uniq() |> Health.for_tracks()

    seats
    |> Enum.group_by(& &1.rec_set_id)
    |> Map.new(fn {id, rows} ->
      severities = for row <- rows, do: gravest(Map.get(health, row.track_id, []))

      {id,
       %{
         count: length(rows),
         duration_ms: rows |> Enum.map(&(&1.duration_ms || 0)) |> Enum.sum(),
         blocking: Enum.count(severities, &(&1 == :blocking)),
         preparation: Enum.count(severities, &(&1 == :preparation))
       }}
    end)
  end

  defp gravest([problem | _]), do: Health.severity(problem)
  defp gravest([]), do: nil

  @spec get(Ecto.UUID.t()) :: RecSet.t() | nil
  defdelegate get(id), to: RecSetQuery

  @doc "Whether this recording already occupies a place in the set."
  @spec member?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def member?(set_id, track_id), do: match?({:ok, _}, RecSetQuery.fetch_row(set_id, track_id))

  @spec tracks(RecSet.t()) :: [Library.Track.t()]
  def tracks(%RecSet{id: id}), do: RecSetQuery.ordered_tracks(id)

  @type entry :: %{
          track: Library.Track.t(),
          role: String.t() | nil,
          position: integer(),
          transition: map() | nil
        }

  @doc "The set's entries (track + section role) in order — what the screen renders."
  @spec entries(RecSet.t()) :: [entry()]
  def entries(%RecSet{id: id}), do: RecSetQuery.ordered_entries(id)

  @doc "The current groups of three, their observed contours and any still-applicable plan intent."
  @spec trios([entry()]) :: [map()]
  defdelegate trios(entries), to: Trio, as: :summaries

  @doc """
  Energy + BPM series for the set's arc chart: one point per entry, in order, each
  `%{role, energy, bpm}` — `energy` (0–1) from `Mixing.intensity/1`, `bpm` the
  effective BPM (or nil). Feeds the `/set/:id` visualization (auto or manual sets).
  """
  @spec arc_series(RecSet.t() | [entry()]) :: [
          %{role: String.t() | nil, energy: float(), bpm: float() | nil}
        ]
  def arc_series(%RecSet{} = set), do: set |> entries() |> arc_series()

  def arc_series(entries) when is_list(entries) do
    Enum.map(entries, fn e ->
      %{role: e.role, energy: Mixing.intensity(e.track), bpm: Library.effective(e.track).bpm}
    end)
  end

  @doc """
  The Discotecagem console hint: the entry that follows `current_track_id` in the
  set's CURRENT order — its track, the incoming transition (timing DERIVED here
  from both tracks' current markers; the row only stores the decision), and the
  playback facts a deck needs (effective BPM, duration, markers). Nil when current
  is last or not a member. Fresh-read every call: a pointer, never a plan.

  With `loop: true` the last entry leads back into the first (see `loop_around/3`).
  """
  @spec entry_after(Ecto.UUID.t(), Ecto.UUID.t(), Library.Track.t() | nil, keyword()) ::
          map() | nil
  def entry_after(set_id, current_track_id, outgoing \\ nil, opts \\ [])
      when is_binary(set_id) do
    hint_after(RecSetQuery.ordered_entries(set_id), current_track_id, outgoing, opts)
  end

  @doc "Resolve the successor by occurrence in an already loaded running order."
  def hint_after(entries, current_track_id, outgoing, opts) do
    entries
    |> Enum.drop_while(&(Track.playback_id(&1.track) != current_track_id))
    |> loop_around(entries, opts)
    |> following_hint(outgoing)
  end

  # A looping set starts over after its last record. The pair last → first was
  # never connected (an opener's stored decision, if any, belongs to another
  # predecessor), so it gets the same automatic suggestion as any new pair. A
  # one-record set never arms itself.
  defp loop_around([last], [first | _], opts) do
    if opts[:loop] && Track.playback_id(first.track) != Track.playback_id(last.track),
      do: [last, %{first | transition: suggest_transition(last.track, first.track)}],
      else: [last]
  end

  defp loop_around(rest, _entries, _opts), do: rest

  defp following_hint([current, next | _], nil), do: build_hint(current.track, next)
  defp following_hint([_current, next | _], outgoing), do: build_hint(outgoing, next)
  defp following_hint(_no_successor, _outgoing), do: nil

  @doc """
  Resolves the next hint in a refreshed queue, using the track actually on air
  for timing. If it was removed, resume after its nearest surviving predecessor.
  An empty predecessor list identifies a removed opener.
  """
  @spec live_hint(list(), Library.Track.t(), [Ecto.UUID.t()] | nil, keyword()) :: map() | nil
  def live_hint(entries, outgoing, predecessors, opts \\ []) do
    case Enum.drop_while(entries, &(Track.playback_id(&1.track) != Track.playback_id(outgoing))) do
      [] when is_list(predecessors) ->
        prior_position = predecessor_position(entries, predecessors, &Track.playback_id(&1.track))

        case Enum.at(entries, prior_position) do
          nil -> [%{track: outgoing}] |> loop_around(entries, opts) |> following_hint(nil)
          next -> build_hint(outgoing, next)
        end

      current_and_rest ->
        current_and_rest |> loop_around(entries, opts) |> following_hint(nil)
    end
  end

  # Both a refreshed hint and a Próxima edit follow the same surviving seat.
  # Stored positions can have gaps, so count ordinals in the supplied order.
  defp predecessor_position(rows, predecessors, track_id) do
    positions = rows |> Enum.with_index(1) |> Map.new(fn {row, pos} -> {track_id.(row), pos} end)
    Enum.find_value(predecessors, 0, &positions[&1])
  end

  @doc """
  Pre-trip check: walks the set's CURRENT entries and reports what would bite
  mid-set — missing files, tracks out of the library, no mix-out marker, no
  BPM. Pass the ordered entries when the caller already holds a fresh queue.
  """
  @spec preflight(RecSet.t() | [entry()]) :: %{total: non_neg_integer(), issues: [map()]}
  def preflight(%RecSet{} = set), do: set |> entries() |> preflight()

  def preflight(entries) when is_list(entries) do
    last = length(entries)
    # The boundary OUT of each track is the NEXT entry's incoming transition —
    # a respiro there means the track plays to its real end (no outro needed).
    exits = Enum.drop(entries, 1) ++ [nil]

    issues =
      entries
      |> Enum.zip(exits)
      |> Enum.with_index(1)
      |> Enum.map(fn {{entry, next}, pos} ->
        entry_issues(entry.track, pos, last, next)
      end)
      |> Enum.reject(&(&1.problems == []))

    %{total: last, issues: issues}
  end

  defp entry_issues(track, pos, last, next) do
    checks = [
      arquivo_sumido: not File.regular?(Path.join(Library.library_root(), track.rel_path)),
      fora_da_biblioteca: track.status != :present,
      sem_saida: pos != last and missing_exit?(track, next),
      sem_bpm: is_nil(Library.effective(track).bpm)
    ]

    %{
      position: pos,
      title: track.tag_title || track.filename,
      problems: for({key, true} <- checks, do: key)
    }
  end

  defp missing_exit?(outgoing, next) do
    pair_timing(outgoing, next).source == :fallback
  end

  @preflight_problems [
    arquivo_sumido: :missing_file,
    fora_da_biblioteca: :not_in_library,
    sem_saida: :no_exit,
    sem_bpm: :no_bpm
  ]

  @doc "The `Beatgrid.Library.Health` problem a `preflight/1` issue stands for."
  @spec preflight_problem(atom()) :: Health.problem()
  def preflight_problem(issue), do: Keyword.fetch!(@preflight_problems, issue)

  @doc """
  What stands between each entry and the floor, keyed by track id and gravest
  first: `Beatgrid.Library.Health` for the recording itself plus what only the
  running order knows from `preflight/1` (the file on disk right now, and an
  exit judged against the next boundary, so a track that plays to its real
  end or closes the set is not "sem saída").
  """
  @spec readiness([entry()]) :: %{Ecto.UUID.t() => [Health.problem()]}
  def readiness(entries) do
    health = Health.for_tracks(Enum.map(entries, & &1.track))
    flagged = Map.new(preflight(entries).issues, &{&1.position, &1.problems})

    entries
    |> Enum.with_index(1)
    # A group's queue can play a recording twice; what either seat lacks stays.
    |> Enum.group_by(fn {%{track: track}, _pos} -> track.id end, fn {_entry, pos} -> pos end)
    |> Map.new(fn {track_id, positions} ->
      found = Enum.flat_map(positions, &Map.get(flagged, &1, []))
      in_order = for {issue, problem} <- @preflight_problems, issue in found, do: problem
      problems = (Map.get(health, track_id, []) -- [:no_exit]) ++ in_order
      {track_id, Enum.filter(Health.problems(), &(&1 in problems))}
    end)
  end

  # A passage is worth hearing before the gig past these jumps.
  @loudness_jump_lu 3.0
  @tempo_jump_ratio 0.08

  @type passage_risk :: :fallback_exit | :voice_clash | :loudness_jump | :tempo_jump
  @type passage_reading :: %{
          bpm_delta: float() | nil,
          harmony: :same | :neighbor | :far | nil,
          loudness_delta: float() | nil,
          risks: [passage_risk()]
        }

  @doc """
  What changes across one boundary — tempo, key and loudness from `outgoing`
  into `entry` — and which of those deserve the DJ's ear. A tempo jump does
  not count across a respiro: the floor resets there.
  """
  @spec passage_reading(Library.Track.t(), entry(), map(), VoiceClash.t() | nil) ::
          passage_reading()
  def passage_reading(outgoing, %{track: incoming} = entry, timing, clash) do
    from = Library.effective(outgoing)
    into = Library.effective(incoming)
    bpm_delta = delta(into.bpm, from.bpm)
    loudness_delta = delta(incoming.loudness_lufs, outgoing.loudness_lufs)

    risks = [
      fallback_exit: timing.source == :fallback,
      voice_clash: match?(%{status: :clash}, clash),
      loudness_jump: is_number(loudness_delta) and abs(loudness_delta) >= @loudness_jump_lu,
      tempo_jump:
        is_number(bpm_delta) and not breather?(entry) and
          abs(bpm_delta) > from.bpm * @tempo_jump_ratio
    ]

    %{
      bpm_delta: bpm_delta,
      harmony: harmony_relation(from.camelot, into.camelot),
      loudness_delta: loudness_delta,
      risks: for({risk, true} <- risks, do: risk)
    }
  end

  defp delta(to, from) when is_number(to) and is_number(from), do: Float.round(to - from, 1)
  defp delta(_to, _from), do: nil

  defp harmony_relation(a, b) when is_nil(a) or is_nil(b), do: nil

  defp harmony_relation(a, b) do
    case Mixing.harmony(a, b) do
      1.0 -> :same
      0.8 -> :neighbor
      _ -> :far
    end
  end

  @doc "Refreshes the already armed pair after a marker edit, including a receiver reached after skipping a broken preload."
  @spec retime_hint(map(), Library.Track.t(), Library.Track.t()) :: map()
  def retime_hint(%{track: %{id: id}} = hint, outgoing, %{id: id} = incoming) do
    # Recompute from the saved decision. The last deck command only contains
    # the effective pause and ending for the markers present at that moment.
    decision = Map.get(hint, :decision, hint.transition)
    build_hint(outgoing, %{hint | track: incoming, transition: decision})
  end

  defp build_hint(outgoing, %{track: track} = entry) do
    %{
      track: track,
      position: entry.position,
      role: entry.role,
      decision: entry.transition,
      transition:
        entry
        |> effective_transition(outgoing)
        |> hint_transition(outgoing, track)
        |> AutomaticEnding.allow_tail_blend(outgoing),
      bpm: Library.effective(track).bpm,
      outgoing_bpm: Library.effective(outgoing).bpm,
      duration_ms: track.duration_ms,
      markers: track.cue_points || []
    }
  end

  # Timing comes from the tracks' CURRENT markers, never from the row: marker
  # re-analysis and hand edits reach the console instantly, and a reordered set
  # can't fire on a predecessor that no longer precedes it. A disabled row plays
  # as plain sequential. The client still re-clamps against real media duration.
  # The hint carries the EFFECTIVE breather (override or positional cadence),
  # so the engine and every 🤝 chip read one truth. A positional breather over
  # a blend decision still ends the forró way — eco esticando a voz (fade/cut
  # endings keep their own character).
  defp effective_transition(entry, outgoing, lines \\ nil)
  defp effective_transition(%{transition: nil}, _outgoing, _lines), do: nil

  defp effective_transition(%{transition: transition} = entry, outgoing, lines) do
    breathes? = breather?(entry)

    transition =
      transition
      |> resolve_closing(entry, outgoing, breathes?)
      |> refresh_vocal_cut(outgoing, entry.track)

    if breathes? do
      arm_breather(transition, entry)
    else
      transition
      |> Map.delete("breather")
      |> AutomaticEnding.resolve(outgoing, entry.track, lines)
    end
  end

  # A saved vocal cut expresses a match between the two records. A removed
  # phrase or a new predecessor must earn another early handoff from today's cues.
  defp refresh_vocal_cut(%{"vocal_from_track_id" => id} = decision, outgoing, incoming) do
    if outgoing.id == id and not is_nil(TransitionTiming.vocal_handoff(outgoing, incoming)) do
      decision
    else
      decision
      |> Map.delete("vocal_from_track_id")
      |> Map.merge(suggest_mix(outgoing, incoming))
      |> Map.put("vocal_unavailable", true)
    end
  end

  defp refresh_vocal_cut(decision, _outgoing, _incoming), do: decision

  defp arm_breather(transition, entry) do
    proposed = transition["type"]
    timing_reason = breather_reason(entry)

    if proposed in ["fade", "cut"] do
      Map.merge(transition, %{"breather" => true, "timing_reason" => timing_reason})
    else
      Map.merge(transition, %{
        "type" => "echo",
        "breather" => true,
        "alternative_type" => if(proposed != "echo", do: proposed),
        "reason" => "O eco acompanha o fim da faixa. A próxima entra depois do respiro.",
        "timing_reason" => timing_reason
      })
    end
  end

  defp breather_reason(entry) do
    if entry.transition["breather"] == true do
      "O DJ marcou um respiro neste par. A próxima faixa aguarda o fim da gravação e a pausa do salão."
    else
      "Esta posição do set marca o respiro da cadência do salão. A próxima faixa aguarda o fim da gravação e a pausa do salão."
    end
  end

  defp resolve_closing(%{"enabled" => true} = decision, entry, outgoing, breathes?) do
    source = decision["finish_from_track_id"] || decision["repeated_entry_from_track_id"]

    if is_nil(source) do
      decision
    else
      learned? =
        match?(
          {_, :learned},
          TransitionTiming.exit_point(outgoing, Map.delete(decision, "finish_at_end"))
        )

      eligible? =
        source == outgoing.id and Trio.boundary?(entry.position) and not breathes? and
          not learned?

      current =
        if eligible?,
          do: suggest_transition(outgoing, entry.track, entry.position),
          else: suggest_transition(outgoing, entry.track)

      refreshed =
        decision
        |> Map.drop(["finish_at_end", "finish_from_track_id", "repeated_entry_from_track_id"])
        |> Map.merge(current)

      arm_ending(refreshed)
    end
  end

  defp resolve_closing(decision, _entry, _outgoing, _breathes?), do: decision

  defp arm_ending(%{"finish_from_track_id" => _} = decision),
    do: Map.put(decision, "finish_at_end", true)

  defp arm_ending(decision), do: decision

  defp hint_transition(nil, _outgoing, _incoming), do: nil
  defp hint_transition(%{"enabled" => false}, _outgoing, _incoming), do: nil

  defp hint_transition(transition, outgoing, incoming) do
    timing = TransitionTiming.resolve(outgoing, incoming, transition)

    hint =
      transition
      |> Map.merge(%{"from_ms" => timing.from_ms, "to_ms" => timing.to_ms})
      |> refresh_vocal_reason(timing)
      |> Map.put_new_lazy("timing_reason", fn -> exit_reason(timing.source, outgoing) end)

    hint = Map.drop(hint, ["pair_rest", "blend_tail"])

    cond do
      transition["breather"] ->
        Map.put(hint, "gap_ms", round(breather_gap_s() * 1000))

      AutomaticEnding.pair_rest?(transition, timing, outgoing, incoming) ->
        Map.put(hint, "pair_rest", true)

      true ->
        hint
    end
  end

  defp exit_reason(:learned, _track),
    do:
      "O DJ ensinou o instante de saída deste par. Esse ponto tem prioridade sobre o marcador detectado."

  defp exit_reason(:vocal, _track),
    do: "A frase foi marcada nas duas gravações. O corte troca as vozes no começo da frase."

  defp exit_reason(:protected, _track),
    do: "O final protegido leva o disparo aos últimos 1,5 s da faixa."

  defp exit_reason(:marker, outgoing) do
    if Marker.manual(outgoing, "outro"),
      do: "O DJ marcou esta saída. O Auto respeita o ponto escolhido.",
      else: "A passagem usa o marcador de saída detectado na faixa."
  end

  defp exit_reason(:fallback, _track),
    do: "Sem saída confiável, a passagem usa a janela de segurança antes do fim."

  defp exit_reason(_source, _track), do: "A próxima faixa aguarda o fim da gravação."

  defp refresh_vocal_reason(hint, %{source: :vocal, phrase: phrase}),
    do: Map.put(hint, "reason", TransitionChooser.vocal_reason(phrase))

  defp refresh_vocal_reason(%{"vocal_from_track_id" => _} = hint, _timing),
    do: Map.put(hint, "reason", "A passagem segue os pontos atuais deste par.")

  defp refresh_vocal_reason(%{"repeated_entry_from_track_id" => _} = hint, timing) do
    reason =
      case Map.get(timing, :entry_source) do
        :chorus -> "O trio fecha com um corte para o refrão marcado pelo DJ."
        :recurring -> "O arranjo volta com as mesmas duas linhas cantadas seguidas."
        _ -> "A passagem segue os pontos atuais deste par."
      end

    Map.put(hint, "reason", reason)
  end

  defp refresh_vocal_reason(hint, _timing), do: hint

  defdelegate derived_timing(outgoing, incoming), to: TransitionTiming

  @doc "The effective window for the set editor, using the same decision as the booth."
  @spec pair_timing(Library.Track.t(), map()) :: map()
  def pair_timing(outgoing, %{track: incoming} = entry) do
    decision =
      if Map.has_key?(entry, :position) do
        [from, into] = Repo.preload([outgoing, incoming], :soundcharts_song)
        effective_transition(%{entry | track: into}, from)
      else
        entry.transition
      end

    timing = TransitionTiming.resolve(outgoing, incoming, decision)

    if decision && decision["type"] != (entry.transition || %{})["type"] do
      Map.put(timing, :effective_type, decision["type"])
    else
      timing
    end
  end

  @doc """
  Whether the voices cross at each boundary of `entries`, keyed by the incoming
  track, for the transition the booth would run today.
  """
  @spec voice_clashes([entry()]) :: %{Ecto.UUID.t() => VoiceClash.t()}
  def voice_clashes(entries) do
    lines = Lyrics.lines_for(Enum.map(entries, & &1.track.id))

    entries
    |> Enum.chunk_every(2, 1, :discard)
    |> Map.new(fn [%{track: outgoing}, %{track: incoming} = entry] ->
      transition =
        entry
        |> effective_transition(outgoing, Map.get(lines, outgoing.id, []))
        |> hint_transition(outgoing, incoming)

      {incoming.id, clash(outgoing, incoming, transition, lines)}
    end)
  end

  @doc "Whether the voices cross when `outgoing` hands over to an armed booth hint."
  @spec voice_clash(Library.Track.t(), %{
          required(:track) => Library.Track.t(),
          required(:transition) => map() | nil,
          optional(any()) => any()
        }) :: VoiceClash.t()
  def voice_clash(outgoing, %{track: incoming, transition: transition}) do
    lines = Lyrics.lines_for([outgoing.id, incoming.id])
    clash(outgoing, incoming, transition, lines)
  end

  # The rulebook: never a voice over a voice for more than two beats.
  defp clash(outgoing, incoming, transition, lines) do
    tolerance =
      case Library.effective(outgoing).bpm do
        bpm when is_number(bpm) and bpm > 0 -> round(120_000 / bpm)
        _unknown -> 1_000
      end

    VoiceClash.check(
      Map.get(lines, outgoing.id, []),
      Map.get(lines, incoming.id, []),
      VoiceClash.window(transition),
      tolerance
    )
  end

  @spec create(String.t()) :: {:ok, RecSet.t()} | {:error, Ecto.Changeset.t()}
  def create(name), do: name |> insert_set() |> notify_picker()

  defp insert_set(name), do: %RecSet{} |> RecSet.changeset(%{name: name}) |> Repo.insert()

  @doc """
  Creates a set already filled with `tracks` in order and every consecutive pair
  connected in one transaction. The queue and set pickers are notified after commit.
  """
  @spec create_filled(String.t() | nil, [Library.Track.t()]) ::
          {:ok, RecSet.t()} | {:error, term()}
  def create_filled(name, tracks) do
    with {:ok, set} <- Repo.transact(fn -> insert_filled(name, tracks) end) do
      announce_created(set)
    end
  end

  @doc "Announce the new set after its enclosing transaction commits."
  @spec announce_created(RecSet.t()) :: {:ok, RecSet.t()}
  def announce_created(set) do
    broadcast_set_changed(set.id)
    notify_picker({:ok, set})
  end

  @doc "Insert an ordered set inside an enclosing transaction; its owner announces it after commit."
  @spec insert_with_tracks_quiet(String.t(), [Library.Track.t()]) ::
          {:ok, RecSet.t()} | {:error, term()}
  def insert_with_tracks_quiet(name, tracks) do
    with {:ok, set} <- insert_set(name), :ok <- append_all_quiet(set, tracks), do: {:ok, set}
  end

  defp insert_filled(name, tracks) do
    with {:ok, set} <- insert_with_tracks_quiet(name, tracks),
         {:ok, _count} <- connect_all_quiet(set) do
      {:ok, set}
    end
  end

  defp append_all_quiet(set, tracks) do
    Enum.reduce_while(tracks, :ok, fn track, :ok ->
      case append_quiet(set, track) do
        {:ok, _row} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @spec rename(RecSet.t(), String.t()) ::
          {:ok, RecSet.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def rename(set, name) do
    with {:ok, renamed} <- update_set(set, %{name: name}) do
      Phoenix.PubSub.broadcast(Beatgrid.PubSub, "sets:names", {:set_renamed, renamed.id})
      {:ok, renamed}
    end
  end

  @doc "Sets the set's target style (genre-folder key) — the anchor for style scoring."
  @spec set_target_style(RecSet.t(), String.t() | nil) ::
          {:ok, RecSet.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def set_target_style(set, key) do
    with {:ok, saved} <- update_set(set, %{target_style: key}) do
      Phoenix.PubSub.broadcast_from(
        Beatgrid.PubSub,
        self(),
        "sets:#{saved.id}",
        {:set_style_changed, saved.id}
      )

      {:ok, saved}
    end
  end

  defp update_set(%RecSet{id: id}, attrs) do
    with_locked_set(id, fn set -> set |> RecSet.changeset(attrs) |> Repo.update() end)
  end

  @doc "Optional profile suggested in the booth. Playback and tuning remain browser-owned."
  @spec fx_profile(RecSet.t()) :: String.t() | nil
  def fx_profile(%RecSet{id: id}) do
    profile = Settings.get(fx_profile_key(id), nil)
    if profile in @fx_profiles, do: profile
  end

  @doc "Remember or clear a set's profile without changing its tracks or the current mix."
  @spec set_fx_profile(RecSet.t(), String.t() | nil, :booth) ::
          {:ok, String.t() | nil} | {:error, Ecto.Changeset.t() | Error.t()}
  def set_fx_profile(%RecSet{id: id}, profile, :booth)
      when profile in @fx_profiles or is_nil(profile) do
    with {:ok, _} <- with_locked_set(id, fn _ -> store_fx_profile(id, profile) end) do
      # A concurrent reader could have refilled the cache before the transaction committed.
      Settings.invalidate()
      {:ok, profile}
    end
  end

  def set_fx_profile(%RecSet{}, _, :booth),
    do: {:error, Error.new(:invalid_fx_profile, "Unknown booth profile")}

  defp fx_profile_key(id), do: "sets:#{id}:fx_profile"

  defp store_fx_profile(id, nil) do
    with :ok <- Settings.delete(fx_profile_key(id)), do: {:ok, nil}
  end

  defp store_fx_profile(id, profile), do: Settings.put(fx_profile_key(id), profile)

  defp delete_set(set) do
    with {:ok, _} <- store_fx_profile(set.id, nil), do: Repo.delete(set)
  end

  @spec delete(RecSet.t()) :: {:ok, RecSet.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def delete(%RecSet{id: id}), do: delete_locked(id, &delete_set/1)

  @doc "Keep any set that acquired a member while the cleanup request was in flight."
  @spec delete_if_empty(RecSet.t()) ::
          {:ok, RecSet.t() | :kept} | {:error, Ecto.Changeset.t() | Error.t()}
  def delete_if_empty(%RecSet{id: id}) do
    delete_locked(id, fn set ->
      if RecSetQuery.count(id) == 0, do: delete_set(set), else: {:ok, :kept}
    end)
  end

  defp delete_locked(id, edit) do
    with {:ok, %RecSet{} = set} <- with_locked_set(id, edit) do
      Settings.invalidate()
      broadcast_set_changed(id)
      notify_picker({:ok, set})
    end
  end

  @doc """
  Duplicates a set into a fresh `"<name> (cópia)"` with its target style, optional
  booth profile and every entry (track, position, role, transition). The copy
  and the original share no rows, so editing one never touches the other.
  """
  @spec duplicate(RecSet.t()) :: {:ok, RecSet.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def duplicate(%RecSet{id: id}) do
    with {:ok, copy} <- with_locked_set(id, &duplicate_locked/1) do
      Settings.invalidate()
      notify_picker({:ok, copy})
    end
  end

  defp duplicate_locked(source) do
    attrs = %{name: RecSet.copy_name(source.name), target_style: source.target_style}

    with {:ok, copy} <- %RecSet{} |> RecSet.changeset(attrs) |> Repo.insert(),
         :ok <- copy_profile(copy.id, fx_profile(source)) do
      copy_rows(source.id, copy.id)
      {:ok, copy}
    end
  end

  defp copy_profile(_copy_id, nil), do: :ok

  defp copy_profile(copy_id, profile) do
    with {:ok, _} <- store_fx_profile(copy_id, profile), do: :ok
  end

  @doc "Creates a third set by musically reordering the distinct recordings of two saved sets."
  @spec merge(RecSet.t(), String.t()) ::
          {:ok, RecSet.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def merge(%RecSet{id: first}, other_id) do
    case Ecto.UUID.cast(other_id) do
      {:ok, second} when not is_nil(second) and second != first ->
        Repo.transact(fn -> merge_sources(first, second) end)
        |> notify_picker()

      _ ->
        {:error, Error.new(:invalid_source, "Choose two different sets")}
    end
  end

  defp merge_sources(first, second) do
    ids = [first, second]

    case RecSetQuery.lock_sources(ids) do
      %{^first => left, ^second => right} ->
        attrs = %{
          name: RecSet.merged_name(left.name, right.name),
          target_style: if(left.target_style == right.target_style, do: left.target_style)
        }

        with {:ok, set} <- %RecSet{} |> RecSet.changeset(attrs) |> Repo.insert() do
          tracks = RecSetQuery.merge_tracks(ids)
          save_selections(set, Planner.remix_selections(tracks, set.target_style))
        end

      _ ->
        {:error, Error.new(:set_not_found, "A source set no longer exists")}
    end
  end

  defp notify_picker({:ok, set} = result) do
    Phoenix.PubSub.broadcast(Beatgrid.PubSub, "sets:names", {:set_list_changed, set.id})
    result
  end

  defp notify_picker({:error, _} = error), do: error

  defp with_locked_set(id, edit) do
    Repo.transact(fn ->
      case RecSetQuery.lock(id) do
        nil -> {:error, Error.new(:set_not_found, "Set no longer exists", %{id: id})}
        set -> edit.(set)
      end
    end)
  end

  defp copy_rows(source_id, copy_id) do
    for row <- RecSetQuery.rows(source_id) do
      %SetTrack{}
      |> SetTrack.changeset(%{
        rec_set_id: copy_id,
        track_id: row.track_id,
        position: row.position,
        role: row.role,
        transition: row.transition
      })
      |> Repo.insert!()
    end
  end

  @doc """
  Appends a track to the end of the set (a no-op if it's already a member),
  optionally tagging it with a section `role` (e.g. `"pico"`).
  """
  @spec append(RecSet.t(), Library.Track.t(), String.t() | nil) ::
          {:ok, SetTrack.t()} | {:error, term()}
  def append(set, track, role \\ nil)

  def append(%RecSet{id: id} = set, track, role) do
    with {:ok, row} <- append_quiet(set, track, role) do
      broadcast_set_changed(id)
      {:ok, row}
    end
  end

  @doc """
  Appends `tracks` in the given order, skipping the ones already there, and announces the
  set once. Returns the ones that entered.
  """
  @spec append_many(RecSet.t(), [Library.Track.t()]) ::
          {:ok, [Library.Track.t()]} | {:error, term()}
  def append_many(%RecSet{id: id} = set, tracks) do
    appended =
      with_locked_set(id, fn _set ->
        members = MapSet.new(cross_set_track_ids([id]))
        new = Enum.reject(tracks, &MapSet.member?(members, &1.id))
        with :ok <- append_all_quiet(set, new), do: {:ok, new}
      end)

    with {:ok, new} <- appended do
      if new != [], do: broadcast_set_changed(id)
      {:ok, new}
    end
  end

  @doc """
  `append/3` without the broadcast — for batch orchestration (the Planner fills
  a whole set slot by slot). The batch owner broadcasts ONCE at the end; a
  per-row broadcast made every subscriber (the live console included) re-load
  the full entry list ~2× per planned track.

  The position is claimed under a row lock on the set: concurrent appends (two
  tabs, console + planner) serialize instead of both reading the same tail, and
  `max + 1` stays correct after a library deletion cascades a hole that `count`
  would land on.
  """
  @spec append_quiet(RecSet.t(), Library.Track.t(), String.t() | nil, map() | nil) ::
          {:ok, SetTrack.t()} | {:error, term()}
  def append_quiet(%RecSet{id: id}, track, role \\ nil, transition \\ nil) do
    with_locked_set(id, fn _set -> append_locked(id, track, role, transition) end)
  end

  defp append_locked(id, track, role, transition) do
    insert_entry(id, track, RecSetQuery.max_position(id) + 1, role, transition)
  end

  defp insert_entry(id, track, position, role, transition) do
    %SetTrack{}
    |> SetTrack.changeset(%{
      rec_set_id: id,
      track_id: track.id,
      position: position,
      role: role,
      transition: transition
    })
    |> Repo.insert(on_conflict: :nothing, conflict_target: [:rec_set_id, :track_id])
  end

  @doc "Removes every track, unannounced: a `:replace` plan clears inside its transaction."
  @spec clear_quiet(RecSet.t()) :: RecSet.t()
  def clear_quiet(%RecSet{id: id} = set) do
    {_n, _} = SetTrack |> where([st], st.rec_set_id == ^id) |> Repo.delete_all()
    set
  end

  @doc "Distinct track ids already in ANY of the given sets — the cross-playlist dedup pool."
  @spec cross_set_track_ids([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  defdelegate cross_set_track_ids(set_ids), to: RecSetQuery

  @doc "Names of the sets each track sits in: `%{track_id => [name]}`."
  defdelegate names_by_track(track_ids), to: RecSetQuery

  @doc "Removes a track from the set and re-numbers the remaining positions."
  @spec remove(RecSet.t(), Library.Track.t()) :: :ok
  def remove(%RecSet{id: id}, track), do: edit_order(id, track.id, :remove)

  @doc "Removes a member, capturing its actual seat and the remaining order under the set lock."
  @spec remove_for_undo(RecSet.t(), Library.Track.t()) ::
          {:ok, %{entry: entry(), order: [Ecto.UUID.t()]}} | {:error, Error.t()}
  def remove_for_undo(%RecSet{id: id}, track) do
    with {:ok, undo} <- edit_order_quiet(id, track.id, {:remove, track}) do
      broadcast_set_changed(id)
      {:ok, undo}
    end
  end

  # What a seat keeps when another recording takes it: the DJ's choices, not measurements.
  @seat_choices ~w(enabled type breather trio)

  @doc """
  Hands the seat of `old` to `new`, another recording, at the same position.
  The seat keeps its section role, the pause and trio choices, and a transition
  type the DJ picked. A suggested pair is suggested again for the new recording;
  timings measured on the old one are dropped, so the booth derives them from the
  new one. Both recordings stay in the library. The booth can require the
  displayed one-based position, counting surviving rows even when stored
  positions have gaps.
  """
  @spec replace(RecSet.t(), Library.Track.t(), Library.Track.t(), pos_integer() | nil) ::
          {:ok, SetTrack.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def replace(%RecSet{id: id}, old, new, expected_position \\ nil) do
    result =
      with_locked_set(id, fn set ->
        rows = RecSetQuery.lock_rows(id)
        {before, seats} = Enum.split_while(rows, &(&1.track_id != old.id))

        cond do
          seats == [] ->
            {:error, Error.new(:track_not_in_set, "Track is no longer in this set")}

          not is_nil(expected_position) and length(before) + 1 != expected_position ->
            {:error, Error.new(:stale_position, "The track has moved to another position")}

          Enum.any?(rows, &(&1.track_id == new.id)) ->
            {:error, Error.new(:already_in_set, "The replacement already has a seat in this set")}

          true ->
            replace_seat(set, seats, length(before) + 1, new.id)
        end
      end)

    with {:ok, _seat} <- result, do: broadcast_set_changed(id)
    result
  end

  defp replace_seat(set, [seat | rest], position, new_id) do
    decision = seat.transition && Map.take(seat.transition, @seat_choices)

    with :ok <- bind_successor_learning(List.first(rest), seat.track_id),
         swapped = SetTrack.changeset(seat, %{track_id: new_id, transition: decision}),
         {:ok, swapped} <- Repo.update(swapped),
         {:ok, _next} <- suggest_new_pair(swapped, List.first(rest), position + 1),
         do: suggest_again(set, swapped, seat.transition)
  end

  # Without its reason a suggestion would read as the DJ's own pick, which no
  # longer waits for the record's real ending.
  defp suggest_again(set, seat, %{"reason" => reason} = saved) when is_binary(reason) do
    pairs = set |> entries() |> Enum.chunk_every(2, 1, :discard)
    pair = Enum.find(pairs, fn [_prev, next] -> next.track.id == seat.track_id end)

    case {keep_decision?(saved), pair} do
      {false, [prev, next]} -> suggest_pair(set, prev, next)
      _kept_or_opener -> {:ok, seat}
    end
  end

  defp suggest_again(_set, seat, _hand_picked), do: {:ok, seat}

  # A legacy exit time lives on the next seat, even when only the outgoing
  # recording changes. Preserve it for a later return to the original pair.
  defp bind_successor_learning(%{transition: %{"learned_from_ms" => _}} = next, from_id) do
    decision = SetTrack.bind_legacy_learning(next.transition, from_id)
    with {:ok, _} <- Repo.update(SetTrack.changeset(next, %{transition: decision})), do: :ok
  end

  defp bind_successor_learning(_next, _from_id), do: :ok

  @doc """
  Reorders a track in the set. Up and down move one place, top and bottom move
  to the ends. A track already removed from the set is a no-op.
  """
  @spec move(RecSet.t(), Library.Track.t(), :up | :down | :top | :bottom) :: :ok
  def move(%RecSet{id: id}, track, direction) when direction in [:up, :down, :top, :bottom],
    do: edit_order(id, track.id, direction)

  @doc """
  Places a member at its one-based ordinal in the current set. Counts only
  surviving members when stored positions have gaps. Repeating a move to the
  same ordinal leaves the sequence untouched.
  """
  @spec move_to_position(RecSet.t(), Ecto.UUID.t(), integer()) ::
          {:ok, pos_integer()} | {:error, Error.t()}
  def move_to_position(%RecSet{id: id}, track_id, position) do
    with :ok <- edit_order(id, track_id, {:position, position}), do: {:ok, position}
  end

  @doc "A clearly better place in the set for one of its records, or nil. See `Beatgrid.Sets.Fit`."
  @spec better_place(RecSet.t(), Library.Track.t()) :: Fit.place() | nil
  def better_place(%RecSet{} = set, track) do
    entries = entries(set)
    Fit.better_place(Enum.map(entries, & &1.track), track.id, pause_rule(entries))
  end

  @doc "Possible new seats for a selection, using the set already loaded on screen."
  @spec places([entry()], [Ecto.UUID.t()]) :: [Fit.destination()]
  def places(entries, ids) do
    Fit.places(Enum.map(entries, & &1.track), ids, pause_rule(entries))
  end

  # The transition travels with its incoming track, the cadence with the seat.
  defp pause_rule(entries) do
    every = breather_every()
    decisions = Map.new(entries, &{&1.track.id, &1.transition})

    fn id, position ->
      breather?(%{position: position, transition: Map.fetch!(decisions, id)}, every)
    end
  end

  @doc """
  Makes `track` the set's Próxima: right after `after_track_id` (the record on air),
  joining the set first when it is not a member. If the playing record was removed,
  follow its nearest surviving predecessor. With neither, start at the first record.
  Returns the one-based position the track now holds.
  """
  @spec play_next(RecSet.t(), Library.Track.t(), Ecto.UUID.t() | nil, [Ecto.UUID.t()] | nil) ::
          {:ok, pos_integer()} | {:error, Error.t()}
  def play_next(set, track, after_track_id, predecessors \\ nil) do
    queue_track(set, track, fn rows, index ->
      anchor = predecessor_position(rows, [after_track_id | predecessors || []], & &1.track_id)
      if index < anchor, do: anchor, else: anchor + 1
    end)
  end

  @doc "Places a library record at the requested ordinal, joining the queue only if the drop succeeds."
  @spec queue_at(RecSet.t(), Library.Track.t(), integer()) ::
          {:ok, pos_integer()} | {:error, Error.t()}
  def queue_at(set, track, position), do: queue_track(set, track, fn _, _ -> position end)

  defp queue_track(%RecSet{id: id}, track, target) do
    result =
      with_locked_set(id, fn _set ->
        rows = RecSetQuery.lock_rows(id)
        queue_member(rows, id, track, target)
      end)

    with {:ok, {position, changed?}} <- result do
      if changed?, do: broadcast_set_changed(id)
      {:ok, position}
    end
  end

  defp queue_member(rows, id, track, target) do
    index = Enum.find_index(rows, &(&1.track_id == track.id))
    slot = index || length(rows)
    position = target.(rows, slot)

    with {:ok, members} <- ensure_member(rows, id, track, index),
         {:ok, change} <- apply_order_edit(members, slot, {:position, position}) do
      {:ok, {position, is_nil(index) or change == :changed}}
    end
  end

  defp ensure_member(rows, id, track, nil) do
    case append_locked(id, track, nil, nil) do
      {:ok, added} -> {:ok, rows ++ [added]}
      {:error, _} -> {:error, Error.new(:track_not_found, "Track no longer available")}
    end
  end

  defp ensure_member(rows, _id, _track, _index), do: {:ok, rows}

  @doc "Insert a newly available recording after its nearest surviving playlist predecessor. Caller holds the set lock."
  @spec insert_playlist_member(RecSet.t(), Library.Track.t(), [Ecto.UUID.t()]) ::
          {:ok, term()} | {:error, term()}
  def insert_playlist_member(set, track, earlier) do
    rows = RecSetQuery.lock_rows(set.id)
    positions = rows |> Enum.with_index(1) |> Map.new(fn {row, pos} -> {row.track_id, pos} end)
    after_position = Enum.find_value(Enum.reverse(earlier), 0, &positions[&1])

    if Map.has_key?(positions, track.id) do
      {:ok, :unchanged}
    else
      with {:ok, added} <- append_locked(set.id, track, nil, nil) do
        apply_order_edit(rows ++ [added], length(rows), {:position, after_position + 1})
      end
    end
  end

  @doc """
  Moves several members as one block: they keep their relative order and the
  first lands on the one-based `position` of the resulting order. One locked
  transaction and one broadcast. Ids that already left the set are ignored;
  with none left the move is a `:track_not_in_set` error.
  """
  @spec move_block(RecSet.t(), [Ecto.UUID.t()], integer()) ::
          {:ok, pos_integer()} | {:error, Error.t()}
  def move_block(%RecSet{id: id}, track_ids, position) do
    with {:ok, _change} <- edit_block(id, track_ids, {:position, position}), do: {:ok, position}
  end

  @doc """
  Moves the entire selection only if the displayed order still holds. The undo
  includes the resulting decisions so it cannot overwrite a later passage edit.
  """
  @spec move_block_for_undo(RecSet.t(), [Ecto.UUID.t()], integer(), [Ecto.UUID.t()]) ::
          {:ok, :unchanged | rewrite()} | {:error, Error.t()}
  def move_block_for_undo(%RecSet{id: id}, track_ids, position, expected_order) do
    edit_block(id, track_ids, {:carry, position, expected_order, length(track_ids)})
  end

  @doc "Removes several members in one locked transaction and one broadcast. Stale ids are ignored."
  @spec remove_block(RecSet.t(), [Ecto.UUID.t()]) :: :ok | {:error, Error.t()}
  def remove_block(%RecSet{id: id}, track_ids) do
    case edit_block(id, track_ids, :remove) do
      {:ok, _change} -> :ok
      {:error, %Error{code: :track_not_in_set}} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Removes selected recordings and returns their places and the surviving order
  from the same locked edit. A track already removed by another editor is omitted.
  """
  @spec remove_block_for_undo(RecSet.t(), [Library.Track.t()]) ::
          {:ok, %{entries: [entry()], order: [Ecto.UUID.t()]}} | {:error, Error.t()}
  def remove_block_for_undo(%RecSet{id: id}, tracks) do
    selected = Map.new(tracks, &{&1.id, &1})

    with {:ok, {:removed, rows, rest}} <- edit_block(id, Map.keys(selected), :remove) do
      entries =
        for {{row, previous}, position} <- Enum.with_index(Enum.zip(rows, [nil | rows]), 1),
            Map.has_key?(selected, row.track_id) do
          %{
            track: Map.fetch!(selected, row.track_id),
            role: row.role,
            position: position,
            transition:
              SetTrack.bind_legacy_learning(row.transition, previous && previous.track_id)
          }
        end

      {:ok, %{entries: entries, order: Enum.map(rest, & &1.track_id)}}
    end
  end

  defp edit_block(set_id, track_ids, action) do
    result =
      with_locked_set(set_id, fn _set ->
        rows = RecSetQuery.lock_rows(set_id)
        {block, rest} = Enum.split_with(rows, &(&1.track_id in track_ids))
        apply_block_edit(rows, block, rest, action)
      end)

    if match?({:ok, change} when change != :unchanged, result), do: broadcast_set_changed(set_id)
    result
  end

  defp apply_block_edit(rows, block, rest, {:carry, position, expected, count}) do
    cond do
      Enum.map(rows, & &1.track_id) != expected ->
        {:error, Error.new(:stale_order, "The queue order has changed")}

      length(block) != count ->
        {:error, Error.new(:track_not_in_set, "Track is no longer in this set")}

      true ->
        with {:ok, :changed} <- apply_block_edit(rows, block, rest, {:position, position}) do
          updated = RecSetQuery.rows(hd(rows).rec_set_id)

          {:ok,
           %{entries: rows, order: Enum.map(updated, & &1.track_id), snapshot: snapshot(updated)}}
        end
    end
  end

  defp apply_block_edit(_rows, [], _rest, _action),
    do: {:error, Error.new(:track_not_in_set, "Track is no longer in this set")}

  defp apply_block_edit(rows, block, rest, :remove) do
    Enum.each(block, &Repo.delete!/1)
    persist_order(rows, Enum.map(rest, &{&1.track_id, &1.role}))
    {:ok, {:removed, rows, rest}}
  end

  defp apply_block_edit(_rows, _block, rest, {:position, position})
       when not is_integer(position) or position < 1 or position > length(rest) + 1 do
    {:error,
     Error.new(:invalid_position, "Position is outside the set", %{
       max_position: length(rest) + 1
     })}
  end

  defp apply_block_edit(rows, block, rest, {:position, position}) do
    {before, later} = Enum.split(rest, position - 1)
    ordered = before ++ block ++ later

    if ordered == rows do
      {:ok, :unchanged}
    else
      persist_order(rows, Enum.map(ordered, &{&1.track_id, &1.role}))
      {:ok, :changed}
    end
  end

  @doc """
  Puts removed entries back where they were, each with its section and the
  transition that led into it: the undo of `remove/2` and `remove_block/2`.
  An entry that is a member again is left alone. A booth undo supplies the expected
  remaining track IDs so a newer queue edit can invalidate the saved position.
  """
  @spec restore(RecSet.t(), [entry()], [Ecto.UUID.t()] | nil) :: :ok | {:error, term()}
  def restore(%RecSet{id: id}, seats, expected_order \\ nil) do
    result =
      with_locked_set(id, fn _ ->
        rows = RecSetQuery.lock_rows(id)

        if is_list(expected_order) and Enum.map(rows, & &1.track_id) != expected_order do
          {:error, Error.new(:stale_order, "The queue order has changed")}
        else
          restore_locked(id, seats, rows)
        end
      end)

    with {:ok, change} <- result do
      if change == :restored, do: broadcast_set_changed(id)
      :ok
    end
  end

  @typedoc "The seats an edit replaced, as stored, and the order it left in their place."
  @type rewrite :: %{
          required(:entries) => [SetTrack.t()],
          required(:order) => [Ecto.UUID.t()],
          optional(:snapshot) => [map()]
        }

  @doc """
  Puts back the whole running order before a plan, remix or move, exactly as it
  was stored. A newer order is never overwritten.
  """
  @spec restore_all(RecSet.t(), rewrite()) :: :ok | {:error, term()}
  def restore_all(%RecSet{id: id} = set, %{entries: seats} = edit) do
    result =
      with_locked_set(id, fn _set ->
        if current_edit?(RecSetQuery.lock_rows(id), edit) do
          clear_quiet(set)
          reseat(id, seats)
        else
          {:error, Error.new(:stale_order, "The queue order has changed")}
        end
      end)

    with {:ok, :restored} <- result do
      broadcast_set_changed(id)
      :ok
    end
  end

  defp current_edit?(rows, edit) do
    Enum.map(rows, & &1.track_id) == edit.order and
      (not Map.has_key?(edit, :snapshot) or snapshot(rows) == edit.snapshot)
  end

  defp snapshot(rows), do: Enum.map(rows, &Map.take(&1, [:id, :position, :role, :transition]))

  defp reseat(id, seats) do
    Enum.reduce_while(seats, {:ok, :restored}, fn seat, done ->
      case insert_entry(id, %{id: seat.track_id}, seat.position, seat.role, seat.transition) do
        {:ok, _row} -> {:cont, done}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp restore_locked(id, seats, rows) do
    members = MapSet.new(rows, & &1.track_id)

    missing =
      seats
      |> Enum.reject(&MapSet.member?(members, &1.track.id))
      |> Enum.uniq_by(& &1.track.id)
      |> Enum.sort_by(& &1.position)

    restore_seats(missing, id, rows, [])
  end

  defp restore_seats([], _id, _rows, []), do: {:ok, :unchanged}

  defp restore_seats([], _id, rows, added) do
    order = Enum.map(rows, &{&1.track_id, &1.role})

    restored =
      Enum.reduce(Enum.reverse(added), order, fn row, acc ->
        List.insert_at(acc, row.position - 1, {row.track_id, row.role})
      end)

    persist_order(rows ++ added, restored)
    {:ok, :restored}
  end

  defp restore_seats([seat | rest], id, rows, added) do
    with {:ok, row} <- insert_entry(id, seat.track, seat.position, seat.role, seat.transition) do
      restore_seats(rest, id, rows, [row | added])
    end
  end

  defp edit_order(set_id, track_id, action) do
    case edit_order_quiet(set_id, track_id, action) do
      {:ok, :changed} ->
        broadcast_set_changed(set_id)
        :ok

      {:ok, :unchanged} ->
        :ok

      {:error, %Error{code: code}}
      when is_atom(action) and code in [:set_not_found, :track_not_in_set] ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp edit_order_quiet(set_id, track_id, action) do
    with_locked_set(set_id, fn _set ->
      rows = RecSetQuery.lock_rows(set_id)

      case Enum.find_index(rows, &(&1.track_id == track_id)) do
        nil -> {:error, Error.new(:track_not_in_set, "Track is no longer in this set")}
        index -> apply_order_edit(rows, index, action)
      end
    end)
  end

  defp apply_order_edit(rows, _index, {:position, position})
       when not is_integer(position) or position < 1 or position > length(rows) do
    {:error,
     Error.new(:invalid_position, "Position is outside the set", %{max_position: length(rows)})}
  end

  defp apply_order_edit(rows, index, :remove) do
    remove_row(rows, index)
    {:ok, :changed}
  end

  defp apply_order_edit(rows, index, {:remove, track}) do
    {row, rest} = remove_row(rows, index)
    previous_id = if index > 0, do: Enum.at(rows, index - 1).track_id
    transition = SetTrack.bind_legacy_learning(row.transition, previous_id)
    entry = %{track: track, role: row.role, position: index + 1, transition: transition}

    {:ok, %{entry: entry, order: Enum.map(rest, & &1.track_id)}}
  end

  defp apply_order_edit(rows, index, action) do
    {row, rest} = List.pop_at(rows, index)
    ordered = List.insert_at(rest, move_index(action, index, length(rest)), row)

    if ordered == rows do
      {:ok, :unchanged}
    else
      persist_order(rows, Enum.map(ordered, &{&1.track_id, &1.role}))
      {:ok, :changed}
    end
  end

  defp remove_row(rows, index) do
    {row, rest} = List.pop_at(rows, index)
    Repo.delete!(row)
    persist_order(rows, Enum.map(rest, &{&1.track_id, &1.role}))
    {row, rest}
  end

  defp persist_order(before, track_roles, trios \\ nil) do
    # Bind older fire times while the outgoing record can still be identified.
    originals =
      before
      |> Enum.zip([nil | before])
      |> Map.new(fn {row, prev} -> {row.track_id, {row, prev && prev.track_id}} end)

    ordered =
      for {{track_id, role}, pos} <- Enum.with_index(track_roles, 1) do
        {row, from_id} = Map.fetch!(originals, track_id)

        decision =
          row.transition
          |> SetTrack.bind_legacy_learning(from_id)
          |> update_trio(trios, track_id)

        row
        |> SetTrack.changeset(%{position: pos, role: role, transition: decision})
        |> Repo.update!()
      end

    # A remix reconnects the whole order itself.
    if is_nil(trios), do: suggest_new_pairs(ordered, originals)
  end

  defp suggest_new_pairs(ordered, originals) do
    for [prev, row] <- Enum.chunk_every(ordered, 2, 1, :discard),
        {_, from_id} = Map.fetch!(originals, row.track_id),
        from_id != prev.track_id,
        do: {:ok, _} = suggest_new_pair(prev, row, row.position)
  end

  # The tempo and key that chose a suggestion belong to one pair. Behind another
  # recording it is chosen again; what the DJ picked or taught rides along.
  defp suggest_new_pair(prev, %{transition: %{"enabled" => true} = saved} = row, position) do
    if keep_decision?(saved) do
      {:ok, row}
    else
      [from, to] = Repo.preload([prev, row], track: :soundcharts_song)
      save_connection(row, suggest_transition(from.track, to.track, position))
    end
  end

  defp suggest_new_pair(_prev, row, _position), do: {:ok, row}

  defp update_trio(decision, nil, _track_id), do: decision

  defp update_trio(decision, trios, track_id) do
    case trios[track_id] do
      nil -> decision && Map.delete(decision, "trio")
      intent -> Map.put(decision || %{}, "trio", intent)
    end
  end

  defp move_index(:top, _index, _last), do: 0
  defp move_index(:bottom, _index, last), do: last
  defp move_index({:position, position}, _index, _last), do: position - 1
  defp move_index(:up, index, _last), do: max(index - 1, 0)
  defp move_index(:down, index, last), do: min(index + 1, last)

  @doc """
  Hands every set seat of `loser_track_id` to `keeper_track_id` — the dedup
  calls this when it quarantines a duplicate, so no set keeps pointing at the
  copy that left the library (the silent party-breaker: the entry looked fine
  until the pre-trip check flagged a ghost). When the keeper already sits in
  the same set, the duplicate's row is dropped and the order reindexed. The
  pair's transition decision rides along (same song; timing re-derives from
  the keeper's markers at hint time). Saved group queues and group styles follow
  too. Undoing the dedup batch does NOT undo the adoption — both copies are the
  same recording, the seat stays valid.
  """
  @spec adopt_memberships(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, non_neg_integer()}
  def adopt_memberships(loser_track_id, keeper_track_id) do
    # Groups lock before sets, the order in which a group queue starts.
    SetGroups.adopt_style(loser_track_id, keeper_track_id)
    GroupSessions.adopt_track(loser_track_id, keeper_track_id)

    rows = RecSetQuery.rows_for_track(loser_track_id)

    affected =
      Enum.map(rows, fn row ->
        adopt_row(row, keeper_track_id)
        row.rec_set_id
      end)

    affected |> Enum.uniq() |> Enum.each(&broadcast_set_changed/1)
    {:ok, length(rows)}
  end

  defp adopt_row(row, keeper_track_id) do
    case RecSetQuery.fetch_row(row.rec_set_id, keeper_track_id) do
      {:ok, _already_member} ->
        edit_order_quiet(row.rec_set_id, row.track_id, :remove)

      {:error, :not_a_member} ->
        row |> SetTrack.changeset(%{track_id: keeper_track_id}) |> Repo.update()
    end
  end

  # ── Connections (transition INTO an entry, from the previous track) ──────────

  @doc """
  Suggests a handoff from `prev` to `this` using marked vocal onsets or the
  pair's mix markers, tempo, energy and harmony. Only the decision persists.
  The booth resolves source positions from the current tracks on each hint.
  """
  @spec suggest_transition(Library.Track.t(), Library.Track.t()) :: map()
  def suggest_transition(prev, this) do
    if match = TransitionTiming.vocal_handoff(prev, this) do
      %{
        "enabled" => true,
        "type" => "cut",
        "vocal_from_track_id" => prev.id,
        "reason" => TransitionChooser.vocal_reason(match.phrase)
      }
    else
      suggest_mix(prev, this)
    end
  end

  @doc "Suggests a set handoff at the one-based audible position of the receiving record."
  @spec suggest_transition(Library.Track.t(), Library.Track.t(), pos_integer()) :: map()
  def suggest_transition(prev, incoming, position) do
    ordinary = suggest_transition(prev, incoming)

    if Trio.boundary?(position) and is_nil(ordinary["vocal_from_track_id"]) do
      Trio.closing(prev, incoming, ordinary)
    else
      ordinary
    end
  end

  @doc "Which automatic techniques the markers and measured signals support on this pair."
  @spec transition_options(Library.Track.t(), Library.Track.t()) :: map()
  def transition_options(outgoing, incoming) do
    TransitionChooser.options(
      Library.effective(outgoing),
      Library.effective(incoming),
      Marker.outro(outgoing),
      Marker.intro(incoming)
    )
  end

  defp suggest_mix(prev, this) do
    out = Marker.outro(prev)
    intro = Marker.intro(this)
    a = Library.effective(prev)
    b = Library.effective(this)

    {type, reason} = TransitionChooser.choose(a, b, out, intro)

    %{
      "enabled" => true,
      "type" => type,
      # Por que o console escolheu esta transição — mostrado na UI para tirar o
      # "mistério" da remixagem automática.
      "reason" => TrackConnection.explain(reason, prev, this)
    }
  end

  @doc """
  Sets the incoming transition on the entry that receives it (the later track).
  A track no longer in the set (edited elsewhere) is an error, not a crash.
  """
  @spec connect(RecSet.t(), Library.Track.t(), map()) ::
          {:ok, SetTrack.t()} | {:error, :not_a_member | Ecto.Changeset.t()}
  def connect(%RecSet{id: set_id} = set, track, attrs) do
    with {:ok, row} <- connect_quiet(set, track, attrs) do
      broadcast_set_changed(set_id)
      {:ok, row}
    end
  end

  @doc "Connects the displayed pair if it is still adjacent, deriving its position under the set lock."
  @spec connect_suggested_pair(RecSet.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, SetTrack.t()} | {:error, term()}
  def connect_suggested_pair(%RecSet{} = set, from_id, to_id),
    do: edit_pair(set, from_id, to_id, :suggest)

  @doc "Pins sequential playback to the pair still displayed in the editor."
  @spec play_sequential_pair(RecSet.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, SetTrack.t()} | {:error, term()}
  def play_sequential_pair(%RecSet{} = set, from_id, to_id),
    do: edit_pair(set, from_id, to_id, :sequential)

  @doc """
  Changes the effect only while both the displayed pair and its saved effect
  still match. Repeating the saved choice preserves its reason and timing.
  """
  @spec change_transition_type(RecSet.t(), Ecto.UUID.t(), Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, :unchanged | :changed} | {:error, Error.t() | Ecto.Changeset.t()}
  def change_transition_type(%RecSet{} = set, from_id, to_id, previous, type)
      when type in @transition_types,
      do: edit_pair(set, from_id, to_id, {:type, previous, type})

  def change_transition_type(%RecSet{}, _from_id, _to_id, _previous, _type),
    do: {:error, Error.new(:invalid_transition, "Unknown transition type")}

  defp edit_pair(%RecSet{id: id}, from_id, to_id, mode) do
    result =
      with_locked_set(id, fn set ->
        pair =
          set.id
          |> RecSetQuery.lock_rows()
          |> Enum.with_index(1)
          |> Enum.drop_while(fn {row, _position} -> row.track_id != from_id end)
          |> Enum.take(2)

        case pair do
          [{prev, _}, {%{track_id: ^to_id} = row, position}] ->
            edit_pair_decision(prev, row, position, mode)

          _stale ->
            stale_transition()
        end
      end)

    if match?({:ok, changed} when changed != :unchanged, result), do: broadcast_set_changed(id)
    result
  end

  defp edit_pair_decision(_prev, row, _position, {:type, previous, type}),
    do: update_transition_type(row, previous, type)

  defp edit_pair_decision(_prev, row, _position, :sequential),
    do: save_connection(row, %{"enabled" => false, "type" => "cut"})

  defp edit_pair_decision(_prev, %{transition: %{"enabled" => true}} = row, _position, :suggest),
    do: {:ok, row}

  defp edit_pair_decision(prev, row, position, :suggest) do
    [from, to] = Repo.preload([prev, row], track: :soundcharts_song)
    save_connection(row, suggest_transition(from.track, to.track, position))
  end

  defp connect_quiet(%RecSet{id: set_id}, %{id: track_id}, attrs) do
    with {:ok, row} <- RecSetQuery.fetch_row(set_id, track_id), do: save_connection(row, attrs)
  end

  # Like a type change, a pair edit keeps the DJ's pause override and trio intent.
  defp save_connection(row, attrs) do
    saved = Map.take(row.transition || %{}, ["breather", "trio"])
    decision = Map.merge(saved, normalize_transition(attrs))
    row |> SetTrack.changeset(%{transition: decision}) |> Repo.update()
  end

  defp update_transition_type(%{transition: %{"enabled" => true} = saved} = row, previous, type) do
    case saved["type"] || "cut" do
      ^type ->
        {:ok, :unchanged}

      ^previous ->
        decision =
          saved
          |> Map.take(["breather", "trio"])
          |> Map.put("type", type)
          |> normalize_transition()

        with {:ok, _} <- row |> SetTrack.changeset(%{transition: decision}) |> Repo.update(),
             do: {:ok, :changed}

      _other ->
        stale_transition()
    end
  end

  defp update_transition_type(_row, _previous, _type), do: stale_transition()

  defp stale_transition, do: {:error, Error.new(:stale_transition, "The connection has changed")}

  @doc "Clears the incoming transition on an entry (back to plain sequential play)."
  @spec disconnect(RecSet.t(), Library.Track.t()) ::
          {:ok, SetTrack.t()} | {:error, :not_a_member | Ecto.Changeset.t()}
  def disconnect(%RecSet{id: set_id}, %{id: track_id}) do
    with {:ok, row} <- RecSetQuery.fetch_row(set_id, track_id),
         {:ok, updated} <- row |> SetTrack.changeset(%{transition: nil}) |> Repo.update() do
      broadcast_set_changed(set_id)
      {:ok, updated}
    end
  end

  @doc """
  Records where the DJ ACTUALLY fired `from_track` into `receiving_track` (the T
  key, or the AUTO window after postponing): the point persists as
  `"learned_from_ms"` on the receiving entry and wins over marker-derived timing
  from then on. Returns `:ignored` when the pair isn't consecutive in the
  CURRENT order, the connection is off, the fire landed in the front half of
  the outgoing track (that's a skip, not a mix-out), or it's within 5s of what
  the console would already do. Re-suggesting or re-typing the pair wipes the
  learning — a fresh decision restarts from markers.
  """
  @spec learn_fire_point(Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), integer()) ::
          {:ok, non_neg_integer()} | :ignored
  def learn_fire_point(set_id, receiving_track_id, from_track_id, at_ms)
      when is_binary(set_id) and is_integer(at_ms) do
    entries = RecSetQuery.ordered_entries(set_id)
    idx = Enum.find_index(entries, &(&1.track.id == receiving_track_id))

    with true <- is_integer(idx) and idx > 0,
         %{track: %{id: ^from_track_id} = outgoing} <- Enum.at(entries, idx - 1),
         %{transition: %{"enabled" => true} = transition} = entry <- Enum.at(entries, idx),
         false <- breather?(entry),
         true <-
           TransitionTiming.learnable?(
             at_ms,
             effective_transition(entry, outgoing),
             outgoing,
             entry.track
           ) do
      persist_learned(
        set_id,
        receiving_track_id,
        Map.put(transition, "learned_from_track_id", from_track_id),
        at_ms
      )
    else
      _not_learnable -> :ignored
    end
  end

  defp persist_learned(set_id, track_id, transition, at_ms) do
    with {:ok, row} <- RecSetQuery.fetch_row(set_id, track_id),
         {:ok, _row} <-
           row
           |> SetTrack.changeset(%{transition: Map.put(transition, "learned_from_ms", at_ms)})
           |> Repo.update() do
      broadcast_set_changed(set_id)
      {:ok, at_ms}
    else
      _gone -> :ignored
    end
  end

  @doc """
  Auto-connects every consecutive pair (suggest + persist). Breathers are NOT
  stamped here: the salão cadence is decided by POSITION at read time (see
  `breather?/1`), so a reorder never drags a pause around — only hand
  overrides on a pair ride along, and they are preserved. `{:ok, count}`.
  """
  @spec connect_all(RecSet.t()) :: {:ok, non_neg_integer()}
  def connect_all(%RecSet{id: id} = set) do
    {:ok, count} = connect_all_quiet(set)
    broadcast_set_changed(id)
    {:ok, count}
  end

  @doc "`connect_all/1` without the broadcast — for batch owners that notify once at the end."
  @spec connect_all_quiet(RecSet.t()) :: {:ok, non_neg_integer()}
  def connect_all_quiet(%RecSet{id: id}) do
    Repo.transact(fn ->
      case RecSetQuery.lock(id) do
        nil -> {:ok, 0}
        set -> {:ok, connect_pairs_quiet(set)}
      end
    end)
  end

  defp connect_pairs_quiet(set) do
    # Bulk suggestions and concurrent edits must agree on the same decisions.
    RecSetQuery.lock_rows(set.id)
    pairs = set |> entries() |> Enum.chunk_every(2, 1, :discard)

    Enum.each(pairs, fn [prev, next] ->
      unless keep_decision?(next.transition || %{}),
        do: {:ok, _} = suggest_pair(set, prev, next)
    end)

    length(pairs)
  end

  defp suggest_pair(set, prev, next) do
    choices = Map.take(next.transition || %{}, ["breather", "trio"])
    suggestion = suggest_transition(prev.track, next.track, next.position)
    connect_quiet(set, next.track, Map.merge(suggestion, choices))
  end

  # Existing rows distinguish hand-picked effects from suggestions by their absent reason.
  defp keep_decision?(%{"enabled" => false}), do: true
  defp keep_decision?(%{"learned_from_ms" => ms}) when is_integer(ms), do: true
  defp keep_decision?(%{"enabled" => true} = saved), do: is_nil(saved["reason"])
  defp keep_decision?(_), do: false

  @doc """
  Marks/unmarks this entry's incoming boundary as a respiro, keeping the rest
  of the decision. Marking an unconnected entry starts from the respiro
  default (echo treatment).
  """
  @spec set_breather(RecSet.t(), Library.Track.t(), boolean()) ::
          {:ok, SetTrack.t()} | {:error, :not_a_member | Ecto.Changeset.t()}
  def set_breather(%RecSet{id: set_id}, track, state)
      when is_boolean(state) or is_nil(state) do
    result =
      Repo.transact(fn ->
        set_id |> RecSetQuery.lock_row(track.id) |> save_breather(state)
      end)

    if match?({:ok, _}, result), do: broadcast_set_changed(set_id)
    result
  end

  defp save_breather(nil, _state), do: {:error, :not_a_member}

  defp save_breather(row, state) do
    decision = row.transition || %{"enabled" => true, "type" => "echo", "reason" => nil}
    # A pause edit keeps the pair's authored effect and learned timing.
    updated =
      if is_nil(state),
        do: Map.delete(decision, "breather"),
        else: Map.put(decision, "breather", state)

    row |> SetTrack.changeset(%{transition: updated}) |> Repo.update()
  end

  # Only the DECISION persists (enabled/type/reason); timing keys are dropped —
  # they froze marker positions from plan day and went stale (the "Tramontina"
  # root cause). Legacy rows may still carry them; hints always overwrite.
  # "learned_from_ms" (a REAL fire the DJ performed) is the one exception, and
  # even it is wiped here: re-deciding a pair restarts from markers.
  defp normalize_transition(attrs) do
    type = attrs["type"] || attrs[:type]
    reason = attrs["reason"] || attrs[:reason]

    decision = %{
      "enabled" => Map.get(attrs, "enabled", Map.get(attrs, :enabled, true)) != false,
      # An unknown type degrades to the SAFEST behavior (plain cut), never to an
      # overlap the engine would then execute with bogus parameters.
      "type" => if(type in @transition_types, do: type, else: "cut"),
      # Preserved when the console suggested it; nil for a hand-set transition.
      "reason" => reason
    }

    decision =
      if decision["type"] == "cut" do
        Map.merge(
          decision,
          Map.take(attrs, [
            "vocal_from_track_id",
            "finish_from_track_id",
            "repeated_entry_from_track_id"
          ])
        )
      else
        decision
      end

    decision = Map.merge(decision, Map.take(attrs, ["trio"]))

    # O override de respiro é DECISÃO (true fixa, false desliga, ausente segue
    # a cadência posicional), então sobrevive à normalização.
    case Map.get(attrs, "breather", Map.get(attrs, :breather)) do
      value when is_boolean(value) -> Map.put(decision, "breather", value)
      _cadence -> decision
    end
  end

  @doc """
  Ranked candidates to append next: scored from the last track (or as an opening
  when the set is empty), anchored on the set's `target_style` and an optional
  `:target_intensity` (the active section's energy target). Excludes members.
  """
  @spec next_candidates(RecSet.t(), keyword()) :: [Mixing.suggestion()]
  def next_candidates(%RecSet{} = set, opts \\ []) do
    Mixing.rank(rank_opts(set, opts))
  end

  @doc """
  Opening candidates for an empty set: ranked by style + an opening-strength
  intensity + rating (no previous track, so no harmony/BPM).
  """
  @spec suggest_opening(RecSet.t(), keyword()) :: [Mixing.suggestion()]
  def suggest_opening(%RecSet{} = set, opts \\ []) do
    set
    |> rank_opts(opts)
    |> Keyword.put(:prev, nil)
    |> Keyword.put(
      :target_intensity,
      opts[:target_intensity] || Mixing.target_intensity("abertura")
    )
    |> Mixing.rank()
  end

  @doc "Extends the set with up to `:count` tracks using the console filters, weights and trio planner."
  @spec auto_fill(RecSet.t(), keyword()) ::
          {:ok, RecSet.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def auto_fill(%RecSet{id: id}, opts \\ []) do
    fill_batch(id, Keyword.get(opts, :count, 8), nil, opts)
  end

  @doc """
  Fills a section: appends `count` tracks targeting the section role's energy,
  chained from the last track and anchored on the set's style. Each appended track
  is tagged with `role`. Stops early if no candidate remains.
  """
  @spec fill_section(RecSet.t(), String.t(), pos_integer(), keyword()) ::
          {:ok, RecSet.t()} | {:error, Ecto.Changeset.t() | Error.t()}
  def fill_section(%RecSet{id: id}, role, count, opts \\ [])
      when is_integer(count) and count > 0 do
    fill_batch(
      id,
      count,
      role,
      Keyword.put(opts, :target_intensity, Mixing.target_intensity(role))
    )
  end

  defp fill_batch(id, count, role, opts) do
    with {:ok, filled} <- with_locked_set(id, &append_section(&1, count, role, opts)) do
      broadcast_set_changed(id)
      {:ok, filled}
    end
  end

  @doc "Configurable long-set planning presets read by the set-builder UI."
  @spec plan_presets() :: [map()]
  defdelegate plan_presets, to: Presets, as: :all

  @doc "Maximum number of tracks the planner accepts in one long-set run."
  @spec max_plan_tracks() :: pos_integer()
  defdelegate max_plan_tracks, to: Presets, as: :max_tracks

  @doc "The studio control values a preset pre-fills (allowed/excluded styles, arc shape)."
  @spec preset_fields(String.t()) :: %{
          allow_styles: [String.t()],
          exclude_styles: [String.t()],
          arc_shape: atom()
        }
  defdelegate preset_fields(key), to: Presets, as: :to_config_fields

  @doc """
  Plans (or extends) `set` from raw Planning-Studio form params: validates them
  into a `PlanConfig` and runs the `Planner` (energy arc → ranked, filtered,
  deduped fill → automatic transitions). The whole plan is one transaction, so
  a `:replace` that fails mid-fill rolls back to the untouched set instead of
  committing the clear and losing it. Subscribers hear one broadcast, after commit.
  Returns what `restore_all/2` needs to put the previous order back.
  """
  @spec plan(RecSet.t(), map()) :: {:ok, rewrite()} | {:error, term()}
  def plan(%RecSet{id: id}, params) when is_map(params),
    do: rewrite(id, &apply_plan(&1, PlanConfig.from_params(params)))

  # The previous seats are read under the lock the edit holds, so the undo
  # cannot miss a change another screen made just before it.
  defp rewrite(id, edit) do
    result =
      with_locked_set(id, fn set ->
        seats = RecSetQuery.lock_rows(id)

        with {:ok, _set} <- edit.(set),
             do: {:ok, %{entries: seats, order: Enum.map(RecSetQuery.rows(id), & &1.track_id)}}
      end)

    with {:ok, _rewrite} <- result, do: broadcast_set_changed(id)
    result
  end

  defp apply_plan(set, config) do
    with {:ok, selections} <- Planner.planned_selections(set, config) do
      prepare_plan_membership(set, config.fill_mode)

      save_selections(set, selections)
    end
  end

  # The audible ordinal decides the handoff; the stored tail may have holes.
  # All callers own the set lock or have just inserted the new set.
  defp save_selections(set, selections) do
    tail = RecSetQuery.max_position(set.id)

    result =
      Enum.reduce_while(selections, {:ok, tail}, fn {prev, track, role, ordinal, trio},
                                                    {:ok, last} ->
        transition = prev && suggest_transition(prev, track, ordinal)
        decision = if trio, do: Map.put(transition, "trio", trio), else: transition

        case insert_entry(set.id, track, last + 1, role, decision) do
          {:ok, _row} -> {:cont, {:ok, last + 1}}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:ok, _tail} <- result, do: {:ok, set}
  end

  defp prepare_plan_membership(set, :replace), do: clear_quiet(set)
  defp prepare_plan_membership(set, :append), do: set

  @doc """
  Rephrases the same recordings using the planner's tempo continuity, energy arc
  and trio intentions, then reconnects the resulting sequence. Returns what
  `restore_all/2` needs to put the previous order back.
  """
  @spec remix(RecSet.t()) :: {:ok, rewrite()} | {:error, term()}
  def remix(%RecSet{id: id}), do: rewrite(id, &remix_tracks/1)

  defp remix_tracks(set) do
    rows = RecSetQuery.lock_rows(set.id)

    selections =
      rows
      |> Repo.preload(track: :soundcharts_song)
      |> Enum.map(& &1.track)
      |> Planner.remix_selections(set.target_style)
      |> Enum.to_list()

    roles = Enum.map(selections, fn {_, track, role, _, _} -> {track.id, role} end)
    trios = Map.new(selections, fn {_, track, _, _, trio} -> {track.id, trio} end)
    persist_order(rows, roles, trios)
    connect_pairs_quiet(set)
    {:ok, set}
  end

  defp append_section(set, count, _role, _opts) when count <= 0, do: {:ok, set}

  defp append_section(set, count, role, opts) do
    members = tracks(set)
    pool = Mixing.candidate_pool(Enum.map(members, & &1.id), opts)
    style = Keyword.get(opts, :target_style, set.target_style)
    selections = Planner.section_selections(members, pool, count, role, style, opts)
    save_selections(set, selections)
  end

  @passthrough [
    :weights,
    :harmonic_only,
    :bpm_min,
    :bpm_max,
    :min_rating,
    :exclude_styles,
    :limit
  ]

  # Anchor on the set's style, chain from the last member, exclude every member;
  # console weights/filters (`@passthrough`) flow through unchanged.
  defp rank_opts(%RecSet{} = set, opts) do
    members = RecSetQuery.ordered_tracks(set.id)

    base = [
      target_style: Keyword.get(opts, :target_style, set.target_style),
      target_intensity: Keyword.get(opts, :target_intensity),
      exclude: Enum.map(members, & &1.id),
      limit: Keyword.get(opts, :limit, 10)
    ]

    base =
      case List.last(members) do
        nil ->
          Keyword.put(
            base,
            :target_intensity,
            opts[:target_intensity] || Mixing.target_intensity("abertura")
          )

        last ->
          [{:prev, last} | base]
      end

    Keyword.merge(base, Keyword.take(opts, @passthrough))
  end

  @doc """
  Writes the set as an `.m3u` playlist under `<library_root>/_Sets`. Only present
  tracks are listed; `skipped` counts the missing or quarantined ones left out. A
  set whose name gives the same file as another set's gets a short id suffix.
  `uses_file_uri?` flags paths with line breaks that require a URI-aware player.
  """
  @spec export_m3u(RecSet.t()) ::
          {:ok, %{path: Path.t(), skipped: non_neg_integer(), uses_file_uri?: boolean()}}
          | {:error, term()}
  def export_m3u(%RecSet{id: id}) do
    with {:ok, {filename, tracks}} <- with_locked_set(id, &playlist_contents/1) do
      {present, gone} = Enum.split_with(tracks, &(&1.status == :present))

      with {:ok, export} <- write_playlist(filename, present),
           do: {:ok, Map.put(export, :skipped, length(gone))}
    end
  end

  defp playlist_contents(%RecSet{id: id, name: name}) do
    filename = M3u.export_filename(id, name, RecSetQuery.other_export_names(id))
    {:ok, {filename, RecSetQuery.ordered_tracks(id)}}
  end

  defp write_playlist(filename, tracks) do
    root = Library.library_root()
    dir = Path.join(root, "_Sets")
    path = Path.join(dir, filename)

    playlist = M3u.render(tracks, root)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, playlist.body) do
      {:ok, %{path: path, uses_file_uri?: playlist.uses_file_uri?}}
    end
  end
end
