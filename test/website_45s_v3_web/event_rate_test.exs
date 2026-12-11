defmodule Website45sV3Web.EventRateTest do
  use ExUnit.Case, async: true

  alias Website45sV3Web.EventRate

  test "a flurry of forty goes through at once, the next does not" do
    tokens =
      Enum.reduce(1..40, 40.0, fn _, tokens ->
        assert {:ok, tokens} = EventRate.take(tokens, 0)
        tokens
      end)

    assert EventRate.take(tokens, 0) == :over
  end

  test "twenty a second are let through, however long it goes on" do
    # Spent, then one event every 50 ms.
    Enum.reduce(1..200, 0.0, fn _, tokens ->
      assert {:ok, tokens} = EventRate.take(tokens, 50)
      tokens
    end)

    # One every 25 ms: about half get through.
    {_tokens, through} =
      Enum.reduce(1..200, {0.0, 0}, fn _, {tokens, through} ->
        case EventRate.take(tokens, 25) do
          {:ok, tokens} -> {tokens, through + 1}
          :over -> {min(tokens + 0.5, 40.0), through}
        end
      end)

    assert through in 95..105
  end

  test "a page that waits has its flurry back, and no more than that" do
    assert {:ok, 39.0} = EventRate.take(0.0, 60_000)
  end
end
