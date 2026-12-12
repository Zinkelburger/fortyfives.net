# What a table costs: redraws, recordings and the tap log (2026-12-11)

The owner asked, after the load test of 2026-12-11
([capacity-report-2026-12-11.md](capacity-report-2026-12-11.md)): why is
a 30 KB recording batch so much, and can the table's redraw be made
cheaper, by doing more in the browser or by sending less. This is what was
measured, what was changed, and what was left alone and why.

## The answer

- **The redraw is not where most of the CPU goes.** One update of one
  player's table takes about 0.14 ms of CPU and 1.3 KB on the wire. In a
  load run that was about a third of the work the server really did and a
  sixth of the CPU the machine counted. Drawing the table in the browser
  would save most of that sixth and nothing else, for a rewrite of every
  part of the table.
- **About a sixth of each update was sent for nothing**, and no longer is
  (the top bar's score and a few attributes went out with every update,
  changed or not). Bytes per update 1,574 → 1,324, CPU per update down
  about 12%.
- **A recording was 87% page changes and 3% taps and mouse**, about
  1.3 MB a game from the browser, and nothing read it but the admin
  player, which nobody watched. The page is no longer recorded. The taps
  are sent on their own, with where on the screen each landed: about
  20 KB a game ("The tap log" below).
- **About half of the CPU the load test measured is the Erlang VM
  spinning while it waits for work.** With three VM flags the same 600
  players cost 0.20 cores instead of 0.37, with the same response times.
  The flags are live since v2.0.1.64 (2026-12-11, `rel/vm.args.eex`); see
  "Where the CPU goes instead".
- **On the production box the three together took a seated player from
  about 2 ms of vCPU a second to 0.7 to 0.9**, the same evening
  (capacity.md, "v2.0.1.64 on the box").

## Recordings

### What was in one

Three recordings from the dev database (the e2e test players, so moves
come faster than people make them; the makeup is the same), by kind of
rrweb event, as they were until 2026-12-11:

| Kind | Share of the bytes |
| --- | --- |
| Page changes (elements added, removed, attributes, text) | 87% |
| The first full copy of the page | 8% |
| Taps and clicks | 3% |
| The click log the site adds (what was tapped, was it a dead tap) | 1.5% |
| Mouse movement | 0.7% |

rrweb records a page the way a film records a play: everything that
changes on the page is written out in full as JSON, an element at a time.
What the player did (the last three rows) is a twentieth of it.

The elements added, by where on the page, before the change below:

| Part of the page | Share of the added elements' bytes |
| --- | --- |
| Score sheet | 17% |
| Cards in flight (`card_motion.mjs`: a copy of the card glides) | 17% |
| Hand | 16% |
| The part of the table that just left, fading (`phase_motion.mjs`) | 15% |
| Trick | 14% |
| Seat row | 9% |
| Bid keys | 9% |
| Turn line and heading | 4% |

In production the average recording was 927 KB decoded in 33 batches
(28 KB a batch), stored as 148 KB gzipped (the 14 days to 2026-12-02,
capacity.md). A phone uploaded the decoded size.

### Why record it at all

The owner's question, the same day: "We know what we're drawing, don't
we? Why record that?" The server does know. Three things were kept for
every game:

| What | Size for one game | Who reads it |
| --- | --- | --- |
| The film of the page (rrweb) | about 1,300 KB from the browser, 190 KB stored | the player at `/admin/replays/:id`, in a browser |
| The taps: what each landed on, whether it did anything | about 14 KB stored | the game's timeline, the insights report |
| The game log: every deal, bid, keep, card, trick, timeout | about 1 KB stored | the same two |

(Averages of the 267 recordings of ten batches or more in the
development database.) The timeline (`Analytics.Timeline`, the text handed
to a model when someone asks what confused a player), the visitor trail
and the insights report are all built from the last two rows and the site
events. Nothing but the admin player ever read the film, the owner does
not watch it, and no analysis in the project's notes used it. What the
film had that the logs did not was the screen: where a tap landed, and
on what size of window.

## The tap log

Since 2026-12-11 the page is not recorded. The taps go on their own.

- `assets/js/tap_log.mjs` (the `TapLog` hook on the table) describes each
  tap as before (the control, its text or card, the phase, whose turn,
  dead or not) and adds `x`, `y`: where it landed, in CSS pixels from the
  window's top left. Every 30 s in which there was a tap it sends them
  (`"taps"`), with the window's size. Nothing is sent when nobody tapped.
