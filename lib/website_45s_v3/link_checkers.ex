defmodule Website45sV3.LinkCheckers do
  @moduledoc """
  Programs that open a link someone sent, in place of the person it was
  sent to.

  A table's link sent over Messenger or Instagram is opened by Meta within
  seconds: a real browser on Meta's own network that runs the page's
  scripts and keeps its live connection for about half a minute. Its user
  agent is an ordinary phone's (Chrome on Android on 2026-12-10, Safari on
  an iPhone on 2026-12-13) and its referrer is the one the Facebook app
  gives a person's tap, so neither tells it from a guest. Where it comes
  from does: no person browses from these addresses.

  A friend table seats whoever opens its link, so on 2026-12-13 that
  browser was seated at a table as a guest's partner. `address?/1` is one
  of the two things that now keep it out of a seat; the other is that its
  page is never on a screen (`Website45sV3Web.QueueLive`).
  `docs/link-checkers.md` has the account of both and how to check them.

  `fetcher?/1` knows the programs that say what they are. They read the
  page for a preview card and open no connection today.
  """

  import Bitwise

  # The routes AS32934 (Meta) announces, joined into the blocks that cover
  # them. To bring the list up to date:
  #
  #     whois -h whois.radb.net -- '-i origin AS32934' | grep -E '^route6?:'
  #
  # Read on 2026-12-14. Every visit of the link checker's from 2026-11-10
  # to that day came from 2a03:2880::/32.
  @meta ~w(
    31.13.24.0/21 31.13.64.0/18 45.64.40.0/22 57.141.0.0/19 57.141.32.0/22
    57.144.0.0/14 66.220.144.0/20 69.63.176.0/20 69.171.224.0/19
    74.119.76.0/22 102.132.96.0/20 103.4.96.0/22 129.134.0.0/16
    147.75.208.0/20 157.240.0.0/16 163.70.128.0/17 163.77.128.0/17
    173.252.64.0/18 179.60.192.0/22 185.60.216.0/22 185.89.216.0/22
    204.15.20.0/22
    2401:db00::/32 2620:0:1c00::/40 2803:6080::/29 2a03:2880::/31
    2a03:2887:ff2c::/47 2a03:83e0::/30 2a10:f781:10:cee0::/64
  )

  @blocks (for text <- @meta do
             [address, length] = String.split(text, "/")
             {:ok, parsed} = :inet.parse_address(String.to_charlist(address))
             {parsed, String.to_integer(length)}
           end)

  @fetchers ~w(
    facebookexternalhit Facebot meta-externalagent meta-externalfetcher
    WhatsApp/ Twitterbot Slackbot Discordbot TelegramBot LinkedInBot
    Googlebot bingbot Applebot SkypeUriPreview Iframely
  )

  @doc """
  Whether `address` (as text, IPv4 or IPv6) is on a network only link
  checkers come from. Anything that is not an address is not.
  """
  def address?(address) when is_binary(address) do
    case :inet.parse_address(String.to_charlist(address)) do
      {:ok, parsed} -> Enum.any?(@blocks, &within?(number(parsed), &1))
      {:error, _} -> false
    end
  end

  def address?(_address), do: false

  @doc """
  Whether `user_agent` names a program that fetches pages for a preview.
  """
  def fetcher?(user_agent) when is_binary(user_agent),
    do: String.contains?(user_agent, @fetchers)

  def fetcher?(_user_agent), do: false

  defp within?({bits, value}, {block, length}) do
    case number(block) do
      {^bits, start} -> value >>> (bits - length) == start >>> (bits - length)
      _other_family -> false
    end
  end

  # An IPv4 address written the IPv6 way (`::ffff:a.b.c.d`) is that IPv4
  # address.
  defp number({0, 0, 0, 0, 0, 0xFFFF, high, low}), do: {32, high <<< 16 ||| low}

  defp number(address) when tuple_size(address) == 4,
    do: {32, address |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< 8 ||| &1))}

  defp number(address) when tuple_size(address) == 8,
    do: {128, address |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< 16 ||| &1))}
end
