defmodule Website45sV3.Analytics do
  @moduledoc """
  Gameplay analytics: the taps players make at a table, and retention of
  those and of the per-game event logs on `game_logs`.

  The game page describes each tap (what it landed on, where on the screen,
  whether it did anything; see `assets/js/tap_log.mjs`) and sends them in
  small batches over its LiveView socket. This module stores them as
  `ReplayClick` rows on the server's clock, under one `Replay` row for that
  seat at that table, and a game's timeline
  (`Website45sV3.Analytics.Timeline`) lists them between the game's own
  events. Nothing here sees IP addresses or accounts; a tap log is tied to
  a game name and the anonymous seat id.

  Through v2.0.1.63 the page was also recorded as a film (rrweb), stored
  gzipped as `ReplayChunk`s: about 1.3 MB a game from the browser, against
  about 15 KB for its taps, and nothing but the admin player ever read it
  (docs/table-redraw.md). Nothing records one now. Those already stored
  play until they are `:replay_days` old; `replay_events_json/1` and the
  chunk half of `rename_in_replays/4` can go once they are gone. The
  tables and options still say "replay" for that reason.

  Retention is driven by the `Website45sV3.Analytics` application env:

    * `:record_replays` - master switch for the tap log (default true; see
      `log_taps?/0`)
    * `:replay_days` - delete tap logs and old recordings older than this
      (default 60)
    * `:replay_max_bytes` - keep their total storage under this by deleting
      the oldest first (default 2 GB)
    * `:replay_daily_bytes` - stop logging taps for the rest of the UTC day
      once this much has been stored in it (default 150 MB)
    * `:game_events_days` - null `game_logs.events` older than this; the
      summary row is kept forever (default 365)
    * `:site_event_days` - delete site events (page views, queue actions)
      older than this (default 365)
    * `:site_event_daily_rows` - stop recording site events for the rest of
      the UTC day once this many have been stored in it (default 50,000)

  One network's share of each day is limited as well
  (`Website45sV3.Security.RateLimiter.check_recording/2` and
  `check_site_event/1`), so that one network alone cannot use up a day.

  `Website45sV3.Analytics.Pruner` applies these once a day.
  """

  import Ecto.Query

  require Logger

  alias Website45sV3.Analytics.Replay
  alias Website45sV3.Analytics.ReplayChunk
  alias Website45sV3.Analytics.ReplayClick
  alias Website45sV3.Analytics.SiteEvent
  alias Website45sV3.Analytics.Writer
  alias Website45sV3.Game.GameLog
  alias Website45sV3.Load
  alias Website45sV3.Repo
  alias Website45sV3.Security.RateLimiter

  # Caps on what one browser may send, to keep a misbehaving (or hostile)
  # client from filling the disk: the taps in one batch, and the stored
  # size of one seat's tap log at one table.
  #
  # A game played to the end is about 100 taps and 20 KB stored. The
  # largest of the 655 logs in the development database on 2026-12-11 was
  # 193 taps and 41 KB, so one log is allowed about ten times that.
  @max_clicks_per_batch 500
  @max_replay_bytes 400_000

  # Stored size charged per click row on top of its data: the row's id,
  # foreign key, timestamp and tuple overhead.
  @click_row_overhead 64

  # What a reported click may carry (see `logClick` in
  # assets/js/tap_log.mjs); anything else is dropped, strings are cut
  # short. `x` and `y` are where on the screen it landed, in CSS pixels
  # from the top left of the window; the log's row has the window's size.
  @click_strings ~w(el phx card text phase)
  @click_flags ~w(dead turn auto paused)
  @click_numbers ~w(x y)
  @click_string_max 120
  @click_number_max 20_000
  # The largest whole number a browser's clock can say (2^53 - 1).
  @max_client_ms 9_007_199_254_740_991

  @defaults [
    record_replays: true,
    replay_days: 60,
    replay_max_bytes: 2_000_000_000,
    # Ten times the busiest day so far (15 MB, 2026-11-30), when a game was
    # stored as a film; a day's taps are about a tenth of its films.
    replay_daily_bytes: 150_000_000,
    game_events_days: 365,
    site_event_days: 365,
    # About fifty times the busiest day so far (922, 2026-11-19). At about
    # 200 bytes a row with its indexes, a full day is 10 MB.
    site_event_daily_rows: 50_000
  ]

  # Bytes of tap log and site events stored so far, by UTC day (see
  # `replay_intake_today/0` and `take_site_event_slot/0`).
  @intake __MODULE__.Intake

  def config(key) do
    :website_45s_v3
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  # The tap log is the first thing a filling server gives up: past three
  # quarters full (`Website45sV3.Load.share/0`) a batch is dropped and the
  # game plays on. The page keeps sending, so the log picks up again when
  # there is room.
  @shed_at 0.75

  @doc """
  Whether game pages should log taps. Read once per mount, so flipping the
  config affects new games only. False for the rest of a day whose budget
  is spent.
  """
  def log_taps?, do: config(:record_replays) == true and not replay_budget_spent?()

  defp shedding?, do: Load.share() >= @shed_at

  ## The day's budget
  #
  # The storage cap keeps the disk from filling by deleting the oldest tap
  # logs, which on its own lets a flood of new ones (scripted clients
  # sending valid batches, or a day far busier than any so far) push every
  # real one out within the hour. So one UTC day takes in no more
  # than `:replay_daily_bytes`; past that no more taps are logged until
  # midnight UTC and the games play on. The count is kept in memory, per
  # node, and starts from what the database holds for today.

  @doc """
  Creates the day's intake counts (tap log bytes and site events).
  Called by `Website45sV3.Analytics.Pruner`, which owns the table.
  """
  def init_intake do
    if :ets.whereis(@intake) == :undefined do
      :ets.new(@intake, [:named_table, :public, write_concurrency: true])
      :ets.insert(@intake, {{:bytes, Date.utc_today()}, stored_today()})
      :ets.insert(@intake, {{:site_events, Date.utc_today()}, site_events_today()})
    end

    :ok
  end

  defp site_events_today do
    midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")
    Repo.aggregate(from(e in SiteEvent, where: e.inserted_at >= ^midnight), :count)
  rescue
    _error -> 0
  end

  defp stored_today do
    midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")

    Repo.one(
      from(r in Replay,
        where: r.inserted_at >= ^midnight,
        select: type(coalesce(sum(r.bytes), 0), :integer)
      )
    )
  rescue
    _error -> 0
  end

  @doc "Bytes of tap log stored so far today (UTC), on this node."
  def replay_intake_today do
    case :ets.lookup(@intake, {:bytes, Date.utc_today()}) do
      [{_key, bytes}] -> bytes
      [] -> 0
    end
  rescue
    # No table: a script running without the application.
    ArgumentError -> 0
  end

  defp replay_budget_spent?, do: replay_intake_today() >= config(:replay_daily_bytes)

  defp count_replay_intake(bytes) do
    key = {:bytes, Date.utc_today()}
    :ets.update_counter(@intake, key, bytes, {key, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Said once a day, by whichever seat is refused first.
  defp replay_budget_refusal do
    today = Date.utc_today()

    if warn_once?({:warned, today}) do
      Logger.warning(
        "Tap log budget for #{today} spent (#{replay_intake_today()} bytes stored, " <>
          "limit #{config(:replay_daily_bytes)}): no more taps are logged until 00:00 UTC"
      )
    end

    {:error, :replay_budget_spent}
  end

  defp warn_once?(key) do
    :ets.insert_new(@intake, {key, 0})
  rescue
    ArgumentError -> false
  end

  ## The day's site events
  #
  # Site events come from the browser, and every per-visitor limit can be
  # dodged with a new session cookie. The per-network limit
  # (`RateLimiter.check_site_event/1`) stops one network; this stops many
  # from growing the table without end. Past it nothing more is recorded
  # until midnight UTC; the pages and games carry on.

  @doc """
  Takes one of the day's `:site_event_daily_rows` slots for a site event
  about to be stored: `:ok`, or `{:error, :site_event_budget_spent}` once
  the day's are gone (logged once a day).
  """
  def take_site_event_slot do
    today = Date.utc_today()
    key = {:site_events, today}
    count = :ets.update_counter(@intake, key, 1, {key, 0})
    limit = config(:site_event_daily_rows)

    cond do
      count <= limit ->
        :ok

      warn_once?({:warned_site_events, today}) ->
        Logger.warning(
          "Site event budget for #{today} spent (limit #{limit}): " <>
            "no more site events are recorded until 00:00 UTC"
        )

        {:error, :site_event_budget_spent}

      true ->
        {:error, :site_event_budget_spent}
    end
  rescue
    # No table: a script running without the application.
    ArgumentError -> :ok
  end

  ## The tap log

  @doc """
  The tap log of one seat at one table: the one it already has there, or a
  new one. A page that reconnects, or the same player on a second screen,
  carries on in the same log, so one seat's taps at one table stay under
  one size cap however often its page reloads.

  Refused with `{:error, :replay_budget_spent}` once the day's budget is
  spent, `{:error, :network_budget_spent}` once the day's budget of the
  `network:` option (the client's address; see `append_taps/3`) is, and
  `{:error, :busy}` when the writer cannot take it. When total storage is
  already over the cap, the oldest logs are deleted first rather than
  waiting for the daily pruner.
  """
  def open_tap_log(attrs, opts \\ []) do
    changeset = Replay.changeset(%Replay{}, attrs)
    network = opts[:network]

    cond do
      not changeset.valid? ->
        {:error, changeset}

      replay_budget_spent?() ->
        replay_budget_refusal()

      network && RateLimiter.recording_spent?(network) ->
        {:error, :network_budget_spent}

      true ->
        seat_tap_log(changeset) || new_tap_log(changeset)
    end
  end

  defp new_tap_log(changeset) do
    prune_replays_over_cap()
    Writer.run(fn -> Repo.insert(changeset) end)
  end

  defp seat_tap_log(changeset) do
    game_name = Ecto.Changeset.get_field(changeset, :game_name)
    player_id = Ecto.Changeset.get_field(changeset, :player_id)

    log =
      Repo.one(
        from(r in Replay,
          where: r.game_name == ^game_name and r.player_id == ^player_id,
          order_by: [desc: r.id],
          limit: 1
        )
      )

    log && {:ok, log}
  end

  @doc """
  Puts the clicks a browser reports with a batch onto the server's clock.

  `clicks` are the maps the TapLog hook sends, each with `"ts"`,
  the browser's `Date.now()` at the click; `client_now` is the browser's
  `Date.now()` when it sent the batch. The difference between that and
  `server_now` is the browser's clock skew (plus a little network delay),
  and shifting every click by it lets the admin timeline line clicks up with
  game events even when the phone's clock is minutes off.

  Unknown keys and oversize strings are dropped, as is anything past the
  per-batch cap. Returns `%{at_ms: epoch_ms, data: click}` maps ready for
  `append_taps/3`; garbage in, empty list out.
  """
  def clicks_from_client(clicks, client_now, server_now \\ System.os_time(:millisecond))

  def clicks_from_client(clicks, client_now, server_now)
      when is_list(clicks) and client_now in 0..@max_client_ms do
    offset = server_now - client_now

    clicks
    |> Enum.take(@max_clicks_per_batch)
    |> Enum.flat_map(fn
      %{"ts" => ts} = click when ts in 0..@max_client_ms ->
        [%{at_ms: ts + offset, data: sanitize_click(click)}]

      _ ->
        []
    end)
  end

  def clicks_from_client(_clicks, _client_now, _server_now), do: []

  defp sanitize_click(click) do
    click
    |> Enum.filter(fn
      {key, value} when key in @click_strings -> is_binary(value)
      {key, value} when key in @click_flags -> is_boolean(value)
      {key, value} when key in @click_numbers -> value in 0..@click_number_max
      _ -> false
    end)
    |> Map.new(fn
      {key, value} when is_binary(value) -> {key, String.slice(value, 0, @click_string_max)}
      pair -> pair
    end)
  end

  @doc """
  Stores a batch of taps (see `clicks_from_client/3`) in a tap log and
  returns the log with its new size.

  Refused with `{:error, reason}`: `:replay_too_large` past the log's size
  cap, `:replay_gone` when the log has since been pruned,
  `:replay_budget_spent` after the day's budget, `:shed` while the server
  is three quarters full, and `:busy` when the writer cannot take it.

  With `network:` (the client's address, or an opaque key for a client
  whose address is unknown), the stored bytes are also charged to that
  network's budget for the day, and a batch past it is refused with
  `{:error, :network_budget_spent}`.
  Never raises for a well-formed call; the game view relies on that.
  """
  def append_taps(replay, clicks, opts \\ [])

  def append_taps(%Replay{} = replay, [], _opts), do: {:ok, replay}

  def append_taps(%Replay{} = replay, clicks, opts) when is_list(clicks) do
    network = opts[:network]
    stored = clicks_bytes(clicks)

    cond do
      replay_budget_spent?() ->
        replay_budget_refusal()

      shedding?() ->
        {:error, :shed}

      replay.bytes + stored > @max_replay_bytes ->
        {:error, :replay_too_large}

      network && RateLimiter.check_recording(network, stored) != :ok ->
        {:error, :network_budget_spent}

      true ->
        fn -> insert_taps(replay, clicks, stored) end
        |> Writer.run()
        |> counted(stored)
    end
  end

  def append_taps(_replay, _clicks, _opts), do: {:error, :invalid}

  defp counted({:ok, _replay} = stored, bytes) do
    count_replay_intake(bytes)
    stored
  end

  defp counted(error, _bytes), do: error

  # What the click rows will occupy.
  defp clicks_bytes(clicks) do
    Enum.reduce(clicks, 0, fn click, acc ->
      acc + @click_row_overhead + byte_size(Jason.encode!(click.data))
    end)
  end

  # Runs in the writer's transaction with other seats' batches, so a batch
  # that is refused returns the reason and must not roll back. The
  # transaction holds the write lock, so the pruner cannot delete this log
  # between the update and the insert.
  defp insert_taps(replay, clicks, stored) do
    case Repo.update_all(
           from(r in Replay, where: r.id == ^replay.id, select: r),
           inc: [bytes: stored],
           set: [updated_at: DateTime.utc_now(:second)]
         ) do
      {1, [updated]} ->
        rows = Enum.map(clicks, &Map.put(&1, :replay_id, replay.id))
        Repo.insert_all(ReplayClick, rows)
        {:ok, updated}

      {0, _} ->
        {:error, :replay_gone}
    end
  end

  ## Reading

  def get_replay!(id), do: Repo.get!(Replay, id)

  def list_replays(opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    Replay
    |> maybe_filter_game(Keyword.get(opts, :game_name))
    |> order_by(desc: :inserted_at)
    |> limit(^limit)
    |> Repo.all()
  end

  defp maybe_filter_game(query, nil), do: query
  defp maybe_filter_game(query, game_name), do: where(query, game_name: ^game_name)

  @doc """
  Every click logged at a table, oldest first, as
  `{display_name, click, epoch_ms}` on the server's clock.
  """
  def list_clicks(nil), do: []

  def list_clicks(game_name) do
    from(c in ReplayClick,
      join: r in assoc(c, :replay),
      where: r.game_name == ^game_name,
      order_by: [asc: c.at_ms, asc: c.id],
      select: {r.display_name, c.data, c.at_ms}
    )
    |> Repo.all()
    |> Enum.map(fn {name, click, at_ms} -> {name || "Anonymous", click, at_ms} end)
  end

  @doc """
  A recording made before the tap log replaced it, as one JSON array
  string ready for rrweb-player. Chunks are concatenated without decoding
  them.
  """
  def replay_events_json(%Replay{id: id}) do
    inner =
      from(c in ReplayChunk, where: c.replay_id == ^id, order_by: c.seq, select: c.data)
      |> Repo.all()
      |> Enum.map(&:zlib.gunzip/1)
      |> Enum.map(&strip_brackets/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(",")

    "[" <> inner <> "]"
  end

  defp strip_brackets(json) do
    json
    |> String.trim()
    |> String.replace_prefix("[", "")
    |> String.replace_suffix("]", "")
    |> String.trim()
  end

  ## Renaming

  # Attribute values a recorded page never shows: what draws it and links
  # it. A name there is left alone so the recording plays back as drawn.
  @unshown_attributes ~w(class id style href src srcset rel type for name _cssText)

  @doc """
  Replaces `name` with `new_name` in the recordings of the tables in
  `game_names` started since `since` (a deleted account's name, see
  `Website45sV3.Accounts.delete_user/2`): in the text and attribute values
  the recorded page shows, and in the text of the clicks. Only the whole
  name: "Mary" is not replaced inside "Mary2". Style sheets, classes and
  links are left as they are. Returns how many recordings changed.
  """
  def rename_in_replays([], _name, _new_name, _since), do: 0

  def rename_in_replays(game_names, name, new_name, since) do
    pattern =
      Regex.compile!(
        ~S"(?<![\p{L}\p{N}_.\-])" <>
          Regex.escape(name) <> ~S"(?![\p{L}\p{N}_\-]|\.[\p{L}\p{N}_])",
        "u"
      )

    rename = &Regex.replace(pattern, &1, fn _ -> new_name end)

    from(r in Replay,
      where: r.game_name in ^game_names and r.inserted_at >= ^since,
      select: r.id
    )
    |> Repo.all()
    |> Enum.count(fn id ->
      {:ok, changed?} = Repo.transaction(fn -> rename_in_replay(id, name, rename) end)
      changed?
    end)
  end

  defp rename_in_replay(id, name, rename) do
    chunks =
      for {chunk_id, data} <-
            Repo.all(from(c in ReplayChunk, where: c.replay_id == ^id, select: {c.id, c.data})),
          {json, new_json} <- [rename_chunk(data, name, rename)],
          new_json != json do
        new_data = :zlib.gzip(new_json)
        Repo.update_all(from(c in ReplayChunk, where: c.id == ^chunk_id), set: [data: new_data])
        {byte_size(new_data) - byte_size(data), byte_size(new_json) - byte_size(json)}
      end

    clicks =
      for {click_id, %{"text" => text} = data} <-
            Repo.all(from(c in ReplayClick, where: c.replay_id == ^id, select: {c.id, c.data})),
          is_binary(text),
          new_text <- [rename.(text)],
          new_text != text do
        new_data = Map.put(data, "text", new_text)
        Repo.update_all(from(c in ReplayClick, where: c.id == ^click_id), set: [data: new_data])
        {byte_size(Jason.encode!(new_data)) - byte_size(Jason.encode!(data)), 0}
      end

    changes = chunks ++ clicks

    if changes != [] do
      {stored, raw} =
        Enum.reduce(changes, {0, 0}, fn {s, r}, {stored, raw} -> {stored + s, raw + r} end)

      Repo.update_all(from(r in Replay, where: r.id == ^id), inc: [bytes: stored, raw_bytes: raw])
    end

    changes != []
  end

  # `{json, renamed json}`, the same string when the name is not in it.
  defp rename_chunk(data, name, rename) do
    json = :zlib.gunzip(data)

    with true <- String.contains?(json, name),
         {:ok, events} <- Jason.decode(json),
         renamed when renamed != events <- rename_shown(events, rename) do
      {json, Jason.encode!(renamed)}
    else
      _ -> {json, json}
    end
  rescue
    # A chunk that does not unzip is left as it is.
    ErlangError -> {data, data}
  end

  # rrweb's serialized nodes and mutations: a text node's `textContent`
  # (not a style sheet's), a text mutation's `value`, and the shown
  # attribute values of an element or an attribute mutation.
  defp rename_shown(map, rename) when is_map(map) do
    text_node? = map["type"] == 3 and map["isStyle"] != true

    Map.new(map, fn
      {"textContent", text} when text_node? and is_binary(text) ->
        {"textContent", rename.(text)}

      {"attributes", attributes} when is_map(attributes) ->
        {"attributes", Map.new(attributes, &rename_attribute(&1, rename))}

      {"texts", texts} when is_list(texts) ->
        {"texts", Enum.map(texts, &rename_text_mutation(&1, rename))}

      {key, value} ->
        {key, rename_shown(value, rename)}
    end)
  end

  defp rename_shown(list, rename) when is_list(list),
    do: Enum.map(list, &rename_shown(&1, rename))

  defp rename_shown(other, _rename), do: other

  defp rename_attribute({key, value}, rename) when is_binary(value) do
    if key in @unshown_attributes or String.starts_with?(key, ["phx-", "data-phx", "rr_"]),
      do: {key, value},
      else: {key, rename.(value)}
  end

  defp rename_attribute(pair, _rename), do: pair

  defp rename_text_mutation(%{"value" => value} = text, rename) when is_binary(value),
    do: %{text | "value" => rename.(value)}

  defp rename_text_mutation(text, _rename), do: text

  @doc """
  Total bytes held in tap logs and old recordings.
  """
  def replay_bytes do
    # sum() over a bigint comes back as a Decimal.
    Repo.one(from(r in Replay, select: type(coalesce(sum(r.bytes), 0), :integer)))
  end

  @doc """
  Whether the browser with `visitor_id` has opened a game other than
  `game_name`, as its site events have it. The table uses this to tell a
  newcomer, whose first hand shows every step, from a player whose browser
  has simply never been shown one.

  A database that does not answer counts as "no": the page this is asked
  for must load either way, and a first hand that shows its steps to
  someone who has seen them costs less than one that hides them from
  someone who has not.
  """
  def played_before?(visitor_id, game_name) when is_binary(visitor_id) do
    from(e in SiteEvent,
      where: e.visitor_id == ^visitor_id and e.name == "game_view" and e.game_name != ^game_name
    )
    |> Repo.exists?()
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Exqlite.Error] ->
      Logger.warning("played_before? not answered: #{Exception.message(error)}")
      false
  end

  def played_before?(_visitor_id, _game_name), do: false

  ## Game logs

  def list_game_logs(opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    from(g in GameLog,
      order_by: [desc: g.inserted_at],
      limit: ^limit,
      select: %{g | events: nil}
    )
    |> Repo.all()
  end

  def get_game_log!(id), do: Repo.get!(GameLog, id)

  def get_game_log_by_name(nil), do: nil

  def get_game_log_by_name(game_name) do
    from(g in GameLog, where: g.game_name == ^game_name, order_by: [desc: g.id], limit: 1)
    |> Repo.one()
  end

  ## Retention

  @doc """
  Applies the retention config. Returns counts of what was removed.
  """
  def prune(now \\ DateTime.utc_now()) do
    %{
      replays_expired: prune_expired_replays(now),
      replays_over_cap: prune_replays_over_cap(),
      game_events_expired: prune_game_events(now),
      site_events_expired: prune_site_events(now)
    }
  end

  defp prune_expired_replays(now) do
    cutoff = DateTime.add(now, -config(:replay_days), :day)
    {count, _} = Repo.delete_all(from(r in Replay, where: r.inserted_at < ^cutoff))
    count
  end

  # Oldest first until the total is back under the cap. Replays are small
  # and few, so walking them in memory is fine.
  defp prune_replays_over_cap do
    over = replay_bytes() - config(:replay_max_bytes)

    case oldest_replays_totalling(over) do
      [] -> 0
      ids -> from(r in Replay, where: r.id in ^ids) |> Repo.delete_all() |> elem(0)
    end
  end

  defp oldest_replays_totalling(bytes) when bytes <= 0, do: []

  defp oldest_replays_totalling(bytes) do
    from(r in Replay, order_by: [asc: r.inserted_at, asc: r.id], select: {r.id, r.bytes})
    |> Repo.all()
    |> Enum.reduce_while({bytes, []}, fn {id, size}, {remaining, ids} ->
      if remaining > 0,
        do: {:cont, {remaining - size, [id | ids]}},
        else: {:halt, {remaining, ids}}
    end)
    |> elem(1)
  end

  defp prune_game_events(now) do
    cutoff = DateTime.add(now, -config(:game_events_days), :day)

    {count, _} =
      Repo.update_all(
        from(g in GameLog, where: g.inserted_at < ^cutoff and not is_nil(g.events)),
        set: [events: nil]
      )

    count
  end

  defp prune_site_events(now) do
    cutoff = DateTime.add(now, -config(:site_event_days), :day)
    {count, _} = Repo.delete_all(from(e in SiteEvent, where: e.inserted_at < ^cutoff))
    count
  end
end
