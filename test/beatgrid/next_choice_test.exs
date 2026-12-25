defmodule Beatgrid.NextChoiceTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.{Mixing, NextChoice, Sets}

  test "credit a tie across third and twelfth without using catalogue order" do
    ranked = for id <- 1..14, do: %{score: if(id == 1, do: 10, else: 8), track: %{id: id}}
    chosen = %{id: 14}
    result = NextChoice.credit(ranked, chosen)
    assert result == NextChoice.credit(Enum.reverse(ranked), chosen)
    assert_in_delta result.hit3, 2 / 13, 1.0e-8
    expected = Enum.sum_by(2..12, &(1 / &1)) / 13
    assert_in_delta result.mrr12, expected, 1.0e-8
  end

  test "a copy counts, a namesake without the digest does not" do
    track = %{id: 1, content_sha256: "copy", tag_title: "Dois"}
    ranked = [%{score: 1, track: track}]
    assert NextChoice.credit(ranked, %{track | id: 2}) == %{hit3: 1.0, mrr12: 1.0}

    assert NextChoice.credit(ranked, %{track | id: 2, content_sha256: nil}) == %{
             hit3: 0.0,
             mrr12: 0.0
           }

    assert NextChoice.credit([], track) == %{hit3: 0.0, mrr12: 0.0}
  end

  test "average sets equally and refuse a gain that sacrifices a cohort" do
    miss = %{hit3: 0.0, mrr12: 0.0}
    win = %{hit3: 1.0, mrr12: 1.0}
    first = NextChoice.mean(List.duplicate(miss, 20))
    assert NextChoice.mean([first, win]).hit3 == 0.5
    pairs = [{:a, miss, win}, {:a, miss, win}]
    assert NextChoice.wins?(pairs ++ [{:b, miss, miss}])
    refute NextChoice.wins?(pairs ++ [{:b, win, miss}])
    refute NextChoice.wins?([{:a, miss, %{win | hit3: 0.09}}])
    refute NextChoice.wins?([{:a, miss, %{win | mrr12: 0.04}}])
    refute NextChoice.wins?([{:a, miss, win}, {:a, miss, miss}])
  end

  # Independent, hand-written orders. No model generates its own answer key.
  # Numbers address the frozen catalogue, not insertion order or popularity.
  @catalogue [
    {110, "8A", 6},
    {128, "9B", 10},
    {104, "7A", 9},
    {124, "5A", 7},
    {115, "6A", 5},
    {100, "9B", 3},
    {132, "8A", 7},
    {117, "4B", 10},
    {109, "3B", 9},
    {120, "8B", 3},
    {106, "9A", 4},
    {123, "7B", 8},
    {98, "5A", 10},
    {118, "8A", 6},
    {102, "8B", 8},
    {135, "2B", 10},
    {127, "6B", 4},
    {113, "9A", 9},
    {125, "8A", 5},
    {121, "3B", 7},
    {101, "4B", 8},
    {131, "7A", 8},
    {114, "2B", 4},
    {111, "5A", 9},
    {119, nil, 7},
    {108, "8B", 8},
    {123, "9B", 5},
    {105, "8A", 4},
    {116, "7A", 10},
    {129, nil, 9}
  ]
  @sets [
    {:pulse, [13, 6, 15, 3, 28, 11, 26]},
    {:pulse, [8, 25, 10, 20, 12, 4, 19]},
    {:pulse, [7, 30, 2, 17, 19, 27, 20]},
    {:pulse, [1, 24, 18, 5, 29, 8, 14]},
    {:key, [28, 1, 14, 19, 7, 22, 29]},
    {:key, [6, 15, 26, 10, 27, 2, 18]},
    {:key, [13, 24, 4, 5, 29, 3, 28]},
    {:key, [22, 19, 14, 10, 26, 1, 11]},
    {:contrast, [13, 3, 9, 29, 8, 2, 16]},
    {:contrast, [30, 22, 4, 12, 18, 24, 13]},
    {:contrast, [21, 15, 26, 8, 20, 2, 7]},
    {:contrast, [9, 24, 29, 18, 8, 16, 30]}
  ]

  test "predict each next recording from the actual set prefix" do
    catalogue =
      @catalogue
      |> Enum.with_index(1)
      |> Enum.reverse()
      |> Map.new(fn {{bpm, key, rating}, n} ->
        track =
          insert(:track,
            bpm_manual: bpm * 1.0,
            camelot_manual: key,
            rating: rating,
            content_sha256: String.pad_leading(Integer.to_string(n), 64, "0")
          )

        {n, track}
      end)

    policies = [
      current: [],
      pulse: [weights: %{Mixing.weights() | harmony: 8, bpm: 30}],
      rating: [weights: %{Mixing.weights() | harmony: 15, rating: 17}]
    ]

    rows =
      for {{group, order}, n} <- Enum.with_index(@sets, 1) do
        {:ok, set} = Sets.create("Order #{n}")
        {:ok, _} = Sets.append(set, Map.fetch!(catalogue, hd(order)))

        steps =
          for {chosen, position} <- Enum.with_index(tl(order), 1) do
            prefix = Enum.take(order, position)

            scores =
              Map.new(policies, fn {name, options} ->
                ranked = Sets.next_candidates(set, [limit: map_size(catalogue)] ++ options)

                pool =
                  ranked |> Enum.map(&String.to_integer(&1.track.content_sha256)) |> Enum.sort()

                assert pool == Enum.sort(Map.keys(catalogue) -- prefix)
                trace(name, n, position, prefix, pool, chosen)
                {name, NextChoice.credit(ranked, Map.fetch!(catalogue, chosen))}
              end)

            {:ok, _} = Sets.append(set, Map.fetch!(catalogue, chosen))
            scores
          end

        {group,
         Map.new(policies, fn {name, _} ->
           {name, NextChoice.mean(Enum.map(steps, &Map.fetch!(&1, name)))}
         end)}
      end

    assert length(rows) == 12

    # Protect the measured baseline while allowing better rankings.
    current = NextChoice.mean(Enum.map(rows, fn {_, scores} -> scores.current end))
    assert current.hit3 >= 0.43055
    assert current.mrr12 >= 0.41974

    for {name, _} <- policies do
      pairs = for {group, scores} <- rows, do: {group, scores.current, Map.fetch!(scores, name)}

      for cohort <- [:all, :pulse, :key, :contrast] do
        scores = for {group, _, score} <- pairs, cohort == :all or group == cohort, do: score
        result = NextChoice.mean(scores)
        IO.puts("CHOICE #{name} #{cohort} hit3=#{result.hit3} mrr12=#{result.mrr12}")
      end

      wins = Enum.count(pairs, fn {_, a, b} -> b.hit3 > a.hit3 end)
      IO.puts("CHOICE #{name} wins=#{wins}/12 passes=#{NextChoice.wins?(pairs)}")
    end
  end

  defp trace(name, n, position, prefix, pool, chosen) do
    if root = System.get_env("NEXT_CHOICE_TRACES") do
      dir = Path.join(root, Atom.to_string(name))
      File.mkdir_p!(dir)
      path = Path.join(dir, "#{n * 100 + position}.txt")
      File.write!(path, Jason.encode!([prefix, pool, chosen]), [:exclusive])
    end
  end
end
