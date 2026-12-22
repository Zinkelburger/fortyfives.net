"""journald entries: parsing, app line structure, normalization, grouping.

An entry here is a dict: `ts` (aware UTC datetime), `ident` (the
SYSLOG_IDENTIFIER, e.g. fortyfives-web-blue-1), `prio` (int or None) and
`msg` (the line, already scrubbed when it came from the sanitizing
sources).
"""
import json
import re
from collections import OrderedDict

from ff_lib import timeutil

APP_IDENTS = ("fortyfives-web-blue-1", "fortyfives-web-green-1")
NGINX_IDENTS = ("fortyfives-nginx-1",)
HOST_IDENTS = ("fortyfives-alert", "fortyfives-watch", "fortyfives-host-check",
               "fortyfives-quiet-reboot", "fortyfives-login-alert",
               "fortyfives-db_backup-1", "fortyfives-certbot-1")
# Host-side units whose lines matter for a brief (systemd's own lines for
# them carry the unit name in the message).
HOST_UNIT_WORDS = ("fortyfives-", "reboot", "Reboot", "Failed", "failed")

LEVELS = ("debug", "info", "notice", "warning", "warn", "error", "critical", "alert", "emergency")
_LEVEL_RANK = {l: i for i, l in enumerate(LEVELS)}
# Production prints `$date $time $metadata[$level] $message` since v2.0.1.71;
# before that the line began at the time.
_APP_LINE = re.compile(
    r"^(?:\d{4}-\d\d-\d\d\s+)?(?P<clock>\d\d:\d\d:\d\d(?:\.\d+)?)\s+(?P<meta>(?:[a-z_]+=\S+\s+)*)"
    r"\[(?P<level>[a-z]+)\]\s?(?P<text>.*)$",
    re.S)
_REQUEST_ID = re.compile(r"request_id=(\S+)")


def _message(value):
    if isinstance(value, list):
        try:
            return bytes(value).decode("utf-8", "replace")
        except (TypeError, ValueError):
            return ""
    if value is None:
        return ""
    return str(value)


def parse_json_line(line):
    """One `journalctl -o json` line -> entry, or None for a separator
    (`-- Boot ...`, `-- cursor: ...`, `-- No entries --`) or junk."""
    line = line.strip()
    if not line or line.startswith("--"):
        return None
    try:
        d = json.loads(line)
    except ValueError:
        return None
    if not isinstance(d, dict):
        return None
    return from_fields(d)


def from_fields(d):
    us = d.get("__REALTIME_TIMESTAMP") or d.get("_SOURCE_REALTIME_TIMESTAMP")
    try:
        ts = timeutil.from_epoch_us(us)
    except (TypeError, ValueError):
        return None
    prio = d.get("PRIORITY")
    try:
        prio = int(prio) if prio is not None else None
    except ValueError:
        prio = None
    return {"ts": ts, "ident": d.get("SYSLOG_IDENTIFIER") or d.get("_COMM") or "?",
            "prio": prio, "msg": _message(d.get("MESSAGE")).rstrip("\n")}


_SHORT_ISO = re.compile(
    r"^(?P<ts>\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:?\d\d)?)\s+(?P<host>\S+)\s+"
    r"(?P<ident>[^\s\[:]+)(?:\[\d+\])?:\s?(?P<msg>.*)$")


def parse_short_iso_line(line):
    """One `journalctl -o short-iso --utc` line -> entry; None for the
    `-- Boot <id> --` / `-- No entries --` separators and anything else."""
    line = line.rstrip("\n")
    if not line or line.startswith("-- "):
        return None
    m = _SHORT_ISO.match(line)
    if not m:
        return None
    ts = m.group("ts")
    if re.search(r"[+-]\d\d\d\d$", ts):
        ts = ts[:-2] + ":" + ts[-2:]
    try:
        when = timeutil.parse_iso(ts)
    except ValueError:
        return None
    return {"ts": when, "ident": m.group("ident"), "prio": None, "msg": m.group("msg")}


def parse_lines(lines):
    """Entries from journalctl output in either JSON or short-iso form,
    separators skipped."""
    for line in lines:
        s = line.strip()
        if not s or s.startswith("--"):
            continue
        e = parse_json_line(s) if s.startswith("{") else parse_short_iso_line(line)
        if e is not None:
            yield e


def app_parts(msg):
    """(level, request_id, text) of an app line, or (None, None, msg) for a
    continuation line (`  Parameters: ...`, crash report lines)."""
    m = _APP_LINE.match(msg or "")
    if not m:
        return None, None, msg
    rid = _REQUEST_ID.search(m.group("meta") or "")
    return m.group("level"), (rid.group(1) if rid else None), m.group("text")


def game_of(msg):
    """The game= an app line carries in front of its level, or None."""
    m = re.search(r"\bgame=([0-9A-F]{12})\b", (msg or "").split("[", 1)[0])
    return m.group(1) if m else None


