"""Can this window's data be trusted? Checks of the sources against each
other, run with every brief and check.

The reports are only as good as the lines the parsers read. On 2026-12-19
production began to print the date before the time, the app-line pattern
stopped matching, and the brief said "0 errors" of a log it had not read.
Each check here exists so that kind of failure announces itself instead of
looking like a quiet day.

A result is {"id", "status", "what", "examples", "means"}:

    ok    checked, nothing wrong
    note  a known quirk; the figures are right, but a raw line can mislead
    warn  some records are off: the figures it names may be a little wrong
    bad   the source was not read or contradicts another: do not use the
          figures it names
    skip  could not be checked (and why)
"""
import re

from ff_lib import events as ev
from ff_lib import journal, timeutil

STATUSES = ("ok", "note", "warn", "bad", "skip")
# Clocks further apart than this are wrong, not slow (measured over 30 days:
# app lines at most 0.06 s, nginx's whole seconds at most 1.5 s).
CLOCK_S = 5.0
EDGE_S = 15

# What the app writes over several lines, or without a clock, on purpose.
_CONTINUATION = re.compile(r"^(\s|$|\*|\(|\||\*\*|Parameters:|Transport:|Serializer:|State:|Last message)")
_PRINTED = re.compile(r"^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d(?:\.\d+)?)\s")
_META_GAME = re.compile(r"\bgame=([0-9A-F]{12})\b")
_TEXT_GAME = re.compile(r"^Game ([0-9A-F]{12})\b")
_STAMP = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?$")

KNOWN_EVENTS = frozenset((
    "deal", "redeal", "bid", "kitty", "discard", "play_start", "play", "trick", "score", "idle", "watch",
    "resume", "pause", "unpause", "abandon", "leave", "join", "sit", "end"))
KNOWN_SITE_EVENTS = frozenset((
    "page_view", "page_leave", "page_exit", "page_hidden", "page_shown", "tap", "game_view", "queue_join",
    "queue_leave", "bot_added", "abandon", "next_game", "start_now", "partners_changed", "private_created",
    "refused", "client_error", "signup_error", "no_connect", "seat_held", "code_typed", "rules_read", "rules_jump",
    "rules_replay", "rules_print", "play_along", "partners_opened", "link_copied"))


def _r(id_, status, what, means="", examples=()):
    examples = [str(e) for e in examples]
    more = ["(+%d more)" % (len(examples) - 5)] if len(examples) > 5 else []
    return {"id": id_, "status": status, "what": what, "means": means, "examples": examples[:5] + more}


# What to run for a check that is not ok (findings.py aims it at the window).
NEXT = {
    "app-log-read": "scripts/ff logs --app --since 24h --limit 20",
    "app-clock": "scripts/ff logs --app --since 24h --limit 20",
    "nginx-read": "scripts/ff logs --nginx --since 24h --limit 20",
    "nginx-clock": "scripts/ff logs --nginx --since 24h --limit 20",
    "log-gaps": "scripts/ff logs --all --since 24h --grep 'Started|Stopped|journal'",
    "games-not-saved": "scripts/ff logs --since 24h --grep 'log not saved'",
    "events-vs-log": "scripts/ff logs --since 24h --grep 'Analytics writer|budget|not recorded'",
}


