# What a table costs: redraws and recordings (2026-12-11)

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
- **A recording is 87% page changes and 3% taps and mouse.** A third of the
  page changes were the copies the page makes to animate a card's glide
  and a phase's fade. They are no longer recorded: playback never showed
  their motion anyway.
- **The first batch of every recording is about 215 KB, 186 KB of it the
  site's stylesheet.** Left as it is; the choice is described below.
- **About half of the CPU the load test measured is the Erlang VM
  spinning while it waits for work.** With three VM flags the same 600
  players cost 0.20 cores instead of 0.37, with the same response times.
  The flags are in the release since 2026-12-11 (`rel/vm.args.eex`); see
  "Where the CPU goes instead".

## Recordings

### What is in one

Three recordings from the dev database (the e2e test players, so moves
come faster than people make them; the makeup is the same), by kind of
rrweb event:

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

In production the average recording is 927 KB decoded in 33 batches (28 KB
a batch), stored as 148 KB gzipped (the 14 days to 2026-12-02,
capacity.md). A phone uploads the decoded size.

### What was changed

The two layers of copies (`.card-motion-layer`, `.phase-ghosts`) are named
in the recorder's `blockSelector` (`assets/js/session_recorder.mjs`,
`UNRECORDED`). rrweb then records each layer as one empty box and nothing
inside it.

- Nothing is lost on playback. The copies move by the Web Animations API,
  which rrweb does not record: a recorded copy only sat still where it
  started until it was removed. The table under the copies is recorded as
  before, so a card still appears in the trick and leaves the hand.
- The empty box keeps its class and nothing else, so `.card-motion-layer`
  has its place in `app.css` (the layer set it by inline style alone);
  without that the box would sit in the page's flow under the table.
- Checked by recording a solo game in Chrome and playing it in
  `/admin/replays/:id`: the table never moves, the boxes are fixed and
  empty, no console errors. In that recording the two layers were 7% of
  the added elements' bytes (they were 32%).
- `assets/test/session_recorder.test.mjs` fails if either layer is
  renamed without the recorder being told.

### Left alone

- **The stylesheet in the first batch (186 KB of 215 KB).** rrweb copies
  every stylesheet into the recording so that playback looks as the page
  did that day. With `inlineStylesheet: false` it would keep only the
  link, and old recordings would play with whatever the stylesheet is on
  the day they are watched (or unstyled, once that file is gone from the
  image). It is about a fifth of what an average recording uploads, and
  gzip brings it down to about 30 KB stored. Worth doing only together
  with keeping each release's stylesheet somewhere the player can load it.
- **The rest of the page changes** are the table really changing: a card
  into the trick, a bid under a name, the score sheet built for each
  hand's results.
- **Recording under load.** Since 2026-12-11 pages opened on a half-full
  server do not record and recordings stop at three quarters
  (capacity.md), so recording no longer sets the box's ceiling. What a
  smaller recording buys is more games inside the day's 150 MB and the
  2 GB kept, and less upload from phones.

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
  calls the site full later than those figures say. One run on the
  production box at the ceiling, with the flags, is still owed.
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