def level_at_least(level, floor):
    if level is None:
        return False
    return _LEVEL_RANK.get(level, 0) >= _LEVEL_RANK.get(floor, 0)


_NORMALIZERS = [
    (re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I), "<uuid>"),
    (re.compile(r"\bip:[0-9a-f]{10}\b"), "<ip>"),
    (re.compile(r"[\w.%+*-]+@[\w-]+(?:\.[\w-]+)+"), "<email>"),
    (re.compile(r"(?<![\w.])\d{1,3}(?:\.\d{1,3}){3}(?![\w.])"), "<ip>"),
    (re.compile(r"\b[0-9A-F]{12}\b"), "<game>"),
    (re.compile(r"#(PID|Reference|Port)<[\d.]+>"), r"#\1<N>"),
    (re.compile(r"\brequest_id=\S+"), "request_id=<id>"),
    (re.compile(r"\b[0-9a-f]{8,}\b"), "<hex>"),
    (re.compile(r"(?<![A-Za-z])-?\d+(?:\.\d+)?"), "N"),
]


def normalize(text):
    """A line with its ids and numbers replaced, so lines that differ only
    in those group together: UUIDs -> <uuid>, game names -> <game>, long
    hex -> <hex>, hashed IPs -> <ip>, numbers -> N."""
    t = text or ""
    for pattern, repl in _NORMALIZERS:
        t = pattern.sub(repl, t)
    return " ".join(t.split())


def group(entries, key=lambda e: e["msg"]):
    """[{pattern, count, first, last, example, idents}] by normalized text,
    most frequent first."""
    groups = OrderedDict()
    for e in entries:
        k = normalize(key(e))
        g = groups.get(k)
        if g is None:
            g = groups[k] = {"pattern": k, "count": 0, "first": e["ts"], "last": e["ts"],
                             "example": e["msg"][:300], "idents": set()}
        g["count"] += 1
        g["last"] = max(g["last"], e["ts"])
        g["first"] = min(g["first"], e["ts"])
        g["idents"].add(e["ident"])
    out = []
    for g in groups.values():
        g = dict(g)
        g["first"] = timeutil.iso(g["first"])
        g["last"] = timeutil.iso(g["last"])
        g["idents"] = sorted(g["idents"])
        out.append(g)
    out.sort(key=lambda g: (-g["count"], g["first"]))
    return out


# Key app lines worth reading one by one.
KEY_LINES = OrderedDict([
    ("cannot_join", re.compile(r"User (?P<user>\S+) cannot join game (?P<game>\S+?),")),
    ("no_seat", re.compile(r"Private lobby (?P<lobby>\S+): (?P<user>\S+) opened the link, no seat \((?P<why>[^)]*)\)(?P<said>.*)")),
    ("reopened_finished", re.compile(r"User (?P<user>\S+) reopened finished game (?P<game>\S+)")),
    ("left_behind", re.compile(r"Private lobby (?P<lobby>\S+): (?P<user>\S+) left game (?P<game>\S+), which nobody was at")),
    ("link_opened_no_table", re.compile(r"Private lobby (?P<lobby>\S+): link opened but (?P<status>.*)")),
    ("no_show", re.compile(r"Game (?P<game>\S+): human seat\(s\) (?P<seats>[\d, ]+) not connected")),
    ("left_empty", re.compile(r"Game (?P<game>\S+): left empty, no place to wait")),
    ("server_full", re.compile(r"Game (?P<game>\S+) not started: the server is full")),
    ("log_not_saved", re.compile(r"Game (?P<game>\S+): log not saved")),
    ("game_crash", re.compile(r"GameController crashed")),
    ("game_not_started", re.compile(r"Failed to start game (?P<game>\S+?):|Game (?P<old>\S+): event=next_game_failed")),
    ("email_failed", re.compile(r"Could not send (?:confirmation|password reset|email-change)")),
    ("analytics_dropped", re.compile(r"Analytics writer: .*not saved|Analytics writer: a write|site event not recorded|"
                                     r"Site event budget|Tap log (?:budget|for game \S+ stopped)")),
    ("event_rate", re.compile(r"(?i)too many events|event rate|events over \d+ a second dropped")),
    ("sign_in_refused", re.compile(r"(Google|Password) sign-in (refused|failed|could not|raised)")),
    ("slot", re.compile(r"Slot \w+: (draining|taking traffic)")),
])

_GAME_ENDED = re.compile(
    r"Game (?P<game>\S+) \((?P<queue>\w+)(?: (?P<lobby>\S+))?\) ended: (?P<how>\w+) after "
    r"(?P<hands>\d+) hand\(s\), (?P<secs>\d+)s, (?P<humans>\d+) human\(s\)")
_GAME_START = re.compile(
    r"Game (?P<game>\S+) starting from the (?P<queue>\w+) queue(?: (?P<lobby>\S+))?: "
    r"(?P<humans>\d+) human\(s\) \[(?P<ids>[^\]]*)\], (?P<bots>\d+) bot\(s\)")
