"""nginx access and error lines from the journal (fortyfives-nginx-1).

site.conf's `ff` format:

    $remote_addr - $remote_user [$time_local] "$request_method $ff_log_uri
    $server_protocol" $status $body_bytes_sent "$ff_log_referer"
    "$http_user_agent" "$http_x_forwarded_for"

`$remote_addr` is the visitor after real_ip (Cloudflare's addresses may set
it). `parse_access` classes the request with the raw address and then
keeps only its keyed hash. A websocket's 101 line is written when it
closes, so its time is the disconnect.
"""
import re
from datetime import datetime

from ff_lib import journal, sanitize, timeutil

_ACCESS = re.compile(
    r'^(?P<ip>\S+) - (?P<user>\S+) \[(?P<time>[^\]]+)\] "(?P<req>[^"]*)" (?P<status>\d{3}) '
    r'(?P<bytes>\d+|-) "(?P<ref>[^"]*)" "(?P<ua>[^"]*)"(?: "(?P<xff>[^"]*)")?')
_ERROR = re.compile(r"^\d{4}/\d\d/\d\d \d\d:\d\d:\d\d \[(?P<level>[a-z]+)\] (?P<text>.*)$")

_ROUTES = [
    (re.compile(r"^/game/[0-9A-Fa-f]{12}(?=/|$)"), "/game/:id"),
    (re.compile(r"^/play/[B-DF-HJ-NP-TV-Z]{4}(?=/|$)"), "/play/:code"),
    (re.compile(r"^/play/private/[^/?]+"), "/play/private/:id"),
    (re.compile(r"^/assets/.*"), "/assets/*"),
    (re.compile(r"^/images/.*"), "/images/*"),
    (re.compile(r"^/live/websocket.*"), "/live/websocket"),
    (re.compile(r"^/live/longpoll.*"), "/live/longpoll"),
    (re.compile(r"^/replays?/[^/?]+"), "/replay/:id"),
]


# The pages and files this site has. Anything else is a probe, whatever the
# browser it says it is.
_SITE = re.compile(r"^/($|\?|(play|game|rules|learn|analysis|privacy|users|auth|admin|assets|images|fonts|live|site|replays?"
                   r"|healthz)(/|\?|$)|(favicon|apple-touch|robots|sitemap|site\.webmanifest|manifest))")

QUIET_LEVELS = ("debug", "info", "notice")
_REQ_IN_ERROR = re.compile(r'request: "[^"]*"')


def route(path):
    p = path or ""
    for pattern, repl in _ROUTES:
        if pattern.search(p):
            return pattern.sub(repl, p)
    return p


def parse_access(msg, hasher, cls_hint=None):
    """A request as a dict with the address hashed and classed, or None.
    The raw address is not in the result. A line from the local index has
    its address hashed already and its class (made from the raw address at
    indexing time) in `cls_hint`."""
    m = _ACCESS.match(msg or "")
    if not m:
        return None
    req = m.group("req").split(" ")
    method = req[0] if req else "-"
    path = req[1] if len(req) > 1 else "-"
    raw_ip = m.group("ip")
    ua = m.group("ua")
    hashed = sanitize.is_hashed(raw_ip)
    cls = sanitize.classify(ip=None if hashed else raw_ip, ua=ua, path=path)
    xff = (m.group("xff") or "").split(",")[0].strip()
    if xff and xff not in ("-", raw_ip) and not sanitize.is_hashed(xff):
        cls = sanitize.stronger(cls, sanitize.classify(ip=xff, ua=ua, path=path))
    if cls_hint:
        cls = sanitize.stronger(cls, cls_hint)
    ref = m.group("ref")
    return {
        "ip": raw_ip if hashed else hasher.ip(raw_ip),
        "cls": cls,
        "method": method,
        "path": sanitize.scrub(path, hasher),
        "status": int(m.group("status")),
        "bytes": 0 if m.group("bytes") == "-" else int(m.group("bytes")),
        "ref": None if ref in ("", "-") else sanitize.scrub(ref, hasher)[:200],
        "ua": sanitize.scrub(ua, hasher)[:200],
    }


def parse_error(msg, hasher):
    m = _ERROR.match(msg or "")
    if not m:
        return None
    return {"level": m.group("level"), "text": sanitize.scrub(m.group("text"), hasher)[:400]}


def new_stats():
    """What `requests_from` counts about its own reading (see integrity.py)."""
    return {"lines": 0, "unread": 0, "unread_examples": [], "clock_off": 0, "clock_worst": 0.0,
            "clock_examples": [], "stamps": set()}


def _count_line(stats, e, hasher, read):
    msg = e["msg"] or ""
    if not msg.strip():
        return
    stats["lines"] += 1
    # One mark a minute is enough to see a gap.
    stats["stamps"].add(e["ts"].replace(second=0, microsecond=0))
    if not read:
        stats["unread"] += 1
        if len(stats["unread_examples"]) < 5:
            stats["unread_examples"].append("%s %s" % (timeutil.iso_z(e["ts"]), sanitize.scrub(msg, hasher)[:120]))
        return
    m = _ACCESS.match(msg)
    if not m:
        return
    try:
        printed = datetime.strptime(m.group("time"), "%d/%b/%Y:%H:%M:%S %z")
    except ValueError:
        stats["clock_off"] += 1
        return
    off = (e["ts"] - printed).total_seconds()
    if abs(off) > 5:
        stats["clock_off"] += 1
        if len(stats["clock_examples"]) < 5:
            stats["clock_examples"].append("logged %s, the line says [%s]" % (timeutil.iso_z(e["ts"]), m.group("time")))
        if abs(off) > abs(stats["clock_worst"]):
            stats["clock_worst"] = off


