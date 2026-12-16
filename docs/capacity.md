# Capacity and limits

How many players the production box can carry, what stops it first, and how
that was measured. Written 2026-12-02 from a load test of the deployed image
(v2.0.1.42, digest `sha256:ab5b10e0…`) on the laptop, and corrected
2026-12-11 from a test of v2.0.1.63 on the production box itself
([capacity-report-2026-12-11.md](capacity-report-2026-12-11.md) has that
test's tables, every limit by service and what could be changed). The
changes that came out of it were released the same evening as v2.0.1.64
and measured on the box again ("v2.0.1.64 on the box" below). Rerun the
test (below) after anything that changes what a move or a page costs, and
update the numbers here.

## The short version

- What costs is a **seated person**, not a game. Their page is redrawn on
  every move and their browser sends a batch of taps every 30 s. Bots and
  the game process itself are close to free.
- **v2.0.1.64 on the box (2026-12-11, evening): 1,200 scripted players
  seated with the site's own limits on**, taps answered in 2 ms typically
  and 22 ms for the slowest 5%, the CPU graph at a third. With the limits
  lifted 1,600 were seated (taps 16 / 107 ms through the test's tunnels);
  where it gives way above that is not measured. v2.0.1.63, the same
  afternoon, held about 900 and was overloaded at 970 playing with 1,640
  connected.
- **A seated person costs 0.7 to 0.9 ms of vCPU time a second and about
  0.8 MB**, a third to a half of what a recorded one cost on v2.0.1.63
  (1.7 to 2.2 ms, 1.2 MB). Three changes did it: taps logged in place of a
  film of the page, the VM no longer spinning while idle, a smaller
  update of the table ([table-redraw.md](table-redraw.md)).
- **The box's 4 vCPUs do the work of 2 cores.** Two busy vCPUs run at full
  speed, a third and fourth add nothing (`openssl speed -multi 1..4`: 1.0,
  1.9, 1.9, 2.0). So 50% on the CPU graph is a full box, and CPU time per
  player doubles past it. The 2026-12-02 figures below assumed four real
  cores.
- **The database no longer gives way first.** On v2.0.1.63 its 3
  connections did, between 400 and 800 recorded players: recordings
  stopped and a game page's first load crashed. Since v2.0.1.64 one
  process writes the tap logs and site events in groups, there are 8
  connections that wait half a second, and the two crashing queries no
  longer crash: no crashed page and no refused query at any step up to
  1,600.
- **The limit is the machine, not a count** (since v2.0.1.64; before, 500
  seated people): new games are refused while the box's CPU or memory is
  seven tenths used, with batches of taps dropped first and the
  per-network limits tightening on the way ("The limit is the machine"
  below). With the test's own clients on the box that was at about 1,200
  scripted players.
- **On v2.0.1.64 what gives way first is the public queue, once the site
  is full.** The people held out wait in one line, and every change to the
  line is sent whole to every page waiting in it. 600 waiting cost the box
  more than 1,200 playing; past about 1,000 waiting the queue stops
  answering and pages crash ("With the site's own limits on" below).
  Changed on main the same night, not released: a page in the line is sent
  its own place and nothing else ("The line behind a full queue" below).
  Measured on the laptop only: 1,500 people joining the line are done in
  1 second with 7,500 small messages, against 45 seconds and 2.3 million
  messages that each carried the line.
- Memory and disk are not the limit: 1,200 seated is 1.2 GB, and the disk
  was never more than a few percent busy.
- Peak so far is 8 people seated at once.

## What limits what

| Limit | Value | Where | What happens at the limit |
| --- | --- | --- | --- |
| New games and open seats | the machine: refused while its CPU or memory is seven tenths used and 50 or more people are seated (since 2026-12-11; before, 500 seated people) | `Website45sV3.Load` (`full?/1`), read by `GameSupervisor` and `GameController.take_seat/3`. See "The limit is the machine". | A full table waits and retries every second; its players see "Server full. Waiting for a table." An open seat at a table that is playing is refused with "Server full", unless it is the seat of a player whose page is gone, who is counted already. One warning in the log when it starts ("Server full: no new games (CPU ...)") and one when it has had room for 30 s. |
| Game processes | 2,000 in production (`config/runtime.exs`), 500 elsewhere | `GameSupervisor`, `:max_concurrent_games` | Same as a full table. Only a backstop: games nobody sits at. |
| Seats one network holds at once | 100 while the server is under half full (`Load.share/0`), then 40 (under 3/4), 12 (under 9/10), 4 | `NetworkSeats`, application env `:network_seats` (`max`, `enabled`) | The join, the new private table or the open seat is refused, with "Due to demand, your wifi is limited to N players." in a box under the lobby's buttons ("Your wifi is limited to 100 players." at the top figure). Nobody is put out of a game. A `refused` site event with reason `network_limit` records it. |
| How long a game stays paused | 30 minutes (flat since 2026-12-07; before, 15 once half the seat cap was in use and 5 past three quarters) | `GameController`, the `:pause_timeout` timing | The paused game ends and its seats come back. A hand pauses by itself when everyone's page is gone, and goes on when one of them is back: at a private table since v2.0.1.66 (2026-12-15), in every game since v2.0.1.67. A private table also pauses when the turn of a friend whose page is gone runs out, until they are back or someone there resumes with a bot. Before, it ended after 60 s (`:unattended_timeout`), and from 2026-12-05 so did a paused game from the public queue. It costs one process (285 KB measured on the box) with one timer running, and its players' seats stay counted. |
| Games waiting with nobody at them | 200 friend tables (v2.0.1.66) and 200 from the public queue (v2.0.1.67), counted apart | `GameController`, `:max_waiting_tables` | A game that goes empty with no place left ends after the 60 s, paused or not, as before. One warning in the log ("left empty, no place to wait"). At 285 KB each the 400 are about 114 MB. One network makes at most 100 tables an hour on a quiet server, so at most about 50 of the 200 friend tables are its own. Of the 200 public ones it can hold up to its seat limit, 100 on a quiet server, so two networks could take them all; a game left by anyone else then ends after the minute, as it always did. |
| Bots | 3 × game cap + 100 | `BotSupervisor.max_bots/0` | "Too many bots are playing right now." |
| Private lobbies still filling | 500 | `PrivateQueueManager`, `:max_private_queues` | "Private games are temporarily at capacity" |
| Remembered table codes | 40,000 (a quarter of the 160,000 codes), each for 30 days from when its table was last made or opened again | `TableCodes`, `:max_table_codes` | Past 40,000 the codes unused longest are forgotten first, so a new table always gets a code; a forgotten code's link says "No table KWPX". A closed table's link opens it again as an empty lobby, counted against the network's 10 new tables an hour. Rows in SQLite (`table_codes`), about 20 bytes each. |
| Open files in the app container | 65,536 (live since v2.0.1.44; Docker's default was 1,024) | `deploy/contabo/docker-compose.yml`, `ulimits` | Every open page of the site is a socket. At the limit the app cannot accept connections or open files at all, games or not. At 1,024 that was about 1,000 open pages. |
| nginx connections | 4 workers × 8,192 (on the host since 2026-12-11 22:16 UTC; 4 × 1,024 with the image's own file before); a proxied socket uses two | `deploy/contabo/nginx/nginx.conf` | About 16,000 open pages (2,000 before). New connections fail; open pages and games carry on. |
| Pages and socket connections one address asks for | 20 a second, 100 at once; static files and the deploy's own checks not counted (on the host since 2026-12-11 22:07 UTC) | `deploy/contabo/nginx/conf.d/site.conf`, `limit_req` | 429. A page's socket tries again by itself. nginx logs a warning ("limiting requests"). |
| Events one game page sends | 20 a second, 40 at once | `Website45sV3Web.EventRate`, attached in `GameLive.mount/3` | The rest are dropped unanswered; the first drop on a page is a warning in the log. The fastest run of taps in a game is six. |
| Open connections from one address | 100 | `deploy/contabo/nginx/conf.d/site.conf`, `limit_conn per_addr` (since 2026-12-02) | The 101st gets 429 and nginx logs a warning ("limiting connections by zone \"per_addr\""). The address is the Cloudflare visitor (`real_ip_header`, trusted only from Cloudflare's ranges), or the connecting address for anyone reaching the origin directly. Without it one script could hold all ~2,000 nginx connections. Connections still sending their request headers are not counted (nginx's 60 s `client_header_timeout` bounds those). |
| Tap log on a filling server | at three quarters full a batch of taps is dropped; the page keeps sending, and the log picks up again when there is room | `Analytics.append_taps/3` (`:shed`) | The seats keep playing. Nothing in the log: the "Server full" lines bracket it. |
| Taps taken in a day | 150 MB stored, per UTC day (a game is about 20 KB) | `Analytics`, `:replay_daily_bytes` | No more taps are logged until 00:00 UTC; games play on. One warning in the log ("Tap log budget for ... spent"). Counted in memory per node, starting from what the database holds for the day. |
| Taps one network sends in a day | 30 MB stored, per UTC day | `RateLimiter`, `recordings: max_network_bytes` | That network's seats stop logging taps and keep playing. Counted in memory per node; a restart starts it again. |
| One seat's tap log at one table | 400 KB stored (about 2,000 taps), 500 taps a batch | `Analytics` (`@max_replay_bytes`, `@max_clicks_per_batch`) | That seat's taps stop being logged; it keeps playing. A page that reconnects carries on in the same log. |
| All tap logs, and the recordings kept from before 2026-12-11 | 2 GB stored, 60 days | `Analytics`, `:replay_max_bytes`, `:replay_days` | The oldest are deleted, when a log is opened and once a day. |
| Site events in a day | 50,000, per UTC day | `Analytics`, `:site_event_daily_rows` | No more site events are kept until 00:00 UTC; pages and games carry on. One warning in the log ("Site event budget for ... spent"). Counted in memory per node, starting from what the database holds for the day. |
| Site events one network sends in a day | 10,000, per UTC day | `RateLimiter`, `site_events: max_network` | That network's events are dropped until 00:00 UTC. In memory per node. |
| One websocket frame | 10 MB | `WebSockAdapter`'s default; the endpoint sets none | The socket is closed (1009). |
| SQLite writes | about 200 synced commits a second on the host's disk | WAL, `synchronous: :full`; recording batches and site events are written by one process, `Analytics.Writer`, in groups | The writer holds up to 1,000 waiting writes; past that, or when one has waited 2 s, the write is refused: that seat's recording stops (`:busy`), a site event is dropped. One warning counts them once the queue is empty. |
| SQLite connections | 8; a query waits half a second for one (a second once the pool has been busy for two) before it is refused | `config/runtime.exs`, `pool_size`, `queue_target`, `queue_interval` | A refused query raises in whatever asked. The first load of a game page (`Analytics.played_before?/2`) and the game log at game end (`GameController.save_game_log/3`, three tries) do not: both crashed in the 2026-12-11 test. |

Before 2026-12-02 the game cap was 50 and the bot cap 300. The bot cap was
the tighter one in practice: most games are one person and three bots, so it
allowed about 100 games.

A private table's next game (`replacing: true`) is not checked against the
caps. A person taking an open seat at a table that is already playing is
checked against the seat cap (since 2026-12-02; before, every running table
could fill its bot seats, up to four people a game).

### The limit is the machine (since 2026-12-11)

Until 2026-12-11 the site stopped starting games at 500 seated people, a
figure worked out from a load test. The owner asked for the limits to be
tied to the machine's CPU instead of a fixed count. `Website45sV3.Load`
does that, and everything that used "seated people out of 500" now asks
it: new games and open seats (`full?/1`), the seats one network may hold,
the room multiplier on the join budgets, and whether a page records
(`share/0`).

- **What is read.** `/proc/stat` and `/proc/meminfo`, every 2 s. Inside a
  container without CPU or memory limits these are the whole machine's, so
  the figure covers the other copy of the app during a deploy, the nginx
  and backup containers and the other services on the box. CPU is the
  vCPUs busy (time stolen by the host counts as busy; waiting on the disk
  does not). Memory is the share not available. The fuller of the two is
  the machine's figure.
- **Real cores.** The busy vCPUs are divided by the cores the machine
  really has, not by the vCPUs it shows: 2 on the Contabo box (the
  2026-12-11 measurement below), set as the default of `MACHINE_CORES` in
  `config/runtime.exs`. On another machine run
  `bin/website_45s_v3 rpc "IO.inspect(Website45sV3.Load.measure_cores())"`
  while it is quiet (it takes one vCPU for 2 s, then all of them for 2 s)
  and set `MACHINE_CORES` to the result. Too low a figure only makes the
  site full early. On the box it returned 1.89.
- **Full at seven tenths.** No game starts while the machine's last few
  seconds (smoothed over about 6 s) are at 0.7 (`:full_at`) or over: 1.4
  busy vCPUs on the box, 35% on a CPU graph. A table that is refused tries
  again every second, so a rush of arrivals is let in as fast as the
  machine takes them. The three tenths left are for a reading that is a
  few seconds old, for the people waiting for a table (their pages cost
  CPU too, and nothing unseats the ones already playing) and for the cliff
  past two busy vCPUs. The 0.7 is the agent's choice; it was 0.8 for the
  first run with the limit on, which let 800 in and then had the slowest
  5% of taps at 0.27 s with 400 more waiting.
- **Nothing is limited under 50 seated** (`:quiet_seats`): the share is
  0.0 whatever the machine reads. Otherwise a backup or a deploy at a
  quiet hour would tell the two people playing that the server is full.
  The 50 is the agent's choice.
- **By degrees, on the last minute.** `share/0` is the machine's figure
  smoothed over about a minute, over 0.7. At a share of 0.5 (0.7 busy
  vCPUs) networks go from 100 seats to 40 and the join budgets from ten
  times their figures to three; at 0.75 batches of taps are dropped,
  networks go to 12 seats and the budgets to their figures; at 0.9
  networks go to 4 seats. These go by the minute and not the last few
  seconds: in the first run with the limit on, the 30 s in which 400
  people arrived read as a full machine, which then ended every recording
  under way. (Until the tap log replaced the recordings, the same day, a
  page opened at 0.5 or more did not record at all and a recording stopped
  at 0.75 did not start again.)
- **The log.** "Server full: no new games (CPU 74% of the machine, ...)"
  when it starts, and "Server has room again" once it has had room for
  30 s. At the limit it goes in and out of full every few seconds, which
  is the limit working.
- **What it does not do.** It gates games, not page loads: a crowd
  reloading a page costs CPU without asking for a seat. nginx's request
  limit per address is what bounds that. And it reads the past: people
  seated in a burst faster than the 6 s it smooths over are all let in.
- **Turning it off.** `LOAD_SOURCE=seats` in the environment, or on a
  running node `Website45sV3.Load.configure(source: :seats)`, puts every
  limit back on `:max_seated_players` (500). Development and the tests
  always go by seats, so a busy laptop refuses nobody. A machine whose
  `/proc` cannot be read goes by seats by itself.
- `Website45sV3.Load.reading/0` returns the figures in use.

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
| Tap log | 30 MB stored a UTC day per network |

These limit how fast one network can ask. How many seats one network holds
at once is `NetworkSeats`' limit, in the table above.

**Room (since 2026-12-07).** The owner asked that limits bind only when the
server is under pressure, and then by degrees: "feels strict to start
restricting for no reason / legitimate users". The three budgets that guard
the server's room (queue joins, tables created, bots added) are multiplied
by `RateLimiter.room/0`:

| How full the server is (`Load.share/0`) | A budget is worth | Joins an hour | Tables an hour | Bots per 10 min |
| --- | --- | --- | --- | --- |
| under 1/2 | 10 times its figure | 1,200 | 100 | 300 |
| under 3/4 | 3 times | 360 | 30 | 90 |
| 3/4 and over | its figure | 120 | 10 | 30 |

The bot budget goes by the fuller of the server and the bot pool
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

## After the database changes (2026-12-11, second run)

The same afternoon, the same way (a copy on the box with its own database,
five client processes on the laptop through twenty tunnels), the live image
(v2.0.1.63) and an image with the changes were each given 400 and then 800
recorded players arriving 12.5 a second, with every limit lifted.

| | v2.0.1.63 | With the changes |
| --- | --- | --- |
| Seated, of 400 and of 800 | 393, 720 | 400, 800 |
| Game pages that crashed on their first load | 80 (every one in `GameLive.seat/4`, the `played_before?` query) | 0 |
| Queries refused for want of a connection | 160 | 0 |
| Site events lost | 325 | 0 |
| Recordings stopped while playing | 407 | 4, as the second 400 arrived |
| App, vCPUs at 800 | 1.3, with half its recordings stopped | 1.8, all 800 recording |
| Tap, typical / slowest 5% at 800 | 11 / 60 ms | 15 / 95 ms |

- With the changes and nothing stopping the recordings, 800 recorded
  players is more than the box's CPU: 2.0 to 2.5 busy vCPUs on a machine
  that has 2 cores' worth. Taps were still answered. In production the
  machine limit gives recording up long before that.
- **The writer is not the bottleneck.** Every group commit was timed inside
  the server for 50 s at 400 recorded players (`:erlang.trace` on
  `Analytics.Writer.commit/1`): 40 writes a second, 5 ms a commit
  typically, 51 ms the slowest, the writer busy a quarter of the time. One
  batch alone on the idle box takes 6 ms, 1.5 ms of it gzip and JSON.
- **The script's "recording batch" times are mostly the test rig.** It saw
  0.8 s for the slowest 5% at 400 players while no commit took over 51 ms:
  a batch is a 30 to 44 KB upload from the laptop through an SSH tunnel.
  The 0.4 to 0.6 s in the first run's table are the same thing. Trust the
  times measured inside the server.
- When the script ended and closed all 800 pages in one second, 174 more
  recordings stopped (`busy`) and the writer dropped 97 writes. Nothing a
  crowd does looks like that, a deploy's switch included (pages reconnect,
  they do not leave), but it is what the writer's 2 s wait and 1,000-write
  queue look like when they are reached.
- `Website45sV3.Load.measure_cores/0` on the box: 1.89.
- The first run's "21 of the first 300 pages crashed at 23 arrivals a
  second" did not happen again on v2.0.1.63 with 304 players (two tries,
  no crash); the crashes came at the 400 step.

## With the site's own limits on (2026-12-11, third run)

The same test copy on the box, `--limits machine`, recorded players
arriving 12.5 a second in steps of 400. Two tries; the second was stopped
at the owner's word one minute into its last step.

| | Full at 0.8, one CPU figure | Full at 0.7, two CPU figures (as committed) |
| --- | --- | --- |
| Seated after asking for 400 / 800 / 1,200 | 400 / 800 / 784 | 400 / 800 / not run |
| Taps at 400, 50% / 95% | 10 / 52 ms | 9 / 52 ms |
| Taps at 800, 50% / 95% | 12 / 68 ms | 11 / 59 ms |
| Taps with 400 more waiting for a table | 17 / 269 ms, slowest 2.8 s | not run |
| Share at 400 / 800 seated | 1.0 / 1.0 | 0.55 / 1.0 |
| "Server full" and "has room again" lines | 13 and 12 | 2 and 1 |
| Crashed pages, refused queries, lost site events | 0 | 0 |

- **The site calls the box full at about 800 scripted players**: the CPU
  of the last minute read 74% of the machine there, against the 900 the
  first run found by hand. The box was at 1.0 to 1.7 busy vCPUs, of which
  the app 0.6 to 1.3; the rest is the test's own 20 SSH tunnels, which a
  real crowd does not bring.
- **A rush is let in.** Each step's 400 arrivals in 30 s took the box to
  3 busy vCPUs and all of them were seated, the tables that were refused
  trying again every second. That is as meant: the limit is for a full
  machine, not for a busy half minute.
- **Whether the last 400 are kept out by the committed figures is not
  measured.** With 0.8 they were (784 seated of 1,200 asked, the 16 short
  being the script's players giving up), but taps slowed to 0.27 s for the
  slowest 5% while 400 pages waited for a table; that is why it is 0.7
  now. The run that would show 0.7 doing better was the one stopped. (Run
  that evening on v2.0.1.64: "v2.0.1.64 on the box" below.)
- **What was recorded is not measured either.** The script sends its
  batches whether or not the server keeps them, and the test copy's
  database went with it. By the readings, pages that opened after about
  400 were seated did not record (share 0.55) and the recordings under way
  ended at about 800 (share 1.0).
- A refused table is one warning in the log ("Game ... not started: the
  server is full"): 792 of them in the second try. Noisy on a full server,
  left as it is.
- 298 pages crashed in the first try, all in the four seconds after the
  script closed 1,200 pages at once: the queue page's `terminate/2`
  calling a `QueueStarter` that was busy with the others. Nothing was lost by
  it (the pages were leaving), and it predates these changes.
- The live site, probed every 10 s through both tries: every answer a
  200, none over 0.5 s. Nobody was seated on it; the run waited 20 minutes
  for a solo player to finish first.

## v2.0.1.64 on the box (2026-12-11, evening)

v2.0.1.64 has everything above plus the tap log in place of the recording
and the VM flags that stop idle schedulers spinning
([table-redraw.md](table-redraw.md)). It went live at 22:15 UTC, the host's
nginx files with it, and was then loaded as a test copy beside the live
site, like the runs above. Nobody was seated on the live site during a run.

### Against v2.0.1.63, the same hour

Clients on the laptop through the twenty tunnels, limits lifted, players
arriving 12.5 a second, measured from 90 s after each step's first arrival.
v2.0.1.63 was sent the 28 KB recording batches it took (`--film`),
v2.0.1.64 the tap batches it takes.

| | v2.0.1.63 | v2.0.1.64 |
| --- | --- | --- |
| Seated, of 400 and of 800 | 400, 741 | 400, 800 |
| App, vCPUs at 400 | 0.88 | 0.27 |
| App, vCPUs at 800 | 1.25, with 512 recordings stopped | 0.66 |
| Memory at 400 / 800 | 857 MB / 1,074 MB | 460 MB / 819 MB |
| Tap at 400, typical / slowest 5% | 10 / 91 ms | 10 / 52 ms |
| Tap at 800 | 11 / 61 ms | 10 / 61 ms |
| Bytes an update of the table, on the wire | about 1,650 | about 1,275 |
| Crashed game pages | 59 | 0 |
| Queries refused for want of a connection | 118 | 0 |
| Site events lost | 270 | 0 |
| Recordings stopped while playing | 512 | none to stop; no batch of taps refused |

v2.0.1.64 went on in the same run to 1,200 (1,198 seated, 1.12 vCPUs,
1,158 MB, taps 14 / 81 ms) and 1,600 (all 1,600 seated within 50 s, the app
at 1.1 to 1.4 vCPUs, the CPU graph at 44 to 50% with the tunnels' sshd in
it, taps 16 / 107 ms). No crashed page and no refused query at any step.
In the afternoon v2.0.1.63 was overloaded at 1,640 connections with 970
playing (97% on the graph, taps 152 / 622 ms).

- **A seated player costs a third to a half of the CPU a recorded one
  did**: 0.7 to 0.9 ms of vCPU a second at 400 to 1,200 seated, against
  1.7 to 2.2 ms recorded on v2.0.1.63 (and 1.3 ms for one it did not
  record). Memory is about 0.8 MB a player, from 1.2 MB.
- **The spinning is gone on the box too.** The test copy's own accounting
  (`:msacc`, 30 s, about 500 seated, in a run spoiled otherwise by the laptop's network): schedulers 15% at work, 0.7%
  spinning, 84% asleep. The container's CPU and the VM's count of work now
  agree, so the CPU figure follows the players.
- **The writer.** Its commits, traced for 50 s twice at about 500 seated
  with pages coming and going: 6 to 7 ms typical, 27 to 30 ms for the
  slowest 5%, half a second the slowest, the writer in a commit 30% of
  the time. In the 30 s in which the last 400 of 1,600 arrived the box
  was at 71% and the writer did not keep up: 133 writes (taps and site
  events) were not saved, in one warning. 354 more when the script closed
  1,600 pages at once. Nothing crashed either time.
- What the copy stored in that 11-minute run: 1,866 tap logs, 174,861
  taps, 249 game logs, 11,271 site events, a 38 MB database.

### With the site's own limits on

The limits as released (full at 0.7, `--limits machine`), 400 more players
asked for every 150 s. For this run the clients ran on the box itself,
straight to the test copy (`--engine docker`; the laptop had moved to a
slower network, which broke a run through the tunnels). So the tap times
have no trip to the laptop in them, and the clients' own CPU, 0.1 to 1.0
vCPUs, is in what the machine reads, as the tunnels' was.

| Asked | Seated | App, vCPUs | CPU graph | Memory | Tap, typical / slowest 5% | Waiting for a table |
| --- | --- | --- | --- | --- | --- | --- |
| 400 | 400 | 0.22 | 9% | 406 MB | 2 / 4 ms | 0 |
| 800 | 800 | 0.65 | 22 to 30% | 877 MB | 2 / 10 ms | 0 |
| 1,200 | 1,200 | 0.98 | 33 to 37% | 1.2 GB | 2 / 22 ms | 0 |
| 1,600 | 1,170, then 988 as the first games ended | 2.1 | 50 to 59% | 1.9 GB | 12 / 163 ms | 430 to 600 |
| 2,000 | 574 and falling | 2.7 to 3.0 | 92 to 96% | 1.6 GB | 19 / 187 ms | 1,000 to 1,400 |

- **The site now seats 1,200 scripted players and calls the box full
  there**, where it called it full at about 800 in the afternoon. At
  1,200 the machine read 1.3 to 1.5 busy vCPUs, 0.4 to 0.6 of them the
  test's own clients. "Server full" was logged twice and "has room again"
  once in the whole run.
- **The seated stay playable past it.** With 600 and then over 1,000
  people held out, taps were 0.16 to 0.19 s for the slowest 5%. In the
  afternoon's run with full at 0.8 they were 0.27 s with 400 held out.
- **The people held out are now what overloads the box.** The app used
  1.0 vCPU with 1,200 seated and nobody waiting, and 2.1 with 990 seated
  and 600 waiting: the waiting cost more than the playing. The public
  queue is one line, and every change to it (someone joins, leaves, is
  dealt in) sends the whole line to every page that has the queue open
  (`QueueStarter.announce/1`, `{:queue_players, version, players, seats}`),
  so its cost goes with the square of the line. That is read from the
  code and the figures; it was not profiled.
- **Past about 1,000 waiting the queue stops answering.** In the last
  step calls to `QueueStarter` timed out after 5 s: 24 requests for
  `/play` answered 500, and 655 queue pages crashed as they closed
  (`QueueLive.terminate/2`, `release_player`), 167 more when the script
  ended. Games in progress carried on. A game that ends while the site is
  full sends its four players into that same line, which is why "seated"
  falls in the last two rows.
- A refused table logged a line at each change to the line behind it:
  2,281 "not started: the server is full" warnings in 13 minutes.
- The live site was probed from outside every 10 s through the evening's
  tunnel runs: 122 answers, all 200, none over 0.5 s.

### The line behind a full queue (after v2.0.1.64, not released)

What changed, 2026-12-11 night:

- **The four seated see the usual page** with "Server full. Waiting for a
  table." under the seats, as before.
- **Everyone behind them sees their place in the line** where the seats
  would be ("Place in line", the number, the same sentence) and a Leave
  button. No seats, no "Add a bot": there is no room for the game a bot
  would start.
- **A page is sent only what it shows.** A change to the four seats goes
  to every page that has the queue open, as `{:queue_seats, version,
  seats}`. A player in the line is sent their own place,
  `{:queue_place, version, place}`, when it changes, at most once every 2
  seconds however fast the line moves, and at once when they leave it (so
  their other tabs follow). Someone joining at the back sends one message.
- **The four whose game was refused are tried again once a second, not at
  every change behind them**, so the log has one "not started: the server
  is full" warning for each four, not one for each join (2,281 in 13
  minutes on the box).
- The line only forms while the server refuses a table, so a site with
  room behaves as it did.

`scripts/queue_line_profile.exs` puts 1,500 people into the queue of a
full server twenty at a time, then has every other one in the line leave,
and counts what the queue's process does and what the waiting pages are
sent. On the laptop, in test mode, the same script on both builds:

| | v2.0.1.64 | After |
| --- | --- | --- |
| 1,500 join: until the queue is done | 45 s | 1.1 s |
| A join waits for its answer, typical / slowest 5% | 242 / 843 ms | 5 / 18 ms |
| Messages to the waiting pages | 2,255,988 | 7,500 |
| Size of those messages, all together | 174 GB | 1.8 MB |
| 748 leave the line: until the queue is done | 33 s | 0.7 s |
| A leave waits for its answer, typical / slowest 5% | 442 / 940 ms | 8 / 18 ms |
| Messages to the waiting pages | 1,124,992 | 1,911 |
| 500 join: until the queue is done | 2.3 s | 0.2 s |
| Messages to the waiting pages | 251,988 | 2,500 |

- The old queue took a quarter of a second to answer a join with nothing
  else running. A page's call to it times out at 5 s, which is what the
  box showed past 1,000 waiting, with the site's other work on top and
  half the cores.
- The pages in the script draw nothing. On the site each message of the
  old kind also had a page look for its player among the names; the new
  ones change one number.
- What is left inside the queue's process goes with the length of the
  line once for each change (it walks the line to see who moved): 0.7 ms
  a join on the laptop with 1,500 waiting, 0.4 ms with 500.
- **Not measured on the box.** The 1,600 and 2,000 steps of "With the
  site's own limits on" are the ones to run again.
- The line has no longest length: nobody is turned away. Each person
  waiting is one connection and one small page.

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
  `:sys.replace_state/2`), and sets `all_bot_timeout` to an hour. Since
  2026-12-11 that includes putting `Load` on a seat count nobody reaches,
  so nothing is refused and nothing stops recording: that is the run that
  finds where the machine gives way. `--limits machine` leaves the site's
  own limits on, to see them hold; the JSON rows then carry `load` (the
  reading) and `recording` (whether a new page would record).
- A copy of the production image on the laptop reads the laptop's whole
  CPU against 2 cores. With `--limits machine` there, start it with
  `-e MACHINE_CORES=<the container's --cpus>` and expect other work on the
  laptop to count.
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
- **Or run the clients on the box itself** (2026-12-11, evening, when the
  laptop's network could not carry 1,200 players through the tunnels:
  multi-second taps and thousands of client errors against an idle
  server). A Python venv with `websockets` in a scratch folder on the
  host, the script copied there, five processes at `nice -n 10` with
  `--url http://<the copy's bridge address>:4000 --engine docker
  --container ff-loadtest`, started with `setsid` so a closed laptop does
  not end the run. They cost the box 0.1 vCPUs at 400 players and 0.5 at
  1,200, about what the tunnels' sshd did, and the tap times have no trip
  to the laptop in them (2 ms where the tunnels showed 10). Remove the
  folder afterwards.
- **Stop when someone sits down on the live site.** A loop beside the
  clients reads the live container's log every 15 s for "Game ... starting"
  or "joined (" and kills them. It fired once that evening, seconds after
  a player joined. An `rpc` into the live container for the same question
  costs a second of CPU each time.
- A laptop that sleeps mid-run leaves twenty dead tunnels holding their
  ports: `kill -9` them before opening new ones, and run the clients under
  `systemd-inhibit --what=idle:sleep`.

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
  seat stayed taken for the rest of the 30 minutes. From then until
  2026-12-15 only a private table's pause outlasted its pages. Now every
  game left mid-hand waits (`GameController.keep_empty_table/1`), because
  players alone with bots kept losing theirs: from Dec 1 to 15, 166 of 759
  ended that way and in 50 of them the player was back on the site within
  30 minutes. What holds it is the 200 places of each kind and the seat
  limit of a network, not an open connection.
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

From the 2026-12-11 tests, ahead of the older items. (Released that
evening as v2.0.1.64: the changes, the nginx files on the host, and the
1,200 step with the limits as committed.)

- **The line behind a full queue, on the box.** The change ("The line
  behind a full queue") is on main, not released, and measured on the
  laptop only. Released, the 1,600 and 2,000 steps with the limits on say
  whether the people held out still cost more than the people playing.
  Until then the limit protects the people playing, not the box.
- **Where the box gives way with the limits lifted.** 1,600 seated was
  fine; 2,000 and 2,400 were started twice on the evening of 2026-12-11
  and stopped both times within two minutes because a player sat down on
  the live site. It needs 15 minutes with nobody on it (07:00 to 07:30
  UTC is the emptiest half hour).
- **The 0.7.** With the clients' CPU out of the reading (a real crowd
  brings none), full would come at about 1,700 scripted players by the
  1,200 figure (0.98 vCPUs for 1,200, full at 1.4). Not measured, and not
  worth raising before the line behind a full queue is measured on the
  box.
- **A fifth of a table update repeats what the browser has**
  ([table-redraw.md](table-redraw.md), "What is still sent for nothing").
  Worth a few percent of a seated player.
- **More than this needs a machine with dedicated cores.** Four real
  cores would roughly double everything above.

1. **Tell someone when the day's recording budget is spent.** It is one
   warning in the app's log; the daily health line and the host's alert
   email do not mention it.
2. **A Cloudflare rate-limiting rule** on `/live/websocket` and `/play`, and
   closing the origin to everything but Cloudflare's ranges once the uptime
   check has another way in. Since 2026-12-11 nginx limits requests per
   address itself (above), which covers the origin either way; the
   Cloudflare rule would stop the same thing one step earlier.
3. Turnstile is off (`TURNSTILE_ENABLED=false`); turning it on is the
   existing answer to a signup or login flood.
