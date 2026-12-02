defmodule Website45sV3.Analytics.UserAgentTest do
  use ExUnit.Case, async: true

  alias Website45sV3.Analytics.UserAgent

  @iphone "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko)"
  @android "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko)"

  @agents [
    {"#{@iphone} Version/17.5 Mobile/15E148 Safari/604.1", "safari", "ios"},
    {"#{@iphone} CriOS/126.0.6478.153 Mobile/15E148 Safari/604.1", "chrome", "ios"},
    {"#{@iphone} FxiOS/127.0 Mobile/15E148 Safari/605.1.15", "firefox", "ios"},
    {"#{@iphone} Mobile/15E148 [FBAN/FBIOS;FBAV/470.0.0.31.108;FBDV/iPhone14,5]", "facebook",
     "ios"},
    {"#{@iphone} Mobile/15E148 [FBAN/MessengerForiOS;FBAV/465.0.0.38.107]", "messenger", "ios"},
    {"#{@iphone} Mobile/15E148 LightSpeed [FBAN/MessengerLiteForiOS;FBAV/465.0]", "messenger",
     "ios"},
    {"#{@iphone} Mobile/15E148 Instagram 337.0.3.24.90", "instagram", "ios"},
    {"#{@iphone} Mobile/15E148", "in_app", "ios"},
    {"#{@android} Chrome/126.0.0.0 Mobile Safari/537.36", "chrome", "android"},
    {"#{@android} SamsungBrowser/25.0 Chrome/121.0.0.0 Mobile Safari/537.36", "samsung",
     "android"},
    {"#{@android} Version/4.0 Chrome/126.0.0.0 Mobile Safari/537.36 [FB_IAB/FB4A;FBAV/470.0]",
     "facebook", "android"},
    {"#{@android} Version/4.0 Chrome/126.0.0.0 Mobile Safari/537.36 [FB_IAB/Orca-Android;FBAV/465.0]",
     "messenger", "android"},
    {"Mozilla/5.0 (Linux; Android 14; Pixel 8; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/126.0.0.0 Mobile Safari/537.36",
     "in_app", "android"},
    {"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36 Edg/126.0.0.0",
     "edge", "windows"},
    {"Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:127.0) Gecko/20100101 Firefox/127.0",
     "firefox", "windows"},
    {"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15",
     "safari", "mac"},
    {"Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
     "chrome", "linux"},
    {"Mozilla/5.0 (X11; CrOS x86_64 14541.0.0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
     "chrome", "chromeos"},
    {"curl/8.5.0", "other", "other"}
  ]

  test "a user agent is read as a browser family and an operating system" do
    for {user_agent, browser, os} <- @agents do
      assert {UserAgent.browser(user_agent), UserAgent.os(user_agent)} == {browser, os},
             user_agent
    end
  end

  test "no user agent is no browser" do
    for user_agent <- [nil, ""] do
      assert UserAgent.browser(user_agent) == nil
      assert UserAgent.os(user_agent) == nil
    end
  end
end
