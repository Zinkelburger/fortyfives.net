"""`ff local sync`: local copies to answer --local from.

* The newest restic snapshot of the production database
  (~/Backups/fortyfives.net/restic, filled daily by
  scripts/pull-prod-backups.sh) restored to ~/.cache/fortyfives/local.db.
* The journal copies (~/Backups/fortyfives.net/logs/journal-*.jsonl.gz,
  scripts/pull-prod-logs.sh) indexed into ~/.cache/fortyfives/logs.db,
  only the app, nginx and host-check lines, with every address hashed
  (keyed by ~/.cache/fortyfives/ip_key) and every email masked as they
  are stored: the index holds no raw IP or email.

Files already indexed are skipped (by name and size); entries are keyed by
journald's sequence number, so a re-run adds nothing twice.
"""
import glob
import gzip
import hashlib
import json
import os
import shutil
import sqlite3
import subprocess
import tempfile

from ff_lib import journal, nginx, sanitize, sources, timeutil

BACKUPS = os.path.expanduser(os.environ.get("FORTYFIVES_BACKUP_DIR", "~/Backups/fortyfives.net"))
RESTIC_REPO = os.path.join(BACKUPS, "restic")
LOGS_DIR = os.path.join(BACKUPS, "logs")

KEY_FILE = os.path.join(sources.CACHE, "ip_key")

KEEP_IDENTS = set(journal.APP_IDENTS + journal.NGINX_IDENTS + journal.HOST_IDENTS)

SCHEMA = """
CREATE TABLE IF NOT EXISTS entries (
  seq TEXT PRIMARY KEY, ts_us INTEGER NOT NULL, ident TEXT NOT NULL,
  prio INTEGER, msg TEXT, cls TEXT);
CREATE INDEX IF NOT EXISTS entries_ts ON entries(ts_us, ident);
CREATE TABLE IF NOT EXISTS files (
  name TEXT PRIMARY KEY, size INTEGER, entries INTEGER, indexed_at TEXT);
"""


def _private_dir(path):
    """The cache directory holds real user data: only its owner reads it."""
    os.makedirs(path, exist_ok=True)
    os.chmod(path, 0o700)


