# Capacity and limits

How many players the production box can carry, what stops it first, and how
that was measured. Written 2026-12-02 from a load test of the deployed image
(v2.0.1.42, digest `sha256:ab5b10e0…`). Rerun the test (below) after anything
that changes what a move or a page costs, and update the numbers here.

## The short version

- What costs is a **seated person**, not a game. Their page is redrawn on
  every move and their browser sends a session-recording batch every 10 s.
  Bots and the game process itself are close to free.
- In production-core terms one seated person costs about **4 ms of CPU a
  second** (2 ms without recording), **1.6 MB** of memory (0.8 MB without
  recording) and **0.1 synced SQLite writes a second**.
- The box (4 vCPU, 8 GB) is therefore full on CPU at roughly **1,000 seated
  people**. 50% is about 500, 75% about 750. Memory and disk are not the
  limit at those numbers: 500 people is about 1.3 GB and about a quarter
  of what the disk can sync.
- The cap is **500 seated people** (`:max_seated_players`). Peak so far is 4
  games.
- These figures are good to about ±30% (see "How far to trust this").

## What limits what

| Limit | Value | Where | What happens at the limit |
| --- | --- | --- | --- |
| Seated people | 500 | `GameSupervisor`, `:max_seated_players` | A full table waits and retries every second; its players see "Server full. Waiting for a table." |
| Game processes | 500 | `GameSupervisor`, `:max_concurrent_games` | Same. Only a backstop: games nobody sits at, tables joined after they started. |
| Bots | 3 × game cap + 100 | `BotSupervisor.max_bots/0` | "Too many bots are playing right now." |
| Private lobbies still filling | 500 | `PrivateQueueManager`, `:max_private_queues` | "Private games are temporarily at capacity" |
| Open files in the app container | 65,536 in the repo's compose file; **1,024 on the host until the next `release.sh deploy --push-compose`** | `deploy/contabo/docker-compose.yml` | Every open page of the site is a socket. At 1,024 the app cannot accept connections or open files at all, games or not. |
| nginx connections | 4 workers × 1,024; a proxied socket uses two | the nginx image's own `nginx.conf` | About 2,000 open pages. |
| Analysis-board evaluations | 2 at once | `Analysis.Gate`, `:analysis_max_evaluations` | The next evaluation waits its turn, first come first served. A warning in the log, at most once a minute, says how many waited. |
| SQLite writes | about 200 synced commits a second on the host's disk | WAL, `synchronous: :full`, pool of 3 | Recording batches queue; a seat whose batch fails stops recording and keeps playing (`GameLive.store_replay_chunk/4`). |

Before 2026-12-02 the game cap was 50 and the bot cap 300. The bot cap was
the tighter one in practice: most games are one person and three bots, so it
allowed about 100 games.

A private table's next game (`replacing: true`) is not checked against the
caps, and neither is a person taking an open seat at a table that is already
playing.

### Per-network rate limits

`config/config.exs`, `security_rate_limits`, enforced by
`Website45sV3.Security.RateLimiter` (fixed windows, in memory, per node).
IPv6 is grouped by /64.

| What | Budget |
| --- | --- |
| Queue joins | 120 an hour per network |
| Private tables created | 10 an hour per network |
| Bots added | 30 per 10 minutes per network (so about 10 solo games per 10 minutes) |
| Logins | 30 per 15 minutes per network, 8 failures per account |
| Registrations | 5 an hour per network |
| Emails | 20 an hour per network, 5 per address, 5 per account |
| Seat moves | 100 per 10 minutes per player |

These limit how fast one network can ask. Nothing limits how many games one
network holds at once (see "Not done").

## Measurements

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

Things that went wrong and how to avoid them:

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

- One network can start about 60 solo games an hour. A solo game can be
  paused, and a paused game with nobody connected keeps its seat for 30
  minutes (`pause_timeout`), so one address holds about 30 seats without
  keeping a single connection open: about 17 addresses fill 500 seats.
  Staying connected holds more (a game lives up to 2 hours), so about 5
  addresses do.
- The origin answers directly, not only through Cloudflare (left open for
  the uptime check), so Cloudflare's protections can be bypassed by anyone
  who knows the address.
- Every recording can store up to 10 MB, a seat can open 5, and total
  recording storage is capped at 2 GB by deleting the oldest. Scripted
  clients can push real recordings out.
- `/analysis` runs the neural nets on the server for every position. Since
  2026-12-02 at most 2 evaluations run at once (`Analysis.Gate`), so the
  board can take two cores and no more; a flood of board pages makes the
  board slow, not the games. Measured on the laptop (production cores are
  about 1.4 times slower): a card to play 1 to 2 ms, a bid about 8 ms, a
  keep 6 to 120 ms, a whole hand about 0.2 s. 40 keeps asked for at once
  were all answered in 0.9 s.

## Not done (in order of value)

1. **A limit on games held at once per network** (for example 8), next to
   the hourly budgets. This is what stops a handful of addresses from taking
   every seat. It needs the network carried from the lobby to
   `ActiveGames`.
2. **Stop starting new recordings when busy** (for example above 150 seated
   people). Recording is over a third of the CPU and all of the steady
   writes; at that load the 2 GB store turns over within a day anyway.
3. **nginx `limit_conn` per address** in `site.conf` (for example 30), so
   one address cannot hold all 2,000 connections. `limit_conn_zone` goes at
   the top of the file, keyed on `$binary_remote_addr` (already the visitor,
   through `real_ip_header`).
4. **A Cloudflare rate-limiting rule** on `/live/websocket` and `/play`, and
   closing the origin to everything but Cloudflare's ranges once the uptime
   check has another way in.
5. Turnstile is off (`TURNSTILE_ENABLED=false`); turning it on is the
   existing answer to a signup or login flood.
