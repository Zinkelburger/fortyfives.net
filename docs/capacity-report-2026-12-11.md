# Capacity report, 2026-12-11

A load test run on the production box itself (the Contabo VPS), what it
showed, every limit now in place by service, and what could be changed.
The standing reference is [capacity.md](capacity.md); this is the report
behind its 2026-12-11 numbers.

## The answer

- **The box holds about 900 people playing at once.** That was measured on
  the box, with taps still answered in well under 0.1 s. At about 1,000
  playing (1,640 open connections) it was overloaded: taps took 0.15 s
  typically and 0.6 s for the slowest 5%, and errors climbed.
- **The "4 vCPU" box does the work of 2 cores.** Two things running at
  once go at full speed; a third and a fourth add nothing. So **50% on the
  CPU graph is a full box.** The "10% CPU" reading means about 20% of what
  the machine can really do.
- **The cap of 500 seated is about 55% of the measured ceiling.** 800
  would be about 90%, with no room for a deploy, a backup or a busy
  neighbour on Contabo's host.
- **The database gives trouble before the CPU does**, once many recorded
  players are on. Somewhere between 400 and 800 recorded players, session
  recordings start failing to save, and up to 3 in 10 game pages crash on
  their first load while people are arriving quickly. Two crash paths were
  found; both are small code fixes (below).
- Memory, disk and the network are nowhere near a limit at these numbers.
- Real numbers today: at most 8 people seated at once in the last 30 days.

## What was run

A second copy of the live image (v2.0.1.63) was started on the production
box with its own empty database, next to the live site, and scripted
players were sent to it from the laptop through SSH tunnels. Nothing went
through the live app, its database or nginx. The copy had no CPU limit, a
5 GB memory limit and half the live site's CPU priority.

Each scripted player loads `/play`, joins the public queue, is seated at a
table of four, reads every update and sends a 30 KB recording batch every
10 s. It never plays a card, so after 30 s a bot plays its seat at bot
speed. That is about 0.6 to 0.7 moves a second at each table; real tables
in the last 30 days made 0.37 (two or more people) to 0.53 (one person and
bots). So the scripted tables are busier than real ones.

While it ran, the live site was probed every 10 s from outside: 344
checks, none failed, `/play` answered in 0.1 s typically and 0.35 s at
worst. No game was running on the live site at any point, and no alert
email was triggered. The test copy, its database and the monitor script
were removed from the box afterwards.

### Players who are not recorded

The site does not record visitors from Europe, and stops recording for
everyone once the day's 150 MB recording budget is spent. At 800 recorded
players that budget lasts about 20 minutes (the last run stored 142 MB in
17), so a real crowd would be in this state for most of its day.

| Playing | CPU graph | App, vCPUs | Tunnel, vCPUs | Memory | Tap, typical / slowest 5% | Errors |
| --- | --- | --- | --- | --- | --- | --- |
| 100 | 10% | 0.2 | 0.1 | 340 MB | 19 / 65 ms | 0 |
| 300 | 26% | 0.65 | 0.2 | 570 MB | 28 / 84 ms | 0 |
| 500 | 34% | 0.85 | 0.3 | 800 MB | 30 / 74 ms | 0 |
| 700 | 44% | 1.1 | 0.4 | 1.0 GB | 30 / 96 ms | 0 |
| 900 | 49% | 1.2 | 0.5 | 1.2 GB | 33 / 84 ms | 0 |

Tap times include about 10 ms for the trip through the tunnel.

### Players who are recorded

Visitors from outside Europe, before the daily budget is spent. Players
arrived 12 a second at each step.

| Connected | Playing | CPU graph | App, vCPUs | Tunnel, vCPUs | Memory | Tap, typical / slowest 5% | Recording batch, typical / slowest 5% | What went wrong |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 400 | 400 | 36% | 1.1 | 0.1 | 830 MB | 13 / 64 ms | 36 / 380 ms | nothing |
| 800 | 675 | 44% | 1.3 | 0.3 | 1.1 GB | 16 / 106 ms | 35 / 380 ms | about 120 of the 400 arriving game pages crashed on first load; 434 recordings stopped in four minutes |
| 1,200 | 830 | 48% | 1.4 | 0.4 | 1.4 GB | 26 / 218 ms | 45 / 615 ms | the same, more of it |
| 1,640 | about 970 | 97% | 2.5 | 1.2 | 1.7 GB | 152 / 622 ms | 295 / 1,600 ms | overloaded |

