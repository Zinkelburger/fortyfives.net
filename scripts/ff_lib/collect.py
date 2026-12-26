"""Report builders. Each takes a source (`sources.HostSource` on the host,
`sources.LocalSource` on the laptop) and returns a JSON-safe dict, so the
same code answers over ssh and with --local.
"""
import re
from datetime import timedelta

from ff_lib import analysis, integrity, journal, nginx, sanitize, timeutil
from ff_lib import events as ev

SE_COLS = ("id, visitor_id, player_id, name, path, game_name, referrer, device, browser, os, "
           "viewport_w, viewport_h, data, inserted_at")
GL_COLS = ("id, game_name, ended, duration_ms, hands, human_count, queue, lobby, winner, "
           "team1_score, team2_score, event_count, inserted_at, hex(events) AS events_hex")

Q_SE_WINDOW = "SELECT %s FROM site_events WHERE inserted_at >= :from AND inserted_at < :to ORDER BY id" % SE_COLS
Q_FIRST_SEEN = (
    "SELECT visitor_id, MIN(inserted_at) AS first FROM site_events WHERE visitor_id IN ("
    "SELECT DISTINCT visitor_id FROM site_events WHERE inserted_at >= :from AND inserted_at < :to "
    "AND visitor_id NOT LIKE 'a-%') GROUP BY visitor_id")
Q_GAMES = "SELECT %s FROM game_logs WHERE inserted_at >= :from AND inserted_at < :to ORDER BY id" % GL_COLS
Q_GAMES_BY_NAME = "SELECT %s FROM game_logs WHERE game_name IN :names ORDER BY id" % GL_COLS
Q_CLICKS_TOTAL = "SELECT COUNT(*) AS n FROM replay_clicks WHERE at_ms >= :from_ms AND at_ms < :to_ms"
Q_DEAD_CLICKS = (
    "SELECT r.game_name, r.player_id, r.display_name, r.device, rc.at_ms, rc.data "
    "FROM replay_clicks rc JOIN replays r ON r.id = rc.replay_id "
    "WHERE rc.at_ms >= :from_ms AND rc.at_ms < :to_ms AND json_extract(rc.data, '$.dead') "
    "ORDER BY rc.at_ms")
Q_USERS = (
    "SELECT id, username, email, google_uid IS NOT NULL AS google, confirmed_at, inserted_at FROM users "
    "WHERE (inserted_at >= :from AND inserted_at < :to) OR (confirmed_at >= :from AND confirmed_at < :to)")

# Windows compare times as text, so a row whose time has another shape is in
# no window at all: these are looked for by their date.
Q_ODD_TIMES = " UNION ALL ".join(
    "SELECT * FROM (SELECT '%s' AS tbl, id, %s AS name, inserted_at FROM %s WHERE substr(inserted_at, 1, 10) "
    "BETWEEN substr(:from, 1, 10) AND substr(:to, 1, 10) AND inserted_at NOT LIKE '____-__-__T__:__:__%%' LIMIT 200)"
    % (t, col, t) for t, col in (("site_events", "name"), ("game_logs", "game_name")))

HOST_AND_SYSTEMD = journal.HOST_IDENTS + ("systemd",)
GAME_NAME = re.compile(r"^[0-9A-Fa-f]{12}$")
CODE = re.compile(r"^[B-DF-HJ-NP-TV-Zb-df-hj-np-tv-z]{4}$")


def _w(window, extra=None):
    p = {"from": timeutil.iso(window.start), "to": timeutil.iso(window.end),
         "from_ms": timeutil.epoch_ms(window.start), "to_ms": timeutil.epoch_ms(window.end)}
    p.update(extra or {})
    return p


def _scrub_rows(rows, hasher):
    return [sanitize.scrub_value(r, hasher) for r in rows]


def _hasher(source):
    h = getattr(source, "hasher", None)
    if h is None and hasattr(source, "_hasher"):
        h = source._hasher()
    return h or sanitize.Hasher(b"ff-local")


