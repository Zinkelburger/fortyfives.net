"""Where the data comes from: the production host (run there, inside the ssh
pipeline) or the laptop's local copies (`ff local sync`).

Both give the same things: `db()` (read-only SQL), `journal()` (scrubbed
entries), `nginx()` (requests with hashed, classed addresses), and, on the
host only, host and slot status. Nothing here writes a file.
"""
import datetime
import hashlib
import os
import re
import sqlite3
import subprocess

from ff_lib import db as dbmod
from ff_lib import journal, nginx, sanitize, timeutil

PROJECT = "/home/fortyfives"
LIVE_CONF = PROJECT + "/nginx/slot/live.conf"
CACHE = os.path.expanduser(os.environ.get("FF_CACHE", "~/.cache/fortyfives"))
LOCAL_DB = os.path.join(CACHE, "local.db")
LOGS_DB = os.path.join(CACHE, "logs.db")

JOURNAL_FIELDS = "MESSAGE,SYSLOG_IDENTIFIER,PRIORITY"


def parse_live_conf(text):
    """{"live": "blue", "draining": "green" or None} from live.conf's
    `# live=X draining=Y` header (never assumed)."""
    m = re.search(r"^# live=([a-z]+) draining=([a-z-]+)\s*$", text or "", re.M)
    if not m:
        return None
    return {"live": m.group(1), "draining": None if m.group(2) == "-" else m.group(2)}


def container_of(slot):
    return "fortyfives-web-%s-1" % slot


def _run(cmd, timeout=60, input_=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                           input=input_)
    except (OSError, subprocess.TimeoutExpired) as e:
        return 127, "", str(e)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


class HostSource(object):
    """Runs on the production host (as root over ssh)."""

    mode = "host"

    def __init__(self, live_conf=LIVE_CONF):
        self.live_conf = live_conf
        self.hasher = sanitize.Hasher(self._host_key())
        self._slots = None
        self._db = None

    @staticmethod
    def _host_key():
        # Never leaves the host: the machine id and the UTC day, so a hash
        # holds for a day of runs and cannot be reversed off the host.
        try:
            with open("/etc/machine-id") as f:
                mid = f.read().strip()
        except OSError:
            mid = os.urandom(16).hex()
        day = datetime.datetime.now(timeutil.UTC).strftime("%Y-%m-%d")
        return hashlib.sha256(("ff-ip:" + mid + ":" + day).encode()).digest()

    # -- slots ------------------------------------------------------------

    def slots(self):
        if self._slots is None:
            try:
                with open(self.live_conf) as f:
                    self._slots = parse_live_conf(f.read())
            except OSError as e:
                self._slots = {"error": str(e)}
            if self._slots is None:
                self._slots = {"error": "no '# live=... draining=...' line in %s" % self.live_conf}
        return self._slots

    def container_state(self, name):
        rc, out, _ = _run(["docker", "inspect", "--format",
                           "{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|"
                           "{{.Config.Image}}|{{.State.StartedAt}}", name], timeout=20)
        if rc != 0:
            return {"name": name, "status": "missing"}
        status, health, image, started = (out.strip().split("|") + ["", "", "", ""])[:4]
        return {"name": name, "status": status, "health": health or None, "image": image,
                "started_at": started[:19] + "Z" if started else None}

    def db_container(self):
        s = self.slots()
        for slot in [s.get("live"), s.get("draining")]:
            if slot and self.container_state(container_of(slot)).get("status") == "running":
                return container_of(slot)
        if self.container_state("fortyfives-db_backup-1").get("status") == "running":
            return "fortyfives-db_backup-1"
        raise dbmod.SQLError("no running container to read the database from")

    def db(self):
        if self._db is None:
            self._db = dbmod.ContainerDB(self.db_container())
        return self._db

    def rpc(self, slot, expr, timeout=40):
        rc, out, err = _run(["docker", "exec", container_of(slot), "bin/website_45s_v3", "rpc", expr],
                            timeout=timeout)
        if rc != 0:
            return None, (err or out).strip()[:300]
        return out, None

    def app_status(self):
        out = {}
        s = self.slots()
        for role in ("live", "draining"):
            slot = s.get(role)
            if not slot:
                continue
            c = self.container_state(container_of(slot))
            if c.get("status") == "running":
                text, err = self.rpc(slot, "IO.write(Website45sV3.Slot.status() <> \" \" <> "
                                           "to_string(Website45sV3.Game.ActiveGames.seated_count()))")
                if text:
                    parts = text.strip().split()
                    if len(parts) >= 4:
                        c.update({"games": int(parts[0]), "queued": int(parts[1]), "state": parts[2],
                                  "seated": int(parts[3]) if parts[3].isdigit() else None})
                    else:
                        c["rpc"] = text.strip()[:200]
                else:
                    c["rpc_error"] = err
            out[role] = dict(c, slot=slot)
        return out

    def health_text(self, days):
        slot = self.slots().get("live")
        if not slot:
            return None
        text, err = self.rpc(slot, "IO.puts(Website45sV3.Analytics.Health.text(days: %d))" % max(1, days),
                             timeout=90)
        return sanitize.scrub(text, self.hasher) if text else "(Health.text failed: %s)" % err

    # -- host -------------------------------------------------------------

    def host_status(self):
        st = {}
        try:
            with open("/proc/uptime") as f:
                st["uptime_hours"] = round(float(f.read().split()[0]) / 3600.0, 1)
            with open("/proc/loadavg") as f:
                st["load"] = f.read().split()[:3]
            mem = {}
            with open("/proc/meminfo") as f:
                for line in f:
                    k, v = line.split(":", 1)
                    mem[k] = int(v.split()[0])
            st["mem_total_mb"] = mem.get("MemTotal", 0) // 1024
            st["mem_available_mb"] = mem.get("MemAvailable", 0) // 1024
        except (OSError, ValueError):
            pass
        disks = {}
        for path in ("/", "/var/lib/docker"):
            try:
                v = os.statvfs(path)
                total = v.f_blocks * v.f_frsize
                free = v.f_bavail * v.f_frsize
                disks[path] = {"total_gb": round(total / 1e9, 1), "free_gb": round(free / 1e9, 1),
                               "used_pct": round(100.0 * (total - free) / total, 1) if total else None}
            except OSError:
                pass
        st["disk"] = disks
        st["reboot_required"] = os.path.exists("/var/run/reboot-required")
        if st["reboot_required"]:
            try:
                with open("/var/run/reboot-required.pkgs") as f:
                    st["reboot_pkgs"] = [l.strip() for l in f if l.strip()][:20]
            except OSError:
                pass
        rc, out, _ = _run(["systemctl", "--failed", "--no-legend", "--plain", "--no-pager"], timeout=20)
        st["failed_units"] = [l.split()[0] for l in out.splitlines() if l.strip()]
        rc, out, _ = _run(["docker", "ps", "-a", "--filter", "name=fortyfives", "--format",
                           "{{.Names}}\t{{.Status}}"], timeout=20)
        st["containers"] = [dict(zip(("name", "status"), l.split("\t", 1))) for l in out.splitlines() if l.strip()]
        st["now"] = timeutil.iso_z(timeutil.now_utc())
        return st

    # -- journal ----------------------------------------------------------

    def _journal_raw(self, window, idents):
        cmd = ["journalctl", "--utc", "--no-pager", "-o", "json", "--output-fields=" + JOURNAL_FIELDS,
               "--since", timeutil.journal_ts(window.start), "--until", timeutil.journal_ts(window.end)]
        for i in idents:
            cmd += ["-t", i]
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            for raw in p.stdout:
                e = journal.parse_json_line(raw.decode("utf-8", "replace"))
                if e is not None and window.contains(e["ts"]):
                    yield e
        finally:
            p.stdout.close()
            p.wait()

    def journal(self, window, idents):
        """Scrubbed entries (emails masked, addresses hashed). nginx lines
        come through `nginx()` instead."""
        for e in self._journal_raw(window, [i for i in idents if i not in journal.NGINX_IDENTS]):
            e["msg"] = sanitize.scrub(e["msg"], self.hasher)
            yield e

    def nginx(self, window, stats=None):
        return nginx.requests_from(self._journal_raw(window, journal.NGINX_IDENTS), self.hasher, stats)

    def copy_ends(self):
        return {}


