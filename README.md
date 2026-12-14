# Fortyfives.net
A website for the card game 45s. <https://fortyfives.net>

## Local development

Prerequisites:

- Elixir 1.20 and Erlang/OTP 29 — the exact versions are pinned in
  `.tool-versions` (`asdf install` or `mise install` picks them up).
  Erlang is built from source and needs the curses headers
  (`ncurses-devel` on Fedora, `libncurses-dev` on Debian/Ubuntu).
- SQLite is embedded through `ecto_sqlite3`; no database server is needed.
  Development uses `priv/dev.db`; override with `DATABASE_PATH`. Tests use
  `priv/test${MIX_TEST_PARTITION}.db`.

```sh
mix setup        # deps, database, migrations, JS/CSS toolchain
mix phx.server   # http://localhost:4000
mix test
```

Set `MIX_TEST_PARTITION=<name>` to give a test run its own database when
several test runs share one checkout. Database tests run sequentially.

### Selenium bots

`python/` holds end-to-end bots that drive the real site in headless Chrome.
`wait_play.py` checks that the queue page loads and join/leave works;
`tbot.py` plays a whole game, and `TBOT_SCENARIO` picks how it gets there
(see the docstring at the top of `tbot.py`). `run_e2e.sh` runs every scenario
at once, which is what CI does:

- four bots fill a table from the public queue;
- a host creates a private lobby, a guest joins by link, the host fills the
  last seats with server bots, and the guest leaves mid-game and comes back
  through "Rejoin Game";
- a player fills a private lobby with bots, then abandons the game and
  checks that the seat is released.

They need Chrome; Selenium Manager finds a matching `chromedriver` (set
`CHROMEDRIVER` to use a specific one).

```sh
python3 -m venv .venv && source .venv/bin/activate
pip install -r python/requirements.txt

mix phx.server                       # in another terminal
python python/wait_play.py           # smoke check
python/run_e2e.sh                    # all scenarios, ~4 minutes
```

`APP_BASE_URL` (default `http://localhost:4000/play`) points the bots at
another server. Each bot logs to `tbot_<name>.log`, and failing bots write
a screenshot and page source to `artifacts/` (`TBOT_ARTIFACT_DIR`). The app
rate-limits bot spawns per network (30 per 10 minutes in prod; dev and test
lift the limit), so a run against a deployed server counts toward it.

### UI check

`.github/workflows/ui-check.yml` guards against accidental visual changes.
On every push and PR it builds this commit and the one before it, then runs
`python/ui_check.py` against both (key pages at desktop, 390px and 320px phone
width):

- **Layout invariants fail the build:** header height, logo size, no
  sideways scrolling, queue buttons sharing one font and size, and the action
  button colours. If you change one of these on purpose, update the
  expected value in `ui_check.py` in the same commit.
- **Screenshot diffs only warn:** `python/ui_diff.py` lists the pages that
  look different in the job summary, and the `ui-screenshots` artifact has
  before | after | changed-pixels images for each one.

Locally, against a running server:

```sh
python python/ui_check.py --url http://localhost:4000 --out /tmp/ui/new --check
```

The Selenium workflow also plays a complete four-player private game using
`python/mobile_check.py`. It checks ten portrait, landscape, tablet, and desktop
viewports, every card in the eight-card discard, selection limits, keyboard
activation, rotation, score/rules dialogs during live updates, reconnecting,
and returning to the lobby. Card and control bounds and hit tests catch clipping
or overlapping controls. Screenshots keep the requested viewport height.

Run against a local/test instance (it creates four temporary guest sessions):

```sh
python python/mobile_check.py --url http://localhost:4000 --out /tmp/ui/game
node --test assets/test/*.test.mjs
```

See [the mobile plan](docs/mobile-first-plan.md) and
[implementation validation](docs/mobile-first-validation.md) for design decisions,
screenshots, and device coverage.

## Quality checks

