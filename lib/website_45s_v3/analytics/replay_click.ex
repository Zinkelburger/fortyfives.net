defmodule Website45sV3.Analytics.ReplayClick do
  @moduledoc """
  One tap a player made at a table, under their
  `Website45sV3.Analytics.Replay` (the seat's tap log).

  `at_ms` is epoch milliseconds on the server's clock (see
  `Website45sV3.Analytics.clicks_from_client/3`); `data` is what the TapLog
  hook observed: the element, the card, whether the tap did anything, the
  phase it happened in, and where on the screen it landed (`x`, `y`).
  """
  use Ecto.Schema

  schema "replay_clicks" do
    belongs_to :replay, Website45sV3.Analytics.Replay
    field :at_ms, :integer
    field :data, :map
  end
end
