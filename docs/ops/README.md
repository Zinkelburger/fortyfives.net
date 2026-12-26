# Ops reference

How to look at production read-only. Host setup, deploys and alerts are in
[deploy/contabo/README.md](../../deploy/contabo/README.md); open post-release
checks and normal numbers are in [watches.json](watches.json).

Production: Contabo VPS `ssh twic-vps` (root, key auth; also hosts the chess
"twic" API). Compose project `/home/fortyfives`. Blue/green app slots; the live
one is named in `nginx/slot/live.conf` (`# live=X draining=Y`). SQLite at
`$DATABASE_PATH` inside the live container. Host clock is Europe/Berlin.

## scripts/ff

Every prod question goes through `scripts/ff`: it finds the live slot, opens
the database read-only, aggregates on the server and keeps client IPs and
emails out of its output. If `scripts/ff --help` differs from this table, the
script is right; fix the table.

| Command | Use |
|---|---|
| `ff check` | **Start here.** Verdict, what people did, what to fix, what to look at, what is harmless, and whether the logs and database can be trusted. Its text can be passed on as it stands. |
| `ff trace <anything>` | A game id, table code, link, visitor id, player id or player name: works out which and runs `game`, `lobby` or `visitor`. |
| `ff people --since 24h` | One row a person: games, own moves, how the games ended. |
| `ff explain <word>` | What a label or a pasted log line means (no word: all of them). |
| `ff schema` | Tables and columns, for `ff sql`. |
| `ff state` | Live/draining slot, image, active games/seated, host health, unshipped commits. |
| `ff brief --since-release` | Every figure behind the check, and the release watches. |
| `ff brief --since 24h` / `--since 7d` | Same for a fixed window. |
| `ff security` | What changed on the host: SSH keys, accounts, ports, units, cron, logins, containers, updates. Exit 1 = findings to review. |
| `ff game <game_id>` | One game: seats, humans vs bots, hands, pauses, taps, how it ended. |
| `ff lobby <CODE or lobby8>` | One friend table: who joined/left, games, Next game taps. |
| `ff visitor <id or name>` | One person's pages, games, taps and player-id changes. |
| `ff sql "SELECT …"` | Read-only SQL on the live DB (SQLite syntax; in place, a file, or stdin). |
| `ff logs` | App/nginx journal lines for a window (UTC handled for you). |
| `ff nginx hits <path>` | Request counts by path/status/agent, IPs aggregated away. |
| `ff since <vX or duration>` | Print the exact UTC ISO start of a release or duration. |
| `ff local sync` | Restore the newest laptop backup from `~/Backups/fortyfives.net/` for offline work. |
| `--local` | Run any query command against that local copy instead of prod. |

Laptop copies (no prod access needed): restic repo
`~/Backups/fortyfives.net/restic` (daily DB, `--insecure-no-password`) and
`~/Backups/fortyfives.net/logs/journal-*.jsonl.gz` (daily journal pull). Both
are only as fresh as the last day the laptop was on. Every `--local` command
says where its copies end (`local copy: database to …, journal to …`) and
warns when the window asked for runs past them: what came later is missing,
not zero. For a closed window the local and prod reports match line for line,
except host status and the address hashes (a different key on each machine).

Never: hardcode `fortyfives-web-blue-1`/`-green-1`, copy throwaway scripts into
a container, pull raw IPs or emails into a report, read `/proc/*/cmdline`.

## Can the data be trusted?

The verdict is `WORKING`, `BROKEN` (something to fix for players) or `DATA FAULT`
(only the logs or records are wrong).

Every `check` and `brief` tests its own sources (`scripts/ff_lib/integrity.py`)
and says so: were the log lines understood, do the clocks agree (app, nginx,
host, laptop), is the journal missing a stretch, do the log and the database
tell of the same games and queue joins, does each saved game agree with
itself, does any row have a time no window finds. `bad` means the figures it
names are unknown, not zero. It exists because on 2026-12-19 the app's log
format changed and the brief went on saying "0 errors" of lines it had not read.