_SENT = re.compile(r"^(?:Sent \d+|Replied|CONNECTED TO \S+)\b.*?\bin (?P<n>\d+(?:\.\d+)?)(?P<unit>ms|µs|us|s)\s*$")
_REQUEST = re.compile(r"^(?P<method>GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS) (?P<path>\S+)")


_QUEUE_JOIN = re.compile(r"^Queue: [0-9a-f]{8} joined ")


def key_line(text):
    """(kind, fields) of a key line, or (None, None)."""
    for kind, pattern in KEY_LINES.items():
        m = pattern.search(text or "")
        if m:
            return kind, m.groupdict()
    return None, None


def game_start(text):
    m = _GAME_START.search(text or "")
    return m.groupdict() if m else None


def game_ended(text):
    m = _GAME_ENDED.search(text or "")
    return m.groupdict() if m else None


def duration_ms(text):
    """The milliseconds a `Sent 200 in 512ms` / `Replied in 3s` line names."""
    m = _SENT.search(text or "")
    if not m:
        return None
    n = float(m.group("n"))
    unit = m.group("unit")
    if unit in ("µs", "us"):
        return n / 1000.0
    if unit == "s":
        return n * 1000.0
    return n


def app_summary(entries, slow_ms=500, key_limit=200):
    """What the app's lines in a window say: counts by level, warnings and
    errors grouped, key lines in order, slow requests with their paths."""
    entries = list(entries)
    levels = {}
    problems = []
    keys = []
    slow = []
    last_request = {}
    starts = []
    ends = []
    queue_joins = []
    previous_problem = None
    for e in entries:
        level, rid, text = app_parts(e["msg"])
        if level is None:
            # A continuation of a warning or error is part of it.
            if previous_problem is not None and text.strip():
                previous_problem["msg"] += " | " + text.strip()[:200]
            continue
        previous_problem = None
        levels[level] = levels.get(level, 0) + 1
        if level_at_least(level, "warning"):
            # A crash line names its game only in front of the level.
            at = game_of(e["msg"])
            item = {"ts": e["ts"], "ident": e["ident"], "msg": "[%s] %s%s" % (
                level, text, " {game=%s}" % at if at and at not in text else "")}
            problems.append(item)
            previous_problem = item
        req = _REQUEST.match(text)
        if req and rid:
            last_request[rid] = "%s %s" % (req.group("method"), req.group("path"))
        ms = duration_ms(text)
        if ms is not None and ms >= slow_ms:
            slow.append({"ts": timeutil.iso(e["ts"]), "ms": round(ms, 1),
                         "request": last_request.get(rid) if rid else None,
                         "line": text[:200], "ident": e["ident"]})
        if _QUEUE_JOIN.match(text):
            queue_joins.append(timeutil.iso(e["ts"]))
        kind, fields = key_line(text)
        if kind:
            keys.append({"ts": timeutil.iso(e["ts"]), "kind": kind, "fields": fields,
                         "ident": e["ident"], "line": text[:300]})
        st = game_start(text)
        if st:
            st["ts"] = timeutil.iso(e["ts"])
            starts.append(st)
        en = game_ended(text)
        if en:
            en["ts"] = timeutil.iso(e["ts"])
            ends.append(en)
    kinds = {}
    for k in keys:
        kinds[k["kind"]] = kinds.get(k["kind"], 0) + 1
    return {
        "lines": len(entries),
        "levels": levels,
        "problems": group(problems),
        "key_counts": kinds,
        "key_lines": keys[-key_limit:],
        "slow_requests": slow,
        "game_starts": starts,
        "game_ends": ends,
        "queue_joins": queue_joins,
    }


def host_summary(entries):
    """Alert, watch, host-check, quiet-reboot, login-alert and backup lines,
    plus any systemd line about a fortyfives unit or a failure."""
    keep = []
    for e in entries:
        ident = e["ident"]
        if ident in HOST_IDENTS or ident.startswith("fortyfives-") and ident not in APP_IDENTS + NGINX_IDENTS:
            keep.append(e)
        elif ident in ("systemd", "systemd-logind") and any(w in e["msg"] for w in HOST_UNIT_WORDS):
            keep.append(e)
    return {
        "lines": [{"ts": timeutil.iso(e["ts"]), "ident": e["ident"], "msg": e["msg"][:300]} for e in keep[-300:]],
        "by_ident": _count(e["ident"] for e in keep),
        "alerts": [{"ts": timeutil.iso(e["ts"]), "msg": e["msg"][:300]}
                   for e in keep if e["ident"] == "fortyfives-alert"],
        "reboots": [{"ts": timeutil.iso(e["ts"]), "msg": e["msg"][:300]}
                    for e in keep if e["ident"] == "fortyfives-quiet-reboot"],
    }


def _count(items):
    out = {}
    for i in items:
        out[i] = out.get(i, 0) + 1
    return out