"Connected" is more than "playing" because a scripted player whose game
page crashed went back to the lobby and waited there (the script does not
press Rejoin, a real browser reloads the page). Their seats were played by
bots, so every table kept moving.

### How to read the CPU column

Between 1,200 and 1,640 connections the CPU graph went from 48% to 97%
while the work grew by a third. That is the two-core limit: up to two
busy vCPUs each one runs at full speed, and past that the same work takes
twice the CPU time. Measured directly on the box with `openssl speed`:

| Running at once | 1 | 2 | 3 | 4 |
| --- | --- | --- | --- | --- |
| Total throughput (1 = one core) | 1.0 | 1.9 | 1.9 | 2.0 |

The same shape showed in the app's own runtime (JSON, SHA-256 and gzip in
four processes at once each took 2.2 times as long as one alone). Linux
reported no steal time, so the host does not show it as stolen: the
second pair of vCPUs is simply not extra hardware.

### How far to trust the 900

- **Leans low: the SSH tunnel.** It used 0.4 to 0.5 of the box's roughly
  2 cores at 900 players. nginx does the same job in production for much
  less (it used 3% of what the app used today), so the app would have had
  more room.
- **Leans low: bot-speed play.** Real tables make about half to three
  quarters as many moves.
- **Leans high: nginx and TLS were not in the path**, and nobody was
  browsing the rules page or sitting in a lobby.
- **One afternoon.** Contabo's cores are shared, and the two-core result
  could be worse at another hour. It was measured twice, ten minutes
  apart, before the load ran.
- The 2 December estimate (full at about 1,000) was made on the laptop
  and assumed four real cores. It landed close for the wrong reason: a
  player costs less than it estimated, and the box has half the cores.
- A fair reading: **900 measured, perhaps 1,000 to 1,200 with real players
  behind nginx, not proven.**

## What gives way, in order

1. **Database connections (3), with recorded players.** At 12 arrivals a
   second it started between 400 and 800 recorded players. At 23 arrivals
   a second, 21 of the first 300 game pages crashed on an empty server. The app has one SQLite file and three
   connections; every recording batch is its own synced write, and one
   write happens at a time. When the three are busy for a second, anything
   else that asks is refused:
   - `GameLive.seat/4` asks "has this browser played before?"
     (`Analytics.played_before?/2`, for the tutorial hand). A refusal
     crashes the page's first load: at least 181 times in the last run.
     The browser reloads and gets in.
   - `GameController.handle_game_end/2` saves the game log. A refusal
     crashes the game process at the very end: at least 31 of about 900
     games lost their log.
   - A recording batch that is refused stops that seat's recording, by
     design. The game plays on. Several hundred recordings stopped this
     way.
   - Site events are dropped, by design (about 1,000 warnings).
2. **CPU**, at about 900 playing. Everybody's taps slow together.
3. **nginx connections**, at about 2,000 open pages (4 workers × 1,024,
   two per page). Not reached in this test, which went around nginx. It
   counts every open page of the site, not only tables.
4. **Memory**: about 1.2 MB a connected player. 2,000 would be about
   2.5 GB of the 7 GB free.
5. **Disk**: never above a few percent busy. 93 GB free.

A sudden crowd is harder than a steady one. 1,100 scripted arrivals inside
10 seconds took the box to 94% CPU and most did not get seated. Part of
that was the tunnel (it was using a full core), so this was not chased;
200 arrivals in 4 seconds went through without one error when the players
were not recorded.

## Limits in place, by service

### The machine (Contabo VPS)

