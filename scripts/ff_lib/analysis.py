"""Pure analysis over rows: traffic, games and the anomaly detectors.

Inputs are plain dicts as SQL returns them (site_events with `data` as JSON
text, game_logs with `events_hex`), journal key lines from
`journal.app_summary`, and nginx requests from `nginx.requests_from`. Every
function here is deterministic and runs the same on the host and locally.

Gotchas built in (from past prod checks):
* people are tracked visitor ids only: `visitor_id LIKE 'a-%'` is one page
  view of an untracked (EU/no-header) visitor, never a person;
* page_leave/page_exit/page_hidden/client_error are sent with nobody at
  the page and are not a visit;
* every game logs an `empty` pause at t of a few ms: skipped (t < 5000);
* `game_logs.inserted_at` is when the game ENDED; it started
  `duration_ms` before.
"""
import json
from datetime import timedelta

from ff_lib import events as ev
from ff_lib import timeutil

UNATTENDED = ("page_leave", "page_exit", "page_hidden", "client_error")
UNTRACKED_PREFIX = "a-"
TROUBLE = ("client_error", "refused", "signup_error", "seat_held", "no_connect")
SELF_REFERRERS = ("fortyfives.net", "www.fortyfives.net")


def tracked(visitor_id):
    return bool(visitor_id) and not str(visitor_id).startswith(UNTRACKED_PREFIX)


def data_of(row):
    d = row.get("data")
    if isinstance(d, dict):
        return d
    if not d:
        return {}
    try:
        v = json.loads(d)
        return v if isinstance(v, dict) else {}
    except ValueError:
        return {}


def ts_of(row, key="inserted_at"):
    v = row.get(key)
    if not v:
        return None
    try:
        return timeutil.parse_iso(v)
    except ValueError:
        return None


def short(i, n=8):
    return (i or "")[:n]


def _inc(d, k, by=1):
    d[k] = d.get(k, 0) + by


def _top(d, n=15):
    return [{"key": k, "count": v} for k, v in sorted(d.items(), key=lambda kv: (-kv[1], str(kv[0])))[:n]]


# --------------------------------------------------------------------------
# games

def _other_scores(doc):
    """The totals of teams 3 to 6, which the row has no columns for."""
    scored = [e for e in ev.events_of(doc) if e.get("e") == "score"]
    return ev.totals(scored[-1])[2:] if scored else []


def load_games(rows):
    """Game dicts from game_logs rows (with `events_hex`)."""
    out = []
    for r in rows:
        doc = ev.decode(r.get("events_hex"))
        end = ts_of(r)
        dur = r.get("duration_ms")
        start = ev.started_at(doc, r.get("inserted_at"), dur) if (doc or dur is not None) else None
        if start is None and end is not None and dur is not None:
            start = end - timedelta(milliseconds=int(dur))
        win = ev.win_ms(doc) if doc else None
        players = ev.players(doc)
        out.append({
            "id": r.get("id"), "name": r.get("game_name"), "ended": r.get("ended"),
            "duration_ms": dur, "hands": r.get("hands"), "human_count": r.get("human_count"),
            "queue": r.get("queue"), "lobby": r.get("lobby"), "winner": r.get("winner"),
            "score": [r.get("team1_score"), r.get("team2_score")] + _other_scores(doc),
            "variant": (doc or {}).get("variant") or "team4",
            "start": start, "end": end, "doc": doc, "players": players,
            "human_ids": [p.get("id") for p in players if not p.get("bot")],
            "win_at": start + timedelta(milliseconds=win) if (start and win is not None) else None,
            "rematch_lobby": (doc or {}).get("rematch_lobby"),
        })
    return out


def peaks(games):
    """(most games at once, most humans seated at once). A game ending as
    another starts is not counted with it."""
    points = []
    for g in games:
        if g["start"] is None or g["end"] is None:
            continue
        h = g["human_count"] or 0
        points.append((g["start"], 1, 1, h))
        points.append((g["end"], 0, -1, -h))
    points.sort(key=lambda p: (p[0], p[1]))
    n = s = pn = ps = 0
    for _, _, dg, dh in points:
        n += dg
        s += dh
        pn = max(pn, n)
        ps = max(ps, s)
    return pn, ps


def games_summary(games, window):
    inw = [g for g in games if g["end"] and window.contains(g["end"])]
    ended, queue, humans, per_day = {}, {}, {}, {}
    no_shows = []
    human_seats = 0
    for g in inw:
        _inc(ended, g["ended"] or "?")
        _inc(queue, g["queue"] or "unknown")
        h = g["human_count"] or 0
        _inc(humans, "0h" if h == 0 else "1h" if h == 1 else "2h" if h == 2 else "3+h")
        _inc(per_day, g["end"].strftime("%Y-%m-%d"))
        if g["doc"]:
            for s in ev.seat_stats(g["doc"]):
                human_seats += 1
                if not s["connected"]:
                    no_shows.append({"game": g["name"], "seat": s["seat"], "name": s["name"]})
    pn, ps = peaks(inw)
    return {
        "total": len(inw), "ended": ended, "queue": queue, "humans": humans,
        "per_day": dict(sorted(per_day.items())),
        "per_day_avg": round(len(inw) / max(window.days, 1e-9), 1),
        "peak_games": pn, "peak_seated": ps,
        "human_seats": human_seats, "no_show_seats": no_shows,
        "crashes": [g["name"] for g in inw if g["ended"] == "crash"],
    }


