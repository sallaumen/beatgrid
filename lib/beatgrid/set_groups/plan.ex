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