def _ms_iso(dt):
    return timeutil.to_utc(dt).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]


# --------------------------------------------------------------------------

def brief(source, window, health=True):
    report = {"mode": source.mode, "window": window.as_dict(),
              "generated_at": timeutil.iso_z(timeutil.now_utc())}
    report["host"] = source.host_status()
    report["slots"] = source.slots()
    report["app_status"] = source.app_status()
    # Health.text only knows whole days back from now. Beside a 13 h window
    # its totals are another window's and read as a contradiction.
    whole = abs(window.days - round(window.days)) < 0.02 and window.days >= 0.98
    if health and whole and source.mode == "host" and (timeutil.now_utc() - window.end) < timedelta(minutes=15):
        report["health_text"] = source.health_text(int(round(window.days)))

    entries = list(source.journal(window, journal.APP_IDENTS + HOST_AND_SYSTEMD))
    app_entries = [e for e in entries if e["ident"] in journal.APP_IDENTS]
    report["host_journal"] = journal.host_summary([e for e in entries if e["ident"] not in journal.APP_IDENTS])
    app = journal.app_summary(app_entries)
    nginx_stats = nginx.new_stats()
    reqs, errors = source.nginx(window, nginx_stats)
    report["nginx"] = nginx.summarize(reqs, errors)

    d = source.db()
    later = window.end + timedelta(hours=3)
    se, first, game_rows, clicks_total, dead, users, odd = d.query_many([
        (Q_SE_WINDOW, _w(window)),
        (Q_FIRST_SEEN, _w(window)),
        (Q_GAMES, _w(window, {"to": timeutil.iso(later)})),
        (Q_CLICKS_TOTAL, _w(window)),
        (Q_DEAD_CLICKS, _w(window)),
        (Q_USERS, _w(window)),
        (Q_ODD_TIMES, _w(window)),
    ])
    users = _scrub_rows(users, _hasher(source))
    games = analysis.load_games(game_rows)
    by_name = {g["name"]: g for g in games}
    wanted = sorted(set((k["fields"] or {}).get("game") for k in app["key_lines"]
                        if k["kind"] in ("cannot_join", "reopened_finished")) - set(by_name) - {None})
    wanted = [w for w in wanted if GAME_NAME.match(w)]
    if wanted:
        for g in analysis.load_games(d.query(Q_GAMES_BY_NAME, {"names": wanted})):
            by_name.setdefault(g["name"], g)
    first_seen = {r["visitor_id"]: r["first"] for r in first}
    running = analysis.running_games(app, set(by_name), window)
    for g in running:
        by_name.setdefault(g["name"], g)
    headless = analysis.headless_games(games, reqs)

    report["traffic"] = analysis.traffic(se, first_seen, users, window, dead_clicks=dead,
                                         clicks_total=(clicks_total[0]["n"] if clicks_total else 0))
    report["games"] = analysis.games_summary(games, window)
    report["rematch"] = analysis.solo_rematch(games, window)
    report["public_queue"] = analysis.public_queue(se, first_seen, window)
    report["pauses"] = {"empty": analysis.pause_outcomes(games, window, "empty"),
                        "away": analysis.pause_outcomes(games, window, "away")}
    report["anomalies"] = {
        "cannot_join_refusals": analysis.cannot_join_refusals(app["key_lines"], by_name, reqs, se),
        "session_id_changes": analysis.session_id_changes(se, games, running),
        "bot_heavy_or_zero_move_seats": analysis.bot_heavy_seats(games, window, headless),
        "abandoned_games": analysis.abandoned_games(games, window, se, games),
        "friend_table_summary": analysis.friend_tables(games, window, se),
        "trouble_events": analysis.trouble_events(se, app["key_lines"]),
        "codes_typed": analysis.codes_typed(se),
    }
    report["newcomers"] = analysis.newcomers(se, games, first_seen, window)
    report["people"] = analysis.people(se, games, window, first_seen)
    report["running_games"] = [{"game": g["name"], "start": timeutil.iso(g["start"]), "queue": g["queue"],
                                "humans": g["human_count"]} for g in running]
    report["headless_games"] = sorted(headless)
    # On the host the watch timer writes a line every 5 minutes; the laptop's
    # copy keeps no such pulse, and a quiet night there has gaps of 2 h.
    report["integrity"] = integrity.check(
        window, app_entries, [e["ts"] for e in entries], app, nginx_stats, se, games, timeutil.now_utc(),
        odd_times=odd, ends=source.copy_ends(), gap_min=20 if source.mode == "host" else 150)
    app.pop("queue_joins", None)
    app["game_starts"] = len(app["game_starts"])
    app["game_ends"] = len(app["game_ends"])
    app["key_lines"] = [k for k in app["key_lines"] if k["kind"] != "slot"][-80:]
    report["app"] = app
    return report