def requests_from(entries, hasher, stats=None):
    """(requests, error lines) from nginx journal entries; each request also
    has `ts` (ISO) from the journal. `stats` (`new_stats()`) is filled with
    how well the lines were read."""
    reqs, errors = [], []
    for e in entries:
        r = parse_access(e["msg"], hasher, e.get("cls"))
        er = parse_error(e["msg"], hasher) if r is None else None
        if stats is not None:
            _count_line(stats, e, hasher, r is not None or er is not None)
        if r is not None:
            r["ts"] = timeutil.iso_ms(e["ts"])
            reqs.append(r)
        elif er is not None:
            er["ts"] = timeutil.iso(e["ts"])
            errors.append(er)
    return reqs, errors


def _top(counter, n):
    return [{"key": k, "count": v} for k, v in sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))[:n]]


def _inc(d, k, by=1):
    d[k] = d.get(k, 0) + by


def summarize(reqs, errors=(), top=15):
    """Status histogram, failing paths, 429s, 404 scanners, classes."""
    status = {}
    by_class_reqs = {}
    by_class_ips = {}
    fivexx = {}
    fivexx_at = {}
    four29 = {}
    four29_ips = {}
    notfound_paths = {}
    notfound_ips = {}
    ip_class = {}
    ip_paths = {}
    agents = {}
    for r in reqs:
        _inc(status, str(r["status"]))
        _inc(by_class_reqs, r["cls"])
        ip_class[r["ip"]] = sanitize.stronger(ip_class.get(r["ip"]), r["cls"])
        key = "%s %s" % (r["method"], route(r["path"]))
        if r["status"] >= 500:
            k5 = "%s %s" % (r["status"], key)
            _inc(fivexx, k5)
            fivexx_at.setdefault(k5, []).append(r.get("ts") or "")
        if r["status"] == 429:
            _inc(four29, key)
            four29_ips.setdefault(key, set()).add(r["ip"])
        if r["status"] == 404:
            _inc(notfound_paths, route(r["path"]))
            _inc(notfound_ips, r["ip"])
            ip_paths.setdefault(r["ip"], set())
            if len(ip_paths[r["ip"]]) < 5:
                ip_paths[r["ip"]].add(r["path"][:80])
        if r["cls"] in ("bot_ua", "meta_as32934", "google_read_aloud"):
            _inc(agents, (r["cls"], r["ua"][:80]))
    for ip, cls in ip_class.items():
        by_class_ips.setdefault(cls, set()).add(ip)
    scanners = []
    for ip, n in sorted(notfound_ips.items(), key=lambda kv: -kv[1])[:top]:
        scanners.append({"ip": ip, "cls": ip_class.get(ip), "count_404": n,
                         "sample_paths": sorted(ip_paths.get(ip, ()))})
    err_groups = {}
    quiet = 0
    for e in errors:
        if e["level"] in QUIET_LEVELS:
            quiet += 1
            continue
        text = _REQ_IN_ERROR.sub('request: "<req>"', e["text"])
        _inc(err_groups, "[%s] %s" % (e["level"], journal.normalize(text)[:160]))
    by_cls_429 = {}
    visitors_429 = {}
    for r in reqs:
        if r["status"] == 429:
            cls = ip_class[r["ip"]]
            if cls == "other" and not _SITE.match(r["path"]):
                cls = "scanner"
            _inc(by_cls_429, cls)
            if cls == "other":
                _inc(visitors_429, "%s %s" % (r["method"], route(r["path"])))
    return {
        "requests": len(reqs),
        "status": dict(sorted(status.items())),
        "classes": {c: {"requests": by_class_reqs.get(c, 0), "addresses": len(by_class_ips.get(c, ()))}
                    for c in sanitize.CLASSES if by_class_reqs.get(c)},
        "5xx": [dict(x, first=min(fivexx_at[x["key"]]), last=max(fivexx_at[x["key"]])) for x in _top(fivexx, top)],
        "429_total": sum(four29.values()),
        "429_by_class": by_cls_429,
        "429_visitors": _top(visitors_429, top),
        "429": [{"key": k, "count": v, "addresses": len(four29_ips[k])}
                for k, v in sorted(four29.items(), key=lambda kv: (-kv[1], kv[0]))[:5]],
        "404_paths": _top(notfound_paths, top),
        "404_scanners": scanners,
        "agents": [{"cls": k[0], "ua": k[1], "count": v}
                   for k, v in sorted(agents.items(), key=lambda kv: -kv[1])[:top]],
        "errors": _top(err_groups, top),
        "notice_lines": quiet,
    }


def hits(reqs, needle, limit=300):
    """Requests whose path contains `needle`, oldest first."""
    out = [r for r in reqs if needle in (r.get("path") or "")]
    return out[-limit:]


def sanitize_line(msg, hasher):
    """(line with every address hashed and email masked, class of the
    request or None) for storing an nginx line without its raw address."""
    r = parse_access(msg, hasher)
    return sanitize.scrub(msg, hasher), (r["cls"] if r else None)
