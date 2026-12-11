# Capacity and limits

How many players the production box can carry, what stops it first, and how
that was measured. Written 2026-12-02 from a load test of the deployed image
(v2.0.1.42, digest `sha256:ab5b10e0…`) on the laptop, and corrected
2026-12-11 from a test of v2.0.1.63 on the production box itself
([capacity-report-2026-12-11.md](capacity-report-2026-12-11.md) has that
test's tables, every limit by service and what could be changed). Rerun the
test (below) after anything that changes what a move or a page costs, and
update the numbers here.

## The short version

- What costs is a **seated person**, not a game. Their page is redrawn on
  every move and their browser sends a session-recording batch every 10 s.
  Bots and the game process itself are close to free.
- **Measured on the box (2026-12-11): about 900 people playing at once**,
  taps answered in under 0.1 s. At about 1,000 playing (1,640 connections)
  it was overloaded. The cap of 500 is about 55% of that.
- **The box's 4 vCPUs do the work of 2 cores.** Two busy vCPUs run at full
  speed, a third and fourth add nothing (`openssl speed -multi 1..4`: 1.0,
  1.9, 1.9, 2.0). So 50% on the CPU graph is a full box, and CPU time per
  player doubles past it. The 2026-12-02 figures below assumed four real
  cores.
- On the box one seated person costs about **1.3 ms of vCPU time a second**
  when not recorded (1.2 vCPUs at 900), somewhat more when recorded, about
  **1.2 MB** of memory and **0.1 synced SQLite writes a second**.
- **With recorded players the database's 3 connections give way before the
  CPU**, somewhere between 400 and 800 players: recordings stop, and a game
  page's first load can crash (`Analytics.played_before?/2` in
  `GameLive.seat/4`), as can the game log's insert at game end. Not fixed
  yet; see "Not done".
- Memory and disk are not the limit: 1,200 connected is 1.4 GB, and the disk
  was never more than a few percent busy.
- The cap is **500 seated people** (`:max_seated_players`). Peak so far is 8
  people seated at once.

## What limits what

