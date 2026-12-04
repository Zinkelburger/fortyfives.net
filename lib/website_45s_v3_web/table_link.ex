defmodule Website45sV3Web.TableLink do
  @moduledoc """
  The address of a private table. A table named by a code is at
  `/play/KWPX`; one from before codes, named by a UUID, stays at
  `/play/private/<uuid>`.
  """
  use Website45sV3Web, :verified_routes

  alias Website45sV3.Game.TableCode

  def path(id) when is_binary(id) do
    if TableCode.valid?(id), do: ~p"/play/#{id}", else: ~p"/play/private/#{id}"
  end

  def path(id, query) when is_binary(id), do: path(id) <> "?" <> URI.encode_query(query)

  def url(id) when is_binary(id),
    do: Phoenix.VerifiedRoutes.unverified_url(Website45sV3Web.Endpoint, path(id))
end
