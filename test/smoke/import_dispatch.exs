# Use a dedicated MIX_ENV=test database partition ending in _dispatch, migrate it,
# then run: mix run --no-start test/smoke/import_dispatch.exs
# Exercise the actual producer and committed database rows, without contacting YouTube.
import ExUnit.Assertions
alias Beatgrid.{Error, Jobs, Playback, Repo}
alias Beatgrid.Workers.DownloadWorker
alias Beatgrid.YouTube.DownloaderMock

partition = System.fetch_env!("MIX_TEST_PARTITION")
true = Mix.env() == :test and String.ends_with?(partition, "_dispatch")
"beatgrid_test" <> ^partition = Application.fetch_env!(:beatgrid, Repo)[:database]

Application.put_env(
  :beatgrid,
  Repo,
  Keyword.put(Repo.config(), :pool, DBConnection.ConnectionPool)
)

app_config = Config.Reader.read!("config/config.exs", env: :dev, target: :host)

Application.put_env(:beatgrid, Oban,
  repo: Repo,
  queues: [youtube: 1],
  plugins: [],
  notifier: Keyword.fetch!(app_config[:beatgrid][Oban], :notifier)
)

{:ok, _} = Application.ensure_all_started(:mox)
Mox.set_mox_global()
observer = self()

Mox.stub(DownloaderMock, :download, fn url, _directory ->
  send(observer, {:started, url})
  {:error, Error.new(:video_unavailable, "Vídeo de teste indisponível.")}
end)

{:ok, _} = Application.ensure_all_started(:beatgrid)

defmodule DispatchFixture do
  alias Beatgrid.YouTube.Preview

  def row do
    id = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)

    %{
      id: id,
      url: "https://www.youtube.com/watch?v=#{id}",
      title: id,
      playlist_url: nil,
      playlist_index: nil,
      playlist_title: nil
    }
  end

  def confirm(rows), do: Preview.confirm(rows, Enum.map(rows, & &1.id), nil)

  def await_pause do
    Enum.reduce_while(1..200, nil, fn _, _ ->
      if match?(%{paused: true}, Oban.check_queue(queue: :youtube)) do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
  end
end

# Keep the outer transaction open past a staging cycle. Signals may arrive before
# the commit, but a producer must only execute work that was durably committed.
idle = DispatchFixture.row()

pending =
  Task.async(fn ->
    Repo.transact(fn ->
      {:ok, _batch} = DispatchFixture.confirm([idle])
      send(observer, :inserted)

      receive do
        :commit -> {:ok, :committed}
      end
    end)
  end)

assert_receive :inserted, 2_000
refute_receive {:started, _}, 1_100
send(pending.pid, :commit)
assert {:ok, :committed} = Task.await(pending)
assert_receive {:started, url}, 3_000
assert url == idle.url

rolled_back = DispatchFixture.row()

assert {:error, :rollback} =
         Repo.transact(fn ->
           {:ok, _batch} = DispatchFixture.confirm([rolled_back])
           {:error, :rollback}
         end)

# An insert from another process/tool may produce no Oban notification.
# The stager must find it on its next pass.
# Wait for the previous worker's completion-triggered dispatch to finish first.
Process.sleep(200)
external = DispatchFixture.row()
Repo.insert!(DownloadWorker.new(%{url: external.url}))
assert_receive {:started, url}, 3_000
assert url == external.url

:ok = Playback.activate_quiet_mode()
assert :ok = DispatchFixture.await_pause()
# Simultaneous confirmations can share more than one URL in a different order.
# Keep the first transaction uncommitted until the second has begun its confirmation.
overlap = for _ <- 1..2, do: DispatchFixture.row()

first_confirmation =
  Task.async(fn ->
    Repo.transact(fn ->
      {:ok, batch} = DispatchFixture.confirm(overlap)
      send(observer, :holding_downloads)

      receive do
        :release_downloads -> {:ok, batch}
      end
    end)
  end)

assert_receive :holding_downloads, 2_000

second_confirmation =
  Task.async(fn ->
    send(observer, :confirming_overlap)
    DispatchFixture.confirm(Enum.reverse(overlap))
  end)

assert_receive :confirming_overlap, 2_000
assert Task.yield(second_confirmation, 200) == nil
send(first_confirmation.pid, :release_downloads)
{:ok, first_batch} = Task.await(first_confirmation)
{:ok, other_batch} = Task.await(second_confirmation)
jobs = Jobs.downloads_in_batch(first_batch)
assert length(jobs) == 2
assert Enum.map(Jobs.downloads_in_batch(other_batch), & &1.id) == Enum.map(jobs, & &1.id)
Enum.each(jobs, fn job -> :ok = Jobs.cancel(job.id) end)

batch = for _ <- 1..4, do: DispatchFixture.row()
single = DispatchFixture.row()
{:ok, _batch_id} = DispatchFixture.confirm(batch)
{:ok, single_id} = DispatchFixture.confirm([single])
assert [%{state: "available", attempted_at: nil}] = Jobs.downloads_in_batch(single_id)
refute_receive {:started, _}, 150
:ok = Playback.deactivate_quiet_mode()
assert_receive {:started, url}, 3_000
assert url == single.url

for row <- batch do
  expected = row.url
  assert_receive {:started, ^expected}, 3_000
end

refute Repo.exists?(Oban.Job.query(worker: DownloadWorker, args: %{url: rolled_back.url}))
:ok = Application.stop(:beatgrid)