| Limit | Value | Where | What happens at the limit |
| --- | --- | --- | --- |
| Seated people | 500 | `GameSupervisor`, `:max_seated_players` | A full table waits and retries every second; its players see "Server full. Waiting for a table." An open seat at a table that is playing is refused with "Server full" (`GameController.take_seat/3`), unless it is the seat of a player whose page is gone, who is counted already. |
| Game processes | 500 | `GameSupervisor`, `:max_concurrent_games` | Same as a full table. Only a backstop: games nobody sits at. |
| Seats one network holds at once | 100 while under half the seat cap is in use, then 40 (under 3/4), 12 (under 9/10), 4 | `NetworkSeats`, application env `:network_seats` (`max`, `enabled`) | The join, the new private table or the open seat is refused, with "Due to demand, your wifi is limited to N players." in a box under the lobby's buttons ("Your wifi is limited to 100 players." at the top figure). Nobody is put out of a game. A `refused` site event with reason `network_limit` records it. |
| How long a game stays paused | 30 minutes (flat since 2026-12-07; before, 15 once half the seat cap was in use and 5 past three quarters) | `GameController`, the `:pause_timeout` timing | The paused game ends and its seats come back. Since 2026-12-05 the pause holds a game with nobody connected only at a private table: any other paused game ends 60 s (`:unattended_timeout`) after its player's page is gone, as a game that is not paused does. |
| Bots | 3 × game cap + 100 | `BotSupervisor.max_bots/0` | "Too many bots are playing right now." |
| Private lobbies still filling | 500 | `PrivateQueueManager`, `:max_private_queues` | "Private games are temporarily at capacity" |
| Remembered table codes | 40,000 (a quarter of the 160,000 codes), each for 30 days from when its table was last made or opened again | `TableCodes`, `:max_table_codes` | Past 40,000 the codes unused longest are forgotten first, so a new table always gets a code; a forgotten code's link says "No table KWPX". A closed table's link opens it again as an empty lobby, counted against the network's 10 new tables an hour. Rows in SQLite (`table_codes`), about 20 bytes each. |
| Open files in the app container | 65,536 (live since v2.0.1.44; Docker's default was 1,024) | `deploy/contabo/docker-compose.yml`, `ulimits` | Every open page of the site is a socket. At the limit the app cannot accept connections or open files at all, games or not. At 1,024 that was about 1,000 open pages. |
| nginx connections | 4 workers × 1,024; a proxied socket uses two. Each worker's open files are also 1,024. | the nginx image's own `nginx.conf` | About 2,000 open pages. New connections fail; open pages and games carry on. |
| Open connections from one address | 100 | `deploy/contabo/nginx/conf.d/site.conf`, `limit_conn per_addr` (since 2026-12-02) | The 101st gets 429 and nginx logs a warning ("limiting connections by zone \"per_addr\""). The address is the Cloudflare visitor (`real_ip_header`, trusted only from Cloudflare's ranges), or the connecting address for anyone reaching the origin directly. Without it one script could hold all ~2,000 nginx connections. Connections still sending their request headers are not counted (nginx's 60 s `client_header_timeout` bounds those). |
| Recording taken in a day | 150 MB stored, per UTC day | `Analytics`, `:replay_daily_bytes` | Nothing more is recorded until 00:00 UTC; games play on. One warning in the log ("Recording budget for ... spent"). Counted in memory per node, starting from what the database holds for the day. |
| Recording one network takes in a day | 30 MB stored, per UTC day | `RateLimiter`, `recordings: max_network_bytes` | That network's seats stop recording and keep playing; its new pages do not record. Counted in memory per node; a restart starts it again. |
| One recording | 2 MB stored, 10 MB decoded, 1 MB a batch, 5 recordings a seat at a table | `Analytics` (`@max_replay_bytes` and the lines by it) | That seat stops recording and keeps playing. |
| All recordings | 2 GB stored, 60 days | `Analytics`, `:replay_max_bytes`, `:replay_days` | The oldest are deleted, when a recording starts and once a day. |
| Site events in a day | 50,000, per UTC day | `Analytics`, `:site_event_daily_rows` | No more site events are kept until 00:00 UTC; pages and games carry on. One warning in the log ("Site event budget for ... spent"). Counted in memory per node, starting from what the database holds for the day. |
| Site events one network sends in a day | 10,000, per UTC day | `RateLimiter`, `site_events: max_network` | That network's events are dropped until 00:00 UTC. In memory per node. |
| One websocket frame | 10 MB | `WebSockAdapter`'s default; the endpoint sets none | The socket is closed (1009). |
| SQLite writes | about 200 synced commits a second on the host's disk | WAL, `synchronous: :full`, pool of 3 | Recording batches queue; a seat whose batch fails stops recording and keeps playing (`GameLive.store_replay_chunk/4`). |

Before 2026-12-02 the game cap was 50 and the bot cap 300. The bot cap was
the tighter one in practice: most games are one person and three bots, so it
allowed about 100 games.

A private table's next game (`replacing: true`) is not checked against the
caps. A person taking an open seat at a table that is already playing is
checked against the seat cap (since 2026-12-02; before, every running table
could fill its bot seats, up to four people a game).

### Per-network rate limits

`config/config.exs`, `security_rate_limits`, enforced by
`Website45sV3.Security.RateLimiter` (fixed windows, in memory, per node).
IPv6 is grouped by /64.

| What | Budget |
| --- | --- |
| Queue joins | 120 an hour per network, times the room (below) |
| Private tables created | 10 an hour per network, times the room |
| Bots added | 30 per 10 minutes per network (so about 10 solo games per 10 minutes), times the room |
| Logins | 30 per 15 minutes per network, 8 failures per account |
| Registrations | 5 an hour per network |
| Emails | 20 an hour per network, 5 per address, 5 per account |
| Seat moves | 100 per 10 minutes per player |
| Site events | 10,000 a UTC day per network |
| Recording | 30 MB stored a UTC day per network |

These limit how fast one network can ask. How many seats one network holds
at once is `NetworkSeats`' limit, in the table above.

**Room (since 2026-12-07).** The owner asked that limits bind only when the
server is under pressure, and then by degrees: "feels strict to start
restricting for no reason / legitimate users". The three budgets that guard
the server's room (queue joins, tables created, bots added) are multiplied
by `RateLimiter.room/0`:

| Seated, of the seat cap | A budget is worth | Joins an hour | Tables an hour | Bots per 10 min |
| --- | --- | --- | --- | --- |
| under 1/2 | 10 times its figure | 1,200 | 100 | 300 |
| under 3/4 | 3 times | 360 | 30 | 90 |
| 3/4 and over | its figure | 120 | 10 | 30 |

The bot budget goes by the fuller of the seat cap and the bot pool
(`BotSupervisor.max_bots/0`), since bots can be added without a person
sitting down. The steps are application env `:rate_limit_room` (default in
`RateLimiter`; the test suite sets `[]`, which keeps the figures). The
multipliers and shares are the agent's choice, not the owner's.

Every other budget (logins, registrations, emails, wrong table codes,
username changes, seat moves, site events, recording) is its figure at any
load. Guessing a password or a table's code, or mailing a stranger, is not
something the server's load shows.

What the figures had cost real players, read from production's `refused`
site events (2026-11-10 to 2026-12-07): the join budget and the table
budget refused nobody, ever. The bot budget refused 9 visitors 71 times
between 2026-11-10 and 2026-11-23, on five days.

Coming back to the private table a player is at (a phone back from another
app; the lobby seat goes with the page) is not charged as a join since
2026-12-07 (`PrivateQueueManager.admit_player`): only the first time a
player sits at a table is, and again after Leave Game.

## Measurements on the production box (2026-12-11)

The owner asked for the box itself to be loaded. A second copy of the live
image ran on the host with its own database (`docker run --name ff-loadtest
--memory 5g --cpu-shares 512 -p 127.0.0.1:4021:4000 ...`), and the laptop's
scripted players reached it through SSH tunnels. The tables are in
[capacity-report-2026-12-11.md](capacity-report-2026-12-11.md). What to
keep in mind from it:

- Unrecorded players, 100 to 900 in steps: the CPU graph read 10%, 26%,
  34%, 44%, 49%; no errors; taps 30 ms typical, under 100 ms for the
  slowest 5%.
- Recorded players, arriving 12 a second: 400 clean; from 800, first page
  loads crashing and recordings stopping (database connections); 1,640
  connections took the box to 97% and taps to 0.15 s typical, 0.6 s for the
  slowest 5%.
- The scripted tables made 0.6 to 0.7 moves a second each. Real tables in
  the 30 days before made 0.37 (two or more people) to 0.53 (one person),
  from `game_logs.event_count / duration_ms`.
- The tunnel itself used 0.4 to 0.5 vCPUs at 900 players, far more than
  nginx would, so the 900 leans low.
- The live site answered every outside probe during the runs (`/play` in
  0.1 s typical, 0.35 s at worst) and no alert fired. Nobody was in a game.

## Measurements on the laptop (2026-12-02)

Load: scripted players over real websockets against the deployed image in a
container held to 4 CPUs and 8 GB. Solo means one person and three bots.
`prod cores` restates laptop CPU time in production-core seconds (see
"Method").

| Load | Laptop cores | Prod cores | BEAM memory | Container memory | Recording batch p50 / p95 | Click p50 / p95 |
| --- | --- | --- | --- | --- | --- | --- |
| idle | 0.01 | | 115 MB | 166 MB | | |
| 100 solo | 0.37 | | 291 MB | 431 MB | 12 / 18 ms | 1 / 2 ms |
| 250 solo | 0.91 | | 524 MB | 767 MB | 11 / 16 ms | 1 / 2 ms |
| 300 solo | 1.01 | 1.22 | 573 MB | 818 MB | 11 / 16 ms | 1 / 2 ms |
| 500 solo | 1.64 | | 913 MB | 1.29 GB | 11 / 23 ms | 1 / 3 ms |
| 600 solo | 1.91 | 1.98 | 1,074 MB | 1.41 GB | 12 / 29 ms | 1 / 3 ms |
| 600 solo, recording off | 1.19 | 1.25 | 600 MB | 905 MB | | 4 / 11 ms |
| 75 tables of four (300 people) | 0.48 | 0.53 | 587 MB | 681 MB | 11 / 18 ms | 1 / 2 ms |
| 150 tables of four (600 people) | 1.28 | 0.94 to 1.4 | 961 MB | 1.14 GB | 13 / 32 ms | 1 / 4 ms |
| 1,000 solo | not usable | | 1,602 MB | 2.09 GB | 30 / 655 ms | 10 / 241 ms |

Reading it:

- CPU and memory grow in a straight line with seated people from 100 to 600.
- Recording is about 37% of the CPU and 44% of the memory at 600 solo games,
  and all of the steady database writes.
- Tables of four cost per person about what solo games do. The two
  four-person rows were measured before every seat was being played at full
  speed (248 page updates a second at 600 people, against about 450 once
  all seats move), so they understate CPU; memory is right.
- The 1,000 step shows trouble starting (slow answers, 151 dropped
  connections), but that run's script blocked its own event loop and the
  laptop's clock speed had changed, so only its memory figures are reliable.
- At 250 solo games the work, by Erlang reductions, was 50% `GameLive`, 35%
  the websocket handler (`Bandit.DelegatingHandler`, mostly reading 30 KB
  recording batches), 7% `GameController`, 0.3% bots. Memory per process:
  `GameLive` 414 KB, websocket handler 526 KB, `GameController` 334 KB, a
  bot 33 KB.

Production facts read the same day (read-only, plus one 1.2 MB temp file):

- 4 vCPU AMD EPYC, 7.9 GB memory, 7.0 GB available, no swap, no CPU steal
  at the time. The box also runs the chess "twic" API.
- App idle: 123 MB BEAM, 204 MB container, 550 processes.
- Disk: 300 synced 4 KB writes took 1.23 to 1.66 s, so 180 to 245 synced
  writes a second (the laptop: 400 to 500).
- The benchmark used for core speed (below): 357 to 413 ms on production,
  246 to 301 ms on the idle laptop.
- Last 30 days: 1,159 games with one person, 35 with two, 17 with three, 6
  with four. Last 14 days: 746 recordings, 148 KB stored and 927 KB raw on
  average, 33 batches each.

## Method

The script is `python/load_test.py`; its docstring has the `podman run`
line. It needs the `websockets` package.

- It runs the real image, not `mix phx.server`: dev mode logs at debug and
  reloads code. Production's `force_ssl` and `check_origin` are satisfied
  without TLS by sending `Host: fortyfives.net`, `X-Forwarded-Proto: https`
  and `Origin: https://fortyfives.net`. Do not add a `Host` header to the
  websocket handshake by hand (Bandit refuses two); connect to
  `ws://fortyfives.net/...` and pass the real address as `host=`/`port=`.
- Each player sends its own `X-Forwarded-For` address, which the app trusts
  from a private-network peer, so the per-network limits do not get in the
  way. Production nginx overwrites that header, so this does not work there.
- The script lifts the caps over `bin/website_45s_v3 rpc` before it starts
  (application env, and the bot supervisor's `max_children` through
  `:sys.replace_state/2`), and sets `all_bot_timeout` to an hour.
- Players never play a card. After the 30 s turn clock a bot plays the seat
  at bot speed (one move a second). That is more updates a second than
  people produce, so the CPU figures lean high. Allow 40 s after seating
  before measuring solo games, and about 2.5 minutes for tables of four
  (four turn clocks have to run out).
- **`--mode solo` only works like this up to v2.0.1.42.** Since commit
  `4a4c81d` a person alone with three bots gets 2 minutes a turn and is
  then paused, with no bot taking the seat, so on newer images scripted
  solo games stop moving. Use `--mode four` (the 30 s clock and the bot
  remain when other people are at the table; the cost per seated person is
  the same), or teach the script to play (`play-card`, `confirm_bid`,
  `confirm_discard` events) before the next solo run.
- Recording batches are synthetic: about 30 KB of rrweb-shaped JSON that
  gzips about 7:1, close to production's averages.
- CPU is the container's cgroup `usage_usec` over the window, not wall time,
  so other work on the laptop does not count.

To load the production box instead (only when the owner asks; it shares
the box with the live site):

- Start the copy on the host with its own volume, a memory limit and
  `--cpu-shares 512` so the live containers win any contest for CPU, and
  remove the container and its volume afterwards.
- Open several tunnels straight to the container's bridge address
  (`ssh -f -N -c aes128-gcm@openssh.com -L 127.0.0.1:4041:172.17.0.2:4000
  twic-vps`, twenty of them), and give each client process four with
  `--url a,b,c,d`. One tunnel carrying hundreds of sockets costs sshd much
  more per message, and `ssh -C` and Docker's port proxy add to it.
- Run five client processes with different `--offset`, the first as it is
  and the rest with `--secondary`, all with `--ssh twic-vps --container
  ff-loadtest --bench-container none --timed --ramp-timeout 50
  --spawn-gap 0.4`. `--timed` keeps their measuring windows together.
- Watch the host, not only the container: `/proc/stat`, each container's
  `cpu.stat`, sshd's CPU time and `ss` for the connection count, every
  10 s. Probe the live site from outside while it runs.
- `--country US` (the default) makes the players recorded ones. In
  production a request with no `CF-IPCountry` header is an untracked
  visitor, whose recording batches are dropped unread, so two runs here
  measured unrecorded players before that was noticed. Use `--country ''`
  for those on purpose.
- The script lifts the day's recording budget too; at 800 recorded players
  150 MB lasts about 20 minutes.
- A scripted player whose game page crashes goes back to `/play` and waits
  there, since the script does not press Rejoin. "seated" then falls short
  of the connections; the tables keep moving on bots.

Things that went wrong and how to avoid them:

- **`pkill -f load_test.py` kills the shell that runs it** when the same
  command line mentions the script anywhere else. Give the kill a command
  of its own and bracket a letter (`pkill -f "python3 python/load_tes[t]"`).
- **A busy laptop gives a container about half the cores it is allowed.**
  On 2026-12-11 the laptop was running other jobs (load average 45, clock
  held at 1.4 GHz); a 4-CPU container got 2.2 cores until
  `systemctl --user set-property --runtime user.slice CPUWeight=10000`
  (undo with `CPUWeight=`). Check with a 4-process burn before trusting a
  laptop run.

- **The laptop's clock speed changes with load** (powersave governor, hybrid
  cores). CPU seconds at 1,000 games were cheaper than at 500. The script
  therefore runs a short JSON benchmark inside the server during every step
  and reports `prod_cores` = cores × (production benchmark ÷ local
  benchmark). The benchmark itself moved between 319 and 523 ms under load,
  which is most of the ±30%.
