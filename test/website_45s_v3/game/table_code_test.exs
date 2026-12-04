defmodule Website45sV3.Game.TableCodeTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Game.TableCode

  test "a code is four consonants with no look-alikes" do
    for _ <- 1..500 do
      code = TableCode.generate()
      assert code =~ ~r/\A[BCDFGHJKLMNPQRSTVWXZ]{4}\z/
      assert TableCode.valid?(code)
    end
  end

  test "a typed code drops case, spaces and dashes" do
    assert TableCode.normalize(" kw-p x ") == "KWPX"
    assert TableCode.normalize(nil) == ""
  end

  test "a pasted link gives the code at its end" do
    assert TableCode.normalize("https://fortyfives.net/play/KWPX") == "KWPX"
    assert TableCode.normalize("fortyfives.net/play/kwpx/?join=1") == "KWPX"
  end

  test "only four letters of the code's alphabet are a code" do
    refute TableCode.valid?("KWP")
    refute TableCode.valid?("KWPXZ")
    refute TableCode.valid?("KWPA")
    refute TableCode.valid?("kwpx")
    refute TableCode.valid?(Ecto.UUID.generate())
  end
end