# --------------------------------------------------------------------------

def _journal_lines(source, window, idents, needles, limit=400):
    out = []
    for e in source.journal(window, idents):
        if any(n and n in e["msg"] for n in needles):
            out.append({"ts": _ms_iso(e["ts"]), "ident": e["ident"], "msg": e["msg"][:400]})
    return out[-limit:]


def _nginx_hits(source, window, needles, limit=200):
    reqs, _ = source.nginx(window)
    out = [r for r in reqs if any(n in (r.get("path") or "") for n in needles)]
    return out[-limit:]


def _se_line(r):
    d = analysis.data_of(r)
    bits = ["%s=%s" % (k, d[k]) for k in sorted(d)]
    return " ".join(bits)


def _unsaved(name, report):
    """What the log says of a game with no row: running, lost, or no game."""
    texts = [(j["ts"], journal.app_parts(j["msg"])[2]) for j in report["journal"]]
    start = next(((ts, journal.game_start(t)) for ts, t in texts if (journal.game_start(t) or {}).get("game") == name), None)
    end = next((ts for ts, t in texts if (journal.game_ended(t) or {}).get("game") == name), None)
    if start and not end:
        s = start[1]
        last = next((t for _, t in reversed(texts) if t.startswith("Game %s: event=" % name)), "")
        state = "paused" if "event=pause" in last else "being played"
        return {"running": True, "note": "STILL RUNNING (a game gets its row when it ends)", "summary": [
            "Started %s UTC from the %s queue with %s person/people (player ids %s) and %s bots." % (
                start[0][:19], s["queue"], s["humans"], s["ids"], s["bots"]),
            "Now %s. Its bids and hands can be read once it has ended." % state]}
    if start and end:
        return {"note": "ENDED BUT NOT SAVED: the log saw it end at %s UTC and the database has no row for it. That is a "
                        "fault: scripts/ff logs --since 48h --grep 'log not saved'" % end[:19]}
    return {"note": "no such game in the database, nor a start of it in the last 2 days of the log"}


def _game_summary(g, stats, win_end):
    """What a reader wants to know of a finished game, in sentences."""
    people = [p for p in g["players"] if not p.get("bot")]
    out = ["%s UTC to %s UTC, %s long. %s with %d bot(s)." % (
        timeutil.iso(g["start"] or g["end"]), timeutil.iso(g["end"]), ev.fmt_clock(g["duration_ms"] or 0),
        " and ".join(p.get("name") or "?" for p in people) or "Nobody", len(g["players"]) - len(people))]
    score = "%s after %s hand(s)" % (" to ".join(str(points) for points in g["score"]), g["hands"])
    if g["win_at"]:
        out.append("Won by %s, %s, at %s UTC; the table then showed the final scores until %s." % (
            (g["winner"] or "?").replace("team", "team "), score, timeutil.iso(g["win_at"])[11:], timeutil.iso(g["end"])[11:]))
    else:
        out.append("Nobody won; the score stood at %s." % score)
    end = analysis.ending(g)
    if end["code"] != "finished":
        out.append("Why it ended: %s." % end["text"])
        if g["ended"] == "abandoned" and end["code"] != "abandon":
            out.append("(The database says \"abandoned\" of every game without a winner. Nobody pressed Abandon.)")
    for s in stats:
        if not s["connected"]:
            out.append("%s's page never connected." % s["name"])
        elif not s["own_moves"]:
            out.append("%s never bid or played a card." % s["name"])
        if s.get("redeals"):
            out.append("%s asked for a new deal %d time(s): allowed for one person with bots, before they bid." % (
                s["name"], s["redeals"]))
    return out