def solo_rematch(games, window, within_s=60):
    """Solo public finished games in the window, and how many of them were
    followed by the same player in another game within `within_s`."""
    by_player = {}
    for g in games:
        for pid in g["human_ids"]:
            if pid:
                by_player.setdefault(pid, []).append(g)
    solo = [g for g in games if g["end"] and window.contains(g["end"]) and g["queue"] == "public"
            and g["ended"] == "finished" and (g["human_count"] or 0) == 1 and len(g["human_ids"]) == 1]
    again = 0
    for g in solo:
        pid = g["human_ids"][0]
        for other in by_player.get(pid, ()):
            if other is g or other["start"] is None:
                continue
            gap = (other["start"] - g["end"]).total_seconds()
            if -5 <= gap <= within_s:
                again += 1
                break
    return {"solo_finished": len(solo), "again_within_%ds" % within_s: again,
            "pct": round(100.0 * again / len(solo), 1) if solo else None}


def running_games(app, saved_names, window):
    """Games the log saw start that had not ended when the window did. They
    have no row yet (`game_logs` is written at the end), so without this a
    refusal or a lost id in a game still going on would match nothing."""
    ended = set(e["game"] for e in app.get("game_ends") or [])
    out = []
    for s in app.get("game_starts") or []:
        if s["game"] in ended or s["game"] in saved_names:
            continue
        ids = [i.strip() for i in (s.get("ids") or "").split(",") if i.strip()]
        out.append({"name": s["game"], "start": timeutil.parse_iso(s["ts"]), "end": None, "ended": None,
                    "human_ids": [], "human_short": ids, "human_count": int(s.get("humans") or 0),
                    "queue": s.get("queue"), "lobby": s.get("lobby"), "win_at": None, "doc": None, "players": [],
                    "running": True})
    return out


def _seated(g, pid):
    """Is this player id (whole) one of the game's people? The log gives a
    running game's ids by their first 8 characters."""
    return bool(pid) and (pid in (g.get("human_ids") or ()) or pid[:8] in (g.get("human_short") or ()))


# --------------------------------------------------------------------------
# traffic

