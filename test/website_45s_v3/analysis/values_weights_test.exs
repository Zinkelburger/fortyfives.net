defmodule Website45sV3.Analysis.ValuesWeightsTest do
  # Not async: it points the weights directory somewhere else for a moment.
  use ExUnit.Case, async: false

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Net
  alias Website45sV3.Analysis.Variant

  @variant Variant.get!("team4")

  @tag weights: "team4"
  test "without a values file the board's values are the bots' weights" do
    if Net.weights_file("team4_values") == nil do
      assert Advisor.values_path(@variant) == Advisor.weights_path(@variant)
      assert Advisor.values_policy(@variant) === Net.policy("team4")
    end
  end

  @tag :tmp_dir
  @tag weights: "team4"
  test "a <variant>_values.bin is the board's values; the bots keep <variant>.bin", %{
    tmp_dir: dir
  } do
    real = Net.weights_dir()
    File.cp!(Path.join(real, "team4.bin"), Path.join(dir, "team4.bin"))
    File.cp!(Path.join(real, "team4.bin"), Path.join(dir, "team4_values.bin"))
    old = Application.get_env(:website_45s_v3, :analysis_weights_dir)

    cached =
      Enum.map(
        [{Net, "team4_values"}, {Net, :file, "team4_values"}],
        &{&1, :persistent_term.get(&1, :unloaded)}
      )

    Application.put_env(:website_45s_v3, :analysis_weights_dir, dir)

    on_exit(fn ->
      if old,
        do: Application.put_env(:website_45s_v3, :analysis_weights_dir, old),
        else: Application.delete_env(:website_45s_v3, :analysis_weights_dir)

      for {key, value} <- cached do
        if value == :unloaded,
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, value)
      end
    end)

    for {key, _} <- cached, do: :persistent_term.erase(key)

    assert "/analysis/weights/team4_values-" <> _ = Advisor.values_path(@variant)
    assert "/analysis/weights/team4-" <> _ = Advisor.weights_path(@variant)
    assert %{kind: :team, players: 4} = Net.policy("team4_values")
    assert Advisor.values_policy(@variant) === Net.policy("team4_values")
    assert Net.policy("team4_values_values") == nil
  end
end
