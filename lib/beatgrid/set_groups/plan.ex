defmodule Beatgrid.SetGroups.Plan do
  @moduledoc "Projection by occurrence. Audio totals exclude unknown lengths, pauses and overlaps."

  def build(group, sources) do
    blocks = Enum.map(group.blocks, &block(&1, sources, group.styles))
    tracks = Enum.flat_map(blocks, & &1.tracks)

    styles =
      tracks
      |> Enum.group_by(& &1.style)
      |> Enum.map(fn {style, rows} -> Map.put(totals(rows), :name, style) end)
      |> Enum.sort_by(&{-&1.duration_ms, &1.name})

    Map.merge(totals(tracks), %{
      group: group,
      unclassified: tracks |> Enum.filter(&is_nil(&1.style)) |> Enum.uniq_by(& &1.id),
      blocks: blocks,
      styles: styles,
      repeats: length(tracks) - length(Enum.uniq_by(tracks, & &1.id)),
      target_ms: Enum.sum(Enum.map(blocks, &(&1.minutes || 0))) * 60_000,
      ready: tracks != [] and Enum.all?(blocks, &(&1.available and &1.count > 0))
    })
  end

  @doc "First mismatch in recording order, including a tail present on only one side."
  @spec first_difference([map()], [map()]) :: map() | nil
  def first_difference(blocks, saved) do
    blocks |> Enum.flat_map(& &1.tracks) |> compare_tracks(saved, 1)
  end

  defp compare_tracks([], [], _position), do: nil

  defp compare_tracks([%{id: id} | planned], [%{id: id} | saved], position),
    do: compare_tracks(planned, saved, position + 1)

  defp compare_tracks(planned, saved, position),
    do: %{position: position, planned: List.first(planned), saved: List.first(saved)}

  @doc "Each return to the same library ID, closest first. Both plays are excluded from the gap."
  @spec repetitions([map()]) :: [map()]
  def repetitions(blocks) do
    initial = %{seen: %{}, rows: [], index: 0, ms: 0, unknown: 0}

    blocks
    |> Enum.with_index(1)
    |> Enum.reduce(initial, &visit_block/2)
    |> Map.fetch!(:rows)
    |> Enum.sort_by(&{&1.between, &1.to.index})
  end

  defp visit_block({block, number}, cursor) do
    block.tracks
    |> Enum.with_index(1)
    |> Enum.reduce(cursor, fn {track, position}, acc ->
      location = %{
        block_id: block.id,
        set_id: block.set_id,
        name: block.name,
        number: number,
        position: position,
        index: acc.index
      }

      visit_track(track, location, acc)
    end)
  end

  # Store the clock after each occurrence and compare it with the clock just
  # before the next one. A missing duration only invalidates gaps spanning it.
  defp visit_track(track, location, cursor) do
    rows =
      case cursor.seen[track.id] do
        nil ->
          cursor.rows

        last ->
          gap = %{
            track: track,
            from: last.location,
            to: location,
            between: location.index - last.location.index - 1,
            duration_ms: if(last.unknown == cursor.unknown, do: cursor.ms - last.ms)
          }

          [gap | cursor.rows]
      end

    known = track.status == :present and is_integer(track.duration_ms) and track.duration_ms > 0
    ms = cursor.ms + if(known, do: track.duration_ms, else: 0)
    unknown = cursor.unknown + if(known, do: 0, else: 1)
    seen = Map.put(cursor.seen, track.id, %{location: location, ms: ms, unknown: unknown})
    %{cursor | seen: seen, rows: rows, index: cursor.index + 1, ms: ms, unknown: unknown}
  end

  defp block(ref, sources, overrides) do
    {name, rows} = Map.get(sources, ref["set_id"], {ref["name"], []})

    tracks =
      Enum.map(rows, fn row ->
        custom = overrides[row.id]
        style = custom || row.style
        Map.merge(row, %{custom: custom, style: if(style && String.trim(style) != "", do: style)})
      end)

    Map.merge(totals(tracks), %{
      id: ref["id"],
      name: name,
      tracks: tracks,
      available: Map.has_key?(sources, ref["set_id"]),
      set_id: ref["set_id"],
      minutes: ref["minutes"],
      color: ref["color"]
    })
  end

  defp totals(tracks) do
    %{
      count: length(tracks),
      duration_ms: Enum.sum(Enum.map(tracks, &(&1.duration_ms || 0))),
      pending: Enum.count(tracks, &is_nil(&1.duration_ms)),
      missing: Enum.count(tracks, &(&1.status != :present))
    }
  end
end