def game(source, ident, taps=False, moves=False):
    d = source.db()
    ident = ident.strip()
    if ident.isdigit():
        rows = d.query("SELECT %s FROM game_logs WHERE id = :id" % GL_COLS, {"id": int(ident)})
    else:
        if not GAME_NAME.match(ident):
            raise ValueError("a game is a 12-character name (4A542221E093) or a game_logs id")
        rows = d.query("SELECT %s FROM game_logs WHERE game_name = :n ORDER BY id DESC LIMIT 1" % GL_COLS,
                       {"n": ident.upper()})
    report = {"mode": source.mode, "query": ident}
    if not rows:
        name = ident.upper()
        report["found"] = False
        # A laptop copy may be old: its last two days, not today's.
        to = source.copy_ends().get("journal_to")
        now = min(timeutil.now_utc(), timeutil.parse_iso(to) + timedelta(seconds=1)) if to else timeutil.now_utc()
        window = timeutil.Window(now - timedelta(days=2), now)
        report["site_events"] = d.query("SELECT %s FROM site_events WHERE game_name = :n ORDER BY id" % SE_COLS,
                                        {"n": name})
        report["journal"] = _journal_lines(source, window, journal.APP_IDENTS, [name])
        report["nginx"] = _nginx_hits(source, window, ["/game/" + name])
        report.update(_unsaved(name, report))
        return report
    g = analysis.load_games(rows)[0]
    name = g["name"]
    doc = g["doc"]
    start = g["start"] or (g["end"] - timedelta(milliseconds=g["duration_ms"] or 0))
    end = g["end"]
    report.update({"found": True, "game": name, "id": g["id"], "ended": g["ended"], "queue": g["queue"],
                   "lobby": g["lobby"], "rematch_lobby": g["rematch_lobby"], "winner": g["winner"],
                   "score": g["score"], "hands": g["hands"], "human_count": g["human_count"],
                   "start": timeutil.iso_z(start), "end": timeutil.iso_z(end),
                   "duration": ev.fmt_clock(g["duration_ms"] or 0), "events_decoded": doc is not None})
    seats = {s["seat"]: s for s in (ev.seat_stats(doc) if doc else [])}
    report["players"] = [dict({"seat": p.get("seat"), "name": p.get("name"), "bot": p.get("bot"),
                               "id": analysis.short(p.get("id"))}, **{k: v for k, v in seats.get(p.get("seat"), {}).items()
                                                                     if k not in ("seat", "name", "id")})
                         for p in g["players"]]
    report["pauses"] = ev.pauses(doc) if doc else []
    report["summary"] = _game_summary(g, list(seats.values()), end)
    pids = [p.get("id") for p in g["players"] if p.get("id") and not p.get("bot")]
    names_by_pid = {p.get("id"): p.get("name") for p in g["players"]}

    lines = []
    if doc:
        for at, t, text in ev.timeline(doc, start, skip_moves=not moves):
            lines.append({"ts": _ms_iso(at) if at else None, "src": "game", "t": ev.fmt_clock(t), "text": text})

    # Returns to a game (reopened, cannot join, Read Aloud) come up to an
    # hour after it ends.
    win = timeutil.Window(start - timedelta(minutes=3), end + timedelta(minutes=60))
    se = d.query(("SELECT %s FROM site_events WHERE (game_name = :n OR player_id IN :pids) "
                  "AND inserted_at >= :from AND inserted_at < :to ORDER BY id") % SE_COLS,
                 _w(win, {"n": name, "pids": pids}))
    # After the end, only what is about this game: its people go on to other
    # games, whose lines read as if this one were still being played.
    before, after = timeutil.iso(start), timeutil.iso(end + timedelta(seconds=5))
    later = 0
    for r in se:
        elsewhere = r.get("game_name") != name and (r["inserted_at"] > after or (
            r["inserted_at"] < before and (r.get("path") == "/game/:id" or r.get("game_name"))))
        if elsewhere:
            later += 1
            continue
        who = names_by_pid.get(r.get("player_id")) or ("v:" + analysis.short(r.get("visitor_id")))
        lines.append({"ts": r["inserted_at"], "src": "site", "text": "%s %s %s %s" % (
            who, r["name"], r.get("path") or "", _se_line(r))})
    clicks = d.query(("SELECT r.player_id, r.display_name, r.device, r.viewport_w, r.viewport_h, rc.at_ms, rc.data "
                      "FROM replay_clicks rc JOIN replays r ON r.id = rc.replay_id WHERE r.game_name = :n "
                      "ORDER BY rc.at_ms"), {"n": name})
    dead = 0
    for c in clicks:
        cd = analysis.data_of(c)
        if cd.get("dead"):
            dead += 1
        if cd.get("dead") or taps:
            lines.append({"ts": _ms_iso(timeutil.from_epoch_ms(c["at_ms"])), "src": "tap",
                          "text": "%s tapped %s%s%s%s" % (
                              c.get("display_name") or "?", cd.get("el"),
                              " (card %s)" % cd["card"] if cd.get("card") else "",
                              " DEAD" if cd.get("dead") else "",
                              " during %s" % cd["phase"] if cd.get("phase") else "")})
    report["taps"] = {"total": len(clicks), "dead": dead,
                      "screens": sorted(set("%s %s %sx%s" % (c.get("display_name"), c.get("device"),
                                                              c.get("viewport_w"), c.get("viewport_h"))
                                            for c in clicks))}
    needles = [name] + [p[:8] for p in pids] + ([g["lobby"]] if g["lobby"] else [])
    for j in _journal_lines(source, win, journal.APP_IDENTS, needles):
        if name not in journal.app_parts(j["msg"])[2] and (j["ts"] > after or (
                j["ts"] < before and journal.game_of(j["msg"]) not in (None, name))):
            later += 1
            continue
        lines.append({"ts": j["ts"], "src": "log", "text": j["msg"]})
    hits = _nginx_hits(source, win, ["/game/" + name] + (["/play/" + g["lobby"]] if g["lobby"] else []))
    for h in hits:
        lines.append({"ts": h["ts"], "src": "nginx", "text": "%s %s %s [%s %s] %s" % (
            h["status"], h["method"], h["path"], h["cls"], h["ip"], h["ua"][:80])})
    report["nginx_classes"] = sorted(set(h["cls"] for h in hits))
    lines.sort(key=lambda l: l["ts"] or "")
    report["timeline"] = lines
    report["later"] = later
    return report


