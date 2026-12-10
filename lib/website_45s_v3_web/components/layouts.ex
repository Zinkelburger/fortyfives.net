defmodule Website45sV3Web.Layouts do
  @moduledoc """
  The root, game-root and app layouts, plus the helpers their `<head>` needs:
  the page description, the canonical URL and the robots directive.

  `canonical_path` is assigned per request by `UserAuth.assign_canonical_path/2`
  (and by the LiveView `handle_params` hook) and is the request path without a
  query string, so `/play?tab=private` already canonicalises to `/play`.
  """
  use Website45sV3Web, :html

  @site_url "https://fortyfives.net"

  @default_description "Play the 45s card game online for free. Forty Fives (45s) is a " <>
                         "classic trick-taking card game. Create a table, invite friends, " <>
                         "and play in your browser. No download needed."

  embed_templates "layouts/*"

  @doc "A sign-in or register link that returns to the player's lobby afterwards, if they are in one."
  def auth_link(path, nil), do: path
  def auth_link(path, lobby_path), do: path <> "?" <> URI.encode_query(return_to: lobby_path)

  @doc "The page's meta description, falling back to the site-wide one."
  def meta_description(assigns), do: assigns[:meta_description] || @default_description

  @doc """
  The absolute canonical URL for the current request. Private table links
  (`/play/KWPX`, and `/play/private/<uuid>` from before codes) are per-game
  and canonicalise to `/play`.
  """
  def canonical_url(assigns), do: @site_url <> canonical_path(assigns[:canonical_path])

  defp canonical_path(nil), do: "/"
  defp canonical_path("/play/" <> _id), do: "/play"
  defp canonical_path(path), do: path

  @doc """
  The address a shared link opens (`og:url`). Facebook and Messenger send a
  tap on a shared link's card to this address, not to the link that was
  pasted, so a private table gives its own link: with `/play` here a guest
  landed in the lobby with no table.
  """
  def share_url(assigns) do
    case assigns[:canonical_path] do
      "/play/" <> _id = path -> @site_url <> path
      _path -> canonical_url(assigns)
    end
  end

  @doc """
  Whether the page names a canonical URL. A private table does not: it is
  kept out of search (`noindex?/1`), and link previews fall back to
  `rel="canonical"` for the address to open.
  """
  def canonical?(assigns), do: not match?("/play/" <> _id, assigns[:canonical_path])

  @doc """
  Whether search engines should skip the page: the live queue and private
  lobbies are dynamic, per-session pages with nothing durable to index.
  """
  def noindex?(assigns), do: noindex_path?(assigns[:canonical_path])

  defp noindex_path?("/play"), do: true
  defp noindex_path?("/play/" <> _id), do: true
  # Sign-in, registration and password pages: nothing there to find by search.
  defp noindex_path?("/users/" <> _rest), do: true
  defp noindex_path?(_path), do: false
end