| Limit | Value now | Reached at | Could be |
| --- | --- | --- | --- |
| CPU | 4 vCPUs that do the work of 2 cores | about 900 playing | A plan with dedicated cores (Contabo calls it VDS), or another host. Four real cores would roughly double the ceiling. The app is one process on one machine, so a bigger machine is the way up; a second machine would need the games moved out of one process's memory. |
| Memory | 7.9 GB, 7.0 GB free, no swap | not before CPU | Leave. |
| Disk | 145 GB, 93 GB free | not by players | Leave. Backups are the largest user (see SQLite). |
| Open TCP connections the kernel tracks | 262,144 (169 in use) | never | Leave. |
| Listen queue | 4,096 (`somaxconn`), SYN backlog 512 | only in a flood | Leave. |
| Firewall | ports 22, 80, 443 open to everyone; fail2ban on SSH | | The origin still answers without Cloudflare (see nginx). |
| Other things on the box | the chess API, `bld-api` (256 MB limit) and a Cloudflare tunnel, all idle today (under 5 CPU-minutes each in 11 hours) | | If the chess API ever gets busy it takes from the same 2 cores. |

### Cloudflare

Nothing was measured here: the test went around it, and the server's API
token cannot read the zone's settings. Cloudflare caches the static files
and the analysis weights, so those cost the box nothing. Its own limits on
websockets depend on the plan and are not published as a number. The
"Not done" list in capacity.md still stands: a rate-limiting rule on
`/live/websocket` and `/play`.

### nginx (container `fortyfives-nginx-1`)