def _by_name(d, text, window):
    """Player ids of everyone who sat in a game under this name."""
    rows = d.query(Q_GAMES.replace("ORDER BY", "AND player_usernames LIKE :n ORDER BY"), _w(window, {"n": "%" + text + "%"}))
    return sorted(set(p.get("id") for g in analysis.load_games(rows) for p in g["players"]
                      if not p.get("bot") and (p.get("name") or "").lower() == text.lower() and p.get("id")))


def visitor(source, prefix, window, verbose=False):
    if not re.match(r"^[0-9A-Za-z_-]{3,64}$", prefix or ""):
        raise ValueError("give the first 4+ characters of a visitor or player id, or a player's name")
    d = source.db()
    rows = d.query(("SELECT %s FROM site_events WHERE visitor_id LIKE :p AND inserted_at >= :from "
                    "AND inserted_at < :to ORDER BY id") % SE_COLS, _w(window, {"p": prefix + "%"}))
    by = "visitor id"
    if not rows:
        # A player id (the log's 8 characters), or the name shown at a table.
        found = d.query("SELECT DISTINCT visitor_id FROM site_events WHERE player_id LIKE :p", {"p": prefix + "%"})
        by = "player id"
        if not found:
            pids = _by_name(d, prefix, window)
            found = d.query("SELECT DISTINCT visitor_id FROM site_events WHERE player_id IN :p", {"p": pids}) if pids else []
            by = "name"
        ids = [r["visitor_id"] for r in found]
        rows = d.query(("SELECT %s FROM site_events WHERE visitor_id IN :ids AND inserted_at >= :from "
                        "AND inserted_at < :to ORDER BY id") % SE_COLS, _w(window, {"ids": ids})) if ids else []
    by_v = {}
    for r in rows:
        by_v.setdefault(r["visitor_id"], []).append(r)
    report = {"mode": source.mode, "window": window.as_dict(), "prefix": prefix, "by": by if by_v else None,
              "visitors": len(by_v), "trails": []}
    for vid, evs in sorted(by_v.items(), key=lambda kv: kv[1][0]["id"])[:5]:
        last = evs[-1]
        trail = {"visitor": vid[:8], "tracked": analysis.tracked(vid), "device": last.get("device"),
                 "browser": last.get("browser"), "os": last.get("os"),
                 "screen": "%sx%s" % (last.get("viewport_w"), last.get("viewport_h")),
                 "referrer": next((r.get("referrer") for r in evs if r.get("referrer")), None),
                 "player_ids": [], "lines": []}
        prev_pid = None
        hidden = None
        for r in evs:
            pid = r.get("player_id")
            if pid and pid not in trail["player_ids"]:
                trail["player_ids"].append(pid)
            if pid and prev_pid and pid != prev_pid:
                trail["lines"].append({"ts": r["inserted_at"], "name": "PLAYER_ID CHANGED",
                                       "text": "%s -> %s" % (prev_pid[:8], pid[:8])})
            if pid:
                prev_pid = pid
            if not verbose and r["name"] in ("page_hidden", "page_shown"):
                if hidden is None:
                    hidden = {"ts": r["inserted_at"], "name": "(background)", "n": 0, "ms": 0}
                    trail["lines"].append(hidden)
                hidden["n"] += 1
                hidden["ms"] += int(analysis.data_of(r).get("hidden_ms") or 0)
                hidden["text"] = "%d hidden/shown, %.0fs in the background" % (hidden["n"], hidden["ms"] / 1000.0)
                continue
            hidden = None
            trail["lines"].append({"ts": r["inserted_at"], "name": r["name"], "path": r.get("path"),
                                   "game": r.get("game_name"), "text": _se_line(r)})
        trail["player_ids"] = [p[:8] for p in trail["player_ids"]]
        names = sorted(set(r["game_name"] for r in evs if r.get("game_name") and GAME_NAME.match(r["game_name"])))
        games = analysis.load_games(d.query(Q_GAMES_BY_NAME, {"names": names})) if names else []
        pids = set(r.get("player_id") for r in evs if r.get("player_id"))
        trail["games"] = []
        for g in games:
            mine = [s for s in (ev.seat_stats(g["doc"]) if g["doc"] else []) if s["id"] in pids]
            trail["games"].append({"game": g["name"], "end": timeutil.iso(g["end"]) if g["end"] else None,
                                   "queue": g["queue"], "lobby": g["lobby"], "ended": g["ended"],
                                   "why": analysis.ending(g)["text"], "humans": g["human_count"], "duration": ev.fmt_clock(g["duration_ms"] or 0),
                                   "seat": [{"name": s["name"], "own": s["own_moves"], "bot": s["bot_moves"],
                                             "leaves": s["leaves"], "abandoned": s["abandoned"]} for s in mine]})
        report["trails"].append(trail)
    return report