- Taps made while the page has lost its server are kept (up to 200) and
  sent when it is back. With the film they were thrown away, and they are
  the taps of someone whose table has stopped answering.
- The server stores them as before (`replay_clicks`, on its own clock),
  under one `replays` row for the seat at that table. A page that
  reconnects carries on in the same row; with the film every reconnect
  opened a new recording and the sixth was refused.
- The timeline gives each tap's place and heads the game with the
  screens: `Screens: Ann = mobile 390x844`, then
  `00:43.5  Ann clicked img#hand-card-5_hearts (card 5_hearts) DEAD CLICK
  during Bidding on their turn at 120,640`.
- The film could be lost whole (a page opened on a half-full server did
  not record, and a recording stopped by a full one did not start again).
  A batch of taps a full server drops is that batch only
  (capacity.md, "What limits what").
- The recordings already stored play at `/admin/replays/:id` until they
  are 60 days old. Then `replay_chunks`, `Analytics.replay_events_json/1`,
  the chunk half of `rename_in_replays/4`, the admin player
  (`assets/js/admin.js`, `assets/vendor/rrweb-player*`) and the empty
  `assets/js/recorder.js` (with its name in the esbuild line of
  `config/config.exs`) can be deleted.
- `/privacy` says "Taps at the table" where it said "Game recordings".

### What it saves

Four runs of `python/load_test.py --mode four --steps 100` (400 players
at 100 tables), on the laptop held to two cores as in "Where the CPU goes
instead", all without the VM's spinning. The film runs are the released
image (v2.0.1.63) with `--film`, which sends the 28 KB batches it took;
the others are an image of this change. CPU is the container's, from its
start to the same point of the same script (230 s); memory and the
database are at the end.

| 400 players | CPU, seconds | Over no logging | Container memory | Database after 4 minutes | Batch answered, typical / slowest 5% |
| --- | --- | --- | --- | --- | --- |
| Film, a batch every 10 s (v2.0.1.63) | 37.6 | +50% | 918 MB | 40 MB | 4 / 8 ms |
| Nothing logged (v2.0.1.63) | 25.0 | | 748 MB | | |
| Taps, a batch every 10 s | 31.0 | +40% | 525 MB | 5.7 MB | 3 / 6 ms |
| Taps, a batch every 30 s (as built) | 26.0 | +18% | 545 MB | 5.6 MB | 4 / 7 ms |
| Nothing logged | 22.1 | | 537 MB | | |

Reading it:

- **What a log costs the server is the batch, not its size.** Each batch
  is a synced write to the database. Taps sent as often as the film was
  cost nearly as much CPU as the film, at a fiftieth of the bytes. So the
  page sends them every 30 s, not 10 (`FLUSH_MS` in `tap_log.mjs`), and at
  once when it is hidden or left. That is what took the cost from 40% to
  18% over a table that logs nothing.
- **Memory is the larger saving**: 370 MB less at 400 players. The film's
  batches were 28 KB strings passing through every page's process.
- **The scripted players tap more than people do** (18 taps a minute, in
  every 30 s; a real game is about 100 taps in ten minutes, and the
  average log in the development database is 46). The database column
  understates the saving for the same reason: a real game stored about
  190 KB of film and stores about 10 to 20 KB of taps.
- **A phone uploads about 20 KB a game where it uploaded about 1.3 MB.**
  Checked in Chrome with `python/solo_check.py`: one hand, 22 taps, 5 KB
  stored, no film, the page's reconnect carried on in the same log.
- The two "nothing logged" rows differ by the redraw change above and the
  capacity changes of the same day.