| Limit | Value now | What happens | Could be |
| --- | --- | --- | --- |
| Connections | 4 workers × 1,024 (the image's default `nginx.conf`); open files 1,024 a worker | About 2,000 open pages. New ones fail, open ones carry on. | Mount our own `nginx.conf` with `worker_connections 8192` and `worker_rlimit_nofile 16384`. Needs doing before the seat cap goes much past 700, because lobby and rules pages count too. |
| Connections from one address | 100 (`limit_conn per_addr`) | The 101st gets 429. | Leave. A school or office behind one address could reach it only with 100 pages open at once. |
| Requests a second | no limit | | Cloudflare is the place for it. |
| Who may connect | anyone, not only Cloudflare | Cloudflare's protection can be skipped by using the address. | Close to Cloudflare's ranges once the uptime check has another way in. |
| CPU | 3% of the app's today | | Not a limit. |

### The app (container `fortyfives-web-<slot>-1`)

| Limit | Value now | What happens | Could be |
| --- | --- | --- | --- |
| Seated people | 500 (`:max_seated_players`) | "Server full. Waiting for a table." | 650 to 700 after the two database fixes below. That is about 75% of the measured ceiling. Not 800. |
| Game processes | 500 | backstop only | Move with the seat cap. |
| Seats one network holds | 100 / 40 / 12 / 4 by how full the server is | "Due to demand, your wifi is limited to N players." | Follows the seat cap. |
| Bots | 3 × game cap + 100 | "Too many bots are playing right now." | Follows the game cap. |
| Private lobbies filling | 500 | "Private games are temporarily at capacity" | Leave. |
| Joins, tables, bots per network | 120 an hour, 10 an hour, 30 per 10 min; × 10 under half full, × 3 under three quarters | refused, logged as a `refused` site event | Leave. They have refused nobody since they were loosened. |
| Logins, sign-ups, emails | 30 per 15 min, 5 an hour, 20 an hour per network | refused | Leave. These protect other people, not the server. |
| Open files | 65,536 | | Leave. |
| CPU, memory | no container limit | | Leave. A limit would only make the app slow sooner. |
| Erlang VM | 4 schedulers, default flags | The VM keeps idle schedulers spinning for a moment before sleeping. At 100 players the box showed 0.2 vCPUs of app time while the VM's own count of real work was 0.05. | Try `+sbwt none +sbwtdcpu none +sbwtdio none` (stop the spinning) on a test copy. On a box that is really 2 cores this may free CPU; not tested today. |
| Deploys | two copies of the app for up to an hour, each with its own caps | Both full does not fit in 2 cores. | Deploy when quiet, as now. Worth a check in `release.sh` if the site ever runs near the cap. |

### SQLite (inside the app container)

| Limit | Value now | What happens | Could be |
| --- | --- | --- | --- |
| Connections | 3 (`pool_size`) | First thing to give way with recorded players (above). | 6 to 8. SQLite lets several read while one writes, so page loads would stop queueing behind recording writes. |
| How long a query waits for a connection | about 50 ms, then refused once the pool has been busy for a second (the library's defaults; nothing set in `runtime.exs`) | Refusals crash whatever did not expect one. | `queue_target: 500, queue_interval: 2000`, so a query waits half a second instead of failing. |
| Writes | one at a time, each synced to disk (`synchronous: :full`); about 70 to 100 recording batches a second | Recording batches queue; the slowest 5% took 0.4 s at 400 players and 0.6 s at 800. | Save recording batches in groups (one writer process that commits every 200 ms), which turns 80 synced writes a second into 5. Or `synchronous: :normal`: no sync on every write; the file cannot be corrupted by it, but a power cut could lose the last second of writes, a sign-up included. |
| Two queries that crash on a refusal | `Analytics.played_before?/2` at page load; the `GameLog` insert at game end | A crashed first page load; a lost game log. | Treat a refusal as "no" for the first, retry the second. Small changes, and the ones to do first. |
| Backups | a copy a day and one per release, kept 14 days: 59 copies, 29 GB today | | Fine with 93 GB free. It grows with the database (606 MB) and with how often releases go out. |

### Session recordings

| Limit | Value now | What happens | Could be |
| --- | --- | --- | --- |
| Whole site, a day | 150 MB stored | Recording stops until 00:00 UTC. With 800 recorded players that is about 20 minutes. | Leave. It is what protects the box and the old recordings on a big day. |
| One network, a day | 30 MB | That network stops being recorded. | Leave. |
| One recording | 2 MB | That seat stops recording. | Leave. |
| All recordings | 2 GB, 60 days | Oldest deleted. | Leave. |
| CPU | between a tenth and a half more per recorded player; the runs did not agree closely (1.1 vCPUs at 400 recorded, 0.85 at 500 unrecorded, 0.7 at 300 recorded) | | Recording could be switched off above a number of seated players, so a crowd never pays for it. Today it sheds itself by failing, which also crashes page loads. |

### Email (Amazon SES)

The sending account's quota cannot be read with the server's key (it may
only send). The app sends at most 20 an hour per network and 5 per
address. A crowd signing up with email would send one confirmation each;
confirmation is optional, so a refused send does not lock anyone out.

### Logs (journald)

4 GB kept, 90 days. An overloaded app writes a long warning per refused
query (about 1,300 lines in 5 minutes at 800 players). That fits, and the
error-watch email would fire on the `[error]` lines among them.

## What to change, in order

**Later the same day** items 1 to 3 were done, the nginx settings were
written, and the 500-seat cap was replaced by a limit that reads the
machine's CPU and memory; none of it is released. The same 400 and 800
recorded players were run against the result: no crashed page, no refused
query, all 800 seated. The figures and what the limit does are in
[capacity.md](capacity.md) ("After the database changes", "The limit is
the machine"). One correction to the tables above came out of it: the
"recording batch" times are mostly the test rig's upload path, not the
database, whose commits never took over 51 ms at 400 recorded players.
All of it was released that evening as v2.0.1.64, with the tap log and the
VM flags of item 6, and loaded on the box again: 1,200 scripted players
seated with the site's own limits on, a seated player at a third to a
half of the CPU, and a new weakest point, the public queue once the site
is full (capacity.md, "v2.0.1.64 on the box"). The list below is as it
was written.


1. **Stop the two crashes when the database is busy** (`played_before?`
   at page load, the game log at game end), and let queries wait
   (`queue_target`, `queue_interval`). Small, and it removes the only
   failures seen below the CPU ceiling.
2. **Raise the database connections to 6 or 8.**
3. **Save recording batches in groups**, or stop recording above a set
   number of seated players. Either removes the write queue.
4. **Rerun this test** after 1 to 3. It takes about 25 minutes with the
   script as it is now (method in capacity.md).
5. **Then raise the seat cap to 650 or 700**, with the nginx connection
   settings.
6. **Try the VM flags** on a test copy the same day. (Tried on the laptop
   the same afternoon and put in the release: half the CPU at 400 and 600
   players, [table-redraw.md](table-redraw.md). Not yet run on the box.)
7. **More than about 900 at once needs more CPU**: a plan with dedicated
   cores. Nothing else on this list moves the ceiling much.

None of this is urgent. The most people ever seated at once is 8.
