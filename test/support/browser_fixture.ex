defmodule Beatgrid.BrowserFixture do
  @moduledoc """
  Runs a browser scenario on an ephemeral endpoint with a temporary library and
  a shared sandbox transaction. The caller owns the checkout and can check it
  in to prove that its data rolls back. Invoke via `MIX_ENV=test mix run --no-start`.
  """

  alias Beatgrid.Repo
  alias BeatgridWeb.Endpoint
  alias Ecto.Adapters.SQL.Sandbox

  @spec run((String.t() -> term())) :: term()
  def run(scenario) do
    database = "beatgrid_test#{System.get_env("MIX_TEST_PARTITION")}"
    repo = Repo.config()

    unless Mix.env() == :test and repo[:database] == database and repo[:pool] == Sandbox and
             Application.fetch_env!(:beatgrid, Oban)[:testing] == :manual and
             is_nil(Process.whereis(Repo)) do
      raise "Run with MIX_ENV=test, the matching test database, SQL Sandbox, manual Oban and mix run --no-start"
    end

    log_level = Logger.level()
    library = Application.fetch_env!(:beatgrid, :library_root)
    endpoint = Application.fetch_env!(:beatgrid, Endpoint)
    root = Path.join(System.tmp_dir!(), "beatgrid-browser-#{Ecto.UUID.generate()}")
    File.mkdir!(root)

    try do
      Logger.configure(level: :warning)
      Application.put_env(:beatgrid, :library_root, root)
      # Two media decks, waveform requests and LiveView share one checkout.
      Application.put_env(
        :beatgrid,
        Repo,
        Keyword.merge(repo, queue_target: 5_000, queue_interval: 5_000)
      )

      Application.put_env(
        :beatgrid,
        Endpoint,
        Keyword.merge(endpoint, server: true, http: [ip: {127, 0, 0, 1}, port: 0])
      )

      {:ok, _} = Application.ensure_all_started(:beatgrid)
      # The player and the track page draw the fixture's own audio.
      {:ok, _} = Application.ensure_all_started(:mox)
      Mox.set_mox_global()
      Mox.stub_with(Beatgrid.Audio.WaveformMock, Beatgrid.Audio.FfmpegWaveform)

      try do
        with_sandbox(scenario)
      after
        Application.stop(:beatgrid)
      end
    after
      Logger.configure(level: log_level)
      Application.put_env(:beatgrid, Repo, repo)
      Application.put_env(:beatgrid, Endpoint, endpoint)
      Application.put_env(:beatgrid, :library_root, library)
      File.rm_rf!(root)
    end
  end

  defp with_sandbox(scenario) do
    :ok = Sandbox.mode(Repo, :manual)
    :ok = Sandbox.checkout(Repo, ownership_timeout: 300_000)

    try do
      :ok = Sandbox.mode(Repo, {:shared, self()})
      {:ok, {_address, port}} = Endpoint.server_info(:http)
      scenario.("http://localhost:#{port}")
    after
      Sandbox.checkin(Repo)
    end
  end
end