- On the production box the same evening, tap log, VM flags and redraw
  change together: 0.27 vCPUs at 400 players against 0.88 for v2.0.1.63
  with its film, 460 MB against 857 MB (capacity.md, "v2.0.1.64 on the
  box"). The three were not measured apart there.

The change the same morning that left the glide and fade copies out of
the film (`blockSelector`) was never released and went with the film.

## The table's redraw

### How it was measured

`scripts/table_redraw_profile.exs` (its moduledoc has the switches) plays one
whole game for one seat, a person and three bots, keeps every view the
game sent that seat (361 of them, ten hands), then feeds them again to a
real table page and measures, per update: the JSON the browser would be
sent, the reductions and wall time of the page's process, and under
`:eprof` where the time goes. The same saved game was replayed before and
after the change.

    mix test scripts/table_redraw_profile.exs

It runs in test mode on the laptop: read the figures against each other,
not as production's. A production core is about 1.4 times slower
(capacity.md, "Method"), and a process that has been idle among thousands
of others runs slower than one replayed in a loop.

### What it showed

| | Before | After |
| --- | --- | --- |
| Bytes an update | 1,574 | 1,324 |
| Reductions an update | 5,275 | 4,828 |
| Wall time an update | 112 µs | 98 µs |
| JSON encoding an update | 55 µs | 42 µs |
| A whole game, one seat | 568 KB | 478 KB |

By phase, after: playing 1,036 bytes an update (260 of the 361 updates),
bidding 2,175, the keep 1,599, a hand's results 3,313. The largest
updates (7 to 8 KB) are the start of each hand, when the bid keys and a
new hand of cards are sent whole.

Where the time goes (eprof, before; after is the same picture): a third in
Elixir's own list, map and string functions, 16% in the table's code, 15%
in LiveView's change tracking, 13% in building the diff, 9% in HTML
escaping, 7% in sending. No one function is as much as 6%. There is no
hot spot to fix.

### What was changed

`GameLive.render/1` worked out the two teams, the top bar's score, whether
a hand is in play and the turn line's words on every render and assigned
them there. An assign made inside `render/1` is new to LiveView every
time, so everything that read one was sent again with every update: the
whole top bar (about 330 bytes), the turn line's attributes, a few
classes. They are now assigned on the socket when a view arrives
(`assign_table/1`), where an unchanged value is known to be unchanged.

What is still sent with every update is what changed: whose turn it is,
the card that was played, which cards in the hand can be tapped.

### What is still sent for nothing

Looked at again on 2026-12-11 after the release, with every update of a
replayed game written out (`PROFILE_OUT`, `table_redraw_diffs.json`) and
each value compared with the last one sent in the same place:

| Phase | Bytes an update | Repeats what the browser has | Templates |
| --- | --- | --- | --- |
| Playing (182 of 253 updates) | 1,055 | 190 (18%) | 173 (16%) |
| Bidding | 2,169 | 522 (24%) | 714 (33%) |
| The keep | 1,389 | 264 (19%) | 465 (34%) |
| A hand's results | 3,081 | 515 (17%) | 1,692 (55%) |
| The whole game | 1,308 | 20% | 25% |

- **A fifth of the bytes repeat a value the browser already has.** Most
  of it is the hand: `render_player_hand/1` assigns its cards, whether
  they are locked and the rest inside the render, the same pattern the
  top bar had, so the section's attributes (`data-count`, the class,
  `data-locked`) go out with every update. Assigning them on the socket
  in `assign_table/1` would stop it.
- **A quarter are templates**: the markup of a card or a panel, sent the
  first time a place on the table shows one (an empty trick slot that
  gets a card, the bid keys, the score sheet). That is how LiveView
  works; only fewer conditional branches would lower it.
- **It was left as it is.** The redraw is about a third of a seated
  player's CPU and bytes are not all of the redraw's cost, so the fifth
  is worth a few percent of a player. The box's limits are elsewhere now
  (capacity.md, "v2.0.1.64 on the box": the people waiting for a table),
  and the hand is where lost taps have come from before.

### Not done: drawing the table in the browser

