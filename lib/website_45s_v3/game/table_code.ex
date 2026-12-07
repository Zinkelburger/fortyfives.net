defmodule Website45sV3.Game.TableCode do
  @moduledoc """
  A private table's code: four letters that name it in its link
  (`/play/KWPX`) and can be read out across a room or typed on a phone.

  The letters are consonants only. With no vowels a code never spells a
  word, and with no I or O nothing looks like a 1 or a 0. Twenty letters
  give 160,000 codes; a new table never gets one that is in use or that a
  closed table is remembered by (`TableCodes`), and wrong guesses are rate
  limited
  (`RateLimiter.check_table_code_miss/2`), since a code is all it takes to
  sit down at a table.
  """

  @alphabet ~c"BCDFGHJKLMNPQRSTVWXZ"
  @length 4

  @doc "A new random code."
  def generate do
    for _ <- 1..@length, into: "", do: <<Enum.at(@alphabet, random_index())>>
  end

  # A strong random byte below 240 (12 × 20), so every letter is as likely.
  defp random_index do
    case :crypto.strong_rand_bytes(1) do
      <<byte>> when byte < 240 -> rem(byte, 20)
      _ -> random_index()
    end
  end

  @doc """
  What someone typed, as a code would be written: capitals, with spaces,
  dashes and anything else that is not a letter dropped. A whole link
  pasted in (`fortyfives.net/play/KWPX`) gives the code at its end.
  """
  def normalize(input) when is_binary(input) do
    input
    |> String.split(["?", "#"], parts: 2)
    |> hd()
    |> String.trim_trailing("/")
    |> String.split("/")
    |> List.last()
    |> String.upcase()
    |> String.replace(~r/[^A-Z]/, "")
  end

  def normalize(_input), do: ""

  @doc "Whether `code` has the shape of a code (`normalize/1` already applied)."
  def valid?(code) when is_binary(code) and byte_size(code) == @length,
    do: code |> String.to_charlist() |> Enum.all?(&(&1 in @alphabet))

  def valid?(_code), do: false

  @doc "How many letters a code has."
  def size, do: @length
end