When you change what the app logs or stores, change the reader with it:
`journal.py` (log lines), `events.py` (game events), `integrity.py`
(`KNOWN_SITE_EVENTS`, `KNOWN_EVENTS`), and `findings.py` (`GLOSSARY`,
`KNOWN_LINES`: what a new warning means).

`test/scripts/test_ff_faults.py` plants 14 faults in a made-up day and checks
that each is found and that an ordinary day is silent. `test/scripts/ff_exam.py`
makes the same days into an exam for a weak language model. Found a fault that
`ff check` missed? Plant it in `test/scripts/ops_world.py` first.

## Tables

| Table | Columns that matter | Notes |
|---|---|---|
| `site_events` | `name`, `visitor_id`, `player_id`, `game_name`, `path`, `data` (JSON), `device`, `browser`, `os`, `referrer`, `viewport_w/h`, `inserted_at` | Since 2026-09-23. `path` is the route pattern, never an id. `visitor_id` = 1-year `ff_vid` cookie; `a-…` = untracked. |
| `game_logs` | `game_name`, `player_usernames`, `human_count`, `queue` (public/private), `lobby` (8 chars), `variant`, `ended`, `winner`, `team1_score`, `team2_score`, `hands`, `duration_ms`, `events` (gzip JSON), `inserted_at` | One row per game, written at its end (`inserted_at` = end, which includes the wait on the final scores). `ended = 'abandoned'` is every game nobody won. `player_usernames` includes Bot1-5, AnonymousN. `variant` is the game played (`ct2`, `ct3`, `team4`, `ct4`, `ct5`, `team6`, `ct6`; NULL before it was recorded = `team4`); with more than two sides the two score columns are teams 1 and 2 only, the timeline has all. |
| `replays` / `replay_clicks` | `replays.player_id`, `game_name`, `device`; `replay_clicks.replay_id`, `at_ms`, `data` | One replay per seat; clicks = game-page taps with screen positions (since v2.0.1.64). Kept 60 days. |
| `table_codes` | `code` (PK), `last_used_at`, `variant` | 4-letter friend-table codes; reopen for 30 days, with the game they played (NULL = `team4`). |
| `users` | `username`, `google_uid`, `confirmed_at`, `inserted_at` | `google_uid` set = Google sign-up. Never select `email`. |
| `users_tokens` | `user_id`, `context`, `inserted_at` | Confirm tokens kept for confirmed accounts since v2.0.1.63. Never select `token`/`sent_to`. |

Site event names worth knowing: `page_view`, `game_view`, `page_leave`,
`page_exit`, `queue_join` (`data.from`), `queue_leave` (`data.reason`
explicit/disconnect), `bot_added`, `abandon`, `private_created`, `next_game`,
`start_now`, `partners_changed`, `tap` (lobby only, `dead`), `refused`,
`client_error`, `signup_error`, `seat_held`, `rules_read`, `code_typed` (a tap
on Join under "enter a friend's code": `data.typed`, `data.result`; since the
release after v2.0.1.74, not for untracked visitors).

Game events (`GameEvents.decode/1` → `{:ok, %{"events" => [...]}}`): each has
`e` and `t` (ms from start). `score` with `win` set marks the winning hand:
win time = `inserted_at - (duration_ms - t)`. `pause`/`unpause` carry
`empty: true` (everyone gone), `away: true` (friend left) or `p` (who tapped).
`abandon` in phase `Final Scoring` is "Back to lobby": the game was over.
`leave` is when the server noticed, up to 60 s after the page went. Since the
release after v2.0.1.74: `end.r` says why (`pause_ran_out`, `shutdown`,
`lifetime`, `deserted`, `unattended`, `left_to_bots`, `next_game`; before it
always `normal`), `idle.why` is `idle` / `held` / `away`, an away `unpause.why`
is `back` / `left`, and `sit` names who took whose seat.

## Query gotchas

- `site_events.inserted_at` uses a `T`: compare with
  `strftime('%Y-%m-%dT%H:%M:%S', …)`, never `datetime()` (joins return 0).
