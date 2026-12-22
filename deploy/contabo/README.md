# Production host (Contabo)

What runs fortyfives.net today, copied from the host so it can be rebuilt.
`docs/deploy.md` describes the repo's own stack (`docker-compose-nginx.yml`,
`nginx.conf`); production predates it and has not been moved over, so the
files here are the ones that matter for the live site.

Check that this directory still matches the host:

```sh
deploy/contabo/check-drift.sh        # read-only; .env compared by key names
```

After changing anything on the host, copy the file back here and commit it.

## Host

- Contabo VPS `89.117.75.142`, SSH alias `twic-vps` (root, key auth). The box
  also runs the chess "twic" API.
- Everything lives in `/home/fortyfives`, Compose project `fortyfives`:

| Host path | In this repo | Notes |
|---|---|---|
| `docker-compose.yml` | `deploy/contabo/docker-compose.yml` | The only compose file in use. `slots.sh` writes the image digests and scales of `web-blue`, `web-green` and `db_backup`. |
| `nginx/slot/live.conf` | `deploy/contabo/nginx/slot/live.conf` | Which slot is live, written by `slots.sh`. A directory mount, so it can be replaced. |
| `nginx/conf.d/site.conf` | `deploy/contabo/nginx/conf.d/site.conf` | Single-file bind mount: edit in place (`cat new > site.conf`), not `sed -i` or `mv`, then `nginx -t` and `nginx -s reload`. |
| `nginx/nginx.conf` | `deploy/contabo/nginx/nginx.conf` | The image's own file with `worker_connections 8192`. Also a single-file bind mount. Adding the mount to a running nginx (the first time, or after it is removed) means `docker compose up -d nginx`, which recreates the container: every open page loses its connection for a few seconds and reconnects. Do it when nobody is playing. |
| `scripts/backup-sqlite.sh` | `scripts/backup-sqlite.sh` | Daily SQLite online backup, 14 days kept. |
| `.env` | `deploy/contabo/env.keys` (key names only) | Secrets stay on the host. |
| `/etc/letsencrypt/renewal/fortyfives.net.conf` | `deploy/contabo/letsencrypt/renewal/fortyfives.net.conf` | Written by certbot; the drift check compares only `[renewalparams]` and below. Keys and certificates stay on the host. |
| `backups/release-vX/` | — | Per-release record: `docker-compose.before.yml`, `live.conf.before`, `env.before`, `previous-image`, `previous-slot`, `new-image`, and the times `started`, `activated`, `retired`, `rolled-back` (UTC). |
| `docker-compose.sqlite.yml` | — | Leftover from the SQLite cutover; not used. |

- Docker volumes (all `external`): `fortyfives_app_data` (the SQLite
  database, `/data/fortyfives.db` in the app containers), `fortyfives_sqlite_backups`
  (`/backups` in `db_backup`), `fortyfives_db_data` (old PostgreSQL data,
  only for the `postgres-rollback` profile).