- **Idle-laptop latencies mean nothing.** With 5 players a trivial query took
  15 ms because sleeping cores wake slowly; under load it took 0.05 ms, the
  same as production.
- **Code typed into `rpc` is interpreted.** A loop of 20 million iterations
  written inline ran for minutes and kept running after the `rpc` client
  was killed; the container had to be restarted. Time only calls into
  compiled functions (`Jason`, `:zlib`, `Repo`), and never paste a long loop
  into production's `rpc`.
- `podman stats` shows the host's memory as the limit even though the 8 GB
  limit is applied (`/sys/fs/cgroup/memory.max` inside the container).
- Rootless podman cannot write a bind-mounted `/data` as the image's user;
  use a named volume with `:U`.

## How far to trust this

- ±30% on CPU, from the core-speed conversion.
- Leans high: bot-speed play. Leans low: nginx and TLS run in another
  container and were not in the test; lobby and rules-page visitors hold a
  socket and a small process each and were not simulated; Contabo's cores
  are shared.
- Disk was not tested to its limit. The 200 commits a second is one `dd` on
  the host, not SQLite under load.
- A deploy runs two copies of the app for up to an hour, and each copy has
  its own caps. Both full is about 2.6 GB of memory, which fits, but twice
  the CPU, which does not; in practice the old copy only finishes the games
  it has.

