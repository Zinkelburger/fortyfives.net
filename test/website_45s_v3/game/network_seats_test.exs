defmodule Website45sV3.Game.NetworkSeatsTest do
  # The limit is one named process and application env.
  use ExUnit.Case, async: false

  alias Website45sV3.Game.NetworkSeats

  defp unique(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  # An address no other test uses.
  defp address, do: "203.0.113.#{rem(System.unique_integer([:positive]), 250) + 1}"

  defp configure(opts) do
    before = Application.get_env(:website_45s_v3, :network_seats)
    Application.put_env(:website_45s_v3, :network_seats, Keyword.put_new(opts, :enabled, true))
    on_exit(fn -> Application.put_env(:website_45s_v3, :network_seats, before) end)
  end

  defp claim_many(ip, n) do
    ids = for _ <- 1..n, do: unique("ns_user_")
    on_exit(fn -> Enum.each(ids, &NetworkSeats.release/1) end)
    for id <- ids, do: NetworkSeats.claim(id, ip)
  end

  describe "limit/3" do
    test "is the most a network may hold while the server is under half full" do
      assert NetworkSeats.limit(0, 500, 100) == 100
      assert NetworkSeats.limit(249, 500, 100) == 100
    end

    test "drops as the server fills" do
      assert NetworkSeats.limit(250, 500, 100) == 40
      assert NetworkSeats.limit(374, 500, 100) == 40
      assert NetworkSeats.limit(375, 500, 100) == 12
      assert NetworkSeats.limit(449, 500, 100) == 12
      assert NetworkSeats.limit(450, 500, 100) == 4
      assert NetworkSeats.limit(500, 500, 100) == 4
    end

    test "never rises above the most a network may hold" do
      assert NetworkSeats.limit(300, 500, 8) == 8
      assert NetworkSeats.limit(460, 500, 2) == 2
    end
  end

  describe "claim/2" do
    test "refuses the place past the limit, with the limit" do
      configure(max: 3)
      ip = address()

      assert claim_many(ip, 3) == [:ok, :ok, :ok]
      assert NetworkSeats.held(ip) == 3
      assert NetworkSeats.claim(unique("ns_user_"), ip) == {:error, {:network_limit, 3}}
      assert NetworkSeats.held(ip) == 3
    end

    test "a player who has a place is not counted twice" do
      configure(max: 2)
      ip = address()
      [:ok, :ok] = claim_many(ip, 2)
      me = unique("ns_user_")
      on_exit(fn -> NetworkSeats.release(me) end)

      # At the limit: the two who hold places may ask again, a third may not.
      assert {:error, {:network_limit, 2}} = NetworkSeats.claim(me, ip)
      NetworkSeats.release(me)
      assert NetworkSeats.held(ip) == 2
    end

    test "asking again keeps the one place" do
      configure(max: 1)
      ip = address()
      me = unique("ns_user_")
      on_exit(fn -> NetworkSeats.release(me) end)

      assert NetworkSeats.claim(me, ip) == :ok
      assert NetworkSeats.claim(me, ip) == :ok
      assert NetworkSeats.held(ip) == 1
    end

    test "a place given up is free again" do
      configure(max: 1)
      ip = address()
      first = unique("ns_user_")
      second = unique("ns_user_")
      on_exit(fn -> Enum.each([first, second], &NetworkSeats.release/1) end)

      assert NetworkSeats.claim(first, ip) == :ok
      assert {:error, {:network_limit, 1}} = NetworkSeats.claim(second, ip)
      NetworkSeats.release(first)
      assert NetworkSeats.claim(second, ip) == :ok
    end

    test "a refused join gives up only the place its claim made" do
      configure(max: 1)
      ip = address()
      me = unique("ns_user_")
      on_exit(fn -> NetworkSeats.release(me) end)

      assert NetworkSeats.claim(me, ip) == :ok
      NetworkSeats.refused(me)
      assert NetworkSeats.held(ip) == 0
    end

    test "a refused second join keeps the place the player already held" do
      configure(max: 1)
      ip = address()
      me = unique("ns_user_")
      other = unique("ns_user_")
      on_exit(fn -> Enum.each([me, other], &NetworkSeats.release/1) end)

      # In the queue, then a create that is refused.
      assert NetworkSeats.claim(me, ip) == :ok
      assert NetworkSeats.claim(me, ip) == :ok
      NetworkSeats.refused(me)

      assert NetworkSeats.held(ip) == 1
      assert {:error, {:network_limit, 1}} = NetworkSeats.claim(other, ip)
    end

    test "other networks are not counted" do
      configure(max: 1)
      [:ok] = claim_many(address(), 1)
      assert claim_many(address(), 1) == [:ok]
    end

    test "IPv6 addresses of one /64 are one network" do
      configure(max: 1)
      n = System.unique_integer([:positive])
      [:ok] = claim_many("2001:db8:#{rem(n, 9000)}:1::1", 1)

      assert {:error, {:network_limit, 1}} =
               NetworkSeats.claim(unique("ns_user_"), "2001:db8:#{rem(n, 9000)}:1::2")
    end

    test "a place nobody sat in stops counting after the wait" do
      configure(max: 1, waiting_ms: 0)
      ip = address()
      [:ok] = claim_many(ip, 1)

      assert NetworkSeats.held(ip) == 0
      assert claim_many(ip, 1) == [:ok]
    end

    test "is always granted when the limit is off" do
      configure(enabled: false, max: 1)
      ip = address()
      assert claim_many(ip, 3) == [:ok, :ok, :ok]
    end
  end
end
