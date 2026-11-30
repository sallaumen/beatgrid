defmodule Beatgrid.Sets.Planner do
  @moduledoc """
  Builds a long set from a `PlanConfig`: lays out the energy arc, then fills each
  slot by ranking library candidates against that slot's target intensity —
  chained from the previous faixa, anchored on the preset's style journey, filtered
  by the config's styles/BPM/rating, and excluding everything already used (this
  set's members, the tracks in the chosen other playlists, and — when asked — the
  artists already placed). Picks one at random among the top few, so plans vary.

  The candidate pool is fetched once per plan (every SQL filter, BPM window
  included, is plan-constant) and each slot re-ranks it in memory; the running
  exclude set is threaded the same way (no per-slot re-query). The planner
  yields ordered choices; the owning Sets context persists them and connects
  consecutive tracks within its existing locked transaction.
  """

  alias Beatgrid.{Error, Gold, Library}
  alias Beatgrid.Library.{Marker, Normalize, Tracks}
  alias Beatgrid.Mixing

  alias Beatgrid.Sets.{
    Breather,
    EnergyArc,
    PlanConfig,
    Presets,
    RecSet,
    RecSetQuery,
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
    exclude = initial_exclusions(members, config)
    pool = fetch_pool(exclude, config, preset, reference)

    if pool == [] do
      {:error, Error.new(:no_candidates, "No tracks match the planning criteria")}
    else
      ctx = %{
        target_style: set.target_style,
        existing_count: length(members),
        breather_every: Breather.every(),
        config: config,
        preset: preset,
        count: min(plan_count(config, preset, pool), length(pool)),
        pool: pool,
        tempos: Trio.tempos(pool),
        profiles: Map.new(pool ++ Enum.take(members, -1), &{&1.id, TrackConnection.profile(&1)}),
        gold_pool: Enum.filter(pool, &Gold.gold?/1)
      }

      {:ok, selection_stream(ctx, members, exclude)}
    end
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

  defp initial_exclusions(members, config) do
    MapSet.new(
      Enum.map(members, & &1.id) ++ RecSetQuery.cross_set_track_ids(config.exclude_set_ids)
    )
  end

  # One SQL fetch per plan (every hard filter is plan-constant); slots re-rank
  # it in memory.
  defp fetch_pool(exclude, config, preset, reference) do
    exclude
    |> MapSet.to_list()
    |> Mixing.candidate_pool(candidate_opts(config, preset, reference))
  end

  defp selection_stream(ctx, members, exclude) do
    Stream.resource(
      fn ->
        artists = MapSet.new(members, &artist_key/1)

        since_gold =
          members |> Enum.reverse() |> Enum.take_while(&(not Gold.gold?(&1))) |> length()

        slots =
          (ctx.count + ctx.existing_count)
          |> EnergyArc.plan(ctx.config.arc_shape)
          |> Trio.slots(ctx.config.arc_shape)
          |> Enum.drop(ctx.existing_count)
          |> Enum.with_index()

        {slots, {exclude, artists, Enum.take(members, -2), since_gold}, nil}
      end,
      fn {slots, acc, previous_pick} ->
        # Advance only when the caller has consumed the previous choice, keeping
        # gold-gap settings reads and random picks interleaved with row writes.
        acc = if previous_pick, do: advance_slot(ctx.config, acc, previous_pick), else: acc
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

  defp next_selection(ctx, [{slot, index} | rest], {exclude, artists, recent, since_gold} = acc) do
    prev = List.last(recent)
    position = ctx.existing_count + index + 1
    opts = rank_opts(ctx, slot, index, exclude, prev)
    continuity = trio_continuity(ctx, slot, position, exclude, prev)

    case ranked_for(ctx, since_gold, opts) do
      [] ->
        {[], {rest, acc, nil}}

      ranked ->
        chosen = pick(ranked, artists, ctx.config.avoid_artist_repeat, slot.role, continuity)
        trio = Trio.decision(slot.intent, recent, position)
        {[{prev, chosen.track, slot.role, position, trio}], {rest, acc, chosen.track}}
    end
  end

  defp advance_slot(config, {exclude, artists, recent, since_gold}, track) do
    {MapSet.put(exclude, track.id), MapSet.put(artists, artist_key(track)),
     Enum.take(recent ++ [track], -2), next_gold_gap(config, since_gold, track)}
  end

  # The gold quota ("garantir 1 ouro a cada N"): when the last N-1 picks had no
  # Selo Ouro, this slot ranks gold candidates only — so no window of N goes
  # gold-less. A dry gold pool falls back to the normal ranking (never stall);
  # a naturally-picked gold resets the gap like a forced one.
  defp ranked_for(%{config: %PlanConfig{gold_every: n}} = ctx, since_gold, opts)
       when is_integer(n) and since_gold >= n - 1 do
    case Mixing.rank_pool(ctx.gold_pool, opts) do
      [] -> Mixing.rank_pool(ctx.pool, opts)
      golds -> golds
    end
  end

  defp ranked_for(ctx, _since_gold, opts), do: Mixing.rank_pool(ctx.pool, opts)

  defp adjustment(_ctx, nil, _index, _slot), do: &opening_fit(&1.track)

  defp adjustment(ctx, previous, index, slot) do
    vocal? = not Breather.at_position?(ctx.existing_count + index + 1, ctx.breather_every)
    outgoing = Map.fetch!(ctx.profiles, previous.id)
    signals = Library.effective(previous)
    neighbors = Camelot.neighbors(signals.camelot)
    weights = weights_for(ctx.config)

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
      target_style: Presets.phase_target_style(ctx.preset, index, ctx.count, ctx.target_style),
      target_intensity: slot.target_intensity,
      exclude: MapSet.to_list(exclude),
      limit: length(ctx.pool),
      weights: weights_for(ctx.config)
    ] ++ tier_opts(ctx.config)
  end

  # Check continuity across the available pool before gold/top-five preferences.
  # A chosen artist spread or scheduled gold quota has already narrowed the field.
  defp trio_continuity(_ctx, _slot, _position, _exclude, nil), do: fn _ -> true end

  defp trio_continuity(ctx, slot, position, exclude, prev) do
    cond do
      Trio.boundary?(position) and not is_nil(slot.intent) ->
        viable = Trio.viable_starts(ctx.tempos, exclude)
        fn candidate -> MapSet.member?(viable, candidate.track.id) end

      not Trio.boundary?(position) ->
        previous = Library.effective(prev).bpm
        fn candidate -> close_tempo?(previous, candidate.bpm) end

      true ->
        fn _ -> true end
    end
  end

  defp close_tempo?(a, b) when is_number(a) and a > 0 and is_number(b) and b > 0,
    do: max(a, b) <= min(a, b) * 1.12

  defp close_tempo?(_, _), do: false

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

  # Library mode: the whole library, gated by the style whitelist/exclusions.
  defp pool_opts(config, preset, nil) do
    [exclude_styles: Enum.uniq(preset.exclude_styles ++ config.exclude_styles)] ++
      style_opts(config)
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

  # Select from the highest ranked candidates behind a preference ladder: honor the
  # artist spread first, then steer Selo Ouro toward the highlights — a pico
  # slot takes a gold when one is in reach, any other slot saves the golds for
  # the peaks (the same "distribute the good stuff" philosophy remix applies to
  # manual sets). Each preference falls back to the full pool when it can't be
  # satisfied, so shaping never beats filling.
  defp pick(ranked, artists, avoid_artist?, role, continuity) do
    ranked
    |> prefer(avoid_artist?, &(not MapSet.member?(artists, artist_key(&1.track))))
    |> prefer(true, continuity)
    |> Enum.take(@topk)
    |> prefer(true, gold_preference(role))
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

  defp gold_preference("pico"), do: &gold?(&1.track)
  defp gold_preference(_role), do: &(not gold?(&1.track))

  defp gold?(track), do: Beatgrid.Gold.gold?(track)

  defp artist_key(track), do: track.norm_artist || track.tag_artist
end
