defmodule Website45sV3.Security.RateLimiter do
  @moduledoc """
  In-memory admission limiter for authentication, outbound mail and anonymous
  game traffic.

  Counters live in a public ETS table and are incremented with
  `:ets.update_counter/4`, so the hot path never serializes through a process.
  The owning GenServer exists only to hold the table and sweep expired buckets.

  Windows are *fixed*: the current wall-clock time is divided into
  `window_ms`-wide buckets and the bucket index is part of the key, which makes
  each hit a single atomic operation and bounds memory to one row per active
  key per window. The trade-off versus a sliding window is that a caller can
  spend a full budget at the end of one bucket and another at the start of the
  next; budgets are sized with that in mind.

  Limits are per node. The public edge should retain its own distributed limits
  when the application is deployed on more than one node.

  The queue, table and bot budgets guard the server's room, nobody's account
  or inbox, so they are only as tight as the server is full (`room/0`): ten
  times their figure while it is under half full, three times under three
  quarters, the figure itself after that. A quiet server refuses nobody who
  is only playing; one that is filling up, by players or by a flood, goes
  back to the figures step by step. Every other budget here is the same
  whatever the load: guessing a password or a table's code, or mailing a
  stranger, does not show as load.
  """

  use GenServer

  alias Website45sV3.Game.ActiveGames
  alias Website45sV3.Game.BotSupervisor
  alias Website45sV3.Game.GameSupervisor

  @table __MODULE__

  @default_login [window_ms: 15 * 60 * 1000, max_ip: 30, max_account: 8]
  @default_queue [window_ms: 60 * 60 * 1000, max_ip: 120, max_create_ip: 10]
  @default_registration [window_ms: 60 * 60 * 1000, max_ip: 5]
  @default_email [window_ms: 60 * 60 * 1000, max_ip: 20, max_address: 5, max_account: 5]
  @default_bots [window_ms: 10 * 60 * 1000, max_ip: 30]
  @default_username [window_ms: 24 * 60 * 60 * 1000, max_account: 5]
  # "Is this name taken?" answers a network gets while typing a username
  # (`check_username_lookup/1`). Picking a name takes a handful.
  @default_username_lookups [window_ms: 60 * 60 * 1000, max_network: 100]
  @default_seats [window_ms: 10 * 60 * 1000, max_player: 100]
  # Wrong private-table codes a network may try (`check_table_code_miss/2`):
  # each different code counts once, so a typo retyped costs nothing.
  @default_table_codes [window_ms: 10 * 60 * 1000, max_network: 20]
  @default_signals [window_ms: 10 * 60 * 1000, max_visitor: 120]
  @default_page_signals [window_ms: 10 * 60 * 1000, max_visitor: 600]
  # Daily budgets. A window of a day starts at 00:00 UTC (the windows are
  # counted from the Unix epoch). The busiest day so far (2026-12-02) was
  # 922 site events and 15 MB of recording for the whole site; the busiest
  # visitor's day 379 events, the busiest player's 8 MB.
  @day_ms 24 * 60 * 60 * 1000
  @default_site_events [window_ms: @day_ms, max_network: 10_000]
  @default_recordings [window_ms: @day_ms, max_network_bytes: 30_000_000]

  # {full below this share, times its figure a room budget is worth}; past
  # the last share a budget is its figure. Application env
  # `:rate_limit_room`; `[]` keeps the figures at any load.
  @default_room [{1 / 2, 10}, {3 / 4, 3}]

  @defaults [
    login: @default_login,
    queue: @default_queue,
    registration: @default_registration,
    email: @default_email,
    bots: @default_bots,
    username: @default_username,
    username_lookups: @default_username_lookups,
    seats: @default_seats,
    table_codes: @default_table_codes,
    signals: @default_signals,
    page_signals: @default_page_signals,
    site_events: @default_site_events,
    recordings: @default_recordings
  ]

  @sweep_interval_ms 5 * 60 * 1000

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  ## Login

  @doc """
  Records a login attempt from `remote_ip` and refuses it once the per-network
  budget is spent.
  """
  def check_login_ip(remote_ip) do
    config = limits(:login)
    hit([{{:login_ip, network_key(remote_ip)}, config[:max_ip]}], config[:window_ms])
  end

  @doc """
  Reports whether an account has spent its failed-attempt budget, *without*
  consuming any of it.

  While exhausted the account refuses every sign-in, correct password
  included (see `Website45sV3Web.UserSessionController`). That is a
  deliberate trade-off: someone who knows a username can keep it locked by
  burning `max_account` guesses per `window_ms`, but the windows are short
  and fixed, so the worst case is a nuisance rather than a takeover, whereas
  admitting a correct password during the lockout would let a guesser keep
  trying at full speed from any number of addresses.
  """
  def login_account_exhausted?(identifier) do
    config = limits(:login)

    exhausted?(
      {:login_account, account_key(identifier)},
      config[:max_account],
      config[:window_ms]
    )
  end

  @doc """
  Consumes one failed-attempt slot for an account.
  """
  def record_login_failure(identifier) do
    config = limits(:login)
    hit([{{:login_account, account_key(identifier)}, config[:max_account]}], config[:window_ms])
  end

  @doc """
  Clears an account's failed-attempt budget after a successful login.
  """
  def reset_login_account(identifier) do
    forget({:login_account, account_key(identifier)})
  end

  ## Registration and outbound mail

  @doc """
  Records a registration attempt from `remote_ip` and refuses it once the
  per-network budget is spent.

  Checking and charging are one atomic counter update, so concurrent submits
  cannot all see a budget that is not yet spent. The caller runs it only
  after the form passes its local checks (see `UserRegistrationLive`), so a
  mistyped password costs nothing, but an attempt refused by the database
  ("email has already been taken") is charged: that answer is what someone
  probing which addresses have accounts is after.
  """
  def check_registration(remote_ip) do
    config = limits(:registration)
    hit([{{:registration_ip, network_key(remote_ip)}, config[:max_ip]}], config[:window_ms])
  end

  @doc """
  Records a request that causes an unauthenticated email to be sent (password
  reset, confirmation resend). Budgeted per network *and* per destination
  address so neither a single sender nor a single victim's inbox can be
  flooded. Both counters are consumed even when one of them is what refuses
  the request.
  """
  def check_email_send(remote_ip, address) do
    config = limits(:email)

    hit(
      [
        {{:email_ip, network_key(remote_ip)}, config[:max_ip]},
        {{:email_address, account_key(address)}, config[:max_address]}
      ],
      config[:window_ms]
    )
  end

  @doc """
  Records a request by a signed-in account to send mail to an address it
  typed (an email change). Budgeted per network, per destination address and
  per account, so a throwaway account cannot turn the site's mail sender on
  someone's inbox.
  """
  def check_email_change(remote_ip, user_id, address) do
    config = limits(:email)

    hit(
      [
        {{:email_ip, network_key(remote_ip)}, config[:max_ip]},
        {{:email_address, account_key(address)}, config[:max_address]},
        {{:email_account, account_key(user_id)}, config[:max_account]}
      ],
      config[:window_ms]
    )
  end

  @doc """
  Records a username change by `user_id` and refuses it once the account's
  budget is spent, so a name cannot be cycled to dodge reports or squat on
  names one after another.
  """
  def check_username_change(user_id) do
    config = limits(:username)
    hit([{{:username_account, account_key(user_id)}, config[:max_account]}], config[:window_ms])
  end

  @doc """
  Records one "is this name taken?" lookup made for a username form as it is
  typed, and refuses once the network's budget is spent. A refusal is not
  shown to anyone: the form just stops answering early and the name is
  checked on submit, as it always is. The budget keeps the answer from being
  a free way to test names in bulk.
  """
  def check_username_lookup(remote_ip) do
    config = limits(:username_lookups)

    hit(
      [{{:username_lookup, network_key(remote_ip)}, config[:max_network]}],
      config[:window_ms]
    )
  end

  ## Queues

  @doc """
  How many times its figure a queue, table or bot budget is worth now: by
  how much of the seat cap (`GameSupervisor.max_players/0`) is in use, the
  measure `Website45sV3.Game.NetworkSeats` goes by.
  """
  def room, do: room(seats_share())

  @doc "`room/0` with `share` (0.0 to 1.0) of the server in use."
  def room(share) do
    :website_45s_v3
    |> Application.get_env(:rate_limit_room, @default_room)
    |> Enum.find_value(1, fn {below, times} -> if share < below, do: times end)
  end

  # A share that cannot be read counts as full: the figures apply.
  defp seats_share do
    ActiveGames.seated_count() / max(GameSupervisor.max_players(), 1)
  rescue
    _error -> 1.0
  end

  # The bot budget goes by the bot pool as well, whichever is fuller: bots
  # can be added without a person sitting down.
  defp bot_room do
    room(max(seats_share(), BotSupervisor.bot_count() / max(BotSupervisor.max_bots(), 1)))
  rescue
    _error -> 1
  catch
    :exit, _reason -> 1
  end

  defp roomy(limit, times) when is_integer(limit), do: limit * times
  defp roomy(limit, _times), do: limit

  def check_queue_join(remote_ip) do
    config = limits(:queue)

    hit(
      [{{:queue_ip, network_key(remote_ip)}, roomy(config[:max_ip], room())}],
      config[:window_ms]
    )
  end

  def check_private_queue_create(remote_ip) do
    config = limits(:queue)
    limit = roomy(config[:max_create_ip], room())

    hit([{{:private_queue_create_network, network_key(remote_ip)}, limit}], config[:window_ms])
  end

  @doc """
  Records a private-table code from `remote_ip` that named no open table.
  A code is all it takes to sit down at a table, and there are only
  160,000 (`Website45sV3.Game.TableCode`), so a network gets
  `max_network` different wrong codes a window; after that every code
  lookup from it is refused (`table_codes_exhausted?/1`) until the window
  ends, so guessing finds nothing. The same code twice counts once: people
  retype their own typo.
  """
  def check_table_code_miss(remote_ip, code) when is_binary(code) do
    config = limits(:table_codes)

    case network_key(remote_ip) do
      nil ->
        {:error, :rate_limited}

      network ->
        if first_miss?(network, code, config[:window_ms]),
          do: hit([{{:table_code_network, network}, config[:max_network]}], config[:window_ms]),
          else: table_code_budget(remote_ip)
    end
  end

  # Whether `network` has not tried `code` before in this window.
  defp first_miss?(network, code, window_ms) do
    bucket = Integer.floor_div(now_ms(), window_ms)
    expires_at = (bucket + 1) * window_ms
    :ets.insert_new(@table, {{{:table_code_seen, network, code}, bucket}, 1, expires_at})
  end

  defp table_code_budget(remote_ip),
    do: if(table_codes_exhausted?(remote_ip), do: {:error, :rate_limited}, else: :ok)

  @doc "Whether `remote_ip` has used up its wrong codes for this window."
  def table_codes_exhausted?(remote_ip) do
    config = limits(:table_codes)

    exhausted?(
      {:table_code_network, network_key(remote_ip)},
      config[:max_network],
      config[:window_ms]
    )
  end

  @doc """
  Records one bot added to a lobby from `remote_ip`. Bots are a shared pool
  (see `Website45sV3.Game.BotSupervisor`). The per-session cap only counts
  bots still waiting, and all-bot games run for up to `:all_bot_timeout`, so
  without this one client clicking "Add bot" could hold the whole pool.
  """
  def check_bot_spawn(remote_ip) do
    config = limits(:bots)
    limit = roomy(config[:max_ip], bot_room())
    hit([{{:bot_network, network_key(remote_ip)}, limit}], config[:window_ms])
  end

  @doc """
  Whether `count` more bots from `remote_ip` fit in its budget, without
  charging any: for a caller that charges them only once they are added.
  No address has no budget, as `check_bot_spawn/1` fails closed.
  """
  def bot_spawn_room?(remote_ip, count) when is_integer(count) and count > 0 do
    config = limits(:bots)

    case network_key(remote_ip) do
      nil ->
        false

      network ->
        bucket = Integer.floor_div(now_ms(), config[:window_ms])

        used =
          case :ets.lookup(@table, {{:bot_network, network}, bucket}) do
            [{_key, used, _expires_at}] -> used
            [] -> 0
          end

        used + count <= roomy(config[:max_ip], bot_room())
    end
  end

  @doc """
  Records one seat taken or changed in a private lobby by `user_id`, a
  session's player id. Each is a call into the one lobby process every
  lobby shares and a broadcast that makes every page in the lobby read its
  seating again. People tap around while choosing partners; the budget is
  far above that.
  """
  def check_seat_move(user_id) do
    config = limits(:seats)
    hit([{{:seat_move_player, account_key(user_id)}, config[:max_player]}], config[:window_ms])
  end

  @doc """
  Records one analytics beacon from `visitor_id`, a browser's anonymous id
  (`Website45sV3Web.PageSignalController`). A browser sends one as a page
  unloads; the budget is a page every five seconds, kept up for ten minutes.
  """
  def check_signal(visitor_id) do
    config = limits(:signals)
    hit([{{:signal_visitor, opaque_key(visitor_id)}, config[:max_visitor]}], config[:window_ms])
  end

  @doc """
  Records one signal a page of `visitor_id` sent over its socket: a tap in
  the lobby, the page going to the background or coming back
  (`Website45sV3Web.PageSignals`). A page sends at most 150 and then stops,
  but a browser can open pages without end; the budget is one a second, kept
  up for ten minutes, which is four busy pages.
  """
  def check_page_signal(visitor_id) do
    config = limits(:page_signals)

    hit(
      [{{:page_signal_visitor, opaque_key(visitor_id)}, config[:max_visitor]}],
      config[:window_ms]
    )
  end

  ## Analytics a network may store in a day

  @doc """
  Records one site event (`Website45sV3Web.SiteTracking`) from `client`, a
  client address or an opaque key, and refuses it once the network's budget
  for the UTC day is spent. Every per-visitor limit can be dodged by getting
  a new session cookie; this one cannot, so no one network can fill the
  table or use up the site's daily cap (`Website45sV3.Analytics`) alone.
  """
  def check_site_event(client) do
    config = limits(:site_events)
    hit([{{:site_events_network, network_key(client)}, config[:max_network]}], config[:window_ms])
  end

  @doc """
  Charges `bytes` of stored recording to `client`'s network and refuses
  once the network's budget for the UTC day is spent, so no one network
  can use up the site's daily recording budget alone.
  """
  def check_recording(client, bytes) when is_integer(bytes) and bytes >= 0 do
    config = limits(:recordings)

    hit(
      [{{:recording_network, network_key(client)}, config[:max_network_bytes]}],
      config[:window_ms],
      bytes
    )
  end

  @doc """
  Whether `client`'s network has spent its recording budget for the UTC
  day, without charging anything. A page from such a network does not
  record at all.
  """
  def recording_spent?(client) do
    config = limits(:recordings)

    exhausted?(
      {:recording_network, network_key(client)},
      config[:max_network_bytes],
      config[:window_ms]
    )
  end

  @doc false
  def reset do
    GenServer.call(__MODULE__, :reset)
  end

  ## Server

  @impl true
  def init(state) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true,
      decentralized_counters: true
    ])

    schedule_sweep()
    {:ok, state}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    # Rows carry their own absolute expiry, so scopes with different window
    # lengths can be swept in one pass.
    now = now_ms()

    :ets.select_delete(@table, [
      {{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}
    ])

    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## Internals

  # Consumes `amount` (one slot, or bytes) against every key and refuses when
  # any of them is over budget. A key we could not build (an IP we could not determine, a blank
  # identifier) is dropped, so the remaining dimensions still apply — an
  # unknown client sending password resets is still capped per destination
  # address. Only when *nothing* is left to charge does this fail closed.
  # Callers that would rather admit unknown clients check for nil themselves.
  defp hit(keys, window_ms, amount \\ 1) when is_integer(window_ms) and window_ms > 0 do
    case valid_keys(keys) do
      [] ->
        {:error, :rate_limited}

      keys ->
        now = now_ms()
        bucket = Integer.floor_div(now, window_ms)
        expires_at = (bucket + 1) * window_ms

        over? =
          Enum.reduce(keys, false, fn {key, limit}, over? ->
            count =
              :ets.update_counter(
                @table,
                {key, bucket},
                {2, amount},
                {{key, bucket}, 0, expires_at}
              )

            over? or count > limit
          end)

        if over?, do: {:error, :rate_limited}, else: :ok
    end
  end

  # Unlike `hit/2` this is a read, not an admission decision, so an absent or
  # unusable key answers "not exhausted" rather than failing closed: a request
  # that never had an account to charge has spent nothing, and answering `true`
  # would report it to the user as throttling.
  defp exhausted?({_scope, nil}, _limit, _window_ms), do: false

  defp exhausted?(key, limit, window_ms)
       when is_integer(limit) and limit > 0 and is_integer(window_ms) and window_ms > 0 do
    bucket = Integer.floor_div(now_ms(), window_ms)

    case :ets.lookup(@table, {key, bucket}) do
      [{_full_key, count, _expires_at}] -> count >= limit
      [] -> false
    end
  end

  defp exhausted?(_key, _limit, _window_ms), do: false

  defp forget({_scope, nil}), do: :ok

  defp forget(key) do
    :ets.match_delete(@table, {{key, :_}, :_, :_})
    :ok
  end

  defp valid_keys(keys) do
    Enum.reject(keys, fn {{_scope, key}, limit} ->
      is_nil(key) or not is_integer(limit) or limit < 1
    end)
  end

  # A configured scope is merged over the defaults so a partial override (say,
  # only `max_ip`) cannot leave `window_ms` or a sibling budget nil.
  defp limits(scope) do
    defaults = Keyword.fetch!(@defaults, scope)

    configured =
      :website_45s_v3
      |> Application.get_env(:security_rate_limits, [])
      |> Keyword.get(scope, [])

    Keyword.merge(defaults, configured)
  end

  defp account_key(identifier) when is_binary(identifier) do
    case String.trim(identifier) do
      "" -> nil
      trimmed -> :crypto.hash(:sha256, String.downcase(trimmed))
    end
  end

  defp account_key(identifier) when not is_nil(identifier) do
    identifier
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
  end

  defp account_key(_), do: nil

  @doc """
  The network a client address belongs to, as every per-network budget here
  groups them: an IPv4 address, an IPv6 /64, or the opaque key itself. `nil`
  when there is no address.
  """
  def network(client_ip), do: network_key(client_ip)

  # Group IPv6 clients by /64 so rotating privacy addresses can neither bypass
  # a budget nor grow the table one row per address. IPv4 clients, and opaque
  # fallback keys such as "session:<id>", keep their individual key.
  defp network_key(value) when is_binary(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      # An IPv4-mapped address is an IPv4 client; collapsing it to a /64 would
      # put every such client in one bucket.
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, _a, _b} = address} -> Website45sV3.Turnstile.unmap(address)
      {:ok, {a, b, c, d, _e, _f, _g, _h}} -> {:ipv6_64, a, b, c, d}
      {:ok, {_a, _b, _c, _d} = address} -> address
      {:error, _reason} -> opaque_key(value)
    end
  end

  defp network_key(_), do: nil

  defp opaque_key(value) when is_binary(value) and byte_size(value) > 0, do: value
  defp opaque_key(_), do: nil

  defp now_ms, do: System.system_time(:millisecond)

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
