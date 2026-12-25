defmodule Beatgrid.Sets.PassageEditsTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.{Repo, Sets}
  alias Beatgrid.Sets.RecSetQuery

  # The incoming decision sits on C in A, B, C. Each edit starts afresh.
  # Two observations matter: the stored map and the legacy binding added on read.
  @manual %{"enabled" => true, "type" => "fade", "reason" => nil}
  @suggested %{@manual | "reason" => "old"}
  @sequential %{"enabled" => false, "type" => "cut", "reason" => nil}
  @choices %{"breather" => false, "trio" => %{"from" => ["one", "two"]}}
  @changed %{@manual | "type" => "spinback"}
  @echo %{@manual | "type" => "echo"}

  #                         replace C, replace B / move / remove B, type, suggest pair, all
  @cases [
    {:empty, :same, :same, :stale, :suggest, :suggest},
    {:suggested, :suggest, :suggest, :change, :same, :suggest},
    {:manual, :seat, :same, :change, :same, :same},
    {:sequential, :seat, :same, :stale, :suggest, :same},
    {:taught_suggestion, :seat, :same, :change, :same, :same},
    {:no_pause_and_trio, :seat, :same, :change, :same, :same},
    {:legacy_learning, :seat, :bind, :change, :same, :same},
    {:legacy_timing, :seat, :same, :change, :same, :same},
    {:atoms, :suggest, :suggest, :change, :same, :suggest},
    {:vocal_cut, :suggest, :suggest, :change, :same, :suggest},
    {:unknown, :seat, :same, :change, :same, :same}
  ]

  for {state, swap, previous, type, pair, all} <- @cases,
      {edit, result} <- [
        replace: swap,
        replace_previous: previous,
        move: previous,
        remove: previous,
        type: type,
        sequential: :sequential,
        suggest: pair,
        pause: :pause,
        reset: :reset,
        all: all,
        duplicate: :same,
        adopt: :same
      ] do
    test "#{state} after #{edit}" do
      state = unquote(state)
      edit = unquote(edit)
      result = unquote(result)
      [a, b, c, d] = tracks()
      {:ok, set} = Sets.create("ABC")
      {:ok, _} = Sets.append_many(set, [a, b])
      saved = given(state, b.id)
      {:ok, _} = Sets.append_quiet(set, c, nil, if(state == :atoms, do: nil, else: saved))

      if state == :atoms do
        {:ok, _} =
          Sets.connect(set, c, %{type: "fade", reason: "old", breather: false, trio: %{}})
      end

      assert stored(set, c) == saved

      bound =
        if state == :legacy_learning,
          do: Map.put(saved, "learned_from_track_id", b.id),
          else: saved

      assert visible(set, c) == bound

      target = apply_edit(edit, set, b, c, d, saved, result)
      incoming = if edit in [:replace, :adopt], do: d, else: c
      choices = Map.take(saved || %{}, ["breather", "trio"])

      expected =
        case result do
          :same -> saved
          :stale -> saved
          :bind -> bound
          :seat -> Map.merge(choices, %{"enabled" => saved["enabled"], "type" => saved["type"]})
          :suggest -> Map.merge(choices, suggestion(edit, a, b, c, d))
          :change -> Map.merge(choices, @changed)
          :sequential -> Map.merge(choices, @sequential)
          :pause -> Map.put(saved || @echo, "breather", true)
          :reset -> Map.delete(saved || @echo, "breather")
        end

      assert stored(target, incoming) == expected

      expected_on_read =
        if state == :legacy_learning and result in [:same, :pause, :reset],
          do: Map.put(expected, "learned_from_track_id", b.id),
          else: expected

      assert visible(target, incoming) == expected_on_read
    end
  end

  test "a cut carries explicit pair bindings, discarding timing and unknown effects" do
    [a, b, c, _] = tracks()
    {:ok, set} = Sets.create("ABC")
    {:ok, _} = Sets.append_many(set, [a, b, c])

    bindings = %{
      "vocal_from_track_id" => b.id,
      "finish_from_track_id" => b.id,
      "repeated_entry_from_track_id" => b.id
    }

    attrs = Map.merge(bindings, %{"type" => "unknown", "from_ms" => 25, "learned_from_ms" => 500})
    {:ok, _} = Sets.connect(set, c, attrs)
    assert stored(set, c) == Map.merge(bindings, %{@manual | "type" => "cut"})
    {:ok, _} = Sets.connect(set, c, Map.put(attrs, "type", "fade"))
    assert stored(set, c) == @manual
  end

  test "a remix replaces obsolete trios with the new closing pair" do
    {:ok, set} = Sets.create("ABC")

    for track <- Enum.take(tracks(), 3) do
      {:ok, _} = Sets.append_quiet(set, track, nil, Map.merge(@manual, @choices))
    end

    {:ok, _} = Sets.remix(set)
    [a, b, c] = Sets.entries(set)
    refute Map.has_key?(a.transition, "trio")
    refute Map.has_key?(b.transition, "trio")
    assert c.transition["trio"]["from"] == [a.track.id, b.track.id]
  end

  defp tracks do
    for bpm <- [97.0, 120.0, 121.0, 133.0] do
      insert(:track, status: :present, bpm_detected: bpm, duration_ms: 200_000)
      |> Repo.preload(:soundcharts_song)
    end
  end

  defp given(:empty, _), do: nil
  defp given(:suggested, _), do: @suggested
  defp given(:manual, _), do: @manual
  defp given(:sequential, _), do: @sequential
  defp given(:no_pause_and_trio, _), do: Map.merge(@manual, @choices)
  defp given(:atoms, _), do: Map.put(@suggested, "breather", false)

  defp given(:taught_suggestion, id),
    do: Map.merge(@suggested, %{"learned_from_ms" => 9000, "learned_from_track_id" => id})

  defp given(:legacy_learning, _), do: Map.put(@manual, "learned_from_ms", 8000)
  defp given(:legacy_timing, _), do: Map.merge(@manual, %{"from_ms" => 8000, "to_ms" => 500})

  defp given(:vocal_cut, id),
    do: Map.put(%{@suggested | "type" => "cut"}, "vocal_from_track_id", id)

  defp given(:unknown, _), do: %{@manual | "type" => "unknown"}

  defp stored(set, track) do
    {:ok, row} = RecSetQuery.fetch_row(set.id, track.id)
    row.transition
  end

  defp visible(set, track),
    do: Enum.find(Sets.entries(set), &(&1.track.id == track.id)).transition

  defp suggestion(:replace, _, b, _, d), do: Sets.suggest_transition(b, d, 3)
  defp suggestion(:replace_previous, _, _, c, d), do: Sets.suggest_transition(d, c, 3)

  defp suggestion(edit, a, _, c, _) when edit in [:move, :remove],
    do: Sets.suggest_transition(a, c, 2)

  defp suggestion(_, _, b, c, _), do: Sets.suggest_transition(b, c, 3)

  defp apply_edit(:duplicate, set, _, _, _, _, _) do
    {:ok, copy} = Sets.duplicate(set)
    copy
  end

  defp apply_edit(edit, set, b, c, d, _, _)
       when edit in [:replace, :replace_previous, :move, :remove, :adopt] do
    case edit do
      :replace -> {:ok, _} = Sets.replace(set, c, d)
      :replace_previous -> {:ok, _} = Sets.replace(set, b, d)
      :move -> :ok = Sets.move(set, c, :up)
      :remove -> :ok = Sets.remove(set, b)
      :adopt -> {:ok, 1} = Sets.adopt_memberships(c.id, d.id)
    end

    set
  end

  defp apply_edit(edit, set, b, c, _, saved, result) do
    case edit do
      :type -> change_type(set, b, c, saved, result)
      :sequential -> {:ok, _} = Sets.play_sequential_pair(set, b.id, c.id)
      :suggest -> {:ok, _} = Sets.connect_suggested_pair(set, b.id, c.id)
      :pause -> {:ok, _} = Sets.set_breather(set, c, true)
      :reset -> {:ok, _} = Sets.set_breather(set, c, nil)
      :all -> {:ok, _} = Sets.connect_all(set)
    end

    set
  end

  defp change_type(set, b, c, saved, result) do
    answer = Sets.change_transition_type(set, b.id, c.id, saved["type"] || "cut", "spinback")

    if result == :stale,
      do: assert({:error, %{code: :stale_transition}} = answer),
      else: assert({:ok, :changed} = answer)
  end
end