The alternative is to send the browser a small event ("Bot2 played the 5
of hearts", about 100 bytes) and have JavaScript move the card, instead of
LiveView sending the changed parts of the page. It would take an update
from about 0.14 ms of CPU to perhaps 0.03 ms, and from 1.3 KB to 0.1 KB.

- In the load run below, 600 players got 448 updates a second: 0.06 of a
  core at 0.14 ms each, of the 0.17 to 0.20 cores of work the VM did and
  the 0.37 the machine counted. The same share of the production box's
  1.2 vCPUs at 900 playing is about 0.2 of a vCPU.
- Every part of the table (seats, trick, hand, bid keys, score sheet,
  steps, pause, the deal) is server-drawn today and would be written
  again in JavaScript, with the rules for what is tappable in two places.
- A game sends a phone about 0.5 MB as it is.

## Where the CPU goes instead

The load test of 2026-12-11 found the production box showing 0.2 vCPUs
of app time at 100 players and noted that the VM keeps idle schedulers
spinning. This measures it.

The released image (v2.0.1.63) ran on the laptop held to 4 schedulers on
the 4 hyperthreads of 2 cores, the shape of the Contabo box's 4 vCPUs.
`python/load_test.py --mode four --country ''` seated tables of four
(players the site does not record, which still send their batches). CPU
is the container's cgroup time over 75 s. The split is the VM's own
microstate accounting (`:msacc`, 30 s): "work" is running Erlang code,
garbage collection and I/O; "spinning" is its `other` state, a scheduler
with nothing to do looping for a while before it sleeps, so that the
next message finds it awake.

| Players | VM flags | Container CPU, cores | VM work | VM spinning | Tap, typical / slowest 5% | Batch, typical / slowest 5% |
| --- | --- | --- | --- | --- | --- | --- |
| 400 | default | 0.31 | | | 0 / 1 ms | 2 / 3 ms |
| 400 | no spinning | 0.15 | | | 0 / 1 ms | 2 / 3 ms |
| 600 | default | 0.37 | 0.17 | 0.21 | 0 / 1 ms | 2 / 3 ms |
| 600 | no spinning | 0.20 | 0.20 | 0.01 | 0 / 1 ms | 2 / 3 ms |

"No spinning" is `+sbwt none +sbwtdcpu none +sbwtdio none`, given to the
container as `ERL_AFLAGS`.

Reading it:

- **More than half of the CPU at these loads is spinning.** It does no
  work, and on a box whose 4 vCPUs are 2 cores it runs on the same cores
  the work needs.
- **The real work is about 0.3 ms of CPU a second for each seated
  player** on these cores: the table's redraw about a third of it, the
  rest the game itself, passing each view to its page, reading what the
  browsers send, and garbage collection (a sixth).
- **Spinning does not grow with the players** (0.31 → 0.37 cores from 400
  to 600 while the work grew by half), so it is a smaller share nearer
  the ceiling. The flags will not double what the box holds. How much
  they add there is not measured: one client process cannot seat enough
  players to fill two cores.
- Without the spinning the CPU figure follows the players, which is what
  `Website45sV3.Load` (capacity.md, "The limit is the machine") wants of
  it. Today part of what it reads is spinning.

**Switched on** in `rel/vm.args.eex` on 2026-12-11, at the owner's word,
so from the first release after v2.0.1.63. Two things follow:

- The capacity figures of 2026-12-11 were measured with the spinning.
  The same players will show less CPU on the box, so `Website45sV3.Load`
  calls the site full later than those figures say. Measured on the box
  the same evening with the flags live: the VM's schedulers were 15% at
  work, 0.7% spinning and 84% asleep at about 500 seated, and the site
  called itself full at about 1,200 scripted players where it had at
  about 800 (capacity.md, "v2.0.1.64 on the box").
- To run an image without them for a comparison, give the container
  `ERL_ZFLAGS="+sbwt medium +sbwtdcpu short +sbwtdio short"` (the VM's
  defaults; flags given last win).

The run, for next time (rootless podman cannot pin a container, so the
threads are pinned from outside once it is up):

    podman run -d --name ff-sbwt --cpus 4 --memory 8g -p 127.0.0.1:4030:4000 \
      -e ERL_AFLAGS="+sbwt none +sbwtdcpu none +sbwtdio none" ... <image>   # v2.0.1.63 and before
    for p in $(podman top ff-sbwt hpid | tail -n +2); do
      podman unshare taskset -a -cp 1-4 $p; done
    python python/load_test.py --url http://127.0.0.1:4030 --container ff-sbwt \
      --mode four --steps 150 --country '' --bench-container none \
      --settle 170 --measure 75
    podman exec ff-sbwt bin/website_45s_v3 rpc ':msacc.start(30_000); IO.inspect(:msacc.stats())'

`--steps` counts tables: 150 is 600 players. CPUs 1 to 4 are two cores'
hyperthreads on this laptop (`lscpu -e`). The script's `sched_util` reads
low (it is a share of eight scheduler threads multiplied by four); use
`:msacc` for the split.