def lobby(source, code_or_tag, window):
    q = (code_or_tag or "").strip()
    if q.lower().startswith(("http", "fortyfives")) or "/" in q:
        q = q.rstrip("/").split("/")[-1].split("?")[0]
    if CODE.match(q):
        tags = [q.upper()]
        code = q.upper()
    elif re.match(r"^[0-9A-Za-z-]{8}$", q):
        tags = sorted(set([q, q.lower(), q.upper()]))
        code = None
    else:
        raise ValueError("a table is a 4-letter code (KWPX) or an 8-character lobby tag")
    d = source.db()
    report = {"mode": source.mode, "window": window.as_dict(), "query": q, "tags": tags, "code": code}
    if code:
        report["table_code"] = (d.query("SELECT code, last_used_at FROM table_codes WHERE code = :c",
                                        {"c": code}) or [None])[0]
    rows = d.query(("SELECT %s FROM game_logs WHERE (lobby IN :tags) AND inserted_at >= :from "
                    "AND inserted_at < :to ORDER BY id") % GL_COLS, _w(window, {"tags": tags}))
    games = analysis.load_games(rows)
    names = [g["name"] for g in games]
    report["games"] = [{"game": g["name"], "start": timeutil.iso(g["start"]) if g["start"] else None,
                        "end": timeutil.iso(g["end"]) if g["end"] else None, "ended": g["ended"],
                        "humans": g["human_count"], "names": [p.get("name") for p in g["players"]
                                                              if not p.get("bot")],
                        "hands": g["hands"], "score": g["score"], "winner": g["winner"],
                        "win_at": timeutil.iso(g["win_at"]) if g["win_at"] else None,
                        "rematch_lobby": g["rematch_lobby"]} for g in games]
    se = d.query(("SELECT %s FROM site_events WHERE inserted_at >= :from AND inserted_at < :to AND "
                  "(json_extract(data, '$.lobby') IN :tags OR game_name IN :names) ORDER BY id") % SE_COLS,
                 _w(window, {"tags": tags, "names": names or ["-"]}))
    report["site_events"] = [{"ts": r["inserted_at"], "visitor": analysis.short(r["visitor_id"]),
                              "player": analysis.short(r.get("player_id")), "name": r["name"],
                              "path": r.get("path"), "game": r.get("game_name"), "device": r.get("device"),
                              "text": _se_line(r)} for r in se]
    report["visitors"] = sorted(set(analysis.short(r["visitor_id"]) for r in se if analysis.tracked(r["visitor_id"])))
    needles = ["lobby %s" % t for t in tags] + [" %s)" % t for t in tags] + [" %s:" % t for t in tags] + \
        ["lobby=%s " % t for t in tags] + names
    report["journal"] = _journal_lines(source, window, journal.APP_IDENTS, needles)
    report["nginx"] = _nginx_hits(source, window, ["/play/%s" % t for t in tags])
    return report