class LocalSource(object):
    """The laptop's copies: the restored database and the journal index."""

    mode = "local"

    def __init__(self, local_db=None, logs_db=None):
        self.local_db = local_db or LOCAL_DB
        self.logs_db = logs_db or LOGS_DB
        self._db = None
        self.hasher = None

    def db(self):
        if self._db is None:
            if not os.path.exists(self.local_db):
                raise dbmod.SQLError("%s is missing: run `ff local sync` first" % self.local_db)
            self._db = dbmod.LocalDB(self.local_db)
        return self._db

    def _hasher(self):
        # The index holds hashed addresses already; this key only hashes
        # anything raw a local query happens to return, for this run.
        if self.hasher is None:
            self.hasher = sanitize.Hasher(os.urandom(32))
        return self.hasher

    def copy_ends(self):
        """Where the local copies stop (UTC ISO, or None): the database's
        newest row and the journal index's newest line. They are pulled at
        different times, so the two usually differ."""
        ends = {"database_to": None, "journal_to": None}
        try:
            rows = self.db().query("SELECT MAX(t) AS t FROM (SELECT MAX(inserted_at) AS t FROM site_events "
                                   "UNION ALL SELECT MAX(inserted_at) FROM game_logs)")
            ends["database_to"] = (rows[0]["t"] or "")[:19] or None
        except dbmod.SQLError:
            pass
        if os.path.exists(self.logs_db):
            conn = sqlite3.connect("file:%s?mode=ro" % self.logs_db, uri=True)
            try:
                us = conn.execute("SELECT MAX(ts_us) FROM entries").fetchone()[0]
                ends["journal_to"] = timeutil.iso(timeutil.from_epoch_us(us)) if us else None
            except sqlite3.Error:
                pass
            finally:
                conn.close()
        return ends

    def slots(self):
        return {"note": "local copy: no slot information"}

    def app_status(self):
        return {}

    def health_text(self, days):
        return None

    def host_status(self):
        return None

    def _entries(self, window, idents):
        if not os.path.exists(self.logs_db):
            return
        conn = sqlite3.connect("file:%s?mode=ro" % self.logs_db, uri=True)
        conn.execute("PRAGMA query_only=1")
        q = ("SELECT ts_us, ident, prio, msg, cls FROM entries WHERE ts_us >= ? AND ts_us < ? "
             "AND ident IN (%s) ORDER BY ts_us, seq" % ",".join("?" * len(idents)))
        args = [timeutil.epoch_ms(window.start) * 1000, timeutil.epoch_ms(window.end) * 1000] + list(idents)
        try:
            for ts_us, ident, prio, msg, cls in conn.execute(q, args):
                yield {"ts": timeutil.from_epoch_us(ts_us), "ident": ident, "prio": prio, "msg": msg, "cls": cls}
        finally:
            conn.close()

    def journal(self, window, idents):
        return self._entries(window, [i for i in idents if i not in journal.NGINX_IDENTS])

    def nginx(self, window, stats=None):
        return nginx.requests_from(self._entries(window, list(journal.NGINX_IDENTS)), self._hasher(), stats)
