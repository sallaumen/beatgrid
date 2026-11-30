# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/set_preparation.exs
alias Beatgrid.{Factory, Mixes, Repo, Sets}
alias BeatgridWeb.Endpoint
alias Ecto.Adapters.SQL.Sandbox

unless Mix.env() == :test and Application.fetch_env!(:beatgrid, Repo)[:pool] == Sandbox and
         Application.fetch_env!(:beatgrid, Oban)[:testing] == :manual do
  raise "Run this browser fixture in MIX_ENV=test with the SQL sandbox and manual jobs"
end

# Let real browser connections share the test owner's uncommitted set. An
# ephemeral loopback port keeps the local DJ application available on 4003.
config = Application.fetch_env!(:beatgrid, Endpoint)

Application.put_env(
  :beatgrid,
  Endpoint,
  Keyword.merge(config, http: [ip: {127, 0, 0, 1}, port: 0], server: true)
)

{:ok, _} = Application.ensure_all_started(:beatgrid)
Logger.configure(level: :warning)
Sandbox.mode(Repo, :manual)
:ok = Sandbox.checkout(Repo, ownership_timeout: 240_000)
Sandbox.mode(Repo, {:shared, self()})

{:ok, {_address, port}} = Endpoint.server_info(:http)
{:ok, set} = Sets.create("Ensaio de montagem")
{:ok, alternate} = Sets.create("Segundo ensaio")

for genre <- ["Forró do salão", "Forró instrumental"],
    do: Factory.insert(:genre_folder, display_name: genre)

recording =
  Factory.insert(:mix,
    status: :ready,
    title: "Ensaio da segunda noite · gravação integral do festival de inverno"
  )

Factory.insert(:mix_segment, mix: recording, position: 0, start_ms: 0, title: "Faixa do ensaio")

tracks =
  for position <- 1..38 do
    track =
      Factory.insert(:track,
        tag_title: "Passagem #{position}",
        tag_artist: "Artista do ensaio",
        bpm_manual: 98.0,
        analyzed_at: DateTime.utc_now(:second)
      )

    {:ok, _} = Sets.append_quiet(set, track)
    track
  end

{_output, status} =
  System.cmd("node", [Path.join(__DIR__, "set_preparation.mjs")],
    into: IO.stream(),
    stderr_to_stdout: true,
    env: [
      {"BEATGRID_FIXTURE_URL", "http://localhost:#{port}"},
      {"BEATGRID_FIXTURE_SET", set.id},
      {"BEATGRID_FIXTURE_OTHER_SET", alternate.id},
      {"BEATGRID_FIXTURE_TRACK", hd(tracks).id},
      {"BEATGRID_FIXTURE_RECORDING", recording.id}
    ]
  )

:ok = Sandbox.checkin(Repo)
:ok = Sandbox.checkout(Repo)
true = is_nil(Sets.get(set.id)) and is_nil(Sets.get(alternate.id))
true = is_nil(Mixes.get_mix(recording.id))
:ok = Sandbox.checkin(Repo)
System.halt(status)
