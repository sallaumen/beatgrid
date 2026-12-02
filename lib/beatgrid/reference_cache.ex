defmodule Beatgrid.ReferenceCache do
  @moduledoc "Node-local cache for small, seldom-written database maps."

  @spec fetch(term(), (-> map())) :: map()
  def fetch(key, load) do
    generation = generation(key)

    case :persistent_term.get(key, nil) do
      {^generation, values} ->
        values

      _ ->
        values = load.()

        # Skip a superseded load when possible. The generation on the stored
        # value also covers an invalidation between this check and the put.
        if generation(key) == generation do
          :persistent_term.put(key, {generation, values})
        end

        values
    end
  end

  @spec invalidate(term()) :: :ok
  def invalidate(key) do
    :persistent_term.put({__MODULE__, key}, System.unique_integer([:positive]))
  end

  defp generation(key), do: :persistent_term.get({__MODULE__, key}, 0)
end