CI runs these; run them locally before pushing:

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix credo --strict
mix sobelow
mix test --cover
```

### Dependency maintenance

Dependabot version updates, security update PRs, and alerts are disabled for
this repository. Keep `.github/dependabot.yml` absent and leave both Dependabot
security settings disabled in GitHub. The Security Audit workflow still checks
Hex and Python dependencies on pushes and pull requests.

Update and audit dependencies manually:

```sh
mix deps.update --all
mix hex.outdated --all
mix hex.audit
mix deps.audit
python3 -m venv /tmp/fortyfives-dependency-tools
/tmp/fortyfives-dependency-tools/bin/pip install pip-tools pip-audit
/tmp/fortyfives-dependency-tools/bin/pip-compile --upgrade --strip-extras --output-file=python/requirements.txt python/requirements.in
/tmp/fortyfives-dependency-tools/bin/pip-audit -r python/requirements.txt
mix assets.build
```

Run the quality checks above after upgrades. Asset compiler versions live in
`config/config.exs`; GitHub Actions and container images are pinned separately.
Tailwind 4 officially targets Safari 16.4+, Chrome 111+ and Firefox 128+. The site
uses few utilities and its own stylesheet, so check `python/ui_check.py` after upgrades.
Elixir/OTP upgrades must keep `.tool-versions`, CI, and both Dockerfiles aligned.

## Deploying

1. Copy `.env.example` to `.env` and replace every `CHANGE_ME` value.
2. Generate `SECRET_KEY_BASE` with `mix phx.gen.secret`.
3. Set `APP_IMAGE` to the immutable digest printed by the release build.
4. Start the TLS-terminating stack:

   `docker compose -f docker-compose-nginx.yml up -d`

Do not commit `.env`. The database is intentionally not published on a host
port. First-time setup (database volume, TLS certificate, backups, rollback)
is documented in [docs/deploy.md](docs/deploy.md).

How many players the production box carries, the caps that follow from it
and the load test behind them are in [docs/capacity.md](docs/capacity.md).
What one seated player costs the server (the table's redraw, a session
recording, the VM's idle spinning) and the benchmark for it are in
[docs/table-redraw.md](docs/table-redraw.md).
Why a friend table seats only a page somebody is looking at (Meta's link
checker took a seat once), and how to check that it holds, is in
[docs/link-checkers.md](docs/link-checkers.md).

For local app-only access, `docker-compose.yml` binds the Phoenix port to
`127.0.0.1`; place a TLS reverse proxy in front before exposing it publicly.

## Gameplay analytics

Two things are recorded, both first-party and both bounded:

- **Game event logs** – every deal, bid, discard, card, trick, score, idle
  timeout, disconnect and abandonment, with millisecond timing and whether a
  bot or a human acted. Kept by `GameController`, written gzipped to
  `game_logs.events` when the game ends (2–3 KB per game). The summary columns
  (`ended`, `winner`, `hands`, scores, `duration_ms`, `human_count`) are
  plain and queryable.
- **Taps at the table** – the game page describes each tap (what it landed
  on, its text or card, where on the screen, whether it did anything) and
  sends them in small batches over the LiveView socket
  (`assets/js/tap_log.mjs`); they are stored in `replays` (one row for a
  seat at a table, with its device and screen size) and `replay_clicks`.
  About 100 taps and 20 KB for a whole game. Only `/game/:id` is logged,
  and never an IP address or account: a tap log is tied to the game and the
  anonymous seat id. `REPLAY_RECORDING=false` switches it off.

Until 2026-12-11 the page was also recorded as a film with
[rrweb](https://github.com/rrweb-io/rrweb), about 1.3 MB a game from the
browser. Nothing but the admin player read it, so nothing records it now
([docs/table-redraw.md](docs/table-redraw.md)); the names `replays` and
`REPLAY_RECORDING` are from then.

Retention (`config :website_45s_v3, Website45sV3.Analytics`): tap logs (and
the recordings stored before 2026-12-11) are deleted after 60 days or once
total storage passes 2 GB (oldest first); event logs are dropped after a
year, keeping the summary row. The `Website45sV3.Analytics.Pruner` process
applies this daily.

`/admin` (user ids listed in `ADMIN_USER_IDS`) lists games and shows each
game's timeline merged with its taps (the text meant for reading or for
handing to a model). A recording from before 2026-12-11 still plays at
`/admin/replays/:id` with rrweb-player until it expires.

## Analysis board

`/analysis` plays any variant against bots: the partnership game, or
cutthroat for 2–6 players. In Analysis mode every choice shows the trained
network's expected points; Play mode hides them until the game ends. Players
can step back through a game, show every hand, move for every seat, deal any
cards (the deal editor), and review each decision on a graph with
lichess-style marks. Moves form a tree like a chess analysis board's: a
different move from an earlier position is a variation beside the game (the
bots play it on to your next decision), shown under the move it replaces;
right-click or long-press a move to promote it, make it the mainline or
delete it, and ↑/↓ switch lines. The whole tree lives in the URL (`?g=`), so
links reload and share; nothing is stored. Live tables keep the site bot.

- `lib/website_45s_v3/analysis/` — a pure, replayable engine for every
  variant (`Engine`), the move tree (`Tree`), the URL format (`Codec`), the
  site bot's rules
  (`Heuristic`) and the networks (`Net`, `TeamPolicy`, `CtPolicy`,
  `Advisor`).
- `<variant>.bin` weights — trained in the private Frank-45s-Opus repo and
  not in git here. Copy them into `priv/analysis/` (or point
  `ANALYSIS_WEIGHTS_DIR` at a folder that has them):
  `approaches/dmc/hidden_play5.bin` → `team4.bin`,
  `approaches/cutthroat/best_<n>p.bin` → `ct<n>.bin` (the nets trained
  with other bidders' suits hidden, 4 and 5 Dec 2026; older weights are
  for a game the board no longer plays). A variant without a
  file plays with the site bot and no hints, and the tests that need it are
  skipped.
- The nets run in the browser, not on the server (since 2 Dec 2026): the
  board sends each position's network inputs (`Advisor.plan/2`) and
  `assets/js/analysis_net.mjs` sends back the values. The browser fetches a
  variant's file from `/analysis/weights/<variant>-<hash>.bin`, so the weights
  are public.
- `test/fixtures/analysis/` — hands and decisions recorded from the research
  engine, which the tests replay exactly. Regenerate them with
  `tools/elixir_vectors.sh` in that repo after new weights are copied in.

Please see [structure.md](structure.md) to see the website's structure

# Resources Used
https://github.com/SportsDAO/playing-card/tree/master
He doesn't have a license on his cards

https://github.com/vcjhwebdev/blackjack
This is the red back of the cards. It also has no license.