def logs(source, window, which=("app",), grep=None, normalize=False, limit=500):
    rx = re.compile(grep) if grep else None
    lines = []
    idents = []
    if "app" in which:
        idents += list(journal.APP_IDENTS)
    if "host" in which:
        idents += list(HOST_AND_SYSTEMD)
    if idents:
        for e in source.journal(window, idents):
            if e["ident"] == "systemd" and not any(w in e["msg"] for w in journal.HOST_UNIT_WORDS):
                continue
            lines.append({"ts": _ms_iso(e["ts"]), "ident": e["ident"].replace("fortyfives-", "").replace("-1", ""),
                          "msg": e["msg"]})
    if "nginx" in which:
        reqs, errors = source.nginx(window)
        for r in reqs:
            lines.append({"ts": r["ts"], "ident": "nginx", "msg": "%s %s %s [%s %s] ref=%s %s" % (
                r["status"], r["method"], r["path"], r["cls"], r["ip"], r["ref"] or "-", r["ua"][:120])})
        for e in errors:
            lines.append({"ts": e["ts"], "ident": "nginx", "msg": "[%s] %s" % (e["level"], e["text"])})
    lines.sort(key=lambda l: l["ts"])
    if rx:
        lines = [l for l in lines if rx.search(l["msg"]) or rx.search(l["ident"])]
    report = {"mode": source.mode, "window": window.as_dict(), "total": len(lines)}
    if normalize:
        entries = [{"ts": timeutil.parse_iso(l["ts"]), "ident": l["ident"], "msg": l["msg"]} for l in lines]
        report["groups"] = journal.group(entries, key=lambda e: _strip_clock(e["msg"]))[:limit]
    else:
        report["lines"] = lines[-limit:]
    return report


