# fortyfives.net

Online 45s card game. Elixir/Phoenix LiveView, SQLite (prod since late Sep 2026), one Contabo VPS
(`ssh twic-vps`, "the contabo") behind Cloudflare + nginx. Blue/green app slots (`web-blue` / `web-green`,
only the live one runs). Release records: `docs/releases/vX.md`. Host files: `deploy/contabo/`.

## Production: checks, logs, data

Use `scripts/ff` for every prod question; start with `scripts/ff check`. Ops reference: `docs/ops/README.md`.
Open release watches and baselines: `docs/ops/watches.json`. Playbook: `.claude/skills/prod-check/SKILL.md`
(health / "what happened") and `.claude/skills/prod-incident/SKILL.md` (one game, table, player).

| Need | Command |
|---|---|
| Is anything wrong? (reasons, what is harmless, can the data be trusted) | `scripts/ff check` · `--since-release` · `--since 7d` |
| One game / table / person / player id / name | `scripts/ff trace <whatever you have>` |
| Who played, how many games | `scripts/ff people --since 24h` |
| What a label or log line means | `scripts/ff explain closed_game` |
| The figures behind the check, release watches | `scripts/ff brief --since-release` |
| Host security: what changed | `scripts/ff security` (`bigman brief` on the host) |
| Read-only SQL, app logs, nginx | `scripts/ff sql "SELECT …"` (`ff schema`) · `scripts/ff logs` · `scripts/ff nginx hits` |
| Work offline from laptop backups | `scripts/ff local sync`, then `--local` |

Never:
- hardcode `fortyfives-web-blue-1` / `-green-1` (the live slot changes every deploy; `ff` resolves it);
- `scp` / `docker cp` throwaway scripts into prod;
- pull raw client IPs or emails into context or reports (aggregate on the server);
- read `/proc/*/cmdline` on the host;
- `pkill -f PATTERN` inside an ssh command (kills its own shell; use `[p]attern`).

## Query gotchas

| Trap | Rule |
|---|---|
| `site_events.inserted_at` has a `T` separator | compare with `strftime('%Y-%m-%dT%H:%M:%S', …)`, not `datetime()`, or joins return 0 |
| `visitor_id LIKE 'a-%'` | untracked visitor, new id per page view: exclude when counting people |
| `journalctl --since/--until` | read in host Berlin time unless the string ends in ` UTC`; always pass `--utc` too |
| `empty` pause at t≈7 ms in every game | page still loading: skip `pause` events with `t < 5000` |
| `game_logs.ended` | string `finished` / `abandoned` / `crash` (NULL before ~2026-09-21), not 0/1. `abandoned` = nobody won, not "pressed Abandon": `ff game` says why |
| `abandon` site event or game event | with phase `Final Scoring` it is "Back to lobby" after the game (85% of them): not a quitter |
| `queue = 'public'` | includes one-tap games against bots; look at `human_count` |
| 0 taps on a game | none are recorded for European visitors: their own moves prove a person |
| nginx websocket `101` line | logged at close: its timestamp is the disconnect |
| `GameEvents.decode/1` | `{:ok, %{"events" => [...]}}` (gzip JSON), not a list |
| Log `Queue: <id8>` | first 8 chars of `site_events.player_id`, not `visitor_id`; match by timestamp |
| `cannot join game` ~1 s after a load | `Google-Read-Aloud` fetcher, harmless |
| `m.facebook.com` referrer, no taps | Meta's link checker, not a guest |

## Owner rules (non-negotiable)

- **Commit straight to main.** No worktrees, feature branches or PRs. Commit only your own files.
- **Commit, don't ship.** Tag/deploy only when the owner says "ship now"; then `deploy/contabo/release.sh`
  (`status`, `tag`, `deploy vX`, `finish vX`). New migrations need `--migrations-ok`.
- **Local dev:** one server on :4010 (`PORT=4010 mix phx.server`); non-interactive shells need
  `PATH=$HOME/.local/share/mise/shims:$PATH`. Never edit `config/*.exs` under the running server.
- **Live tests: bots only** (`/play?start=bots` or a friend table). Never join the public queue.
- **UI copy terse:** real 45s terms and numbers; no explanatory or AI-sounding text.
- **Privacy:** no cookie banner, ever; EU visitors silently untracked; no raw IPs in reports.
- **Ops scope:** lead with usage and player experience. No outage/uptime-monitoring work.
  Emails only when something is wrong (no summaries). Backups stay laptop-only (no cloud bucket).
- Old secrets in git history are test credentials: do not flag them.

## Local commands

```sh
export PATH=$HOME/.local/share/mise/shims:$PATH
mix test                                   # unit/LiveView tests
python3 test/scripts/test_ff.py && python3 test/scripts/test_ff_faults.py   # scripts/ff
PORT=4010 setsid nohup mix phx.server > tmp/dev-4010.log &   # after mix.lock changes, restart it
python python/solo_check.py --url http://localhost:4010     # browser checks live in python/
```

## Where things are

| Path | What |
|---|---|
| `lib/website_45s_v3/game/` | game server, `game_log.ex`, `game_events.ex` |
| `lib/website_45s_v3/analytics/` | `health.ex`, `insights.ex`, site events, replays |
| `lib/website_45s_v3_web/` | LiveViews, layouts, hooks |
| `deploy/contabo/` | host copies, `release.sh`, `slots.sh`, `check-drift.sh`, host README |
| `docs/` | `ops/`, `releases/`, `capacity.md`, `link-checkers.md`, `table-redraw.md` |
| `python/` | Selenium checks (`solo_check`, `private_table_check`, `link_checker_check`, `auth_e2e`) |
