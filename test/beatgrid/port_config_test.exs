defmodule Beatgrid.PortConfigTest do
  # A port mocked only in test.exs compiles fine here and breaks dev (#508).
  use ExUnit.Case, async: true

  @dev Config.Reader.read!("config/config.exs", env: :dev, target: :host)[:beatgrid]
  @test Config.Reader.read!("config/config.exs", env: :test, target: :host)[:beatgrid]

  test "every port mocked in test has a real dev adapter that implements it" do
    mocked =
      for {port, opts} <- @test,
          is_list(opts),
          mock = opts[:adapter],
          mox?(mock),
          do: {port, mock}

    assert mocked != []

    for {port, mock} <- mocked do
      real = @dev[port][:adapter]
      assert real, "#{inspect(port)} is mocked in test.exs but has no adapter in config.exs"
      refute mox?(real), "#{inspect(port)} uses a mock outside test"
      assert Code.ensure_loaded?(real), "#{inspect(real)} does not exist"

      for behaviour <- mock.__mock_for__(),
          {fun, arity} <- behaviour.behaviour_info(:callbacks),
          {fun, arity} not in behaviour.behaviour_info(:optional_callbacks) do
        assert function_exported?(real, fun, arity),
               "#{inspect(real)} lacks #{inspect(behaviour)}.#{fun}/#{arity}"
      end
    end
  end

  defp mox?(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :__mock_for__, 0)
end