## Abuse: what the caps do and do not cover

The caps keep running games smooth when more are asked for than the box can
carry. They do not stop one actor from using the caps up. Worked out from
the limits above, not tested:

- Until 2026-12-02 nothing limited the seats one network held at once. One
  network can start about 60 solo games an hour, and a paused game with
  nobody connected kept its seat for 30 minutes (`pause_timeout`, until
  2026-12-05; see below), so 17
  addresses could fill 500 seats without keeping a connection open.
  Staying connected, tables of four scripted players need no bots: 120
  queue joins an hour and a game that lives up to 2 hours is about 240
  seats an address, so 2 or 3 addresses could.
- Now a network holds at most 100 seats, and fewer as the server fills
  (`NetworkSeats`): 100 each up to 250 seated, 40 each up to 375, 12 each
  up to 450, 4 each after that. Filling all 500 seats takes about 27
  addresses (3 + 4 + 7 + 13), and the last 50 seats go 4 to an address.
  The owner chose a limit that scales with demand over a flat one (a flat
  12 would need 42 addresses) so that a quiet server limits nobody. A
  phone on mobile data can share its address with strangers; a refusal
  is a `refused` site event with reason `network_limit`, so it can be
  counted.
- Since 2026-12-07 the join, table and bot budgets are ten times their
  figures while the server is under half full (see "Room"). What that
  gives a flood on a quiet server, worked out and not tested: one network
  can add 300 bots per 10 minutes, and the budget drops to 90 once half
  the 1,600-bot pool is in use and to 30 past three quarters, so the
  pool's last quarter still fills at the old rate. One network can make
  100 tables an hour; an empty lobby is reaped after 15 minutes, so it
  holds about 25 at a time against the cap of 500 lobbies, which about 20
  networks could fill (about 200 before). The table budget does not
  tighten as lobbies fill, only as seats do. Seats held are `NetworkSeats`'
  limit, which did not change.
