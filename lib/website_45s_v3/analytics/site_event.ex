defmodule Website45sV3.Analytics.SiteEvent do
  @moduledoc """
  One thing a visitor did outside the game table: a page view, joining or
  leaving the queue, adding a bot, opening a game. Recorded from connected
  LiveViews only (see `Website45sV3Web.SiteTracking`), so crawlers that do
  not run JavaScript never appear.

  Names: `"page_view"`, `"queue_join"`, `"queue_leave"`, `"bot_added"`,
  `"private_created"`, `"game_view"`, `"abandon"`, and `"refused"`: the
  lobby turned down a create, join or bot (`data` has `action` and
  `reason`). Events from a private lobby carry its tag in `data.lobby`.
  `"code_typed"` is a tap on Join under "or enter a friend's code": what was
  `typed` (12 characters at most, else its length) and the `result`
  (`QueueLive.look_up_code/3`); not recorded for untracked visitors.
  A page view's `data.nav` says how the page was reached (`"back"` for the
  browser's Back; see `Website45sV3Web.SiteTracking`). Each page view has a
  `"page_leave"` when its page closed, with `data.seconds` open (see
  `Website45sV3Web.PageLeaves`).
  At a finished private table (`data.game_name`): `"partners_changed"`
  (a tap of the swap button; `overwrote`: another player had changed the
  pairing in the 3 seconds before) and `"next_game"` (`partners_changed`:
  the pairing was changed at this table since the game ended; `queue`
  `"public"` for Play again at a public game, `"private"` for a friend
  table's Next game; until 2026-12-16 neither was recorded), and
  `"start_now"` (a ready player started the next game with `bots` in the
  seats of the players who had not tapped).
  `"partners_opened"` (the Partners dialog, until 2026-12-03) and
  `"link_copied"` (the Scores dialog's Copy table link button, until
  2026-12-07) are kept for the rows already recorded.
  On `/rules`: `"play_along"` (a play-along `scene`, `stage` `"started"`
  or `"done"`), and from the browser `"rules_read"`, `"rules_jump"` and
  `"rules_print"`, plus `"rules_replay"` (replay `stage` `"started"` or `"done"`);
  from any page `"client_error"` (see
  `Website45sV3Web.ClientEvents`).
  At a friend table's link: `"seat_held"`, the page was not seated on
  arrival because nobody was looking at it (`why` `"hidden"`; see
  `docs/link-checkers.md`); a `"queue_join"` follows once it is.
  On `/users/register`: `"signup_error"`, something the form told the
  visitor was wrong (`field`, the `error` message, and `at` `"typing"` or
  `"submit"`; never what was typed), once per page for each.
  From the browser itself (see `Website45sV3Web.PageSignals`):
  `"page_hidden"` and `"page_shown"` (the lobby or the table went to the
  background and came back), `"tap"` (a tap in the lobby), `"page_exit"`
  (how a page was left) and `"no_connect"` (a page that ran without a live
  connection).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @names ~w(page_view queue_join queue_leave bot_added private_created game_view abandon refused
             partners_opened partners_changed next_game start_now link_copied
             play_along rules_read rules_jump rules_print rules_replay client_error page_leave
             page_hidden page_shown tap page_exit no_connect signup_error seat_held
             code_typed)

  schema "site_events" do
    field :visitor_id, :string
    field :player_id, :string
    field :name, :string
    field :path, :string
    field :game_name, :string
    # Host only ("google.com"), never the full URL.
    field :referrer, :string
    # "mobile" | "desktop"
    field :device, :string
    # The browser's family and the operating system ("messenger", "ios";
    # see Website45sV3.Analytics.UserAgent). Events from before 2026-12 have none.
    field :browser, :string
    field :os, :string
    field :viewport_w, :integer
    field :viewport_h, :integer
    field :data, :map, default: %{}
    timestamps(updated_at: false)
  end

  def names, do: @names

  # Sent with nobody at the page: it closed or was unloaded, it went to the
  # background (a phone locking does that by itself), a script failed. A tab
  # left open overnight sends these the next day.
  @unattended ~w(page_leave page_exit page_hidden client_error)

  @doc """
  The names that are not a visitor doing something, so do not count as a
  visit: `"page_shown"` is one coming back to the page, and `"no_connect"`
  is a page they opened.
  """
  def unattended, do: @unattended

  # A visitor who is not tracked (`Website45sV3Web.TrackingRegion`) gets a
  # new id for every page connection, made on the server and never stored
  # in the browser. Their ids are page views, not people.
  @untracked_prefix "a-"

  @doc "The start of every untracked visitor id."
  def untracked_prefix, do: @untracked_prefix

  @doc "True for an id made for one page connection of an untracked visitor."
  def untracked?(visitor_id) when is_binary(visitor_id),
    do: String.starts_with?(visitor_id, @untracked_prefix)

  def untracked?(_visitor_id), do: false

  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :visitor_id,
      :player_id,
      :name,
      :path,
      :game_name,
      :referrer,
      :device,
      :browser,
      :os,
      :viewport_w,
      :viewport_h,
      :data
    ])
    |> validate_required([:visitor_id, :name])
    |> validate_inclusion(:name, @names)
    |> validate_inclusion(:device, ["mobile", "desktop"])
    |> validate_length(:visitor_id, max: 64)
    |> validate_length(:player_id, max: 64)
    |> validate_length(:path, max: 200)
    |> validate_length(:game_name, max: 64)
    |> validate_length(:referrer, max: 100)
    |> validate_length(:browser, max: 20)
    |> validate_length(:os, max: 20)
    |> validate_number(:viewport_w, greater_than: 0, less_than: 20_000)
    |> validate_number(:viewport_h, greater_than: 0, less_than: 20_000)
  end
end
