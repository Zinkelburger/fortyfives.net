"""UTC windows: durations, ISO bounds, release times.

Every bound handed to SQLite is ISO with a T (`2026-12-17T19:33:33`): the
app's naive datetimes are stored that way, and a space-separated bound
compares wrong against them. Every bound handed to journalctl ends in
" UTC": the host clock is Europe/Berlin, and journalctl reads a bare time
in the host's zone.
"""
import glob
import os
import re
from datetime import datetime, timedelta, timezone

UTC = timezone.utc
ISO_T = "%Y-%m-%dT%H:%M:%S"

_DURATION = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*(s|sec|m|min|h|hr|d|day|days|w|wk)\s*$", re.I)
_UNITS = {"s": 1, "sec": 1, "m": 60, "min": 60, "h": 3600, "hr": 3600,
          "d": 86400, "day": 86400, "days": 86400, "w": 604800, "wk": 604800}
_RELEASE = re.compile(r"^v?\d+(\.\d+)+$")


def now_utc():
    return datetime.now(UTC).replace(microsecond=0)


def iso(dt):
    """`2026-12-17T19:33:33`, UTC, for SQLite."""
    return to_utc(dt).strftime(ISO_T)


def iso_ms(dt):
    """With milliseconds: `2026-12-17T19:33:33.250`."""
    return to_utc(dt).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]


def iso_z(dt):
    return iso(dt) + "Z"


def journal_ts(dt):
    """`2026-12-17 19:33:33 UTC`, for journalctl --since/--until."""
    return to_utc(dt).strftime("%Y-%m-%d %H:%M:%S") + " UTC"


def to_utc(dt):
    if dt.tzinfo is None:
        return dt.replace(tzinfo=UTC)
    return dt.astimezone(UTC)


def epoch_ms(dt):
    return int(to_utc(dt).timestamp() * 1000)


def from_epoch_ms(ms):
    return datetime.fromtimestamp(ms / 1000.0, UTC)


def from_epoch_us(us):
    return datetime.fromtimestamp(int(us) / 1e6, UTC)


def parse_duration(text):
    """`24h`, `7d`, `30m`, `90s`, `2w` -> timedelta; None if not a duration."""
    m = _DURATION.match(text or "")
    if not m:
        return None
    return timedelta(seconds=float(m.group(1)) * _UNITS[m.group(2).lower()])


def parse_iso(text):
    """An ISO-ish time as an aware UTC datetime. Accepts a date alone, a T or
    a space, fractions, and a trailing Z, +00:00 or " UTC". A time with no
    zone is UTC. Raises ValueError otherwise."""
    s = (text or "").strip()
    if not s:
        raise ValueError("empty time")
    s = re.sub(r"\s*UTC$", "", s, flags=re.I)
    if s.endswith(("Z", "z")):
        s = s[:-1] + "+00:00"
    s = s.replace(" ", "T", 1) if re.match(r"^\d{4}-\d\d-\d\d \d", s) else s
    if re.match(r"^\d{4}-\d\d-\d\d$", s):
        s += "T00:00:00"
    # Python 3.8's fromisoformat takes only 3 or 6 fraction digits.
    m = re.match(r"^(.*T\d\d:\d\d(?::\d\d)?)(\.\d+)?(.*)$", s)
    if m and m.group(2):
        frac = (m.group(2)[1:] + "000000")[:6]
        s = m.group(1) + "." + frac + m.group(3)
    dt = datetime.fromisoformat(s)
    return to_utc(dt)


def is_release(text):
    return bool(_RELEASE.match((text or "").strip()))


def release_time(text):
    """When a release went live, from a docs/releases/vX.md body.

    Blue/green records: "Deployed on 2026-12-17: started 19:33:09, live from
    19:33:33, old slot stopped 19:33:49 UTC" -> the "live from" time.
    Older records: "Deployed on 2026-10-15 from 17:34:41 to 17:34:58 UTC"
    -> the end; "Deployed on 2026-10-03 at 00:57:15 UTC" -> that time.
    """
    flat = " ".join((text or "").split())
    m = re.search(r"Deployed on (\d{4}-\d\d-\d\d)\b(.{0,160}?)\bUTC", flat)
    if not m:
        return None
    day, rest = m.group(1), m.group(2)
    for pattern in (r"live from (\d\d?:\d\d(?::\d\d)?)",
                    r"\bto (\d\d?:\d\d(?::\d\d)?)",
                    r"\bat (\d\d?:\d\d(?::\d\d)?)",
                    r"(\d\d?:\d\d(?::\d\d)?)"):
        t = re.search(pattern, rest)
        if t:
            hms = t.group(1)
            if hms.count(":") == 1:
                hms += ":00"
            if len(hms) == 7:
                hms = "0" + hms
            return parse_iso(day + "T" + hms)
    return None


