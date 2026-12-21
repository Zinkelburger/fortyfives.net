# Privacy plan (2026-12-03; revised after a Gemini review the same day; built on main the same day, not yet deployed)

fortyfives.net is a free, non-commercial hobby site for the card game 45s, run by one person in the US. It has no ads, no third-party trackers and sells no data. Traffic in the last 30 days: about 414 unique visitors (23 a day), 1,229 games and 75 registered accounts in total. Most visitors are from the US, with some from Canada and a few from Ireland and the UK.

Goal: be reasonably compliant with GDPR, the UK GDPR, ePrivacy and US state law **without showing players any cookie banner, consent prompt or notice**. The owner's firm requirement is that a visitor just plays.

Reviewers: please check the reasoning in "Approach", the open questions at the end, and anything missing.

## What the site collects today

| Data | Where | Kept for | Notes |
|---|---|---|---|
| Session cookie `_website_45s_v3_key` | browser | browser session | Signed. Holds the anonymous seat id (`:user_id`, a random UUID), the login token and a copy of the visitor id. Needed for play and login. |
| Remember-me cookie | browser | 60 days | Set at every sign-in (no box to tick since 2026-12-21), renewed weekly on a visit, deleted on log out. |
| Visitor cookie `ff_vid` | browser | 1 year | Random UUID, for analytics only (returning vs new visitors). `lib/website_45s_v3_web/visitor_id.ex`. |
| localStorage `ff_name`, replay speed, a page-restore flag | browser | until cleared | Preferences the user set. Never sent for tracking, except the guest name, which is shown at the table. |
| Accounts: email, username, password hash or Google id, confirmed-at | `users`, `users_tokens` | forever | No self-service deletion. |
| Site events: page views and actions (join queue, add bot, ...), with visitor id, seat id, browser family, OS, phone/desktop, viewport size, referrer host and route pattern | `site_events` | 365 days | No IP, no full URL. Rate-limited per network; the IP is used only for that and never stored. |
| Game logs: moves, usernames at the table (including guest names and bots) | `game_logs` | 365 days (event detail) | |
| Taps at the game table: what was tapped (the control, its text, the card), where on the screen, whether it did anything | `replays`, `replay_clicks` | 60 days, 2 GB cap | Game table only. A tapped control's text can be a display name. `assets/js/tap_log.mjs`. Until 2026-12-11 the table was also recorded with rrweb (`replay_chunks`, inputs masked); nothing records it now, and what was stored goes at 60 days. |
| Server logs, including client IPs and user agents (nginx access log and app logs) | journald on the host (Contabo VPS in Germany) | until 4 GB (currently 1.9 GB; nothing deleted since July 2026) | App log lines use user ids, not emails. |
| Copies of the server logs | owner's laptop | 400 days | Kept for security: the host was compromised once (2026-07). `scripts/pull-prod-logs.sh`. |
| Database backups (everything above) | owner's laptop (restic) | 52 weekly + 12 monthly snapshots (up to 1 year) | `scripts/pull-prod-backups.sh`. |

Processors: Contabo (hosting, Germany), Cloudflare (CDN/proxy, sees all requests), Amazon SES (transactional email: sign-up confirmation, password reset, email change), Google (sign-in with Google; Search Console sees only aggregate search data). There is no privacy policy page today.

## Approach