- TLS: Let's Encrypt, renewed by the `certbot` container (see
  [TLS certificate](#tls-certificate)).
- Cloudflare proxies the site, but the server also answers direct requests
  that name the site (the uptime workflow relies on this). A request to the
  bare address, the Contabo hostname or any other name is dropped by the two
  default servers at the top of `site.conf`: port 80 closes the connection,
  port 443 refuses the TLS handshake and shows no certificate. A check made
  by address has to name the site (`curl --resolve`, `openssl -servername`).
  nginx trusts `CF-Connecting-IP` only from Cloudflare's ranges (listed in
  `site.conf`) and overwrites `CF-Connecting-IP`, `X-Forwarded-For` and
  `X-Real-IP` with the result, which Phoenix uses as the client IP
  (`Turnstile.client_ip/1`) for rate limits. If Cloudflare adds ranges
  (https://www.cloudflare.com/ips), visitors on them share their edge's IP
  until the list is updated.

## TLS certificate

One ECDSA Let's Encrypt certificate covers `fortyfives.net` and
`www.fortyfives.net`. It lives in `/etc/letsencrypt` on the host (not a Docker
volume) and is bind-mounted read-only into nginx. Nothing on the host itself
renews it: there is no host certbot, cron job or systemd timer. The `certbot`
service in `docker-compose.yml` is the only renewer.

- **Renewal:** the container runs `certbot renew --webroot -w /var/www/certbot`
  every 12 hours. certbot renews once the certificate has 30 days left
  (certificates last 90 days). Renewal settings are in
  `/etc/letsencrypt/renewal/fortyfives.net.conf`; a copy is in
  `letsencrypt/renewal/` here (the ACME account key under `accounts/` is not).
- **Challenge:** HTTP-01 over the webroot. certbot writes the token to
  `./certbot/www`, and nginx serves it on port 80 at
  `/.well-known/acme-challenge/` without redirecting to HTTPS. This works
  through Cloudflare for both names. If that changes (an "Always Use HTTPS"
  rule, or a block on port 80), renewals fail.
- **Pickup:** there are no deploy hooks (`renewal-hooks/` is empty). nginx
  reloads itself every 24 hours, so a renewed certificate is served within a
  day.
- **The service must keep `restart: unless-stopped`.** Without it the
  container stays stopped after a host reboot, and the certificate quietly
  expires. That happened on the 2026-10-19 reboot and was caught on
  2026-10-24, with 55 days left.

Check:

```sh
ssh twic-vps 'docker ps --filter name=fortyfives-certbot-1 --format "{{.Status}}"'      # should be Up
ssh twic-vps 'openssl x509 -noout -enddate -in /etc/letsencrypt/live/fortyfives.net/cert.pem'
ssh twic-vps 'cd /home/fortyfives && docker compose exec -T certbot certbot renew --dry-run'  # staging; waits up to ~8 min first
```

If the certificate has already expired, or `renew` keeps failing, force a
renewal and reload nginx straight away:
`docker compose exec certbot certbot renew --force-renewal && docker compose exec nginx nginx -s reload`.

## Deploying a release

Production runs blue/green: two copies of the app, `web-blue` and
`web-green`, behind one nginx. One is live; the other is stopped (scale 0)
until a deploy starts the new image in it. Nobody waits for idle tables and
the site does not answer 502 at a switch.

`deploy/contabo/release.sh` does all of it:

```sh
deploy/contabo/release.sh status            # live slot, games on each, unreleased commits
deploy/contabo/release.sh tag               # waits for CI on origin/main, tags the next vX, waits for the image
deploy/contabo/release.sh deploy vX         # backs up, starts vX in the idle slot, checks, switches,
                                            # waits for the old slot's games, stops it, writes docs/releases/vX.md
# rewrite the "Changes" list in docs/releases/vX.md
deploy/contabo/release.sh finish vX         # commits the notes, compose file and slot map [skip ci], pushes
deploy/contabo/release.sh rollback vX       # back to the image before vX, the same way
deploy/contabo/release.sh restart           # the live image again in the other slot (after an .env change)
```

What a switch does to players:

| Player | After the switch |
|---|---|
| In a game | Stays on the old slot until the game ends; a refresh or reconnect goes back there. Their next page after the game is on the new slot. |
| In the public queue or a private lobby | The page reloads on the new slot, seated again with the bots they added. The lobby keeps its link. |
| Anywhere else (home, `/analysis`, settings) | The page reloads on the new slot. `/analysis` keeps the board, which is in the URL. |
| New visitor | New slot. |

A finished private game on the old slot sends its players to the table's
lobby on the new slot, under the same link and code.

How it works:

- `nginx/slot/live.conf` (written by `slots.sh`) maps each request to an
  upstream: the live slot by default; the draining slot for a browser whose
  `ff_slot` cookie names it; any slot for a request with an `X-FF-Slot`
  header sent from inside the nginx container (the deploy's checks use that
  to try the new slot before the switch; `site.conf` ignores the header from
  any other address, so visitors cannot reach a slot that is not live). The app sets the cookie on every page it serves, and a draining
  slot sets it only for players seated in one of its games
  (`Website45sV3Web.SlotRouting`).
- At the switch `slots.sh` reloads nginx and calls `Website45sV3.Slot.drain/0`
  on the old slot, which tells every open page there to reload, except a
  seated player's. Lobby and queue pages reload with a signed handoff that
  seats the player again on the new slot.
- A friend table that is playing on the old slot still takes latecomers
  there. The new slot knows such a table only by its code (`table_codes`, in
  the shared database), so for a link to a table it does not have
  (`/play/KWPX`) it sets the cookie to the other slot and redirects to the
  same address with `?b=1`. nginx follows the cookie only to a draining
  slot. That slot serves the page if the table is playing there, and the
  latecomer takes a seat in the game; if not it clears the cookie and
  redirects, as for any visitor, and the new slot, seeing `b=1`, opens the
  table as an empty lobby. With nothing draining the marked request comes
  straight back to the live slot. No nginx change was needed for this. The
  old slot has to run a version that keeps such a request (since the
  release after v2.0.1.53); an older one sends it on, and the link opens an
  empty lobby as it did before.
- Both slots use the same SQLite database and `.env`. Responses carry
  `x-ff-slot: blue|green`.

`release.sh deploy` in order: back up the database, start vX in the idle
slot, check `/healthz`, `/healthz/auth`, `/`, `/play` and `/analysis` on it
through nginx on the host (`slots.sh probe`, with `X-FF-Slot`), switch (only
if the new slot runs vX's image), check again through the public site, wait up
to `--wait` minutes (default 60) for the old slot's games, stop the old slot,
copy the compose file and slot map back, write the notes.

- **If the new slot fails to start or fails a check before the switch**, it
  is stopped again and prod is unchanged.
- **If a check fails after the switch**, the old slot keeps running and
  `deploy` exits non-zero: `rollback vX` goes back at once, `deploy vX` again
  checks once more and carries on if it passes.
- **The old slot is stopped only once it answers that it has no games.** If
  it does not answer, `retire` refuses; `slots.sh retire --force` stops it
  anyway. `retire` also fails if the container is still running afterwards.
- **One deploy at a time.** `slots.sh` commands that change anything take
  `.slots.lock` on the host, `start` refuses to replace a candidate another
  deploy started in the idle slot, and `switch` checks the image it switches to.
  A `deploy` cut off right after the switch (before `activated` was written)
  records the switch on the next run and carries on.
- **Migrations** run when the new slot starts, while the old one still uses
  the database. `deploy` lists the migrations vX adds and stops unless
  `--migrations-ok` says they are safe for the old version: new tables and
  nullable columns are; renames, drops and new `NOT NULL` columns are not
  (do those in two releases).
- **A non-zero exit means "not done"**, and the last lines say what to run
  next. If the old slot still has games after `--wait`, prod is already on
  vX; `deploy vX` again picks up the wait. Every step can be run again after
  it was cut short.
- **`rollback vX`** switches straight back while the old slot still runs
  (the usual case right after a deploy); otherwise it starts the previous
  image in the idle slot and switches to it. `--now` stops vX's slot without
  waiting for its games. Migrations are not undone.
- **`--push-compose`**: if the repo's `docker-compose.yml` has an edit the
  host lacks (a new environment variable), `deploy` stops; this uploads the
  repo's file, keeping the host's image and scale lines. Only the app slots
  and `db_backup` are restarted by a deploy; restart other services by hand.
  Files outside the compose file (like the analysis weights) are still
  copied by hand: see [Analysis weights](#analysis-weights).
- **`finish`** commits only the notes, the compose file and the slot map,
  and refuses while local `main` and `origin/main` differ: anything pushed
  along with a `[skip ci]` commit reaches `main` without CI.
- **`tag`** skips `[skip ci]` commits at the top of `main` (a tag on one
  builds no image) and tags the newest commit below them. A failed tbot e2e
  run is usually the flaky one: `gh run rerun <run> --failed`, then `tag`
  again.

### Analysis weights

The analysis board's six nets are not in the image. They sit in the
`fortyfives_app_data` volume at `/data/analysis` (`ANALYSIS_WEIGHTS_DIR`),
owned by the image's `app` user, mode 600, so a release leaves them alone.
The app reads each file the first time its variant is used and keeps it
until the slot stops. It also serves each file to the board's visitors, whose
browsers run the nets, at `/analysis/weights/<variant>-<hash>.bin`, where the
hash is of the file read then. The name changes with new weights, so
Cloudflare's and the browsers' year-long copies of old files are never used
again.

They come from the private Frank-45s-Opus repo:
`approaches/dmc/hidden_play5.bin` → `team4.bin`,
`approaches/cutthroat/best_<n>p.bin` → `ct<n>.bin` for n = 2 to 6. These are
the nets trained with other bidders' suits hidden, as the board has played
since v2.0.1.50 (4 and 5 Dec 2026). `priv/analysis/` on the development
machine holds the same six files, and the fixtures in
`test/fixtures/analysis/` were made from them, so the copy is:

```sh
ssh twic-vps 'mkdir -p /tmp/analysis'
scp priv/analysis/team4.bin priv/analysis/ct?.bin twic-vps:/tmp/analysis/
ssh twic-vps 'V=/var/lib/docker/volumes/fortyfives_app_data/_data/analysis
  B=/home/fortyfives/backups/analysis-weights-$(date +%Y%m%d)/before
  mkdir -p "$B" && cp -p "$V"/*.bin "$B"/
  for f in /tmp/analysis/*.bin; do
    install -o 100 -g 101 -m 600 "$f" "$V/.new" && mv "$V/.new" "$V/$(basename "$f")"
  done; md5sum "$V"/*.bin'
```

Do it just before `release.sh deploy`, so the new slot starts on the new
files (or `release.sh restart` when the code does not change). The sums
to expect are those of `md5sum priv/analysis/*.bin`.

The weights and the board's code go together: the policy tests in
`test/website_45s_v3/analysis/` pass only with the weights the fixtures were
made from. The files replaced on 1 Dec 2026 (v2.0.1.42) and on 5 Dec 2026
(v2.0.1.52) are kept on the host in
`/home/fortyfives/backups/analysis-weights-20261201/before/` and
`…-20261205/before/`. The second set is the 1 Dec nets, which were trained
seeing other bidders' suits: a rollback past v2.0.1.50 should put them back.

### Testing a change to the deploy

`deploy/contabo/test/run.sh` rehearses two switches on this machine (docker
or podman): the repo's compose file, nginx config and `slots.sh` with a
self-signed certificate, and browsers seated in a game, the queue and a
private lobby. It checks where each one ends up and that `/` never answers
anything but 200. The "Deploy rehearsal" workflow runs it on every push
that touches the deploy or the slot code. Run it before changing
`slots.sh`, `live.conf`, `site.conf`, the compose file or the slot code.

### By hand

`slots.sh` runs on the host in `/home/fortyfives`
(`ssh twic-vps 'cd /home/fortyfives && bash -s -- state' < deploy/contabo/slots.sh`):

```sh
slots.sh state              # live=green draining=-, image and games of each slot
slots.sh start IMAGE        # IMAGE in the idle slot; waits for /healthz, then for nginx to reach it
slots.sh probe green        # GET /healthz, /, /play... through nginx with X-FF-Slot: green
slots.sh switch [IMAGE]     # nginx to the other running slot (if it runs IMAGE); the old one drains
slots.sh wait 60            # until the draining slot has no games
slots.sh retire             # stop it once it says it has no games (--force: even with games, or silent)
```

Take a backup first:
`docker exec fortyfives-db_backup-1 sh -c 'sqlite3 "$DATABASE_PATH" ".timeout 30000" "BEGIN; SELECT count(*) FROM sqlite_master;" ".backup /backups/fortyfives-pre-vX.db" >/dev/null && sqlite3 /backups/fortyfives-pre-vX.db "PRAGMA integrity_check"'`
should print `ok`. Then copy `docker-compose.yml` and `nginx/slot/live.conf`
back here and add `docs/releases/vX.md`.

## Checking that players are fine

The database and the logs together answer "did anyone run into trouble?".

Summary of the last N days (games, no-show seats, queue departures,
sign-ups and sign-ins); the app also logs the last day's as "Daily health"
once a day:

```sh
ssh twic-vps 'cd /home/fortyfives && docker compose exec -T web-$(sed -n "s/^# live=\([a-z]*\) .*/\1/p" nginx/slot/live.conf) bin/website_45s_v3 rpc "IO.puts(Website45sV3.Analytics.Health.text(days: 7))"'
```

- **crashed** should be 0.
- **no-show seats** are humans seated at a table whose page never connected,
  so bots played their seat. Until v2.0.1.26 these were mostly players who
  had left the queue by navigating to another page, then got matched anyway.
  Any new one is worth a look at the logs around that game's start.

### Friend table links shared on Facebook

Facebook and Messenger do not open the link a player pasted. Their fetcher
reads the page's `og:url` (or, without one, `rel="canonical"`) and a tap on
the preview card goes there. Until v2.0.1.62 a table page named
`https://fortyfives.net/play` in both, so a guest who tapped the card landed
in the lobby with no table (found 2026-12-10: a host posted a table link
twice and waited 21 minutes). A table page now gives its own link as
`og:url` and has no canonical URL (`Layouts.share_url/1`, `canonical?/1`).

After any change to the page head (`root.html.heex`, `Layouts`), check what
the fetcher is told. Any four letters will do as the code:

```sh
curl -s -A facebookexternalhit/1.1 https://fortyfives.net/play/KWPX | grep -oE '<(meta property="og:url"|link rel="canonical")[^>]*>'
```

It should print one line, `og:url` with `/play/KWPX` in it, and no canonical
line. The same command on `/play` and `/rules` should print both lines with
the page's own address.

What Facebook does with it can only be seen from a Facebook account, so the
owner runs this part: make a friend table, paste its link into
<https://developers.facebook.com/tools/debug/>, press Debug (and Scrape
Again for a link Facebook has seen before). "Canonical URL" should be the
table link, not `/play`. Then send the link in Messenger and tap the card:
it should open the table. An agent that changes the page head asks the
owner to do this before the release is called done.

In the logs a shared link looks like this, none of it a guest: a burst of
`facebookexternalhit` requests for the link and, on some shares, a phone's
browser from Facebook's own addresses in the same minute (referrer
`http://m.facebook.com`) that opens the link for about 30 seconds. Until
2026-12-14 that browser was seated at the table like anyone who opens the
link, and on 2026-12-13 a game started with it. It is now kept out of a
seat ("Private lobby XXXX: ... opened the link, no seat (checker)") and
writes no site events. The rule, what it rests on and how to check it on
the live site are in [docs/link-checkers.md](../../docs/link-checkers.md).

### Logs

Since v2.0.1.29 every container logs to the host's journald (persistent, in
`/var/log/journal`), tagged with its container name. The logs survive
deploys and container recreation; before that, each deploy wiped them.
`docker logs` still shows the current container's lines. Requests that carry
a secret are logged without it: nginx's `ff` format drops query strings and
the token in account-email links (also from the Referer), and the app does
not log those links at all (`Endpoint.log_level/1`). For older runs:

```sh
ssh twic-vps 'journalctl -t fortyfives-web-blue-1 -t fortyfives-web-green-1 --utc --since "2026-11-10 06:00" --until "2026-11-10 07:00" --no-pager'
ssh twic-vps 'journalctl -t fortyfives-web-blue-1 -t fortyfives-web-green-1 --utc --since -2d --no-pager | grep "Private lobby"'
```

Tags: `fortyfives-web-blue-1` and `fortyfives-web-green-1` (`fortyfives-web-1`
before blue/green, 2026-11-17), `fortyfives-nginx-1`, `fortyfives-certbot-1`,
`fortyfives-db_backup-1`. App lines carry only a time of day; use journald's
timestamp for the date. The journal is capped at 4 GB for the whole host
(the site writes about 3 MB a day) and is copied to the laptop daily, see
[Logs off the host](#logs-off-the-host). The app does not log `/healthz`
requests (the container healthcheck asks every 30 seconds); nginx still logs
the ones that come from outside.

What to grep for in the web logs:

| Line | Meaning |
|---|---|
| `[error]` | A crash: a LiveView, a game (`GameController crashed`) or a failed email. Should be rare. |
| `human seat(s) N not connected 60s after the start` | A no-show (see above). |
| `Game X starting from the public queue: …` / `Game X (public) ended: …` | One of each per game; the end line says how it ended and names seats that never connected. A private game says `private queue <lobby>` / `(private <lobby>)`. |
| `Queue: <id> joined / left / dropped: its page closed without leaving` | Queue movements. `<id>` is the first 8 characters of `site_events.player_id`. |
| `Private lobby <lobby>: created / reopened / <id> joined / left / dropped`, `Expiring private lobby <lobby> (N seated)`, `… link opened but the lobby is gone` | Private lobby movements. `<lobby>` is the first 8 characters of the lobby id, the same tag as `game_logs.lobby` and `site_events.data.lobby`. |
| `Google sign-in ok` / `refused` / `failed`, `Password sign-in ok` / `refused: <message>` | Every sign-in attempt. |
| `Account created` / `Account created with Google` / `Google account linked` / `Email confirmed` / `Email changed` / `Password changed` / `Password reset`, each `: user <id>` | Changes to an account, by user id only. |
| `Admin page <path>: user <id>` | Every `/admin` page view. |
| `Daily health: …` | The summary above, once a day. |

## Auditing and alerts

Everything here is installed by `deploy/contabo/host/apply.sh` from
`deploy/contabo/host/files/` (laid out like the host's filesystem). It is
safe to run again and changes nothing on an up-to-date host; `check-drift.sh`
compares the files and checks that the pieces are running.

| What | Where on the host | Notes |
|---|---|---|
| Audit rules | `/etc/audit/rules.d/50-fortyfives.rules` | Every command run in a login session, and changes to accounts, SSH keys and config, PAM, units, cron, `/usr/local`, `/home/fortyfives`, the rest of `/etc`, plus logs touched from a login session and kernel modules. Ten 50 MB files in `/var/log/audit`. |
| Audit records in journald | `/etc/audit/plugins.d/syslog.conf` (`active = yes`) | Tag `audisp-syslog`, so the audit trail leaves the host with the journal. |
| Journal size | `/etc/systemd/journald.conf.d/50-fortyfives.conf` | 4 GB, persistent. Holds sshd, the firewall, auditd and the containers. |
| SSH | `/etc/ssh/sshd_config.d/00-hardening.conf` | Keys only. `ufw` allows 22, 80 and 443; `fail2ban` watches sshd; security updates install themselves (`unattended-upgrades`). |
| Alerts | `/usr/local/sbin/fortyfives-alert` | Writes to journald (tag `fortyfives-alert`) and emails `ALERT_TO` from `/etc/fortyfives/alert.env` through SES with the site's send-only credentials. `apply.sh` fills `ALERT_TO` with the admin accounts' addresses (`ADMIN_USER_IDS`) the first time; edit the file to change it. |
| Login alert | `/usr/local/sbin/fortyfives-login-alert`, last line of `/etc/pam.d/sshd` | One alert the first time anyone logs in from an address not in `/var/lib/fortyfives/ssh-known-sources`. It is sent while the session opens. |
| Error watch | `fortyfives-watch.timer` (every 5 minutes) | App log lines at `[error]` or above, requests nginx answered with a 5xx, nginx's own `crit` lines, and the live web container unhealthy on two runs in a row. The first finding is emailed at once; what follows is held and sent together an hour later. State in `/var/lib/fortyfives/watch.*`. |
| Daily check | `fortyfives-host-check.timer` (08:30 UTC) | Containers up and healthy, a database backup under 26 hours old, 14 days left on the certificate, disk under 85%, auditd/fail2ban/ufw on, audit rules loaded, no failed units, no password logins, only root has uid 0, `authorized_keys` unchanged, only 22/80/443 listening, no packaged file modified, no reboot pending for over a week. Alerts when the list of problems changes and weekly while it stays; nothing is emailed when it clears. |
| Security brief | `/usr/local/bin/bigman` ([Bigman](https://github.com/Zinkelburger/bigman-antivirus), copied by hand, not by `apply.sh`) | `scripts/ff security` runs `bigman brief`: what changed since the starting point of 2026-12-22. By hand only: no timer, no email. Record in `/var/lib/bigman`, who ran it in `/root/.local/share/bigman/usage.jsonl` (`bigman usage`). After your own change to keys, units or cron: `bigman brief --recognise ID`. To remove: delete those three. |
| Reboot for updates | `fortyfives-quiet-reboot.timer` (07:15 UTC) | Only when `/var/run/reboot-required` exists. Waits until 11:00 UTC for every game to end and for nobody to be seated in the queue, in a friend lobby or on a game screen, skips while a deploy is draining, otherwise tries the next day. See [Reboots](#reboots). |
| Uptime | `.github/workflows/uptime.yml` | Every 30 minutes from GitHub, straight to the server: `/healthz`, `/healthz/auth`, certificate expiry. GitHub emails a failed run to whoever last edited the schedule. |

```sh
ssh twic-vps fortyfives-host-check --print                  # the daily check, now
ssh twic-vps fortyfives-watch --print                       # errors and failed requests, last hour
ssh twic-vps 'echo test | fortyfives-alert "test alert"'    # send an alert
ssh twic-vps 'ausearch --input-logs -k exec -ts today -i'   # commands run in login sessions
ssh twic-vps 'ausearch --input-logs -k ssh-keys -i'         # changes to /root/.ssh
ssh twic-vps 'aureport --input-logs -x --summary -ts this-week'
```

Audit keys: `exec`, `identity`, `ssh-keys`, `sshd`, `pam`, `persistence`,
`site-config`, `etc`, `log-tamper`, `modules`. `ausearch` needs
`--input-logs` when it is not run from a terminal.

After deliberately changing root's `authorized_keys`, run `apply.sh` again
so the daily check takes the new file as the one to compare against.

### Reboots

Unattended upgrades install security updates but never reboot. When a kernel
or libc update needs one, `fortyfives-quiet-reboot` reboots the host at
07:15 UTC, the quietest time of day, as soon as nobody is playing or about
to: no game is running in either web slot, and for 5 minutes nobody has been
seated in the queue, in a friend lobby or on a game screen (final scores
included). A game everyone has left counts as running while it waits for
them, up to 30 minutes. The script counts Phoenix.Presence entries with non-`bot_` keys,
and a slot it cannot ask blocks the reboot. The app tracks presence when
someone takes a seat or opens a game, so a person who is only looking at the
lobby, the rules or the analysis board is not counted and can still be
caught by a reboot. A tab left open on a seat or on a friend table's final
scores does count, and holds the reboot off for as long as it stays
connected. The final scores of a game from the public queue stop counting a
minute after its end, when the game closes; the page stays up.

The script checks every minute until 11:00 UTC, then leaves it for the next
day. It never reboots from 08:20 to 08:40 UTC, so the daily check at
08:30 UTC is not cut short or run against containers that are still
starting. Everything comes back by itself: Docker starts at boot, every
container is `restart: unless-stopped`, `live.conf` still names the live slot,
and the host's other services (`twic-api`, `bld-api`, `cloudflared`) are
enabled. The site is down for a minute or two. The daily check reports the
result, and alerts if a reboot has been pending for a week.

```sh
ssh twic-vps fortyfives-quiet-reboot --dry-run                  # what it would do now
ssh twic-vps 'journalctl -t fortyfives-quiet-reboot --since -7d'
ssh twic-vps systemctl disable --now fortyfives-quiet-reboot.timer  # turn it off
deploy/contabo/quiet-hours.sh 60                                # redo the study below
```

The time comes from `quiet-hours.sh`: games per UTC hour over the 60 days to
2026-11-23 (2,309 games). The host's clock is Europe/Berlin, so the timer
names UTC explicitly.

| UTC | Games | | UTC | Games | | UTC | Games |
|---|---|---|---|---|---|---|---|
| 00 | 152 | | 08 | 13 | | 16 | 119 |
| 01 | 111 | | 09 | 15 | | 17 | 159 |
| 02 | 120 | | 10 | 19 | | 18 | 107 |
| 03 | 97 | | 11 | 55 | | 19 | 110 |
| 04 | 58 | | 12 | 112 | | 20 | 150 |
| 05 | 30 | | 13 | 137 | | 21 | 119 |
| 06 | 15 | | 14 | 145 | | 22 | 153 |
| **07** | **6** | | 15 | 152 | | 23 | 155 |

07:00–07:30 UTC had 2 games in 60 days, and no game between 07:00 and 10:00
had more than one human. Unattended upgrades run around 05:40 UTC and the
Tuesday `twic-weekly` job 06:00–06:10 UTC, so 07:15 avoids both.

### Logs off the host

Someone with root on the host can delete every log on it.
`scripts/pull-prod-logs.sh` copies the journal to the machine it runs on:
everything since the last run, as
`~/Backups/fortyfives.net/logs/journal-<UTC time>.jsonl.gz` (one JSON
object per line, every journald field kept, 180 days kept). Log:
`~/Backups/fortyfives.net/pull-logs.log`. On Andrew's laptop anacron runs it
daily (next to the daily database pull, see
[Off-host backups](#off-host-backups)):

- `~/.config/anacron/anacrontab`: `1  15  fortyfives-logs  /home/anbernal/Projects/fortyfives.net/scripts/pull-prod-logs.sh`

So at most the last day of logs (longer while the laptop is off) exists only
on the host.

```sh
cd ~/Backups/fortyfives.net/logs
zgrep -h 'Accepted' journal-*.jsonl.gz | jq -r '[.__REALTIME_TIMESTAMP, .MESSAGE] | @tsv'
zgrep -h '"audisp-syslog"' journal-*.jsonl.gz | jq -r .MESSAGE | grep EXECVE
zgrep -hE '"fortyfives-web(-blue|-green)?-1"' journal-*.jsonl.gz | jq -r .MESSAGE | grep '\[error\]'
```

## If the host is broken into

The host was compromised once before it was reinstalled on 2026-07-19;
nothing from that install survives, so how it happened is not known. What
exists now is meant to make the next time answerable.

1. Do not clean up first. Pull the logs while they exist:
   `scripts/pull-prod-logs.sh`, then copy `/var/log/audit/` and
   `/var/log/auth.log*` as well.
2. In the Contabo panel, take a snapshot of the disk, then shut the host
   down or cut its network if it is doing harm.
3. Find the way in from the copies on the laptop (the host's own copies may
   have been edited): accepted SSH logins and their addresses, `exec`
   records around that time, `ssh-keys`, `identity`, `persistence` and
   `site-config` changes, and nginx/app lines just before the first one.
4. Assume every secret on the host is known. Rotate the SSH key, everything
   in `.env` (`SECRET_KEY_BASE` signs everyone out; AWS, Google OAuth,
   Turnstile and Cloudflare tokens in their consoles), the Docker Hub token,
   and the twic and bld services' secrets.
5. Reinstall rather than repair: [Rebuilding the host](#rebuilding-the-host)
   with the database from the laptop's restic repository, then `apply.sh`.

## Updating nginx, certbot and postgres

These images are pinned by tag and digest, so they only change when the
compose file does. To pick up security fixes:

1. Find the new tag's digest, e.g.
   `skopeo inspect --raw docker://docker.io/library/nginx:1.30.9-alpine3.24 | sha256sum`
   (nginx: the newest stable `1.<even>.x-alpine` tag).
2. Copy `docker-compose.yml` into `backups/maint-<date>/`, then replace only
   the `image:` lines. Keep `restart: unless-stopped` on certbot.
3. `docker compose pull nginx certbot`, then
   `docker compose run --rm --no-deps -T nginx nginx -t` (tests the live
   config with the new image), then `docker compose up -d --no-deps nginx certbot`.
4. Check `/healthz`, `docker compose exec -T certbot certbot renew --dry-run`,
   and copy `docker-compose.yml` back here.

## Restoring a backup over the live database

For a release whose migrations the old image cannot run on, or a damaged
database. Everything since the backup is lost: games, accounts, settings.
The site is down from step 2 to step 5, and running games end.

Never copy a backup over `fortyfives.db` while its `-wal` file is beside it:
SQLite applies the old log to the new file and corrupts it. Move all three
files aside together, with nothing running that has them open.

1. In `/home/fortyfives`, note the live slot (`# live=` in
   `nginx/slot/live.conf`) and pick the backup:
   `docker run --rm -v fortyfives_sqlite_backups:/backups alpine ls -la /backups`
   (`fortyfives-pre-vX.db` is the one a deploy made before it switched).
2. Stop everything that opens the database:
   `docker compose stop web-blue web-green db_backup`.
3. Swap the files. `IMAGE` is the live slot's `image:` line, `BACKUP` the file:

   ```sh
   docker run --rm --user root --entrypoint sh \
     -v fortyfives_app_data:/data -v fortyfives_sqlite_backups:/backups IMAGE -c '
       set -eu
       test "$(sqlite3 /backups/BACKUP "PRAGMA integrity_check")" = ok
       old=/data/replaced-$(date -u +%Y%m%dT%H%M%SZ); mkdir "$old"
       for f in /data/fortyfives.db /data/fortyfives.db-wal /data/fortyfives.db-shm; do
         [ ! -e "$f" ] || mv "$f" "$old"/
       done
       cp /backups/BACKUP /data/fortyfives.db
       chown 100:101 /data/fortyfives.db'
   ```

4. To go back to an older image too, put it in the live slot's `image:` line
   now (`backups/release-vX/previous-image` names it).
5. Start the live slot and the backups:
   `docker compose up -d --no-deps web-<live> db_backup`, then check
   `curl https://fortyfives.net/healthz` (`ok`) and `/healthz/auth`.
6. Once the site is right, delete `/data/replaced-*`: it is as big as the
   database. Copy `docker-compose.yml` back here if step 4 changed it.

## Rebuilding the host

1. Install Docker with the Compose plugin. Create `/home/fortyfives` with
   `docker-compose.yml`, `nginx/nginx.conf`, `nginx/conf.d/site.conf`,
   `nginx/slot/live.conf`, `scripts/backup-sqlite.sh` from this repo and an
   empty `certbot/www/`. Copy every file before the first `up`: Docker makes
   a directory in the place of one that is missing, and nginx will not start.
   The slot that `live.conf` names live must have scale 1 in the compose
   file, the other scale 0.
2. Write `.env` (mode 600) with the keys in `env.keys`. The values are in
   the old host's `.env`, or from the services themselves: a new
   `SECRET_KEY_BASE` (`mix phx.gen.secret`) signs everyone out; AWS SES, the
   Google OAuth client and the Turnstile secret come from their consoles.
3. Create the volumes: `docker volume create fortyfives_app_data`, and the
   same for `fortyfives_sqlite_backups` and `fortyfives_db_data`.
4. Restore the database: copy the latest `fortyfives-*.db` backup into
   `fortyfives_app_data` as `fortyfives.db`. Copy the analysis weights into
   the same volume as `analysis/` (see [Analysis weights](#analysis-weights)).
   Then give the volume's directory to the image's `app` user, not just the
   file: SQLite creates `fortyfives.db-wal` and `-shm` next to the database
   and cannot open it for writing without them:
   `docker run --rm -v fortyfives_app_data:/data --user root --entrypoint sh IMAGE -c 'chown -R app:app /data'`.
5. Point Cloudflare's DNS at the new IP (keep it proxied). Let's Encrypt's
   HTTP-01 challenge asks for `http://fortyfives.net/.well-known/...`, which
   must reach the new host, so this comes before the certificate.
6. Certificates: copy `/etc/letsencrypt` from the old host, or get a new one
   before nginx can start (it needs the files):
   `docker run --rm -p 80:80 -v /etc/letsencrypt:/etc/letsencrypt certbot/certbot certonly --standalone -d fortyfives.net -d www.fortyfives.net`.
   Renewals then use the webroot. Until nginx starts, visitors get
   Cloudflare's error page.
7. `docker compose up -d` and check `curl https://fortyfives.net/healthz`
   (expect `ok`) and `/healthz/auth`.
8. `deploy/contabo/host/apply.sh <ssh-host>` for auditing, alerts, the
   firewall and SSH hardening (see [Auditing and alerts](#auditing-and-alerts)),
   then `deploy/contabo/check-drift.sh`. Update `ORIGIN` in
   `.github/workflows/uptime.yml` when the IP changes.

## Off-host backups

The host keeps 14 days of daily backups in `fortyfives_sqlite_backups`; each
is a full copy of the database (about 520 MB in December 2026, nearly all of
it session replays, which the app stores gzipped and keeps 60 days). One
copy a day leaves the host, pulled by the laptop into a restic repository.
restic stores each piece of data once, so a daily snapshot only adds what
changed rather than another full copy. It keeps one snapshot per day for two weeks, then one
per week and one per month for a year, so replays outlive production's 60
days by a year. No longer: `/privacy` promises that backups, and the deleted
accounts in them, are gone within a year.

`scripts/pull-prod-backups.sh` copies the newest daily backup into
`~/Backups/fortyfives.net/restic` on the machine it runs on, after
`PRAGMA integrity_check`. The repository has no password (the laptop disk is
encrypted). Log: `~/Backups/fortyfives.net/pull.log`. The host cannot reach
this copy, so someone who breaks into the host cannot delete it; it is only
as fresh as the last day the laptop was on. The owner chose this over an
upload from the host to a bucket (2026-12-08).

```sh
restic -r ~/Backups/fortyfives.net/restic --insecure-no-password snapshots
restic -r ~/Backups/fortyfives.net/restic --insecure-no-password restore latest --target /tmp/restore
```

On Andrew's laptop it runs daily through a per-user anacron, which catches
up after the laptop was off:

- crontab: `@hourly /usr/bin/anacron -s -t $HOME/.config/anacron/anacrontab -S $HOME/.local/state/anacron`
- `~/.config/anacron/anacrontab`: `1  10  fortyfives-backups  /home/anbernal/Projects/fortyfives.net/scripts/pull-prod-backups.sh`
- `~/.config/anacron/anacrontab` also has the daily log pull, see
  [Logs off the host](#logs-off-the-host).

The laptop jobs need passphrase-less SSH to `twic-vps` (no agent under cron).
