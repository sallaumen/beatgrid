defmodule Beatgrid.Sets.FxProfileTest do
  use Beatgrid.DataCase, async: false

  alias Beatgrid.{Error, Sets, Settings}

  setup do
    on_exit(&Settings.invalidate/0)
    {:ok, set} = Sets.create("Baile")
    %{set: set}
  end

  test "one optional profile per set, isolated even for matching names", %{set: set} do
    {:ok, other} = Sets.create(set.name)
    assert is_nil(Sets.fx_profile(set))

    for id <- ~w(classic roots voice pulse space psy) do
      assert {:ok, ^id} = Sets.set_fx_profile(set, id, :booth)
      assert Sets.fx_profile(set) == id
      assert is_nil(Sets.fx_profile(other))
    end

    assert {:ok, nil} = Sets.set_fx_profile(set, nil, :booth)
    assert is_nil(Sets.fx_profile(set))
  end

  test "unknown IDs cannot overwrite the preference and retired IDs are ignored", %{set: set} do
    assert {:ok, "roots"} = Sets.set_fx_profile(set, "roots", :booth)

    for value <- ["loud", "", %{"profile" => "psy"}, ["roots"]] do
      assert {:error, %Error{code: :invalid_fx_profile}} = Sets.set_fx_profile(set, value, :booth)
    end

    assert Sets.fx_profile(set) == "roots"
    assert {:ok, _} = Settings.put("sets:#{set.id}:fx_profile", "retired")
    assert is_nil(Sets.fx_profile(set))
  end

  test "a backup starts with the saved profile and rehearsing it cannot change the original",
       %{set: set} do
    {:ok, "roots"} = Sets.set_fx_profile(set, "roots", :booth)
    assert {:ok, copy} = Sets.duplicate(set)
    Settings.invalidate()
    assert Sets.fx_profile(copy) == "roots"

    assert {:ok, "voice"} = Sets.set_fx_profile(copy, "voice", :booth)
    assert Sets.fx_profile(set) == "roots"
    assert {:ok, _} = Sets.delete(set)
    assert Sets.fx_profile(copy) == "voice"
  end

  test "a retired profile is not carried into a new copy", %{set: set} do
    {:ok, _} = Settings.put("sets:#{set.id}:fx_profile", "retired")
    assert {:ok, copy} = Sets.duplicate(set)
    assert is_nil(Settings.get("sets:#{copy.id}:fx_profile", nil))
  end

  test "deletion removes the preference and a stale save cannot recreate it", %{set: set} do
    assert {:ok, "voice"} = Sets.set_fx_profile(set, "voice", :booth)
    assert Sets.fx_profile(set) == "voice"
    assert {:ok, _} = Sets.delete(set)
    assert {:error, %Error{code: :set_not_found}} = Sets.set_fx_profile(set, "psy", :booth)
    assert is_nil(Settings.get("sets:#{set.id}:fx_profile", nil))
  end
end
