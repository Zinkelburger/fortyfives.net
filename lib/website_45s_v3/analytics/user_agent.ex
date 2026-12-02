defmodule Website45sV3.Analytics.UserAgent do
  @moduledoc """
  The two things the site analytics keep of a browser's user agent: its
  family (`browser/1`) and the operating system (`os/1`). The user agent
  itself is not stored.

  The family matters most for the browsers inside other apps. A link tapped
  in Messenger or Facebook opens in the app's own browser, which keeps its
  own cookies, closes on a swipe and is put to sleep with the app; a problem
  seen only there is the app's browser, not the site.
  """

  @doc """
  `"messenger"`, `"facebook"`, `"instagram"` or `"in_app"` (another app's
  built-in browser), else `"edge"`, `"samsung"`, `"opera"`, `"firefox"`,
  `"chrome"`, `"safari"` or `"other"`. `nil` without a user agent.
  """
  def browser(user_agent) when is_binary(user_agent) and user_agent != "" do
    Enum.find_value(browsers(), "other", fn {browser, is} -> is.(user_agent) && browser end)
  end

  def browser(_user_agent), do: nil

  @doc """
  `"ios"`, `"android"`, `"windows"`, `"chromeos"`, `"mac"`, `"linux"` or
  `"other"`. `nil` without a user agent. An iPad asking for desktop pages
  says it is a Mac.
  """
  def os(user_agent) when is_binary(user_agent) and user_agent != "" do
    Enum.find_value(systems(), "other", fn {os, pattern} -> user_agent =~ pattern && os end)
  end

  def os(_user_agent), do: nil

  # The first that fits is the browser. The order matters: every app's
  # browser also says Safari or Chrome, and so do Chrome's relatives.
  defp browsers do
    [
      {"messenger", &(&1 =~ ~r/messenger|orca/i)},
      {"facebook", &(&1 =~ ~r/FBAN|FBAV|FB_IAB|FB4A/)},
      {"instagram", &(&1 =~ ~r/Instagram/)},
      {"edge", &(&1 =~ ~r/Edg(e|A|iOS)?\//)},
      {"samsung", &(&1 =~ ~r/SamsungBrowser\//)},
      {"opera", &(&1 =~ ~r/OPR\/|OPiOS\//)},
      {"firefox", &(&1 =~ ~r/Firefox\/|FxiOS\//)},
      {"in_app", &in_app?/1},
      {"chrome", &(&1 =~ ~r/Chrome\/|CriOS\/|Chromium\//)},
      {"safari", &(&1 =~ ~r/Version\/[\d.]+.*Safari\//)}
    ]
  end

  # iOS before Mac and Android before Linux: each names the other too.
  defp systems do
    [
      {"ios", ~r/iPhone|iPad|iPod/},
      {"android", ~r/Android/},
      {"windows", ~r/Windows/},
      {"chromeos", ~r/CrOS/},
      {"mac", ~r/Macintosh|Mac OS X/},
      {"linux", ~r/Linux/}
    ]
  end

  # A page shown inside an app: Android's WebView says "wv"; on iOS the
  # app's browser leaves out the "Safari/" every real browser there has.
  defp in_app?(user_agent) do
    user_agent =~ ~r/; wv\)/ or
      (user_agent =~ ~r/iPhone|iPad|iPod/ and user_agent =~ ~r/AppleWebKit/ and
         not (user_agent =~ ~r/Safari\//))
  end
end