def traffic(site_events, first_seen, users, window, dead_clicks=None, clicks_total=None):
    people = {}
    untracked_views = 0
    names = {}
    referrers = {}
    paths = {}
    devices = {}
    per_day = {}
    each_24h = {}  # counted from the window's start, whole ones only
    whole = int(window.days)
    taps = dead_taps = 0
    for r in site_events:
        name = r.get("name")
        _inc(names, name)
        vid = r.get("visitor_id")
        if name == "page_view" and not tracked(vid):
            untracked_views += 1
        if name == "tap":
            taps += 1
            if data_of(r).get("dead"):
                dead_taps += 1
        if not tracked(vid) or name in UNATTENDED:
            continue
        t = ts_of(r)
        people.setdefault(vid, r.get("device"))
        if t:
            per_day.setdefault(t.strftime("%Y-%m-%d"), set()).add(vid)
            n = int((t - window.start).total_seconds() // 86400)
            if 0 <= n < whole:
                each_24h.setdefault(n, set()).add(vid)
        if name == "page_view":
            _inc(paths, r.get("path") or "?")
    first_ref = {}
    for r in site_events:
        vid = r.get("visitor_id")
        ref = r.get("referrer")
        if tracked(vid) and vid not in first_ref and ref and ref not in SELF_REFERRERS:
            first_ref[vid] = ref
    for vid, ref in first_ref.items():
        if vid in people:
            referrers.setdefault(ref, set()).add(vid)
    for vid, dev in people.items():
        _inc(devices, dev or "?")
    new = [v for v in people if first_seen.get(v) and ts_of({"x": first_seen[v]}, "x") >= window.start]
    signups = [u for u in users if ts_of(u) and window.contains(ts_of(u))]
    confirmed = [u for u in users if not u.get("google") and ts_of(u, "confirmed_at")
                 and window.contains(ts_of(u, "confirmed_at"))]
    full_days = {d: len(v) for d, v in per_day.items()}
    out = {
        "tracked_visitors": len(people),
        "new": len(new), "returning": len(people) - len(new),
        "untracked_page_views": untracked_views,
        "devices": devices,
        "per_day": dict(sorted(full_days.items())),
        # Visitors of a day, on average. Not the window's visitors over its
        # days: who comes daily counts once in those (a week read as 13 a day).
        "per_day_avg": round(sum(len(v) for v in each_24h.values()) / float(whole), 1) if whole else len(people),
        "referrers": _top({k: len(v) for k, v in referrers.items()}, 12),
        "paths": _top(paths, 12),
        "events": dict(sorted(names.items(), key=lambda kv: -kv[1])),
        "lobby_taps": {"total": taps, "dead": dead_taps},
        "signups": {
            "total": len(signups), "google": sum(1 for u in signups if u.get("google")),
            "email": sum(1 for u in signups if not u.get("google")),
            "email_confirmed_in_window": len(confirmed),
            "list": [{"at": u.get("inserted_at"), "username": u.get("username"), "email": u.get("email"),
                      "google": bool(u.get("google")), "confirmed_at": u.get("confirmed_at")} for u in signups],
        },
    }
    if clicks_total is not None:
        dead = dead_clicks or []
        out["game_taps"] = {
            "total": clicks_total, "dead": len(dead),
            "dead_pct": round(100.0 * len(dead) / clicks_total, 3) if clicks_total else None,
            "dead_list": [{"at": timeutil.iso(timeutil.from_epoch_ms(c["at_ms"])), "game": c.get("game_name"),
                           "who": c.get("display_name"), "device": c.get("device"),
                           "el": data_of(c).get("el"), "phase": data_of(c).get("phase")}
                          for c in dead[:30]],
        }
    return out


# --------------------------------------------------------------------------
# detectors

def _nginx_near(reqs_by_game, game, when, before_s=6, after_s=3):
    out = []
    for r in reqs_by_game.get(game, ()):
        t = timeutil.parse_iso(r["ts"])
        if -before_s <= (t - when).total_seconds() <= after_s:
            out.append(r)
    return out


def index_game_requests(reqs):
    by = {}
    for r in reqs:
        p = r.get("path") or ""
        if p.startswith("/game/"):
            g = p[6:18]
            by.setdefault(g, []).append(r)
    return by


def cannot_join_refusals(key_lines, games_by_name, reqs, site_events=()):
    """Each "cannot join game" line, classed:
    read_aloud      Google's Read Aloud fetcher asked for the page (harmless)
    meta_checker    Meta's link checker / network asked for it (harmless)
    mid_hand_lockout  the game was still running, this id was not a player
                    in it, and a tracked visitor who had been seated in it
                    shows up with this id: someone who lost their player id
                    (the ff_seat fix should make this 0)
    running_not_player  the game was running and the id is nobody's seat
                    and no visitor's known id: a cookieless fetch (a
                    browser prefetch) or someone else's link
    closed_game     the game had ended (within a day)
    old_link        the game ended over a day before, or is not in the log
    """
    by_game = index_game_requests(reqs)
    # player id -> the other ids its tracked visitor used
    ids_of_visitor = {}
    visitor_of = {}
    for r in site_events:
        vid, pid = r.get("visitor_id"), r.get("player_id")
        if tracked(vid) and pid:
            ids_of_visitor.setdefault(vid, set()).add(pid)
            visitor_of.setdefault(pid, vid)
    items, counts = [], {}
    for k in key_lines:
        if k["kind"] != "cannot_join":
            continue
        when = timeutil.parse_iso(k["ts"])
        gname = (k["fields"] or {}).get("game")
        user = (k["fields"] or {}).get("user")
        near = _nginx_near(by_game, gname, when)
        classes = sorted(set(r["cls"] for r in near))
        g = games_by_name.get(gname)
        if "google_read_aloud" in classes:
            cls = "read_aloud"
        elif "meta_as32934" in classes:
            cls = "meta_checker"
        elif g is None or (g.get("end") is None and not g.get("running")):
            cls = "old_link"
        elif (g.get("running") or g["end"] > when) and (g.get("start") is None or g["start"] <= when):
            # Won already: only the final scores were still up.
            if _seated(g, user) or (g.get("win_at") and g["win_at"] <= when):
                cls = "closed_game"
            else:
                others = ids_of_visitor.get(visitor_of.get(user), set())
                cls = "mid_hand_lockout" if any(_seated(g, o) for o in others) else "running_not_player"
        elif g.get("end") is None:
            cls = "old_link"
        elif (when - g["end"]).total_seconds() <= 86400:
            cls = "closed_game"
        else:
            cls = "old_link"
        _inc(counts, cls)
        items.append({"ts": k["ts"], "game": gname, "user": short(user), "class": cls,
                      "game_ended": timeutil.iso(g["end"]) if g and g.get("end") else None,
                      "game_how": g.get("ended") if g else None,
                      "running": bool(g and g.get("running")),
                      "nginx": [{"ts": r["ts"], "cls": r["cls"], "ip": r["ip"], "status": r["status"],
                                 "ua": r["ua"][:90]} for r in near[:4]]})
    return {"count": len(items), "by_class": counts, "items": items}


def _player_games(games):
    idx = {}
    for g in games:
        for pid in g["human_ids"]:
            if pid:
                idx.setdefault(pid, []).append(g)
    return idx


def session_id_changes(site_events, games, running=()):
    """Tracked visitors whose player id changed (the ff_seat signal). A
    change is MID-HAND when the old id was seated in a game that was still
    running then, with no win before it. `running` are games with no row
    yet (`running_games`)."""
    by_v = {}
    for r in site_events:
        vid = r.get("visitor_id")
        if tracked(vid) and r.get("player_id"):
            by_v.setdefault(vid, []).append(r)
    pg = _player_games(games)
    out = []
    for vid, rows in by_v.items():
        rows.sort(key=lambda r: (r.get("inserted_at") or "", r.get("id") or 0))
        ids = []
        for r in rows:
            if r["player_id"] not in ids:
                ids.append(r["player_id"])
        if len(ids) < 2:
            continue
        prev = None
        for r in rows:
            pid = r["player_id"]
            if prev is not None and pid != prev["player_id"]:
                when = ts_of(r)
                mid = None
                for g in pg.get(prev["player_id"], ()):
                    if g["start"] and g["end"] and g["start"] <= when <= g["end"] and \
                            (g["win_at"] is None or g["win_at"] > when):
                        mid = g
                        break
                if mid is None:
                    mid = next((g for g in running if g["start"] <= when and _seated(g, prev["player_id"])), None)
                out.append({
                    "visitor": short(vid), "ts": r.get("inserted_at"), "old": short(prev["player_id"]),
                    "new": short(pid), "device": r.get("device"), "browser": r.get("browser"),
                    "os": r.get("os"), "event": r.get("name"), "path": r.get("path"),
                    "mid_hand": bool(mid), "game": mid["name"] if mid else None,
                    "game_how": mid["ended"] if mid else None,
                })
            prev = r
    out.sort(key=lambda c: c["ts"] or "")
    return {"visitors": len(set(c["visitor"] for c in out)), "changes": len(out),
            "mid_hand": sum(1 for c in out if c["mid_hand"]), "items": out}


def headless_games(games, reqs):
    """Games opened by a headless browser (a release check or a test run),
    never by a person."""
    names = set(g["name"] for g in games)
    out = set()
    for name, hits in index_game_requests(reqs).items():
        if name in names and hits and all("Headless" in (r.get("ua") or "") for r in hits):
            out.add(name)
    return out


def bot_heavy_seats(games, window, headless=()):
    """Human seats in games that ended in the window that made no move of
    their own, or where a bot made half or more of their moves."""
    out = []
    for g in games:
        if not (g["end"] and window.contains(g["end"]) and g["doc"]):
            continue
        for s in ev.seat_stats(g["doc"]):
            total = s["own_moves"] + s["bot_moves"]
            if s["own_moves"] == 0 or (total and s["bot_moves"] >= s["own_moves"] and s["bot_moves"] > 0):
                out.append({"game": g["name"], "ended": g["ended"], "queue": g["queue"], "lobby": g["lobby"],
                            "humans": g["human_count"], "seat": s["seat"], "name": s["name"],
                            "player": short(s["id"]), "own": s["own_moves"], "bot": s["bot_moves"],
                            "connected": s["connected"], "leaves": s["leaves"], "idles": s["idles"],
                            "zero_moves": s["own_moves"] == 0, "headless": g["name"] in headless,
                            "end": timeutil.iso(g["end"])})
    return {"count": len(out), "zero_move": sum(1 for s in out if s["zero_moves"]), "items": out}


def ending(g):
    """{"code", "text"}: why the game ended, in words (events.ENDINGS)."""
    code, seat, waited = ev.how_ended(g["doc"], g["ended"])
    text = ev.ENDINGS[code]
    if waited is not None:
        text += " (%s)" % ev.fmt_clock(waited)
    if seat is not None:
        who = next((p.get("name") for p in g["players"] if p.get("seat") == seat), None)
        text += " [%s]" % (who or "seat %s" % seat)
    return {"code": code, "text": text}


def abandoned_games(games, window, site_events, later_games):
    """Abandoned games that ended in the window: how, who, on what, and
    whether the player came back afterwards."""
    dev_by_player = {}
    seen_after = {}
    visitor_of = {}
    visitor_seen = {}
    for r in site_events:
        pid = r.get("player_id")
        vid = r.get("visitor_id")
        t = ts_of(r)
        if tracked(vid) and t and r.get("name") not in UNATTENDED:
            visitor_seen.setdefault(vid, []).append((t, pid))
        if pid:
            if tracked(vid):
                visitor_of.setdefault(pid, vid)
            if r.get("device"):
                dev_by_player.setdefault(pid, r.get("device"))
            if t and (pid not in seen_after or t > seen_after[pid]):
                seen_after[pid] = t
    pg = _player_games(later_games)
    out = []
    for g in games:
        if not (g["end"] and window.contains(g["end"]) and g["ended"] == "abandoned"):
            continue
        humans = [p for p in g["players"] if not p.get("bot")]
        returned = []
        for p in humans:
            pid = p.get("id")
            again = [o for o in pg.get(pid, ()) if o is not g and o["start"] and o["start"] >= g["end"]]
            if again:
                returned.append("%s: next game %s" % (p.get("name"), again[0]["name"]))
            elif pid in seen_after and seen_after[pid] > g["end"]:
                returned.append("%s: back on the site" % p.get("name"))
            else:
                later = [(t, other) for t, other in visitor_seen.get(visitor_of.get(pid), ()) if t > g["end"]]
                if later:
                    new_id = any(other and other != pid for _, other in later)
                    returned.append("%s: back on the site at %s%s" % (
                        p.get("name"), timeutil.iso(later[0][0])[11:16], " with a NEW player id" if new_id else ""))
        out.append({"game": g["name"], "queue": g["queue"], "lobby": g["lobby"], "humans": g["human_count"],
                    "names": [p.get("name") for p in humans],
                    "devices": sorted(set(dev_by_player.get(p.get("id")) or "?" for p in humans)),
                    "duration": ev.fmt_clock(g["duration_ms"] or 0), "hands": g["hands"],
                    "how": ending(g)["text"], "why": ending(g)["code"],
                    "returned": returned, "end": timeutil.iso(g["end"])})
    by_why = {}
    for a in out:
        _inc(by_why, a["why"])
    return {"by_why": by_why, "count": len(out), "returned": sum(1 for a in out if a["returned"]), "items": out}


def friend_tables(games, window, site_events):
    """Friend tables in the window: lobbies, games, waits, Next game taps,
    and meet-ups that went nowhere."""
    priv = [g for g in games if g["end"] and window.contains(g["end"]) and g["queue"] == "private"]
    lobbies = {}
    for g in priv:
        lob = lobbies.setdefault(g["lobby"] or "?", {"games": 0, "finished": 0, "max_humans": 0,
                                                      "names": set(), "visitors": set(), "joins": 0,
                                                      "untracked": set()})
        lob["games"] += 1
        lob["finished"] += 1 if g["ended"] == "finished" else 0
        lob["max_humans"] = max(lob["max_humans"], g["human_count"] or 0)
        for p in g["players"]:
            if not p.get("bot"):
                lob["names"].add(p.get("name"))
    created = 0
    next_game = {"private": 0, "public": 0}
    start_now = 0
    for r in site_events:
        name = r.get("name")
        d = data_of(r)
        if name == "private_created":
            created += 1
        if name == "next_game":
            _inc(next_game, d.get("queue") or "private")
        if name == "start_now":
            start_now += 1
        lob_tag = d.get("lobby")
        if lob_tag:
            lob = lobbies.setdefault(lob_tag, {"games": 0, "finished": 0, "max_humans": 0, "names": set(),
                                               "visitors": set(), "joins": 0, "untracked": set()})
            if tracked(r.get("visitor_id")):
                lob["visitors"].add(short(r.get("visitor_id")))
            elif name == "queue_join":
                # One id per page connection: a join is one page.
                lob.setdefault("untracked", set()).add(r.get("visitor_id"))
            if name == "queue_join":
                lob["joins"] += 1
    waits = {"empty": 0, "away": 0, "back": 0, "ran_out": 0, "resume": 0, "abandon": 0}
    for g in priv:
        for p in ev.pauses(g["doc"]) if g["doc"] else []:
            if p["kind"] in ("empty", "away"):
                waits[p["kind"]] += 1
                if p["end"] == "abandon":
                    waits["abandon"] += 1
                elif p["end"] == "back":
                    waits["back"] += 1
                elif p["end"] == "resume":
                    waits["resume"] += 1
                else:
                    waits["ran_out"] += 1
    failed, short_meet = [], []
    for tag, lob in lobbies.items():
        if lob["games"] == 0 and len(lob["visitors"]) + len(lob.get("untracked", ())) >= 2:
            failed.append({"lobby": tag, "visitors": sorted(lob["visitors"]),
                           "untracked_pages": len(lob.get("untracked", ())), "joins": lob["joins"]})
    for g in priv:
        if (g["human_count"] or 0) >= 2 and ((g["duration_ms"] or 0) < 180000 or g["ended"] != "finished"):
            short_meet.append({"game": g["name"], "lobby": g["lobby"], "humans": g["human_count"],
                               "ended": g["ended"], "duration": ev.fmt_clock(g["duration_ms"] or 0)})
    return {
        "lobbies_created": created,
        "lobbies": {k: {"games": v["games"], "finished": v["finished"], "max_humans": v["max_humans"],
                        "names": sorted(n for n in v["names"] if n), "visitors": len(v["visitors"]),
                        "untracked_joins": len(v.get("untracked", ())), "joins": v["joins"]}
                    for k, v in sorted(lobbies.items(), key=lambda kv: -kv[1]["games"])},
        "games": len(priv), "multi_human_games": sum(1 for g in priv if (g["human_count"] or 0) >= 2),
        "three_plus_human_games": [g["name"] for g in priv if (g["human_count"] or 0) >= 3],
        "waits": waits, "next_game": next_game, "start_now": start_now,
        "failed_meetups": failed, "short_or_failed_games": short_meet,
    }


OPENED = ("open", "closed")


def codes_typed(site_events):
    """Taps on Join under "enter a friend's code" (`code_typed`, since the
    release after v2.0.1.74): what was typed, where, and what came of it.
    `stuck` are visitors with 3 or more that opened nothing and none that did."""
    by_result, items, who = {}, [], {}
    for r in site_events:
        if r.get("name") != "code_typed":
            continue
        d = data_of(r)
        result = d.get("result") or "?"
        _inc(by_result, result)
        items.append({"ts": r.get("inserted_at"), "visitor": short(r.get("visitor_id")), "at_table": d.get("lobby"),
                      "typed": d.get("typed"), "result": result})
        who.setdefault(short(r.get("visitor_id")), []).append(result)
    stuck = sorted(v for v, rs in who.items() if len(rs) >= 3 and not any(x in OPENED for x in rs))
    return {"count": len(items), "by_result": by_result, "stuck": stuck, "items": items[-60:]}


def pause_outcomes(games, window, kind):
    """Pauses of `kind` (empty/away) after start-up in games ending in the
    window: how many came back, were resumed, or ran out."""
    out = {"pauses": 0, "back": 0, "resume": 0, "abandon": 0, "ran_out": 0, "games": []}
    for g in games:
        if not (g["end"] and window.contains(g["end"]) and g["doc"]):
            continue
        hit = False
        for p in ev.pauses(g["doc"]):
            if p["kind"] != kind:
                continue
            hit = True
            out["pauses"] += 1
            if p["end"] == "back":
                out["back"] += 1
            elif p["end"] in ("resume", "abandon"):
                out[p["end"]] += 1
            else:
                out["ran_out"] += 1
        if hit:
            out["games"].append(g["name"])
    out["games"] = out["games"][:20]
    return out


def trouble_events(site_events, key_lines):
    by_name = {}
    items = []
    for r in site_events:
        if r.get("name") in TROUBLE:
            _inc(by_name, r["name"])
            items.append({"ts": r.get("inserted_at"), "name": r["name"], "visitor": short(r.get("visitor_id")),
                          "path": r.get("path"), "game": r.get("game_name"), "device": r.get("device"),
                          "data": data_of(r)})
    no_shows = [k for k in key_lines if k["kind"] == "no_show"]
    if no_shows:
        by_name["no_show (log)"] = len(no_shows)
        for k in no_shows:
            items.append({"ts": k["ts"], "name": "no_show", "game": k["fields"].get("game"),
                          "data": {"seats": k["fields"].get("seats")}})
    items.sort(key=lambda i: i["ts"] or "")
    return {"by_name": by_name, "items": items[-60:]}


REJOIN_S = 5


def public_queue(site_events, first_seen, window):
    """How waits in the public queue ended. A `queue_leave` is always a wait
    that ended without a game (a matched player is taken out before any
    departure is recorded), unless the same player joins again within 5 s;
    a `game_view` after a join is the game. People
    are tracked visitors; a newcomer was first seen inside the window."""
    joins = found_waiting = leaves = under_10s = hinted = again = 0
    waiting_since, just_left = {}, {}
    to_game = []
    joined, left, played = {}, set(), set()
    for r in site_events:
        name = r.get("name")
        if name not in ("queue_join", "queue_leave", "game_view"):
            continue
        d = data_of(r)
        if name != "game_view" and d.get("queue") != "public":
            continue
        pid, vid, at = r.get("player_id"), r.get("visitor_id"), ts_of(r)
        if name == "queue_join":
            joins += 1
            found_waiting += 1 if (d.get("waiting") or 0) > 0 else 0
            waiting_since[pid] = at
            gone = just_left.pop(pid, None)
            if gone and at and (at - gone[0]).total_seconds() <= REJOIN_S:
                # A double tap on Join, or a second thought: not a wait given up.
                again += 1
                leaves -= 1
                under_10s -= gone[1]
                hinted -= gone[2]
                if not gone[3]:
                    left.discard(vid)
            if tracked(vid):
                joined.setdefault(vid, at)
        elif name == "queue_leave":
            leaves += 1
            early, saw = int((d.get("waited_ms") or 0) < 10000), int(bool(d.get("hinted")))
            under_10s += early
            hinted += saw
            just_left[pid] = (at, early, saw, vid in left)
            waiting_since.pop(pid, None)
            if tracked(vid):
                left.add(vid)
        else:
            since = waiting_since.pop(pid, None)
            if since and at:
                to_game.append((at - since).total_seconds())
            if vid in joined and at and at >= joined[vid]:
                played.add(vid)
    newcomers = [v for v in joined if first_seen.get(v) and ts_of({"x": first_seen[v]}, "x") >= window.start]
    to_game.sort()
    return {
        "joins": joins, "found_waiting": found_waiting, "people": len(joined),
        "leaves": leaves, "leaves_rejoined": again, "leaves_under_10s": under_10s, "leaves_hinted": hinted,
        "people_left": len(left & set(joined)), "people_no_game": len(set(joined) - played),
        "newcomers": {"joined": len(newcomers), "no_game": len([v for v in newcomers if v not in played]),
                      "left": len([v for v in newcomers if v in left])},
        "join_to_game_median_s": round(to_game[len(to_game) // 2], 1) if to_game else None,
    }


def _left_before(doc, seat, t):
    """Did this seat's person go before `t` and never come back?"""
    out = None
    for e in ev.events_of(doc):
        if e.get("p") != seat:
            continue
        if e.get("e") in ("leave", "abandon"):
            out = e.get("t")
        elif e.get("e") == "join":
            out = None
    return out is not None and out < t


def newcomers(site_events, games, first_seen, window):
    """People first seen in the window who played, and how many of them were
    gone before the first hand of their first game was scored."""
    who = {}
    for r in site_events:
        vid = r.get("visitor_id")
        if tracked(vid) and r.get("player_id") and first_seen.get(vid) and \
                ts_of({"x": first_seen[vid]}, "x") >= window.start:
            who.setdefault(r["player_id"], vid)
    first = {}
    for g in games:
        if not (g["doc"] and g["start"] and g["end"] and window.contains(g["end"])):
            continue
        for p in ev.human_seats(g["doc"]):
            vid = who.get(p.get("id"))
            if vid and (vid not in first or g["start"] < first[vid][0]["start"]):
                first[vid] = (g, p.get("seat"))
    quit_ = []
    for vid, (g, seat) in first.items():
        scored = next((e.get("t") for e in ev.events_of(g["doc"]) if e.get("e") == "score"), None)
        if scored is None or _left_before(g["doc"], seat, scored):
            quit_.append({"visitor": short(vid), "game": g["name"]})
    return {"played": len(first), "quit_first_hand": len(quit_), "items": quit_[:30],
            "pct": round(100.0 * len(quit_) / len(first), 1) if first else None}


def people(site_events, games, window, first_seen=None):
    """One row a person: the games they sat in that ended in the window, by
    how each ended. A person is a tracked visitor; the ids of an untracked
    one (Europe) change with every page, so those are rows by player id."""
    visitor_of, seen = {}, {}
    for r in site_events:
        vid, pid = r.get("visitor_id"), r.get("player_id")
        if pid and tracked(vid):
            visitor_of.setdefault(pid, vid)
        if tracked(vid) and r.get("device"):
            seen.setdefault(vid, "%s %s" % (r.get("device"), r.get("browser") or ""))
    rows = {}
    for g in games:
        if not (g["end"] and window.contains(g["end"])):
            continue
        for p in g["players"]:
            if p.get("bot"):
                continue
            pid = p.get("id")
            vid = visitor_of.get(pid)
            key = "v:" + short(vid) if vid else "p:" + short(pid)
            row = rows.setdefault(key, {"who": key, "names": set(), "device": (seen.get(vid) or "?").strip(),
                                        "new": bool(first_seen and vid and first_seen.get(vid) and
                                                    ts_of({"x": first_seen[vid]}, "x") >= window.start),
                                        "games": 0, "game_ids": [], "ends": {}, "own_moves": 0, "first": None, "last": None})
            row["games"] += 1
            row["game_ids"].append(g["name"])
            row["names"].add(p.get("name") or "?")
            _inc(row["ends"], ending(g)["code"])
            for s in ev.seat_stats(g["doc"]) if g["doc"] else ():
                if s["seat"] == p.get("seat"):
                    row["own_moves"] += s["own_moves"]
            a, b = timeutil.iso(g["start"]) if g["start"] else None, timeutil.iso(g["end"])
            row["first"] = min(x for x in (row["first"], a) if x) if (row["first"] or a) else None
            row["last"] = max(x for x in (row["last"], b) if x)
    out = [dict(r, names=sorted(r["names"])) for r in rows.values()]
    out.sort(key=lambda r: (-r["games"], r["who"]))
    return out


# --------------------------------------------------------------------------
# watches

def watch_values(report):
    """Live values for the baselines in docs/ops/watches.json."""
    g = report.get("games") or {}
    t = report.get("traffic") or {}
    n = report.get("nginx") or {}
    a = report.get("anomalies") or {}
    fivexx = sum(int(c) for s, c in (n.get("status") or {}).items() if str(s).startswith("5"))
    gt = t.get("game_taps") or {}
    tr = (a.get("trouble_events") or {}).get("by_name") or {}
    return {
        "games_per_day": g.get("per_day_avg"),
        "tracked_visitors_per_day": t.get("per_day_avg"),
        "max_concurrent_games": g.get("peak_games"),
        "solo_rematch_within_60s_pct": (report.get("rematch") or {}).get("pct"),
        "newcomer_first_hand_quit_pct": (report.get("newcomers") or {}).get("pct"),
        "dead_tap_rate_pct": gt.get("dead_pct"),
        "crashes": len(g.get("crashes") or []),
        "no_shows": len(g.get("no_show_seats") or []),
        "http_5xx": fivexx,
        "client_errors": tr.get("client_error", 0),
    }


PER_DAY = ("games_per_day", "tracked_visitors_per_day")
MIN_DAY_HOURS = 20


def judge(value, baseline, hours=None):
    """"ok", "HIGH", "LOW", or "n/a" for a value against a baseline entry.
    A baseline with `"more_is_good": true` is never HIGH: "ok (above usual)".
    `hours` is given for a per-day figure: under 20 h there is no day to
    judge yet, since the site has quiet and busy hours."""
    if value is None or not isinstance(baseline, dict):
        return "n/a"
    if hours is not None and hours < MIN_DAY_HOURS:
        return "n/a (only %.0f h)" % hours
    v = _judge(value, baseline)
    return "ok (above usual)" if v == "HIGH" and baseline.get("more_is_good") else v


def _judge(value, baseline):
    lo, hi, exact = baseline.get("min"), baseline.get("max"), baseline.get("value")
    if lo is not None and value < lo:
        return "LOW"
    if hi is not None and value > hi:
        return "HIGH"
    if exact is not None and lo is None and hi is None:
        if exact == 0:
            return "ok" if value == 0 else "HIGH"
        return "ok" if value <= exact else "HIGH"
    return "ok"


def watch_detectors(report):
    """A live figure for each known watch id."""
    a = report.get("anomalies") or {}
    t = report.get("traffic") or {}
    ft = a.get("friend_table_summary") or {}
    keys = (report.get("app") or {}).get("key_counts") or {}
    ev_counts = t.get("events") or {}
    sc = a.get("session_id_changes") or {}
    pa = report.get("pauses") or {}
    tr = (a.get("trouble_events") or {}).get("by_name") or {}
    rm = report.get("rematch") or {}
    pq = report.get("public_queue") or {}
    return {
        "bot-hint-at-once": "public joins %s by %s people; left without a game %s (%s under 10 s); "
                            "never played %s; newcomers %s: %s never played" % (
            pq.get("joins"), pq.get("people"), pq.get("leaves"), pq.get("leaves_under_10s"),
            pq.get("people_no_game"), (pq.get("newcomers") or {}).get("joined"),
            (pq.get("newcomers") or {}).get("no_game")),
        "left-behind-game": "games left for a friend table: %s" % keys.get("left_behind", 0),
        "ff-seat-lockout": "%s mid-hand id change(s) (%s changes, %s visitors); cannot-join: %s" % (
            sc.get("mid_hand"), sc.get("changes"), sc.get("visitors"),
            (a.get("cannot_join_refusals") or {}).get("by_class")),
        "public-play-again": "next_game public %s; solo rematch within 60 s %s%% of %s" % (
            (ft.get("next_game") or {}).get("public", 0), rm.get("pct"), rm.get("solo_finished")),
        "friend-leaves-pause": "away pauses %s: back %s, resume %s, ran out %s" % (
            (pa.get("away") or {}).get("pauses"), (pa.get("away") or {}).get("back"),
            (pa.get("away") or {}).get("resume"), (pa.get("away") or {}).get("ran_out")),
        "empty-hand-wait": "empty pauses %s: back %s, ran out %s; reopened finished %s; cannot join %s" % (
            (pa.get("empty") or {}).get("pauses"), (pa.get("empty") or {}).get("back"),
            (pa.get("empty") or {}).get("ran_out"), keys.get("reopened_finished", 0),
            keys.get("cannot_join", 0)),
        "next-game-3-4-humans": "3+ human friend games: %s; next_game private %s, start_now %s" % (
            len(ft.get("three_plus_human_games") or []), (ft.get("next_game") or {}).get("private", 0),
            ft.get("start_now", 0)),
        "facebook-link-checker": "no-seat lines %s; seat_held events %s" % (
            keys.get("no_seat", 0), ev_counts.get("seat_held", 0)),
        "signup-errors": "signup_error %s; sign-ups %s (email confirmed %s); email send failures %s" % (
            tr.get("signup_error", 0), (t.get("signups") or {}).get("total"),
            (t.get("signups") or {}).get("email_confirmed_in_window"), keys.get("email_failed", 0)),
    }