- A paused game holds its seats with nobody playing, for 30 minutes.
  From 2026-12-02 to 2026-12-07 that dropped to 15 minutes once half the
  seats were taken and 5 once three quarters were; the owner had it made
  flat again, since it only applied from 250 seated people and what a
  network can hold is bounded by its seat limit above.
- Until 2026-12-05 the pause also held a game nobody was connected to:
  pause (or let the 2-minute solo clock run out), close the page, and the
  seat stayed taken for the rest of the 30 minutes. Now only a private
  table's pause outlasts its pages (`GameController.pause_holds_table?/1`).
  A game from the public queue or against bots ends 60 s after its
  player's page is gone, paused or not, so holding a seat by pausing
  takes an open connection, which nginx counts (100 an address).
- The origin answers directly, not only through Cloudflare (left open for
  the uptime check), so Cloudflare's protections can be bypassed by anyone
  who knows the address. Since 2026-12-02 nginx holds at most 100 open
  connections per address (checked on prod: of 110 websockets opened from
  one address, 100 got 101 and 10 got 429), so a single machine can no
  longer take all ~2,000; many addresses still could.
- Recordings cannot fill the disk: they are capped at 2 GB by deleting the
  oldest, the journal at 4 GB, and 14 days of database backups (30 copies,
  13.4 GB on 2026-12-02 with a 514 MB database) would come to about 65 GB
  with the store full, on a 145 GB disk with 112 GB free.