1. **No banner, so no consent.** Strictly necessary storage (the session cookie, remember-me at the user's request, user-set preferences) needs no consent anywhere under ePrivacy Art. 5(3). The analytics cookie and session recordings would need opt-in consent from visitors in the EU/EEA and UK. Instead of asking, **the site doesn't track those visitors at all.** Visitors elsewhere are tracked as now; US law has no general cookie-consent rule, and the CCPA/CPRA thresholds don't apply to a non-commercial site of this size.
2. **A privacy page** (`/privacy`, linked from the footer) meets the GDPR Art. 13 notice, CalOPPA (California's posted-policy law, if it applies to a free site) and Google's requirement for a privacy policy URL on the OAuth consent screen.
3. **Time limits on everything**, stated on the privacy page.
4. **Self-service account deletion**, plus an email address for any other request.

## Changes

### 1. Region gate: no tracking for European visitors

- New plug `Website45sV3Web.Region`, placed before `Website45sV3Web.VisitorId` in the `:browser` pipeline (`lib/website_45s_v3_web/router.ex`). It reads Cloudflare's `CF-IPCountry` header and sets `:track` in the session.
- **Not tracked:** EU 27, EEA (IS, LI, NO), UK, CH; the French overseas departments that carry their own codes (GP, MQ, GF, RE, YT, MF); the UK Crown Dependencies and Gibraltar (JE, GG, IM, GI). Also `XX` (unknown), `T1` (Tor) and a missing header, so the default is no tracking.
- For a visitor who isn't tracked:
  - `ff_vid` is not set, and an existing one is deleted (expired).
  - `site_events` are still written, under a random id made per page connection on the server (`a-<uuid>`) and never stored in the browser. Those events carry no seat id, guest name or username, so a visit can be followed within one page but not across visits.
  - Only what the server itself sees is kept for them: page views, joining and leaving the queue, adding bots, game views, abandons. What the browser would report is dropped: viewport, referrer and how the page was reached (connect params), `ClientEvents` (rules reading, client errors), `PageSignals` (hidden/shown, lobby taps) and the unload beacons. This keeps clear of reading the device for analytics (EDPB Guidelines 2/2023 on the scope of ePrivacy Art. 5(3)).
  - Counting: each such connection has its own id, so counting distinct ids would count each page view as a visitor. `Health` and `Insights` leave them out of everything about people (visitors, new and returning, the funnel, referrers, last pages, came back) and report their page views on their own (`SiteEvent.untracked?/1`). In SQL, leave them out with `visitor_id NOT LIKE 'a-%'`.
  - No tap log: `game_live.ex` computes `@log_taps` as false.
  - Play, accounts and everything else work the same, and the page shows nothing different.
- Review (Gemini): the per-connection id needs no consent under ePrivacy because nothing is stored on or read from the device, and without a seat id, name or IP it is anonymous data under GDPR.
- Verify before relying on it: Cloudflare's IP Geolocation setting is on, and the origin nginx (`/home/fortyfives/nginx/conf.d/site.conf`) passes `CF-IPCountry` through (proxy_pass forwards request headers by default). The direct-to-origin uptime check has no header and is simply not tracked.
- Gaps, accepted: VPN users and travelers are classified by IP location. The LiveView socket reads `:track` from the session, so a visitor whose location changes mid-session keeps the first answer until the session ends.
- Tests: plug unit tests for each case, and a LiveView test that a gated session sets no `ff_vid`, writes events only under a per-connection id with no seat id or name, and renders `data-record="false"`.
- Effect on analytics: in Search Console (2026-08-29 to 2026-11-28) Europe was about 6% of clicks (Ireland 42, UK 3, Italy 2, Spain 1, Netherlands 1 of 829), and Irish visitors mostly know a different game called 45. For those visitors the site loses session recordings and the link between visits (returning, retention). Within-visit events (where they stop, what they tap) stay. Visitors elsewhere are unchanged.

### 2. Privacy page

`/privacy` is a static page in the site's plain style, linked from the footer and the sign-up form. It lists, in short sentences:
- what is collected (the table above, in plain words) and why: accounts to play under a name; analytics and recordings to fix problems and improve the game; logs for security;
- the legal bases: contract (accounts), legitimate interests (security logs; analytics for visitors outside Europe);
- that visitors in Europe are not tracked;
- every retention period from section 4;
- the processors and that data is hosted in Germany;
- no ads, no selling or sharing of data;
- how to delete an account, and a contact email (a forwarding address on fortyfives.net; still to be chosen);
- the date of the last change.

Not a cookie banner, and not linked from inside the game screen.

### 3. Delete account

- In Settings: a "Delete account" button. Confirmation is the password, or for an account made with Google (whose password is random and never shown) the username.
- Deletes the `users` row; `users_tokens` cascade (`on_delete: :delete_all`). Logs the user out everywhere (broadcast disconnect on their live socket ids).
- Past games keep their seats, but the username is replaced with "Deleted player" in `game_logs.player_usernames`. The user's recordings are deleted, not renamed, because the rrweb snapshots show the name on the table itself. Deleting also clears `ff_name` from that browser's localStorage. Seat ids in `site_events` are random UUIDs not linked to the account, so they stay.
- The username becomes free to register again.
- Backups still hold the deleted account until the snapshot ages out (see section 4); the privacy page says so.

### 4. Retention

| Data | Now | Proposed |
|---|---|---|
| Host journald (server logs with IPs) | 4 GB cap only | add `MaxRetentionSec=90day` to `/etc/systemd/journald.conf.d/50-fortyfives.conf` via `deploy/contabo/host/apply.sh` |
| Laptop log copies | 400 days | 180 days (`scripts/pull-prod-logs.sh`). Review: 400 days of raw IPs is hard to defend; 180 is a common upper bound for routine security logs. |
| Database backups | up to 1 year | Decided 2026-12-04: `--keep-weekly 52 --keep-monthly 12`, so the page's "up to 1 year" holds; game recordings are kept for a year in the backups, not five. |
| `site_events` | 365 days | unchanged |
| `replays` | 60 days | unchanged |
| `game_logs` events | 365 days | unchanged |
| `ff_vid` | 1 year | unchanged (under the 13 months regulators commonly cite) |
| Accounts | forever | until deleted by the user. Accounts unused for 3 years could be deleted later; not in this plan. |

Storage of the copies: the laptop's /home is on a LUKS-encrypted disk. The restic repo itself has no password, so the privacy page may say the copies are kept on an encrypted disk, not that the backups are encrypted.

Sign in with Google is a redirect to Google's OAuth endpoint; the site's pages load no Google script, so Google sets nothing for a visitor who doesn't sign in.

## Not doing, and why

- **Treating the German server as a reason GDPR covers every visitor (review point, rejected):** GDPR Art. 3(1) is about the controller's establishment, and the controller is a person in the US with none in the EU. The EDPB's guidelines on territorial scope (3/2018) say that using a processor in the EU does not by itself bring a non-EU controller's processing under GDPR. US visitors are served by Cloudflare's US edges.

- **Cookie banner or consent prompt:** the owner's requirement. Covered by not tracking European visitors.
- **Data protection officer:** not required (Art. 37: no large-scale monitoring or special-category data).
- **EU representative:** Art. 27(2) exempts occasional, low-risk processing that isn't large-scale. After the region gate, European visitors' data is limited to accounts and security logs.
- **Records of processing:** Art. 30(5) small-organization exemption. Also, this document serves as one.
- **Data agreements with Contabo, Cloudflare, AWS and Google:** each includes a DPA in its standard terms.

## Order of work

1. Region gate with tests. Check locally with the header set by hand.
2. Delete account with tests.
3. Privacy page and footer link. `/privacy` must load without signing in before its URL goes on the Google OAuth consent screen.
4. Deploy (blue/green via `deploy/contabo/release.sh`), then confirm on prod: a request with no `CF-IPCountry` and one through a European exit get no `ff_vid` and no events.
5. Host journald retention via `apply.sh`; laptop backup retention in `pull-prod-backups.sh`.
6. Add the privacy URL to the Google OAuth consent screen.

## Questions put to the first review (answered)

1. Is skipping analytics and recordings for EU/EEA/UK/CH visitors (no ePrivacy storage, no monitoring) enough to avoid needing consent, given that strictly necessary cookies stay?
2. Is the random per-connection id for European page counts (the option in section 1) acceptable without consent?
3. Are server logs with IPs for European visitors fine under legitimate interests (security) at 90 days on the host and 400 days on the laptop?
4. Does the list of countries miss anything, and is treating unknown/Tor/missing as not tracked the right default?
5. Is anything here an over-reach for a non-commercial site, or is anything missing (for example Canada's PIPEDA, which covers commercial activity)?
