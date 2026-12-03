defmodule Website45sV3Web.TrackingRegion do
  @moduledoc """
  Whether a visitor may be followed between visits, by where Cloudflare says
  the request comes from (its `CF-IPCountry` header).

  Visitors in the EU, the EEA, the UK and Switzerland, and in the
  territories that carry their own country codes but fall under the same
  rules, are not: the site does not ask for consent, so it stores nothing
  on their device beyond what play and sign-in need, reads nothing from it
  for analytics, and records no replay of their game. See
  `docs/privacy-plan.md` and the privacy page.

  An unknown country (`XX`), Tor (`T1`) and a missing header count as not
  tracked in production, which is only reached through Cloudflare. In dev
  and test there is no Cloudflare, so a missing header counts as tracked;
  `config :website_45s_v3, #{inspect(__MODULE__)}, require_country: true`
  turns that on there too.
  """

  import Plug.Conn

  # EU 27; the EEA (IS, LI, NO); UK; CH; Åland (AX, part of Finland); the
  # French overseas departments with codes of their own (GP, MQ, GF, RE, YT,
  # MF); the Crown Dependencies and Gibraltar (JE, GG, IM, GI); "EU" for
  # an address placed only in the Union; XX unknown; T1 Tor.
  @untracked ~w(
    AT BE BG HR CY CZ DK EE FI FR DE GR HU IE IT LV LT LU MT NL PL PT RO SK SI ES SE
    IS LI NO GB CH AX GP MQ GF RE YT MF JE GG IM GI EU XX T1
  )

  @require_country_default Application.compile_env(:website_45s_v3, :secure_cookies, false)

  @doc "The country codes whose visitors are not tracked."
  def untracked_countries, do: @untracked

  @doc """
  True when this request's visitor may get the visitor cookie, be recorded
  under it and have their game replayed.
  """
  def tracked?(%Plug.Conn{} = conn) do
    conn |> get_req_header("cf-ipcountry") |> List.first() |> tracked_country?()
  end

  @doc false
  def tracked_country?(nil), do: not require_country?()
  def tracked_country?(""), do: not require_country?()

  def tracked_country?(country) when is_binary(country),
    do: String.upcase(String.trim(country)) not in @untracked

  defp require_country? do
    :website_45s_v3
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:require_country, @require_country_default)
  end
end