- What a flood of recordings could do is push the real ones out of the
  2 GB store. Until 2026-12-02 one recording could store 10 MB and a seat
  could open 5, so one network (60 solo games an hour) could store about
  3 GB an hour and turn the whole store over within the hour. Production
  held 415 MB in 2,955 recordings then (60 days), the largest 361 KB
  stored and 2.5 MB decoded, the busiest day 15 MB; in three weeks of logs
  no recording had been stopped for its size. Now one recording stores at
  most 2 MB and a UTC day takes in at most 150 MB, ten times the busiest
  day. At that rate the 1.6 GB of room above the real recordings lasts
  about 10 days before the first real one is deleted, and the log has
  said so since the first day. The database backups also hold deleted
  recordings for 14 days.
- Since 2026-12-02 one network takes in at most 30 MB of recording a UTC
  day (twice the whole site's busiest day so far; the busiest player's day
  was 8 MB), so spending the site's 150 MB takes five networks. Before,
  one network with 10 private tables an hour could store about 100 MB an
  hour and stop recording for everyone in about 90 minutes.
- Site events (page views, taps, beacons and the rest) were limited per
  visitor only, and a visitor is a session cookie, so a script taking a
  new cookie every 120 beacons could add rows without end and fill the
  disk the database is on. Since 2026-12-02 one network keeps at most
  10,000 a UTC day and the site 50,000 (the busiest day so far was 922;
  the busiest visitor's day 379). A full day is about 10 MB; 365 days of
  them, the retention, would be about 3.7 GB.
- The day's budget is also what sheds recording under real load: 150 MB
  is about 1,000 recordings of average size, so on a day far busier than
  any so far recording stops and takes its share of the CPU (over a
  third) and all the steady writes with it.
- `/analysis` does not run the neural nets on the server. Since 2026-12-02
  the browser evaluates them (`assets/js/analysis_net.mjs`); the server
  replays the game, works out the network inputs and sends them, which is
  list work like a move at a table. Each variant's weights (1.5 to 1.6 MB)
  come from `/analysis/weights/<variant>-<hash>.bin`, cached for a year by
  the browser and by Cloudflare (no cookie on it). Measured on the laptop
  before the move (production cores are about 1.4 times slower): a card to
  play 1 to 2 ms, a bid about 8 ms, a keep 6 to 120 ms, a whole hand about
  0.2 s.

## Not done (in order of value)

From the 2026-12-11 test, ahead of the older items:

- **Stop the two crashes when the database is busy**: treat a refused
  `Analytics.played_before?/2` as "no", retry the `GameLog` insert in
  `GameController.handle_game_end/2`, and set `queue_target` and
  `queue_interval` on the Repo so a query waits instead of failing after
  about 50 ms.
- **More database connections** (`pool_size` 3 to 6 or 8), and recording
  batches saved in groups (or recording off above a number of seated
  players).
- **nginx's own `nginx.conf`** with more `worker_connections` before the
  seat cap passes about 700.
- **Try `+sbwt none +sbwtdcpu none +sbwtdio none`** on a test copy: at 100
  players the container used 0.2 vCPUs while `:scheduler.utilization/1`
  counted 0.05.
- Then rerun the test and consider a seat cap of 650 to 700. More than
  about 900 needs a machine with dedicated cores.

1. **Tell someone when the day's recording budget is spent.** It is one
   warning in the app's log; the daily health line and the host's alert
   email do not mention it.
2. **A Cloudflare rate-limiting rule** on `/live/websocket` and `/play`, and
   closing the origin to everything but Cloudflare's ranges once the uptime
   check has another way in.
3. Turnstile is off (`TURNSTILE_ENABLED=false`); turning it on is the
   existing answer to a signup or login flood.
