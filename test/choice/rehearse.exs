# Hosted runner only, after creating a disposable beatgrid_test.
alias Beatgrid.{Factory, NextChoice, Repo, Sets}
alias Ecto.Adapters.SQL.Sandbox

[output] = System.argv()
:test = Mix.env()
"beatgrid_test" = Repo.config()[:database]
Sandbox = Repo.config()[:pool]
{:ok, _} = Application.ensure_all_started(:beatgrid)
:ok = Sandbox.mode(Repo, :auto)
{:ok, _} = Application.ensure_all_started(:ex_machina)

song = Factory.insert(:soundcharts_song, tempo_bpm: 104.0, camelot: "2B", energy: 0.8)

pool =
  for n <- 1..21 do
    Factory.insert(:track,
      tag_title: "PRIVATE\t#{n}\n\\.",
      personal_note: "PRIVATE",
      content_sha256: "digest-#{max(n, 2)}",
      genre_folder: "forro",
      rating: if(n == 1, do: 6, else: 5),
      bpm_detected: 100.0,
      bpm_manual: if(n == 3, do: 102.0),
      camelot_detected: "2A",
      soundcharts_song_id: if(n == 5, do: song.id),
      status: if(n == 18, do: :missing, else: :present),
      integrity_status: if(n == 19, do: :corrupt, else: :ok),
      quality_issues: if(n == 20, do: [:corrupt], else: [])
    )
  end

# Ask the real panel before appending the hidden answer. Include a tie
# across both cutoffs, an unavailable answer and a duplicate recording.
results =
  for order <- [[3, 8, 1, 2, 19, 4], [5, 4]] do
    [first | rest] = Enum.map(order, &Enum.at(pool, &1 - 1))
    {:ok, set} = Sets.create_filled("PRIVATE #{length(order)}", [first])

    rows =
      for chosen <- rest do
        panel = Sets.panel_candidates(set, limit: 100)
        {:ok, _} = Sets.append(set, chosen)
        NextChoice.credit(panel, chosen)
      end

    {set.id, NextChoice.mean(rows)}
  end

{:ok, imported} = Sets.create_filled("PRIVATE playlist", Enum.take(pool, 4))

Repo.query!(
  "INSERT INTO playlist_imports(set_id,source_url,manifest) VALUES ($1,'PRIVATE','{}')",
  [
    Ecto.UUID.dump!(imported.id)
  ]
)

[{id, first}, _] = results
overall = NextChoice.mean(Enum.map(results, &elem(&1, 1)))

for {name, result} <- [{"all", overall}, {"one", first}] do
  File.write!(
    Path.join(output, name),
    "#{Float.round(result.hit3 * 100, 2)} #{Float.round(result.mrr12, 4)}"
  )
end

File.write!(Path.join(output, "pick"), "/set/" <> id)
