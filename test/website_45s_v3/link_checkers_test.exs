defmodule Website45sV3.LinkCheckersTest do
  use ExUnit.Case, async: true

  alias Website45sV3.LinkCheckers

  describe "address?/1" do
    test "Meta's network, in both families" do
      for address <- [
            # Where its requests to the site have come from.
            "2a03:2880:22ff:7::face:b00c",
            "2a03:2880:f800:b::1",
            "2a03:2881::1",
            "173.252.127.9",
            "69.171.250.3",
            "66.220.149.10",
            "31.13.71.36",
            "157.240.22.35",
            "57.144.0.1",
            "129.134.25.6",
            "2620:0:1c00::1",
            # An IPv4 address a dual-stack listener hands over the IPv6 way.
            "::ffff:173.252.127.9"
          ] do
        assert LinkCheckers.address?(address), address
      end
    end

    test "nobody's home, phone or office network" do
      for address <- [
            "2601:189:8000::17",
            "2600:1000:b0a1::9",
            "2607:fb90::5",
            "98.118.20.4",
            "8.8.8.8",
            "127.0.0.1",
            "::1",
            # Next door to Meta's blocks on either side.
            "2a03:287f:ffff::1",
            "2a03:2882::1",
            "173.252.63.255",
            "173.252.128.0",
            "157.239.255.255",
            "157.241.0.0",
            "31.13.63.255",
            "31.13.128.0",
            "::ffff:8.8.8.8"
          ] do
        refute LinkCheckers.address?(address), address
      end
    end

    test "anything that is not an address" do
      for value <- [
            "",
            "session:abc",
            "173.252.127",
            "not an address",
            nil,
            1,
            {173, 252, 127, 9}
          ] do
        refute LinkCheckers.address?(value), inspect(value)
      end
    end
  end

  describe "fetcher?/1" do
    test "programs that say they fetch a page for its preview" do
      for agent <- [
            "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)",
            "facebookexternalhit/1.1;line-poker/1.0",
            "Facebot",
            "meta-externalagent/1.1 (+https://developers.facebook.com/docs/sharing/webmasters/crawler)",
            "WhatsApp/2.23.20.0",
            "Twitterbot/1.0",
            "Slackbot-LinkExpanding 1.0 (+https://api.slack.com/robots)",
            "Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)",
            "TelegramBot (like TwitterBot)",
            "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
          ] do
        assert LinkCheckers.fetcher?(agent), agent
      end
    end

    test "people's browsers, the Facebook and Instagram apps' own included" do
      for agent <- [
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1",
            "Mozilla/5.0 (iPhone; CPU iPhone OS 26_6_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/23G83 Instagram 458.0.0.33.128 (iPhone14,5; iOS 26_6_1; en_US; en; scale=3.00; 1170x2532)",
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 [FBAN/FBIOS;FBAV/540.0.0;FBDV/iPhone14,5]",
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/150.0 Mobile Safari/537.36 [FB_IAB/FB4A;FBAV/540.0.0.0;]",
            "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36",
            # A phone whose maker's name has "bot" in it, and the test browsers.
            "Mozilla/5.0 (Linux; Android 13; CUBOT KINGKONG 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0 Mobile Safari/537.36",
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/150.0.0.0 Safari/537.36",
            "",
            nil
          ] do
        refute LinkCheckers.fetcher?(agent), inspect(agent)
      end
    end
  end
end
