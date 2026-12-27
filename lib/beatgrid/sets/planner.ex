defmodule Beatgrid.Sets.Planner do
  @moduledoc """
  Builds a long set from a `PlanConfig`: lays out the energy arc, then fills each
  slot by ranking library candidates against that slot's target intensity —
  chained from the previous faixa, anchored on the preset's style journey, filtered
  by the config's styles/BPM/rating, and excluding everything already used (this
  set's members, other recordings of a song already placed, the tracks in the chosen
  other playlists, and — when asked — the artists already placed). Picks one at
  random among the top few, so plans vary.

  The candidate pool is fetched once per plan (every SQL filter, BPM window
  included, is plan-constant) and each slot re-ranks it in memory; the running
  exclude set is threaded the same way (no per-slot re-query). The planner
  yields ordered choices; the owning Sets context persists them and connects
  consecutive tracks within its existing locked transaction.
  """

  alias Beatgrid.{Error, Gold, Library}
  alias Beatgrid.Library.{Marker, Normalize, Tracks, Version}
  alias Beatgrid.Mixing

  alias Beatgrid.Sets.{
    Breather,
    EnergyArc,
    PlanConfig,
    Presets,
    RecSet,
    RecSetQuery,
    Remixer,
    TrackConnection,
    Trio
  }

  alias Beatgrid.Soundcharts.Camelot

  @topk 5

  # Planning weights differ from the live console's: the energy arc (intensity) and
  # tempo continuity (bpm) lead, so respiros actually calm down and the tempo
  # doesn't jump — the user's "arco digno de DJ, reduzindo o tempo aos poucos".
  @weights %{style: 20, harmony: 25, intensity: 35, bpm: 18, rating: 2}

  # "Priorizar bem avaliadas": rating takes the lead but the arc still breathes.
  # An influence, never a filter — the DJ's ratings are sparse, so unrated tracks
  # keep competing on the other dimensions.
  @rating_weights %{style: 15, harmony: 20, intensity: 25, bpm: 12, rating: 28}

  @doc """
  Prepares the candidate pool and returns a stream of `{previous, track, role}`
  choices without mutating the set. The caller consumes the stream once, inside
  the same locked transaction, after clearing a replacement set.
  """
  @spec selections(RecSet.t(), PlanConfig.t()) :: {:ok, Enumerable.t()} | {:error, Error.t()}
  def selections(%RecSet{} = set, %PlanConfig{} = config) do
    with {:ok, selections} <- planned_selections(set, config) do
      {:ok, Stream.map(selections, fn {prev, track, role, _, _} -> {prev, track, role} end)}
    end
  end

  @doc "Ordered choices with their audible position and completed trio intention."
  @spec planned_selections(RecSet.t(), PlanConfig.t()) ::
          {:ok, Enumerable.t()} | {:error, Error.t()}
  def planned_selections(%RecSet{} = set, %PlanConfig{} = config) do
    # Read BEFORE a :replace clears — the reference may be this very set.
    reference = reference_pool(config)
    preset = Presets.get(config.preset)
    members = if config.fill_mode == :append, do: RecSetQuery.ordered_tracks(set.id), else: []
    heard = members ++ RecSetQuery.tracks_in(config.exclude_set_ids || [])
    exclude = MapSet.new(heard, & &1.id)
    {pool, songs} = exclude |> fetch_pool(config, preset, reference) |> unheard_songs(heard)

    if pool == [] do
      {:error, Error.new(:no_candidates, "No tracks match the planning criteria")}
    else
      count = min(plan_count(config, preset, pool), map_size(songs))
      slots = members |> energy_arc(pool, count, config) |> Trio.slots(config.arc_shape)
      opts = [target_style: set.target_style, songs: songs]
      {:ok, select(members, pool, slots, config, exclude, opts)}
    end
  end

  @doc "Orders exactly the supplied, preloaded recordings, with their musical connections and trio intentions."
  @spec remix_selections([Library.Track.t()], String.t() | nil) :: Enumerable.t()
  def remix_selections([], _target_style), do: []

  def remix_selections(tracks, target_style) do
    config = %PlanConfig{mode: :tracks}

    slots =
      []
      |> energy_arc(tracks, length(tracks), config)
      |> Trio.slots(config.arc_shape)
      |> Remixer.targets(tracks)

    select([], tracks, slots, config, MapSet.new(),
      target_style: target_style,
      complete_pool: true
    )
  end

  @doc "Extends the audible order from a prefiltered console pool, honoring the DJ's section and scoring controls."
  @spec section_selections(
          [Library.Track.t()],
          [Library.Track.t()],
          integer(),
          String.t() | nil,
          String.t() | nil,
          keyword()
        ) :: Enumerable.t()
  def section_selections(members, pool, count, role, target_style, opts) do
    excluded = MapSet.new(members, & &1.id)
    config = %PlanConfig{mode: :tracks}
    {pool, songs} = unheard_songs(pool, members)
    count = count |> min(map_size(songs)) |> max(0)
    {prefix, tail} = members |> energy_arc(pool, count, config) |> Enum.split(length(members))

    tail =
      Enum.map(tail, fn slot ->
        %{slot | role: role, target_intensity: opts[:target_intensity] || slot.target_intensity}
      end)

    slots = Trio.slots(prefix ++ tail, config.arc_shape)

    opts =
      Keyword.merge(opts,
        target_style: target_style,
        songs: songs,
        weights: Mixing.clamp_weights(opts[:weights])
      )

    select(members, pool, slots, config, excluded, opts)
  end

  @doc """
  Estimates how many tracks fill `minutes`, from the average duration of present
  library tracks that fit the preset (its excluded styles are left out of the mean).
  """
  @spec estimate_count_for_duration(pos_integer(), keyword()) :: pos_integer()
  def estimate_count_for_duration(minutes, opts \\ []) when is_integer(minutes) and minutes > 0 do
    preset = Presets.get(Keyword.get(opts, :preset, "custom"))

    track_ms = preset.exclude_styles |> Tracks.avg_present_duration_ms() |> duration_ms()

    minutes
    |> Kernel.*(60_000)
    |> Kernel./(track_ms)
    |> ceil()
    |> max(2)
    |> min(preset.max_tracks)
  end

  defp duration_ms(nil), do: 210_000
  defp duration_ms(%Decimal{} = value), do: Decimal.to_float(value)
  defp duration_ms(value), do: value

  # On the floor another recording of a song already played is the same song again.
  # Leaves out every song in `heard` and groups the rest by song.
  defp unheard_songs(pool, heard) do
    heard = MapSet.new(heard, &song_key/1)
    keyed = for track <- pool, key = song_key(track), key not in heard, do: {key, track}
    {Enum.map(keyed, &elem(&1, 1)), Enum.group_by(keyed, &elem(&1, 0), &elem(&1, 1).id)}
  end

  defp song_key(track) do
    artist = Normalize.normalize(track.tag_artist)
    title = Version.base_title(track.tag_title || Path.rootname(track.filename || ""))
    if artist == "" or title == "", do: track.id, else: {artist, title}
  end

  # One SQL fetch per plan (every hard filter is plan-constant); slots re-rank
  # it in memory.
  defp fetch_pool(exclude, config, preset, reference) do
    exclude
    |> MapSet.to_list()
    |> Mixing.candidate_pool(candidate_opts(config, preset, reference))
  end

  defp energy_arc(members, pool, count, config) do
    average_ms = mean_duration(pool)
    prefix_ms = Enum.sum(Enum.map(members, &known_duration(&1, average_ms)))
    available_ms = count * average_ms

    added_ms =
      if config.mode == :duration,
        do: min(config.duration_minutes * 60_000, available_ms),
        else: available_ms

    (length(members) + count)
    |> EnergyArc.plan(config.arc_shape, (prefix_ms + added_ms) / 60_000)
  end

  defp mean_duration(tracks) do
    case for(%{duration_ms: ms} <- tracks, is_integer(ms) and ms > 0, do: ms) do
      [] -> 210_000
      durations -> Enum.sum(durations) / length(durations)
    end
  end

  defp known_duration(%{duration_ms: ms}, _) when is_integer(ms) and ms > 0, do: ms
  defp known_duration(_track, fallback), do: fallback

  defp select(members, pool, all_slots, config, exclude, opts) do
    # Absent when the DJ chose the recordings: a remix keeps every one of them.
    songs = opts[:songs] || %{}

    ctx = %{
      target_style: opts[:target_style],
      complete_pool: opts[:complete_pool] == true,
      existing_count: length(members),
      breather_every: Breather.every(),
      config: config,
      preset: Presets.get(config.preset),
      count: length(all_slots),
      weights: opts[:weights] || weights_for(config),
      harmonic_only: opts[:harmonic_only] == true,
      pool: pool,
      songs: songs,
      expected_ms:
        if(config.mode == :duration,
          do: config.duration_minutes * 60_000 / (length(all_slots) - length(members))
        ),
      average_ms: mean_duration(pool),
      tempos: Trio.tempos(pool),
      profiles: Map.new(pool ++ Enum.take(members, -1), &{&1.id, TrackConnection.profile(&1)}),
      quota: config.gold_every && gold_quota(pool, songs)
    }

    slots = all_slots |> Enum.drop(ctx.existing_count) |> Enum.with_index()
    selection_stream(ctx, slots, members, exclude)
  end

  defp selection_stream(ctx, slots, members, exclude) do
    Stream.resource(
      fn ->
        artists = MapSet.new(members, &artist_key/1)

        since_gold =
          members |> Enum.reverse() |> Enum.take_while(&(not Gold.gold?(&1))) |> length()

        state = %{
          used: exclude,
          artists: artists,
          recent: Enum.take(members, -2),
          since_gold: since_gold,
          elapsed_ms: 0
        }

        {slots, state, nil}
      end,
      fn {slots, acc, previous_pick} ->
        # Advance only when the caller has consumed the previous choice, keeping
        # gold-gap settings reads and random picks interleaved with row writes.
        acc = if previous_pick, do: advance_slot(ctx, acc, previous_pick), else: acc
        next_selection(ctx, slots, acc)
      end,
      fn _state -> :ok end
    )
  end

  # nil = plan from the whole library; a list = restrict the pool to these track
  # ids (the reference set's members). Read once, up front.
  defp reference_pool(%PlanConfig{reference_set_id: id}) when id in [nil, ""], do: nil
  defp reference_pool(%PlanConfig{reference_set_id: id}), do: RecSetQuery.track_ids_in([id])

  defp plan_count(config, preset, pool) do
    config
    |> PlanConfig.count(&estimate_from_pool(pool, &1, preset))
    |> min(preset.max_tracks)
    |> max(1)
  end

  defp estimate_from_pool(pool, minutes, preset) do
    durations = for %{duration_ms: ms} <- pool, is_integer(ms) and ms > 0, do: ms

    case durations do
      [] -> estimate_count_for_duration(minutes, preset: preset.key)
      known -> max(2, ceil(minutes * 60_000 * length(known) / Enum.sum(known)))
    end
  end

  defp next_selection(_ctx, [], acc), do: {:halt, {[], acc, nil}}

  defp next_selection(ctx, [{slot, index} | rest], state) do
    prev = List.last(state.recent)
    position = ctx.existing_count + index + 1
    opts = rank_opts(ctx, slot, index, state.used, prev)

    case ranked_for(ctx, state, length(rest), opts) do
      [] ->
        {:halt, {[], state, nil}}

      ranked ->
        chosen = pick(ranked, ctx, slot, position, state, prev)
        trio = Trio.decision(slot.intent, state.recent, position)
        {[{prev, chosen.track, slot.role, position, trio}], {rest, state, chosen.track}}
    end
  end

  defp advance_slot(ctx, state, track) do
    recordings = Map.get(ctx.songs, song_key(track), [track.id])

    %{
      state
      | used: MapSet.union(state.used, MapSet.new(recordings)),
        artists: MapSet.put(state.artists, artist_key(track)),
        recent: Enum.take(state.recent ++ [track], -2),
        since_gold: next_gold_gap(ctx.config, state.since_gold, track),
        elapsed_ms: state.elapsed_ms + known_duration(track, ctx.average_ms)
    }
  end

  # The gold quota ("garantir 1 ouro a cada N"): when the last N-1 picks had no
  # Selo Ouro, this slot ranks gold candidates only — so no window of N goes
  # gold-less. Before that, a gold the later windows will need is held back. A dry
  # pool falls back to the normal ranking (never stall); a naturally-picked gold
  # resets the gap like a forced one.
  defp ranked_for(%{quota: nil} = ctx, _state, _slots_after, opts),
    do: Mixing.rank_pool(ctx.pool, opts)

  defp ranked_for(%{quota: quota, config: %{gold_every: n}} = ctx, state, slots_after, opts) do
    golds_left = Enum.count(quota.songs, fn [id | _] -> id not in state.used end)

    pool =
      cond do
        state.since_gold >= n - 1 -> quota.golds
        golds_left <= div(slots_after, n) -> quota.plain
        true -> quota.golds_and_plain
      end

    with [] <- Mixing.rank_pool(pool, opts), do: Mixing.rank_pool(ctx.pool, opts)
  end

  # Playing one recording of a song uses up the others, so under the quota a song
  # with a Selo Ouro recording plays in it or waits.
  defp gold_quota(pool, songs) do
    golds = Enum.filter(pool, &Gold.gold?/1)
    ids = MapSet.new(golds, & &1.id)
    gold_songs = for {_song, takes} <- songs, Enum.any?(takes, &(&1 in ids)), do: takes
    kept = gold_songs |> List.flatten() |> MapSet.new()

    %{
      golds: golds,
      songs: gold_songs,
      plain: Enum.reject(pool, &(&1.id in kept)),
      golds_and_plain: Enum.reject(pool, &(&1.id in kept and &1.id not in ids))
    }
  end

  defp adjustment(_ctx, nil, _index, _slot), do: &opening_fit(&1.track)

  defp adjustment(ctx, previous, index, slot) do
    vocal? = not Breather.at_position?(ctx.existing_count + index + 1, ctx.breather_every)
    outgoing = Map.fetch!(ctx.profiles, previous.id)
    signals = Library.effective(previous)
    neighbors = Camelot.neighbors(signals.camelot)
    weights = ctx.weights

    fn suggestion ->
      incoming = Map.fetch!(ctx.profiles, suggestion.track.id)
      connection = TrackConnection.bonus(TrackConnection.evidence(outgoing, incoming, vocal?))

      connection + harmonic_adjustment(suggestion, neighbors, weights.harmony) +
        Trio.tempo_adjustment(slot, signals.bpm, suggestion, weights.bpm)
    end
  end

  # With harmonic planning enabled, neighbors and relative keys deserve the
  # same full weight as unisons. Otherwise compatibility only breaks close ties.
  defp harmonic_adjustment(suggestion, neighbors, weight) do
    if suggestion.camelot in neighbors do
      1 + weight * (1 - suggestion.breakdown.harmony)
    else
      0
    end
  end

  # A DJ's warm-up tag is a stronger signal than a detected first sound.
  # The slot's ordinary energy/style scores still weigh the whole recording.
  defp opening_fit(track) do
    tags = Enum.map(track.tags || [], &Normalize.normalize/1)

    cond do
      Enum.any?(tags, &(&1 in ["abertura", "aquecimento", "warm up", "warmup"])) -> 10
      Enum.any?(tags, &(&1 in ["pico", "pico da pista", "encerramento"])) -> -8
      match?(%{"ms" => ms} when ms <= 8_000, Marker.intro(track)) -> 2
      true -> 0
    end
  end

  defp next_gold_gap(%PlanConfig{gold_every: nil}, since_gold, _track), do: since_gold

  defp next_gold_gap(_config, since_gold, track) do
    if Beatgrid.Gold.gold?(track), do: 0, else: since_gold + 1
  end

  defp rank_opts(ctx, slot, index, exclude, prev) do
    [
      prev: prev,
      adjustment: adjustment(ctx, prev, index, slot),
      target_style:
        Presets.phase_target_style(
          ctx.preset,
          ctx.existing_count + index,
          ctx.count,
          ctx.target_style
        ),
      target_intensity: slot.target_intensity,
      exclude: MapSet.to_list(exclude),
      limit: length(ctx.pool),
      weights: ctx.weights,
      harmonic_only: ctx.harmonic_only
    ] ++ tier_opts(ctx.config)
  end

  # Check continuity across the available pool before gold/top-five preferences.
  defp viable_starts(ctx, slot, position, exclude) do
    if Trio.boundary?(position) and slot.intent, do: Trio.viable_starts(ctx.tempos, exclude)
  end

  defp prefer_viable(ranked, nil), do: ranked

  defp prefer_viable(ranked, viable),
    do: prefer(ranked, true, &MapSet.member?(viable, &1.track.id))

  defp preserve_route(ranked, %{complete_pool: true, tempos: tempos}, used),
    do: prefer_viable(ranked, Trio.reachable_starts(tempos, used))

  defp preserve_route(ranked, _ctx, _used), do: ranked

  defp prefer_near_tempo(ranked, previous) when is_number(previous) and previous > 0 do
    within_reach(ranked, Trio.tempo_limit(), fn candidate ->
      bpm = candidate.bpm
      if is_number(bpm) and bpm > 0, do: max(previous, bpm) / min(previous, bpm)
    end)
  end

  defp prefer_near_tempo(ranked, _previous), do: ranked

  # A duration plan has an approximate clock. Keep musical freedom within one
  # average slot of schedule, and choose the nearest finish on the final pick.
  defp prefer_duration(ranked, %{expected_ms: nil}, _position, _elapsed_ms), do: ranked

  defp prefer_duration(ranked, ctx, position, elapsed_ms) do
    target = ctx.expected_ms * (position - ctx.existing_count) - elapsed_ms
    tolerance = if position == ctx.count, do: 0, else: ctx.expected_ms
    within_reach(ranked, tolerance, &abs(known_duration(&1.track, ctx.average_ms) - target))
  end

  defp within_reach(ranked, tolerance, distance) do
    measured =
      for candidate <- ranked,
          value = distance.(candidate),
          is_number(value),
          do: {candidate, value}

    case measured do
      [] ->
        ranked

      _ ->
        {_, closest} = Enum.min_by(measured, &elem(&1, 1))
        limit = max(tolerance, closest)
        for {candidate, value} <- measured, value <= limit, do: candidate
    end
  end

  # pool_opts/3 may also carry :style_tiers — a scoring knob candidate_pool/2
  # just ignores.
  defp candidate_opts(config, preset, reference) do
    [
      bpm_min: config.bpm_min,
      bpm_max: config.bpm_max,
      min_rating: config.min_rating,
      less_vocals: config.less_vocals
    ] ++ pool_opts(config, preset, reference)
  end

  # Library mode: the whole library, gated by the style whitelist/exclusions. A
  # preset is a starting point: a style the DJ marked is no longer excluded by it.
  defp pool_opts(config, preset, nil) do
    unmarked = preset.exclude_styles -- (config.allow_styles ++ config.secondary_styles)
    [exclude_styles: Enum.uniq(unmarked ++ config.exclude_styles)] ++ style_opts(config)
  end

  # Reference mode: the pool IS the reference set, PLUS any marked style pulled
  # from the full library (the "escape"). The style whitelist/exclusions don't
  # filter the curated reference; tier WEIGHTS still score the escaped tracks.
  defp pool_opts(config, _preset, reference_ids) do
    escape = Enum.uniq(config.allow_styles ++ config.secondary_styles)
    [restrict_ids: reference_ids, escape_styles: escape] ++ tier_opts(config)
  end

  # The style scale: primaries score full, "se muito boa" folders join the pool
  # at a reduced style weight — they only crack the top-K when rating/gold/arc
  # fit make them stand out. Nothing marked = every style, plain affinity.
  @secondary_tier 0.4

  defp style_opts(config) do
    case tiers_map(config) do
      tiers when map_size(tiers) == 0 -> []
      tiers -> [allow_styles: Map.keys(tiers), style_tiers: tiers]
    end
  end

  defp tier_opts(config) do
    case tiers_map(config) do
      tiers when map_size(tiers) == 0 -> []
      tiers -> [style_tiers: tiers]
    end
  end

  defp tiers_map(config) do
    config.secondary_styles
    |> Map.new(&{&1, @secondary_tier})
    |> Map.merge(Map.new(config.allow_styles, &{&1, 1.0}))
  end

  # Harmony chains each pick to the PREVIOUS track's key, and over a long plan
  # that locks the whole playlist into one key neighborhood ("playlist só de
  # 9A") — so planning zeroes it unless the DJ opts back in with match_keys.
  # The live console keeps its harmony weight: there it scores one next track,
  # not a 96-long chain.
  defp weights_for(config) do
    base = if config.prioritize_rating, do: @rating_weights, else: @weights
    if config.match_keys, do: base, else: %{base | harmony: 0}
  end

  # The hard pool and scheduled gold quota have already been applied. Keep the
  # outgoing tempo within reach before favoring an artist, a complete trio or
  # a highlight. Missing tempo on both sides leaves the other signals in charge.
  defp pick(ranked, ctx, slot, position, state, prev) do
    previous_bpm = prev && Library.effective(prev).bpm

    ranked
    |> prefer_near_tempo(previous_bpm)
    |> preserve_route(ctx, state.used)
    |> prefer_viable(viable_starts(ctx, slot, position, state.used))
    |> prefer(
      ctx.config.avoid_artist_repeat,
      &(not MapSet.member?(state.artists, artist_key(&1.track)))
    )
    |> prefer_duration(ctx, position, state.elapsed_ms)
    |> Enum.take(@topk)
    |> prefer(true, gold_preference(slot))
    |> pick_close()
  end

  # Keep variation among musically equivalent options. A tiny or depleted
  # pool should not give a clearly weaker choice the same odds as its leader.
  defp pick_close([best | _] = ranked) do
    ranked |> Enum.take_while(&(&1.score >= best.score - 0.5)) |> Enum.random()
  end

  defp prefer(pool, false, _keep?), do: pool

  defp prefer(pool, true, keep?) do
    case Enum.filter(pool, keep?) do
      [] -> pool
      kept -> kept
    end
  end

  defp gold_preference(slot) do
    prefer_gold = Map.get(slot, :prefer_gold, slot.role == "pico")
    &(Gold.gold?(&1.track) == prefer_gold)
  end

  defp artist_key(track), do: track.norm_artist || track.tag_artist
end