def _off(seconds):
    """How far a clock is off, in words: `seconds` is what it says minus what
    is true. Whole hours are a time zone, whole days a wrong date."""
    way = "ahead" if seconds > 0 else "behind"
    hours = abs(seconds) / 3600.0
    if hours >= 0.9 and abs(hours - round(hours)) < 0.02:
        n = int(round(hours))
        if n % 24 == 0:
            return "%d day%s %s: a wrong date" % (n // 24, "" if n == 24 else "s", way)
        berlin = ", as Berlin is in %s" % {1: "winter", 2: "summer"}[n] if way == "ahead" and n in (1, 2) else ""
        return "%d h %s: a time zone%s, not a slow clock" % (n, way, berlin)
    return "%.0f s %s" % (abs(seconds), way)


# --- one source at a time ---------------------------------------------------

def app_lines(entries):
    """Were the app's lines read, and do their printed clocks agree with the
    journal's?"""
    total = read = 0
    unread, late = [], []
    for e in entries:
        msg = e["msg"] or ""
        level, _, _ = journal.app_parts(msg)
        if level is None:
            if not _CONTINUATION.match(msg):
                total += 1
                unread.append(e)
            continue
        total += 1
        read += 1
        m = _PRINTED.match(msg)
        if m:
            off = (e["ts"] - timeutil.parse_iso(m.group(1) + "T" + m.group(2))).total_seconds()
            if abs(off) > CLOCK_S:
                late.append((off, e))
    out = []
    share = len(unread) / float(total) if total else 0.0
    shown = ["%s %s" % (timeutil.iso_z(e["ts"]), e["msg"][:120]) for e in unread]
    if not total:
        out.append(_r("app-log-read", "warn", "no app log lines in the window",
                      "Errors, refusals and game starts cannot be seen. If games were played, the log is missing."))
    elif share > 0.2:
        out.append(_r("app-log-read", "bad", "%d of %d app log lines were not understood" % (len(unread), total),
                      "The app's log format changed. App errors, refusals and key lines read as zero here but are "
                      "UNKNOWN. Fix _APP_LINE in scripts/ff_lib/journal.py.", shown))
    elif share > 0.02 and len(unread) > 5:
        out.append(_r("app-log-read", "warn", "%d of %d app log lines were not understood" % (len(unread), total),
                      "Some lines are not counted anywhere: read the examples.", shown))
    else:
        out.append(_r("app-log-read", "ok", "%d app log lines read (%d not understood)" % (read, len(unread)),
                      examples=shown))
    if late:
        worst = max(late, key=lambda x: abs(x[0]))
        out.append(_r("app-clock", "bad" if len(late) > read * 0.2 else "warn",
                      "%d of %d app log lines print a wrong time: the clock in the line is %s" % (
                          len(late), read, _off(-worst[0])),
                      "The figures here are right: they use the journal's time (the first column of ff logs). Anyone "
                      "who reads the time inside the line is misled. Fix it in the app: `utc_log: true` in "
                      "config/prod.exs, and TZ in the container.",
                      ["%s %s" % (timeutil.iso_z(e["ts"]), e["msg"][:120]) for _, e in late]))
    elif read:
        out.append(_r("app-clock", "ok", "times printed by the app agree with the journal"))
    return out


def nginx_lines(stats):
    out = []
    lines, unread = stats.get("lines", 0), stats.get("unread", 0)
    if not lines:
        return [_r("nginx-read", "warn", "no nginx lines in the window",
                   "Page loads, 5xx and scanners cannot be seen.")]
    if unread > max(5, lines * 0.02):
        out.append(_r("nginx-read", "bad" if unread > lines * 0.2 else "warn",
                      "%d of %d nginx lines were not understood" % (unread, lines),
                      "The access log format changed: request and 5xx counts are too low. Fix _ACCESS in "
                      "scripts/ff_lib/nginx.py.", stats.get("unread_examples") or ()))
    else:
        out.append(_r("nginx-read", "ok", "%d nginx lines read (%d not understood)" % (lines, unread)))
    if stats.get("clock_off"):
        out.append(_r("nginx-clock", "warn", "%d of %d nginx lines print a wrong time: the clock in the line is %s" % (
            stats["clock_off"], lines, _off(-(stats.get("clock_worst") or 0))),
            "The figures here are right: they use the journal's time. The time in [brackets] of the raw line is wrong. "
            "Look at nginx's log_format and at what forwards its log.", stats.get("clock_examples") or ()))
    else:
        out.append(_r("nginx-clock", "ok", "nginx times agree with the journal"))
    return out


def holes(stamps, window, limit_min):
    """[(from, to, minutes)] with no line from anything."""
    marks = sorted(set(stamps))
    edges = [window.start] + marks + [window.end]
    found = []
    for a, b in zip(edges, edges[1:]):
        minutes = (b - a).total_seconds() / 60.0
        if minutes > limit_min:
            found.append((a, b, minutes))
    return found


def _inside(ts, found):
    return ts is not None and any(a <= ts <= b for a, b, _ in found)


def gaps(found, limit_min, games=()):
    """The stretches of `holes`. Games that ended in one prove that lines are
    missing: the site was not quiet."""
    if found:
        played = sum(1 for g in games if _inside(g["end"], found))
        return [_r("log-gaps", "bad" if played else "warn", "no log line at all for %s%s" % (
            ", ".join("%d min" % m for _, _, m in found[:5]),
            ", yet %d game(s) ended in that time: the log is missing" % played if played else ""),
            "Errors, refusals and page loads in those stretches are UNKNOWN, not zero. Games, visitors and taps come "
            "from the database and are complete.",
            ["%s .. %s" % (timeutil.iso_z(a), timeutil.iso_z(b)) for a, b, _ in found])]
    return [_r("log-gaps", "ok", "no stretch over %d min without a log line" % limit_min)]


def _odd_times(rows):
    """Rows whose time is not text like 2026-12-17T19:33:33. No window finds
    them, so they come from a query of their own."""
    if not rows:
        return [_r("event-times", "ok", "every stored time has the usual form")]
    return [_r("event-times", "bad", "%s%d row(s) have a time in another format" % (
        "at least " if len(rows) >= 200 else "", len(rows)),
        "Times are compared as text (2026-12-17T19:33:33), so these rows are missing from every figure here. Find what "
        "writes them (grep the event's name in lib/): it must store a T between date and time.",
        ["%s id %s %s %r" % (r.get("tbl"), r.get("id"), r.get("name"), r.get("inserted_at")) for r in rows])]


def site_events(rows, now):
    out = []
    good = [(r, timeutil.parse_iso(r["inserted_at"])) for r in rows if _STAMP.match(str(r.get("inserted_at") or ""))]
    future = [r for r, t in good if (t - now).total_seconds() > CLOCK_S]
    back = []
    newest = None
    for r, t in good:
        if newest is not None and (newest - t).total_seconds() > CLOCK_S:
            back.append((r, (newest - t).total_seconds()))
        newest = t if newest is None else max(newest, t)
    if future or back:
        out.append(_r("event-order", "warn", "%d site event(s) are in the future, %d were stored after a later one" % (
            len(future), len(back)),
            "The server's clock moved, or rows were stored late: do not read their order as what happened first.",
            ["id %s %s %s" % (r.get("id"), r.get("name"), r.get("inserted_at")) for r in
             future + [b[0] for b in back]]))
    elif rows:
        out.append(_r("event-order", "ok", "%d site events in order, none in the future" % len(rows)))
    names = {}
    for r in rows:
        if r.get("name") not in KNOWN_SITE_EVENTS:
            names[r.get("name")] = names.get(r.get("name"), 0) + 1
    if names:
        out.append(_r("event-names", "note", "site events ff does not know: %s" % ", ".join(
            "%s %d" % kv for kv in sorted(names.items())),
            "They are in no total. Find what sends them (grep the name in lib/), then add them to "
            "KNOWN_SITE_EVENTS in scripts/ff_lib/integrity.py."))
    return out


def game_records(games, window):
    """Each saved game against itself."""
    bad = {"undecoded": [], "clock": [], "order": [], "hands": [], "score": [], "winner": []}
    unknown = {}
    n = 0
    for g in games:
        if not (g["end"] and window.contains(g["end"])):
            continue
        n += 1
        if not g["doc"]:
            bad["undecoded"].append(g["name"])
            continue
        evs = ev.events_of(g["doc"])
        dur = g["duration_ms"] or 0
        if g["start"] is not None:
            gap = (g["end"] - g["start"]).total_seconds() - dur / 1000.0
            if abs(gap) > CLOCK_S:
                bad["clock"].append("%s start and end are %.0f s apart, its clock counted %.0f s" % (
                    g["name"], (g["end"] - g["start"]).total_seconds(), dur / 1000.0))
        ts = [e.get("t") or 0 for e in evs]
        if any(b < a for a, b in zip(ts, ts[1:])) or any(t < 0 or t > dur + 5000 for t in ts):
            bad["order"].append(g["name"])
        scores = [e for e in evs if e.get("e") == "score"]
        hands = len(scores)
        last = [scores[-1].get("t1"), scores[-1].get("t2")] if scores else [0, 0]
        if g["score"][0] is not None and list(g["score"])[:2] != last:
            bad["score"].append("%s ends at %s to %s in its row, %s to %s in its last scored hand" % (
                (g["name"],) + tuple(g["score"][:2]) + tuple(last)))
        if g["hands"] is not None and hands != g["hands"]:
            bad["hands"].append("%s has %d scored hands, its row says %s" % (g["name"], hands, g["hands"]))
        won = ev.win_ms(g["doc"]) is not None
        if won != (g["ended"] == "finished") and g["ended"] != "crash":
            bad["winner"].append("%s is %s %s a winning hand" % (g["name"], g["ended"], "with" if won else "without"))
        for e in evs:
            if e.get("e") not in KNOWN_EVENTS:
                unknown[e.get("e")] = unknown.get(e.get("e"), 0) + 1
    out = []
    words = {"undecoded": ("bad", "game(s) whose event log cannot be read", "Pauses, moves and who left are unknown for them."),
             "clock": ("warn", "game(s) whose start, end and length disagree", "Do not trust their times to the second."),
             "order": ("warn", "game(s) with events out of order or outside the game", "Their timeline is not what happened."),
             "hands": ("warn", "game(s) whose hand count is wrong", "Use the scored hands in the timeline."),
             "score": ("warn", "game(s) whose saved score is not that of their last hand", "Use the last scored hand in the timeline."),
             "winner": ("warn", "game(s) whose ending and score disagree", "Check who won before saying a game was finished or abandoned.")}
    for key, items in bad.items():
        if items:
            status, what, means = words[key]
            out.append(_r("game-" + key, status, "%d %s" % (len(items), what), means, items))
    if unknown:
        out.append(_r("game-event-names", "warn", "game events ff does not know: %s" % ", ".join(
            "%s %d" % kv for kv in sorted(unknown.items(), key=str)),
            "They show as a bare word in ff game. Teach describe() in scripts/ff_lib/events.py."))
    if not out:
        out.append(_r("game-records", "ok", "%d saved games agree with themselves" % n))
    return out


# --- one source against another ---------------------------------------------

def _between(ts, lo, hi):
    return ts is not None and (lo is None or ts > lo) and (hi is None or ts < hi)


def log_against_games(app, games, window, db_to=None, journal_from=None, journal_to=None, readable=True, missing=()):
    """The app log says a game ended; its row must exist, and the reverse.
    Games that ended where the log is `missing` say nothing new."""
    if not app.get("lines") or not readable:
        return [_r("log-vs-games", "skip", "saved games not compared with the app log: %s" % (
            "the log was not understood" if app.get("lines") else "there is none"))]
    from datetime import timedelta
    edge = timedelta(seconds=EDGE_S)
    lo = max([window.start] + ([journal_from] if journal_from else [])) + edge
    hi = min([window.end] + [t for t in (db_to, journal_to) if t]) - edge
    logged = {e["game"]: e for e in app.get("game_ends") or []}
    saved = {g["name"]: g for g in games}
    lost = [e for n, e in logged.items() if n not in saved and _between(timeutil.parse_iso(e["ts"]), lo, hi)]
    silent = [g for n, g in saved.items() if n not in logged and _between(g["end"], lo, hi) and not _inside(g["end"], missing)]
    differ, off = [], []
    for n, e in logged.items():
        g = saved.get(n)
        if not g:
            continue
        if e.get("how") != g["ended"]:
            differ.append("%s: log says %s, row says %s" % (n, e.get("how"), g["ended"]))
        if g["end"] and abs((timeutil.parse_iso(e["ts"]) - g["end"]).total_seconds()) > CLOCK_S:
            off.append("%s: log %s, row %s" % (n, e["ts"], timeutil.iso(g["end"])))
    out = []
    if lost:
        out.append(_r("games-not-saved", "bad", "%d game(s) ended in the log but were not saved" % len(lost),
                      "They are missing from every games figure. Look for 'log not saved' in ff logs.",
                      ["%s ended %s (%s)" % (e["game"], e["ts"], e.get("how")) for e in lost]))
    if silent:
        out.append(_r("games-not-logged", "warn", "%d saved game(s) have no end line in the app log" % len(silent),
                      "The log is incomplete there, or its wording changed (_GAME_ENDED in journal.py).",
                      ["%s ended %s" % (g["name"], timeutil.iso_z(g["end"])) for g in silent]))
    if differ or off:
        out.append(_r("games-disagree", "warn", "%d game(s) differ between the log and the database" % (
            len(differ) + len(off)), "Say which source a figure came from.", differ + off))
    if not out:
        out.append(_r("log-vs-games", "ok", "every game that ended in the log was saved, and the reverse"))
    return out


def log_against_events(app, rows, window, db_to=None, journal_to=None, readable=True, missing=(), odd=()):
    """The app logs each public queue join and stores a site event for it.
    Where they differ, the side with fewer is the one that lost some."""
    if not app.get("lines") or not readable:
        return [_r("events-vs-log", "skip", "site events not compared with the app log: %s" % (
            "the log was not understood" if app.get("lines") else "there is none"))]
    hi = min([window.end] + [t for t in (db_to, journal_to) if t])
    logged = sum(1 for t in app.get("queue_joins") or [] if timeutil.parse_iso(t) < hi)
    stored = 0
    from ff_lib import analysis
    for r in rows:
        if r.get("name") == "queue_join" and analysis.data_of(r).get("queue") == "public":
            t = analysis.ts_of(r)
            stored += 1 if t and t < hi and not _inside(t, missing) else 0
    both = "%d public queue joins in the log, %d stored as site events" % (logged, stored)
    if abs(logged - stored) <= max(5, 0.15 * max(logged, stored)):
        return [_r("events-vs-log", "ok", both)]
    if stored > logged:
        return [_r("events-vs-log", "bad", both + ": the app log is losing lines",
                   "Errors and refusals may be missing. Games, visitors and taps come from the database and are right.")]
    if logged - stored <= sum(1 for r in odd if r.get("name") == "queue_join"):
        return [_r("events-vs-log", "note", both + ": the others are among the rows with a badly formed time",
                   "One fault, not two: see the finding about times in another format.")]
    return [_r("events-vs-log", "bad", both + ": %d site events are lost" % (logged - stored),
               "Visitors, taps and queue figures are too low. Games are right. Look for 'Analytics writer' and 'budget' in "
               "ff logs, then at lib/website_45s_v3/analytics/.")]


def mislabelled(entries):
    """`game=` in front of a line is the page's game, which for "Game X
    starting" after Play again was the game before (fixed in the app after
    v2.0.1.74): the name in the text is the right one."""
    found = []
    for e in entries:
        level, _, text = journal.app_parts(e["msg"])
        if level is None:
            continue
        said = _TEXT_GAME.match(text or "")
        meta = _META_GAME.search(e["msg"].split("[", 1)[0])
        if said and meta and said.group(1) != meta.group(1):
            found.append(e)
    if not found:
        return []
    return [_r("log-labels", "note", "%d log line(s) are labelled game=<another game>" % len(found),
               "Use the game named in the text (\"Game X starting\"), not the game= before it.",
               ["%s %s" % (timeutil.iso_z(e["ts"]), e["msg"][:130]) for e in found])]


def host_clock(now_host, asked_at, answered_at):
    """The host's clock against this laptop's, from one ssh call."""
    if now_host < asked_at - _seconds(CLOCK_S) or now_host > answered_at + _seconds(CLOCK_S):
        off = (now_host - asked_at).total_seconds() if now_host < asked_at else (now_host - answered_at).total_seconds()
        return _r("host-clock", "warn", "seen from this machine, the server's clock is %s" % _off(off),
                  "One of them is wrong. Every time in this report is the server's.")
    return _r("host-clock", "ok", "the server's clock agrees with this machine's")


def _seconds(n):
    from datetime import timedelta
    return timedelta(seconds=n)


def check(window, app_entries, other_stamps, app, nginx_stats, rows, games, now, ends=None, gap_min=30,
          odd_times=()):
    """Every check for a window. `ends` are where a laptop copy stops:
    {"database_to", "journal_to"} (ISO or None)."""
    ends = ends or {}
    when = lambda k: timeutil.parse_iso(ends[k]) if ends.get(k) else None  # noqa: E731
    db_to, journal_to = when("database_to"), when("journal_to")
    out = app_lines(app_entries)
    readable = out[0]["status"] != "bad"
    missing = []
    out += nginx_lines(nginx_stats)
    until = min([window.end, now] + ([journal_to] if journal_to else []))
    if until > window.start:
        missing = holes([e["ts"] for e in app_entries] + list(other_stamps) + list(nginx_stats.get("stamps") or ()),
                        timeutil.Window(window.start, until), gap_min)
        out += gaps(missing, gap_min, games)
    out += _odd_times(odd_times)
    out += site_events(rows, now)
    out += game_records(games, window)
    out += log_against_games(app, games, window, db_to=db_to, journal_to=journal_to, readable=readable, missing=missing)
    out += log_against_events(app, rows, window, db_to=db_to, journal_to=journal_to, readable=readable, missing=missing,
                              odd=odd_times)
    out += mislabelled(app_entries)
    return out


def verdict(checks):
    """"bad", "warn" or "ok" for the lot."""
    states = set(c["status"] for c in checks or ())
    return "bad" if "bad" in states else "warn" if "warn" in states else "ok"