- People = distinct `visitor_id NOT LIKE 'a-%'`.
- `game_logs.ended` is `finished` / `abandoned` / `crash` (NULL before ~2026-09-21).
- Skip `empty` pauses with `t < 5000`: every game logs one while the page loads.
- `journalctl`: `--since`/`--until` are Berlin time unless the string ends in
  ` UTC`; `--utc` only changes the display. Tags `fortyfives-web-blue-1`,
  `-green-1`, `fortyfives-nginx-1`, `-certbot-1`, `-db_backup-1`. Journal starts
  2026-11-09 20:33Z (earlier logs were wiped per deploy).
- App log `Queue: <id8>` / `Private lobby <lobby8>`: id8 is the first 8 chars
  of `site_events.player_id`; lobby8 matches `game_logs.lobby` and `data.lobby`.
- nginx logs a websocket's `101` when it closes: that time is the disconnect.
  Access format `ff` drops query strings (`?-`) and account-link tokens.
  Cloudflare's real client IP is the last quoted field: aggregate, never print.
- `client_error` after 2026-12-08 16:31 UTC (v2.0.1.55) is a real script error.
- `Insights.report/1` has no end date and returns a map; `Health.text(days: N)`
  is the daily summary (also logged as `Daily health:`).

## Not a real person

| Looks like | Is |
|---|---|
| `cannot join game` ~1 s after a player's own load, Chrome on Android, no cookies | `Google-Read-Aloud` fetcher |
| `facebookexternalhit`; phone browser from Meta's ranges, referrer `http://m.facebook.com`, no taps, ~30 s on a table link | Meta's link checker (held since v2.0.1.65: "no seat (checker)") |
| Game with 0 human moves and no site events at its start | headless release check |
| `tbot` / Selenium runs | headless: no site events |
| One path probed hundreds of times in a minute, 429s | scanner (`.env` etc.) |

Count a friend-table human only if they have taps or moves of their own
(European visitors' taps are not recorded). Known test tables/games
are listed in `watches.json` under `known_test_artifacts`.

## Releases

- `deploy/contabo/release.sh status | tag | deploy vX | finish vX | rollback vX | restart`
  (details in the host README). Only when the owner says ship now.
- Each release writes `docs/releases/vX.md` with exact start/live/stop times
  (UTC) and the image digest: use those times as the window for `ff brief`.
- Quietest half hour: 07:00-07:30 UTC. Quiet reboot timer 07:15 UTC.

## Backup restore drill (worked 2026-12-04)

1. `restic -r ~/Backups/fortyfives.net/restic --insecure-no-password restore latest --target <scratch>`
2. `sqlite3 <db> 'PRAGMA integrity_check'`
3. Copy the db into a chmod-777 scratch dir; `podman run -v <dir>:/data:Z -e DATABASE_PATH=/data/fortyfives.db
   -e SECRET_KEY_BASE=<96 chars> -e PHX_HOST=localhost -e AWS_ACCESS_KEY_ID=x -e AWS_SECRET_ACCESS_KEY=x
   -e GOOGLE_CLIENT_ID=x -e GOOGLE_CLIENT_SECRET=x -e REPLAY_RECORDING=off <image>`
4. `curl -H 'Host: 127.0.0.1'` (skips the HTTPS redirect). Image migrates on boot; `/healthz/auth` fails on the dummy Google client, expected.
5. Delete every restored copy afterwards (real user data).

## Email, alerts, sign-in

- Email: Bamboo + Amazon SES us-east-1, from `noreply@fortyfives.net`, IAM user
  `email_contabo` (send-only). Sends only sign-up confirmation, password reset,
  email change. Failure logs `Could not send confirmation email`.
- Host alerts mail the owner only on problems: `fortyfives-watch` (app
  `[error]`, nginx 5xx, unhealthy container), daily `fortyfives-host-check`,
  login alert for a new SSH source address. No summary emails.
- Turnstile is OFF in prod by choice (`TURNSTILE_ENABLED=false`); rate limits
  always apply. Live sign-in check workflow stays disabled by choice.
- Explained incidents (do not re-investigate): see `explained_incidents` in
  `watches.json`.
