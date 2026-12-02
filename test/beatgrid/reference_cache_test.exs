defmodule Beatgrid.ReferenceCacheTest do
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Library.GenreFolders
  alias Beatgrid.{ReferenceCache, Settings}

  setup do
    Settings.invalidate()
    GenreFolders.invalidate()

    on_exit(fn ->
      Settings.invalidate()
      GenreFolders.invalidate()
    end)
  end

  test "a delayed settings read cannot restore a deleted override" do
    {:ok, _} = Settings.put(:target_lufs, -12)
    read = fn -> Settings.get(:target_lufs, -14) end
    reader = pause_after_read("settings", read)

    assert :ok = Settings.delete(:target_lufs)
    assert read.() == -14
    send(reader.pid, :resume)
    Task.await(reader)
    assert read.() == -14
  end

  test "a delayed folder read cannot restore the previous display name" do
    {:ok, folder} = GenreFolders.create_from_name("Samba", nil)
    read = fn -> GenreFolders.by_key()[folder.key].display_name end
    reader = pause_after_read("genre_folders", read)

    assert {:ok, _} = GenreFolders.update(folder, %{display_name: "Samba de roda"})
    assert read.() == "Samba de roda"
    send(reader.pid, :resume)
    Task.await(reader)
    assert read.() == "Samba de roda"
  end

  test "a failed load can be retried and a warm read reuses the successful result" do
    key = {__MODULE__, :failed_load}
    ReferenceCache.invalidate(key)

    assert_raise RuntimeError, "read failed", fn ->
      ReferenceCache.fetch(key, fn -> raise "read failed" end)
    end

    assert %{loaded: true} = ReferenceCache.fetch(key, fn -> %{loaded: true} end)
    assert %{loaded: true} = ReferenceCache.fetch(key, fn -> flunk("unexpected reload") end)
  end

  defp pause_after_read(source, read) do
    owner = self()
    handler = make_ref()
    on_exit(fn -> :telemetry.detach(handler) end)

    task =
      Task.async(fn ->
        :ok =
          :telemetry.attach(
            handler,
            [:beatgrid, :repo, :query],
            &__MODULE__.pause_reader/4,
            {self(), owner, source}
          )

        read.()
      end)

    assert_receive {:read, ^source}, 2_000
    task
  end

  def pause_reader(_event, _measurements, %{source: source}, {reader, owner, source})
      when reader == self() do
    send(owner, {:read, source})

    receive do
      :resume -> :ok
    after
      5_000 -> raise "timed out waiting for the cache invalidation"
    end
  end

  def pause_reader(_event, _measurements, _metadata, _config), do: :ok
end
