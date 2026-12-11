defmodule Website45sV3.Analytics do
  @moduledoc """
  Gameplay analytics: browser session replays and retention of both replays
  and the per-game event logs on `game_logs`.

  Recording is client-side (rrweb, see `assets/js/app.js`): the game page
  ships batches of events over its LiveView socket and this module stores
  each batch gzipped as a `ReplayChunk`, plus the clicks in it as
  `ReplayClick` rows on the server's clock so a game's timeline never has to
  decode a recording. Nothing here sees IP addresses or accounts; a replay
  is tied to a game name and the anonymous seat id.

  Retention is driven by the `Website45sV3.Analytics` application env:

    * `:record_replays` - master switch for browser recording (default true).
      Whatever it says, nothing is recorded while the server is filling
      (see `record_replays?/0`).
    * `:replay_days` - delete replays older than this (default 60)
    * `:replay_max_bytes` - keep total compressed replay storage under this
      by deleting the oldest replays first (default 2 GB)
    * `:replay_daily_bytes` - stop recording for the rest of the UTC day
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
  # client from filling the disk or the admin's memory: one batch, one whole
  # recording (stored bytes, clicks included, and decoded bytes, which is
  # what the player has to hold), the clicks reported with one batch, and
  # the recordings one seat may open at one table (each reconnect opens a
  # new one).
  #
  # The largest of the 2,955 recordings production held on 2026-12-02 was
  # 361 KB stored and 2.5 MB decoded, and none had ever been stopped for
  # its size, so a whole recording is allowed about five times that.
  @max_chunk_bytes 1_000_000
  @max_replay_bytes 2_000_000
  @max_replay_raw_bytes 10_000_000
  @max_clicks_per_chunk 500
  @max_replays_per_seat 5

  # Stored size charged per click row on top of its data: the row's id,
  # foreign key, timestamp and tuple overhead.
  @click_row_overhead 64

  # rrweb's EventType values (DomContentLoaded .. Plugin).
  @rrweb_event_types 0..6

  # What a reported click may carry (see SessionRecorder.logClick in
  # assets/js/app.js); anything else is dropped, strings are cut short.
  @click_strings ~w(el phx card text phase)
  @click_flags ~w(dead turn auto paused)
  @click_string_max 120

  @defaults [
    record_replays: true,
    replay_days: 60,
    replay_max_bytes: 2_000_000_000,
    # Ten times the busiest day so far (15 MB, 2026-11-30).
    replay_daily_bytes: 150_000_000,
    game_events_days: 365,
    site_event_days: 365,
    # About fifty times the busiest day so far (922, 2026-11-19). At about
    # 200 bytes a row with its indexes, a full day is 10 MB.
    site_event_daily_rows: 50_000
  ]

  # Bytes of recording and site events stored so far, by UTC day (see
  # `replay_intake_today/0` and `take_site_event_slot/0`).
  @intake __MODULE__.Intake

  def config(key) do
    :website_45s_v3
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  # Recording is the first thing a filling server gives up: a recorded seat
  # costs up to half as much CPU again as one that is not, and a synced
  # write every 10 s (docs/capacity.md). A page that opens with the server
  # (`Website45sV3.Load.share/0`) half full or more does not record, and
  # past three quarters the recordings under way stop at their next batch.
  @record_start_below 0.5
  @record_stop_at 0.75

  @doc """
  Whether game pages should record. Read once per mount, so flipping the
  config affects new games only. False for the rest of a day whose
  recording budget is spent, and while the server is half full or more.
  """
  def record_replays?,
    do:
      config(:record_replays) == true and not replay_budget_spent?() and
        Load.share() < @record_start_below

  defp shedding?, do: Load.share() >= @record_stop_at

  ## The day's recording budget
  #
  # The storage cap keeps the disk from filling by deleting the oldest
  # recordings, which on its own lets a flood of new ones (scripted clients
  # sending valid batches, or a day far busier than any so far) push every
  # real recording out within the hour. So one UTC day takes in no more
  # than `:replay_daily_bytes`; past that nothing more is recorded until
  # midnight UTC and the games play on. The count is kept in memory, per
  # node, and starts from what the database holds for today.

  @doc """
  Creates the day's intake counts (recording bytes and site events).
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

  @doc "Compressed bytes of recording stored so far today (UTC), on this node."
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
        "Recording budget for #{today} spent (#{replay_intake_today()} bytes stored, " <>
          "limit #{config(:replay_daily_bytes)}): nothing more is recorded until 00:00 UTC"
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

  ## Recording

  @doc """
  Opens a recording for one seat at one table.

  Refused with `{:error, :too_many_replays}` once the seat has opened
  `#{@max_replays_per_seat}` recordings at that table, so reconnecting in a
  loop cannot mint fresh per-recording budgets, and with
  `{:error, :replay_budget_spent}` once the day's recording budget is spent,
  or `{:error, :network_budget_spent}` once the day's budget of the
  `network:` option (the client's address; see `append_chunk/5`) is, and
  with `{:error, :busy}` when the writer cannot take it.
  When total replay storage is already over the cap, the oldest recordings
  are deleted first rather than waiting for the daily pruner.
  """
  def start_replay(attrs, opts \\ []) do
    changeset = Replay.changeset(%Replay{}, attrs)
    network = opts[:network]

    cond do
      not changeset.valid? ->
        {:error, changeset}

      replay_budget_spent?() ->
        replay_budget_refusal()

      network && RateLimiter.recording_spent?(network) ->
        {:error, :network_budget_spent}

      seat_replay_count(changeset) >= @max_replays_per_seat ->
        {:error, :too_many_replays}

      true ->
        prune_replays_over_cap()
        Writer.run(fn -> Repo.insert(changeset) end)
    end
  end

  defp seat_replay_count(changeset) do
    game_name = Ecto.Changeset.get_field(changeset, :game_name)
    player_id = Ecto.Changeset.get_field(changeset, :player_id)

    Repo.aggregate(
      from(r in Replay, where: r.game_name == ^game_name and r.player_id == ^player_id),
      :count
    )
  end

  @doc """
  Puts the clicks a browser reports with a batch onto the server's clock.

  `clicks` are the maps the SessionRecorder hook sends, each with `"ts"`,
  the browser's `Date.now()` at the click; `client_now` is the browser's
  `Date.now()` when it sent the batch. The difference between that and
  `server_now` is the browser's clock skew (plus a little network delay),
  and shifting every click by it lets the admin timeline line clicks up with
  game events even when the phone's clock is minutes off.

  Unknown keys and oversize strings are dropped, as is anything past the
  per-batch cap. Returns `%{at_ms: epoch_ms, data: click}` maps ready for
  `append_chunk/4`; garbage in, empty list out.
  """
  def clicks_from_client(clicks, client_now, server_now \\ System.os_time(:millisecond))

  def clicks_from_client(clicks, client_now, server_now)
      when is_list(clicks) and is_integer(client_now) do
    offset = server_now - client_now

    clicks
    |> Enum.take(@max_clicks_per_chunk)
    |> Enum.flat_map(fn
      %{"ts" => ts} = click when is_integer(ts) ->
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
      _ -> false
    end)
    |> Map.new(fn
      {key, value} when is_binary(value) -> {key, String.slice(value, 0, @click_string_max)}
      pair -> pair
    end)
  end

  @doc """
  Stores one batch of rrweb events (`json`, a JSON array as sent by the
  client) as chunk `seq` of the replay, with the `clicks` reported alongside
  it (see `clicks_from_client/3`).

  `json` must be an array of rrweb events (objects with an integer `type`
  and `timestamp`): the admin replay page splices chunks together and hands
  them to the player, so anything else is refused with `:invalid_events`
  rather than stored.

  Batches beyond the size caps, replayed sequence numbers, batches for a
  replay that has since been pruned, batches after the day's recording
  budget is spent and batches the writer cannot take (`:busy`) are refused
  with `{:error, reason}`, as is every batch while the server is three
  quarters full (`:shed`).

  With `network:` (the client's address, or an opaque key for a client
  whose address is unknown), the stored bytes are also charged to that
  network's budget for the day, and a batch past it is refused with
  `{:error, :network_budget_spent}`.
  Never raises for a well-formed call; the game view relies on that.
  """
  def append_chunk(replay, seq, json, clicks \\ [], opts \\ [])

  def append_chunk(%Replay{} = replay, seq, json, clicks, opts)
      when is_integer(seq) and seq >= 0 and is_binary(json) and is_list(clicks) do
    with :ok <- chunk_fits(replay, json),
         :ok <- recording_open() do
      if rrweb_events?(json),
        do: store_chunk(replay, seq, json, clicks, opts[:network]),
        else: {:error, :invalid_events}
    end
  end

  def append_chunk(_replay, _seq, _json, _clicks, _opts), do: {:error, :invalid}

  defp chunk_fits(replay, json) do
    cond do
      byte_size(json) > @max_chunk_bytes -> {:error, :chunk_too_large}
      replay.raw_bytes + byte_size(json) > @max_replay_raw_bytes -> {:error, :replay_too_large}
      true -> :ok
    end
  end

  # Whether the site is taking recording at all just now.
  defp recording_open do
    cond do
      replay_budget_spent?() -> replay_budget_refusal()
      shedding?() -> {:error, :shed}
      true -> :ok
    end
  end

  defp store_chunk(replay, seq, json, clicks, network) do
    data = :zlib.gzip(json)
    stored = byte_size(data) + clicks_bytes(clicks)

    cond do
      replay.bytes + stored > @max_replay_bytes ->
        {:error, :replay_too_large}

      network && RateLimiter.check_recording(network, stored) != :ok ->
        {:error, :network_budget_spent}

      true ->
        fn -> insert_chunk(replay, seq, json, data, stored, clicks) end
        |> Writer.run()
        |> counted(stored)
    end
  end

  defp counted({:ok, _replay} = stored, bytes) do
    count_replay_intake(bytes)
    stored
  end

  defp counted(error, _bytes), do: error

  defp rrweb_events?(json) do
    case Jason.decode(json) do
      {:ok, events} when is_list(events) -> Enum.all?(events, &rrweb_event?/1)
      _ -> false
    end
  end

  defp rrweb_event?(%{"type" => type, "timestamp" => ts})
       when type in @rrweb_event_types and is_integer(ts),
       do: true

  defp rrweb_event?(_event), do: false

  # What the click rows will occupy, so they count against the same caps as
  # the recording itself.
  defp clicks_bytes(clicks) do
    Enum.reduce(clicks, 0, fn click, acc ->
      acc + @click_row_overhead + byte_size(Jason.encode!(click.data))
    end)
  end

  # Runs in the writer's transaction with other seats' batches, so a batch
  # that is refused returns the reason and must not roll back. The
  # transaction holds the write lock, so the pruner cannot delete this
  # replay between the check and the insert. (SQLite does not report
  # foreign-key constraint names.)
  defp insert_chunk(replay, seq, json, data, stored, clicks) do
    with true <- Repo.exists?(from(r in Replay, where: r.id == ^replay.id)),
         {:ok, _chunk} <-
           %ReplayChunk{replay_id: replay.id, seq: seq, data: data}
           |> Ecto.Changeset.change()
           |> Ecto.Changeset.unique_constraint([:replay_id, :seq])
           |> Ecto.Changeset.foreign_key_constraint(:replay_id)
           |> Repo.insert() do
      insert_clicks(replay, clicks)

      {1, [updated]} =
        Repo.update_all(
          from(r in Replay, where: r.id == ^replay.id, select: r),
          inc: [bytes: stored, raw_bytes: byte_size(json), chunk_count: 1],
          set: [updated_at: DateTime.utc_now(:second)]
        )

      {:ok, updated}
    else
      false -> {:error, :replay_gone}
      {:error, changeset} -> {:error, rejection(changeset)}
    end
  end

  defp insert_clicks(_replay, []), do: :ok

  defp insert_clicks(replay, clicks) do
    rows = Enum.map(clicks, &Map.put(&1, :replay_id, replay.id))
    Repo.insert_all(ReplayClick, rows)
    :ok
  end

  # The replay row is gone when the pruner removed it mid-game (it deletes
  # the oldest recordings first, and a long game's can be the oldest); the
  # only other constraint on a chunk is its sequence number.
  defp rejection(%Ecto.Changeset{errors: errors}) do
    if Enum.any?(errors, fn {_field, {_msg, opts}} -> opts[:constraint] == :foreign end),
      do: :replay_gone,
      else: :duplicate_seq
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
  Every click recorded at a table, oldest first, as
  `{display_name, click, epoch_ms}` on the server's clock. A query over the
  click rows only; no recording is decoded.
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
  The whole recording as one JSON array string, ready for rrweb-player.
  Chunks are concatenated without decoding them.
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
  Total compressed bytes held in replays.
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
