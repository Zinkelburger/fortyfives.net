---
name: prod-incident
description: Trace one specific thing in fortyfives.net production. Use when the user names a table code (e.g. QTRH), lobby tag, game id, player or username, pastes a bug report, or asks "was this person confused?" / "what happened at that table?".
---

# prod-incident

Reconstructs one game, table or person from production data and gives a
verdict. Reference: `docs/ops/README.md`. Explained incidents and test
artifacts: `docs/ops/watches.json`.

Only `scripts/ff`. No raw ssh, no hardcoded slot names, no scripts copied into
prod, no raw IPs or emails in context or output.

## 1. Find it

| Given | Start with |
|---|---|
| 4-letter code or 8-char lobby tag | `scripts/ff lobby <CODE>` |
| game id | `scripts/ff game <id>` |
| visitor id / player id / username | `scripts/ff visitor <id>` |
| bug report with a time | `scripts/ff logs` for that window (UTC), then the ids it names |

If it is in `explained_incidents` or `known_test_artifacts`, say so and stop.

## 2. Build the timeline

One UTC timeline, second resolution, merging:
- lobby: created / joined / left / dropped / "no seat (checker)";
- game: start, each hand, bids, pauses (`empty`, `away`, who resumed), score
  with `win`, end and how;
- each person: page views, `game_view`, taps (`replay_clicks`, dead taps),
  `page_leave`/`page_exit`, `next_game`/`start_now`, Abandon;
- nginx: websocket `101` lines (logged at disconnect), refusals, 5xx.

Use `ff game` / `ff visitor` again for every other id the timeline brings in.

## 3. Check the code

For each step that looks odd (a pause that did not end, a seat a bot took, a
refused join, a button that did nothing), find the Elixir branch that produced
it and confirm the timeline matches it, or name the bug.

## 4. Real person or not

| Signal | Verdict |
|---|---|
| taps, varied timing, plays cards | person |
| `m.facebook.com` referrer / `facebookexternalhit` same second, no taps | Meta link checker |
| `cannot join game` ~1 s after the player's own load, no cookies | Google Read-Aloud |
| 0 human moves, no site events at start | headless check |

## 5. Verdict

- One or two sentences: what happened and why.
- Timeline: the 5-15 lines that matter.
- **Verified** (in logs/DB) vs **inferred** (timing, guesses about intent) vs
  **unseen** (what the data cannot show).
- At most one fix or follow-up, if the cause is a bug.

Offer to add an `explained_incidents` entry to `docs/ops/watches.json` if this
is likely to come up again.