def _version_key(path):
    name = os.path.basename(path)[1:-3]
    return [int(p) if p.isdigit() else p for p in re.split(r"[.]", name)]


def release_files(repo):
    files = glob.glob(os.path.join(repo, "docs", "releases", "v*.md"))
    return sorted(files, key=_version_key)


def release_path(repo, tag):
    tag = tag if tag.startswith("v") else "v" + tag
    return os.path.join(repo, "docs", "releases", tag + ".md")


def release_start(repo, tag):
    path = release_path(repo, tag)
    if not os.path.exists(path):
        raise ValueError("no release record %s" % os.path.relpath(path, repo))
    with open(path, encoding="utf-8") as f:
        t = release_time(f.read())
    if t is None:
        raise ValueError("no deploy time found in %s" % os.path.relpath(path, repo))
    return t


def latest_release(repo):
    """(tag, live time) of the newest docs/releases/vX.md with a time."""
    for path in reversed(release_files(repo)):
        with open(path, encoding="utf-8") as f:
            t = release_time(f.read())
        if t is not None:
            return os.path.basename(path)[:-3], t
    return None, None


def releases(repo):
    """[(tag, live time)] of every record with a time, oldest first."""
    out = []
    for path in release_files(repo):
        with open(path, encoding="utf-8") as f:
            t = release_time(f.read())
        if t is not None:
            out.append((os.path.basename(path)[:-3], t))
    return sorted(out, key=lambda x: x[1])


def resolve_since(spec, repo=None, now=None):
    """The start meant by `spec`: a duration back from now (24h, 7d), a
    release tag (v2.0.1.70, its live time), or an ISO time."""
    now = now or now_utc()
    d = parse_duration(spec)
    if d is not None:
        return to_utc(now) - d
    if is_release(spec):
        if repo is None:
            raise ValueError("a release needs the repository")
        return release_start(repo, spec)
    return parse_iso(spec)


class Window(object):
    """A half-open UTC window [start, end)."""

    def __init__(self, start, end, label=""):
        self.start = to_utc(start).replace(microsecond=0)
        self.end = to_utc(end).replace(microsecond=0)
        if self.end <= self.start:
            raise ValueError("window ends before it starts: %s .. %s" % (iso(self.start), iso(self.end)))
        self.label = label

    @property
    def hours(self):
        return (self.end - self.start).total_seconds() / 3600.0

    @property
    def days(self):
        return self.hours / 24.0

    def as_dict(self):
        return {"from": iso(self.start), "to": iso(self.end), "label": self.label,
                "hours": round(self.hours, 2)}

    @classmethod
    def from_dict(cls, d):
        return cls(parse_iso(d["from"]), parse_iso(d["to"]), d.get("label", ""))

    def contains(self, dt):
        return self.start <= to_utc(dt) < self.end

    def __repr__(self):
        return "Window(%s .. %s)" % (iso(self.start), iso(self.end))


def resolve_window(since=None, from_=None, to=None, since_release=False, repo=None,
                   now=None, default="24h"):
    """The window the options ask for. `--from/--to` win over `--since`;
    `--since-release` starts at the latest release's live time."""
    now = to_utc(now or now_utc())
    end = parse_iso(to) if to else now
    if from_:
        start = parse_iso(from_)
        label = "%s .. %s" % (iso(start), iso(end))
    elif since_release:
        tag, start = latest_release(repo)
        if start is None:
            raise ValueError("no release record with a deploy time in docs/releases")
        label = "since %s (live %s)" % (tag, iso_z(start))
    else:
        spec = since or default
        start = resolve_since(spec, repo=repo, now=end if not to else now)
        if parse_duration(spec) is not None and to:
            start = end - parse_duration(spec)
        label = "since %s" % spec if not is_release(spec) else "since %s (live %s)" % (spec, iso_z(start))
    return Window(start, end, label)