def _strip_clock(msg):
    # The date, the time and the metadata (request_id=, game=, player=, ...).
    return re.sub(r"^(\d{4}-\d\d-\d\d\s+)?\d\d:\d\d:\d\d(\.\d+)?\s+([a-z_]+=\S+\s+)*", "", msg or "")


def nginx_report(source, window, mode="summary", needle=None, limit=300):
    reqs, errors = source.nginx(window)
    report = {"mode": source.mode, "window": window.as_dict()}
    if mode == "hits":
        report["needle"] = needle
        report["hits"] = nginx.hits(reqs, needle or "", limit=limit)
        report["total"] = sum(1 for r in reqs if (needle or "") in (r.get("path") or ""))
    else:
        report["summary"] = nginx.summarize(reqs, errors)
    return report


def people(source, window):
    d = source.db()
    se, first, rows = d.query_many([(Q_SE_WINDOW, _w(window)), (Q_FIRST_SEEN, _w(window)), (Q_GAMES, _w(window))])
    games = analysis.load_games(rows)
    first_seen = {r["visitor_id"]: r["first"] for r in first}
    return {"mode": source.mode, "window": window.as_dict(), "games": len(games),
            "people": analysis.people(se, games, window, first_seen)}


def schema(source):
    rows = source.db().query("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' "
                             "ORDER BY name")
    out = []
    for r in rows:
        body = (r.get("sql") or "").split("(", 1)[-1].rsplit(")", 1)[0]
        cols = re.findall(r'(?:^|,)\s*"?([a-z_][a-z_0-9]*)"?\s+(TEXT|INTEGER|BLOB|NUMERIC|REAL|DATETIME|BOOLEAN)', body)
        out.append({"table": r["name"], "columns": ["%s %s" % c for c in cols]})
    return {"mode": source.mode, "tables": out}


def state(source):
    return {"mode": source.mode, "slots": source.slots(), "app_status": source.app_status(),
            "host": source.host_status()}


def sql(source, text):
    rows = source.db().script(text)
    return {"mode": source.mode, "rows": _scrub_rows(rows, _hasher(source))}


def run(source, args):
    """Dispatch one command (`args` from the laptop, JSON-safe)."""
    cmd = args["cmd"]
    win = timeutil.Window.from_dict(args["window"]) if args.get("window") else None
    if cmd == "brief":
        return brief(source, win, health=args.get("health", True))
    if cmd == "state":
        return state(source)
    if cmd == "people":
        return people(source, win)
    if cmd == "schema":
        return schema(source)
    if cmd == "sql":
        return sql(source, args["sql"])
    if cmd == "logs":
        return logs(source, win, tuple(args.get("which") or ("app",)), args.get("grep"),
                    args.get("normalize", False), args.get("limit", 500))
    if cmd == "nginx":
        return nginx_report(source, win, args.get("mode", "summary"), args.get("needle"), args.get("limit", 300))
    if cmd == "game":
        return game(source, args["ident"], taps=args.get("taps", False), moves=args.get("moves", False))
    if cmd == "visitor":
        return visitor(source, args["prefix"], win, verbose=args.get("verbose", False))
    if cmd == "lobby":
        return lobby(source, args["query"], win)
    raise ValueError("unknown command %r" % cmd)