def local_hasher(key_file=None):
    """The laptop's address-hashing key (made once, kept in the cache)."""
    key_file = key_file or KEY_FILE
    _private_dir(os.path.dirname(key_file))
    if not os.path.exists(key_file):
        fd = os.open(key_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(os.urandom(32))
    with open(key_file, "rb") as f:
        return sanitize.Hasher(f.read())


def restore_db(repo=RESTIC_REPO, dest=None, restic="restic", runner=subprocess.run):
    """Restores the newest snapshot's database to `dest`; returns details."""
    dest = dest or sources.LOCAL_DB
    _private_dir(os.path.dirname(dest))
    tmp = tempfile.mkdtemp(prefix="restore-", dir=os.path.dirname(dest))
    try:
        snap = runner([restic, "-r", repo, "--insecure-no-password", "snapshots", "latest", "--json"],
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        info = {}
        try:
            snaps = json.loads(snap.stdout.decode("utf-8") or "[]")
            if snaps:
                info = {"snapshot": snaps[-1].get("short_id") or snaps[-1].get("id", "")[:8],
                        "time": snaps[-1].get("time"), "tags": snaps[-1].get("tags")}
        except ValueError:
            pass
        p = runner([restic, "-r", repo, "--insecure-no-password", "-q", "restore", "latest", "--target", tmp],
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if p.returncode != 0:
            raise RuntimeError("restic restore failed: %s" % p.stderr.decode("utf-8", "replace")[-500:])
        found = [os.path.join(d, f) for d, _, fs in os.walk(tmp) for f in fs if f.endswith(".db")]
        if not found:
            raise RuntimeError("no .db file in the restored snapshot")
        db = max(found, key=os.path.getsize)
        conn = sqlite3.connect("file:%s?immutable=1" % db, uri=True)
        check = conn.execute("PRAGMA quick_check").fetchone()[0]
        conn.close()
        if check != "ok":
            raise RuntimeError("restored database failed quick_check: %s" % check)
        os.chmod(db, 0o600)
        os.replace(db, dest)
        info.update({"path": dest, "bytes": os.path.getsize(dest)})
        return info
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def open_index(path=None):
    path = path or sources.LOGS_DB
    _private_dir(os.path.dirname(path))
    conn = sqlite3.connect(path)
    conn.executescript(SCHEMA)
    os.chmod(path, 0o600)
    return conn


def _seq(d, e):
    if d.get("__SEQNUM_ID") and d.get("__SEQNUM"):
        return "%s:%s" % (d["__SEQNUM_ID"], d["__SEQNUM"])
    if d.get("__CURSOR"):
        return hashlib.sha1(d["__CURSOR"].encode()).hexdigest()
    return hashlib.sha1(("%s|%s|%s" % (e["ts"], e["ident"], e["msg"])).encode()).hexdigest()


def keep(entry):
    ident = entry["ident"]
    if ident in KEEP_IDENTS or (ident.startswith("fortyfives-")):
        return True
    return ident == "systemd" and any(w in entry["msg"] for w in journal.HOST_UNIT_WORDS[:1])


def clean(entry, hasher):
    """(msg, cls) as stored: nothing raw."""
    if entry["ident"] in journal.NGINX_IDENTS:
        return nginx.sanitize_line(entry["msg"], hasher)
    return sanitize.scrub(entry["msg"], hasher), None


def index_lines(conn, lines, hasher, cutoff_us=0):
    """Index journal JSON lines; returns how many entries were added."""
    added = 0
    rows = []
    for line in lines:
        line = line.strip()
        if not line or line.startswith("--"):
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        e = journal.from_fields(d) if isinstance(d, dict) else None
        if e is None or not keep(e):
            continue
        ts_us = int(d.get("__REALTIME_TIMESTAMP") or 0)
        if ts_us < cutoff_us:
            continue
        msg, cls = clean(e, hasher)
        rows.append((_seq(d, e), ts_us, e["ident"], e["prio"], msg, cls))
        if len(rows) >= 5000:
            added += _insert(conn, rows)
            rows = []
    added += _insert(conn, rows)
    return added


def _insert(conn, rows):
    if not rows:
        return 0
    before = conn.total_changes
    conn.executemany("INSERT OR IGNORE INTO entries (seq, ts_us, ident, prio, msg, cls) VALUES (?,?,?,?,?,?)", rows)
    return conn.total_changes - before


def index_journal(logs_dir=LOGS_DIR, index_path=None, days=30, hasher=None, now=None):
    hasher = hasher or local_hasher()
    now = now or timeutil.now_utc()
    cutoff_us = (timeutil.epoch_ms(now) - int(days * 86400 * 1000)) * 1000
    conn = open_index(index_path)
    done = dict(conn.execute("SELECT name, size FROM files").fetchall())
    stats = {"files_seen": 0, "files_indexed": 0, "entries_added": 0, "pruned": 0}
    for path in sorted(glob.glob(os.path.join(logs_dir, "journal-*.jsonl.gz"))):
        stats["files_seen"] += 1
        name, size = os.path.basename(path), os.path.getsize(path)
        if done.get(name) == size:
            continue
        if os.path.getmtime(path) * 1e6 < cutoff_us:
            continue
        with gzip.open(path, "rt", encoding="utf-8", errors="replace") as f:
            n = index_lines(conn, f, hasher, cutoff_us)
        conn.execute("INSERT OR REPLACE INTO files (name, size, entries, indexed_at) VALUES (?,?,?,?)",
                     (name, size, n, timeutil.iso_z(timeutil.now_utc())))
        conn.commit()
        stats["files_indexed"] += 1
        stats["entries_added"] += n
    cur = conn.execute("DELETE FROM entries WHERE ts_us < ?", (cutoff_us,))
    stats["pruned"] = cur.rowcount
    conn.commit()
    row = conn.execute("SELECT COUNT(*), MIN(ts_us), MAX(ts_us) FROM entries").fetchone()
    stats["entries"] = row[0]
    if row[1]:
        stats["from"] = timeutil.iso_z(timeutil.from_epoch_us(row[1]))
        stats["to"] = timeutil.iso_z(timeutil.from_epoch_us(row[2]))
    conn.close()
    return stats
