"""ff's command line (laptop side)."""
import argparse
import json
import os
import re
import subprocess
import sys

from ff_lib import remote, render, sources, timeutil
from ff_lib import db as dbmod

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

DESCRIPTION = """Read-only server and log analysis for fortyfives.net.

Every command reads only. Over ssh (default host: twic-vps, or $FF_HOST) it
makes ONE ssh call that pipes ff_lib to the host's python3 on stdin (no
file is written there); SQLite is opened as file:$DATABASE_PATH?mode=ro
with PRAGMA query_only=1 in the live slot's container (read from
nginx/slot/live.conf). Client addresses are hashed and classed and emails
masked on the host before anything is sent back. With --local, the same
reports come from `ff local sync`'s copies in ~/.cache/fortyfives.

`ff security` is the exception to the pipe: it runs the host's own
`bigman brief`, which writes nothing but its record in /var/lib/bigman.

Times are UTC. A window is --since 24h|7d|v2.0.1.70|<ISO>, or --from/--to
ISO, or --since-release (the newest docs/releases/vX.md)."""


def _window_args(p, default="24h", release=True):
    p.add_argument("--since", help="24h, 7d, 30m, a release (v2.0.1.70) or an ISO time (default %s)" % default)
    p.add_argument("--from", dest="from_", metavar="ISO", help="window start, UTC (2026-12-17T19:33:33)")
    p.add_argument("--to", metavar="ISO", help="window end, UTC (default now)")
    if release:
        p.add_argument("--since-release", action="store_true", help="from the latest release's live time")
    p.set_defaults(window_default=default)


def _common(p, local=True):
    p.add_argument("--json", action="store_true", help="print the raw JSON report")
    if local:
        p.add_argument("--local", action="store_true", help="use the local copies from `ff local sync`")


def build_parser():
    ap = argparse.ArgumentParser(prog="ff", description=DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default=remote.DEFAULT_HOST, help="ssh host (default %(default)s)")
    sub = ap.add_subparsers(dest="cmd", metavar="COMMAND")
    sub.required = True

    p = sub.add_parser("state", help="slots, image, games/seated, host health, latest release, unshipped commits")
    _common(p, local=False)

    p = sub.add_parser("brief", help="everything for a window in one ssh call: host, app log, nginx, traffic, "
                                     "games, anomaly detectors, watches")
    _window_args(p)
    _common(p)
    p.add_argument("--no-health", action="store_true", help="skip the app's Health.text rpc")

    p = sub.add_parser("security", help="what changed on the host: SSH keys, accounts, ports, units, cron, logins, "
                                        "containers, security updates (bigman brief)")
    _common(p, local=False)

    p = sub.add_parser("sql", help="a read-only SQLite query against the live slot (or the local copy)")
    p.add_argument("file", nargs="?", default="-", help="SQL file, or - for stdin (default)")
    _common(p)

    p = sub.add_parser("logs", help="journal lines (app, nginx, host), scrubbed")
    _window_args(p, release=False)
    g = p.add_mutually_exclusive_group()
    g.add_argument("--app", dest="which", action="store_const", const=("app",), help="app lines (default)")
    g.add_argument("--nginx", dest="which", action="store_const", const=("nginx",), help="nginx requests")
    g.add_argument("--host", dest="which", action="store_const", const=("host",),
                   help="alert/watch/host-check/quiet-reboot/backup lines")
    g.add_argument("--all", dest="which", action="store_const", const=("app", "nginx", "host"))
    p.add_argument("--grep", metavar="RE", help="only lines matching this regular expression")
    p.add_argument("--normalize", action="store_true", help="group lines that differ only in ids and numbers")
    p.add_argument("--limit", type=int, default=500, help="at most this many lines (the latest), default 500")
    _common(p)

    p = sub.add_parser("nginx", help="nginx summary, or hits on a path")
    p.add_argument("action", nargs="?", default="summary", choices=("summary", "hits"))
    p.add_argument("needle", nargs="?", help="with hits: a substring of the path (/play/QTRH)")
    _window_args(p, release=False)
    p.add_argument("--limit", type=int, default=300)
    _common(p)

    p = sub.add_parser("game", help="one game's whole timeline: events, taps, site events, log, nginx")
    p.add_argument("game", help="game name (4A542221E093) or game_logs id")
    p.add_argument("--taps", action="store_true", help="every tap, not only dead ones")
    p.add_argument("--moves", action="store_true", help="card plays, discards and tricks too")
    _common(p)

    p = sub.add_parser("visitor", help="a visitor's trail by visitor id prefix")
    p.add_argument("prefix")
    _window_args(p, default="7d", release=False)
    p.add_argument("--verbose", action="store_true", help="keep page_hidden/page_shown lines")
    _common(p)

    p = sub.add_parser("lobby", help="a friend table by 4-letter code or 8-character lobby tag")
    p.add_argument("table")
    _window_args(p, default="7d", release=False)
    _common(p)

    p = sub.add_parser("local", help="local copies: `ff local sync`")
    p.add_argument("action", choices=("sync",))
    p.add_argument("--days", type=float, default=30, help="journal days to keep indexed (default 30)")
    p.add_argument("--skip-db", action="store_true", help="do not restore the database")
    p.add_argument("--skip-logs", action="store_true", help="do not index the journal")

    p = sub.add_parser("since", help="print the UTC ISO start of a release (v2.0.1.70) or a duration (24h)")
    p.add_argument("spec")
    return ap


def window_of(a):
    return timeutil.resolve_window(since=getattr(a, "since", None), from_=getattr(a, "from_", None),
                                   to=getattr(a, "to", None), since_release=getattr(a, "since_release", False),
                                   repo=REPO, default=getattr(a, "window_default", "24h"))


def call(a, args):
    if getattr(a, "local", False):
        source = sources.LocalSource()
        r = remote.run_local(args, source)
        r["local_copy"] = local_copy(source.copy_ends(), (args.get("window") or {}).get("to"))
        # The brief prints them in its header instead.
        for line in r["local_copy"]["lines"] if args.get("cmd") != "brief" else ():
            print("ff: " + line, file=sys.stderr)
        return r
    return remote.run(args, host=a.host)


def local_copy(ends, window_to=None):
    """Where the laptop's copies stop, and a warning when the window asked
    for runs past them: what happened after that is missing, not zero."""
    db_to, journal_to = ends.get("database_to"), ends.get("journal_to")
    lines = ["local copy: database to %s, journal to %s UTC" % (db_to or "(none)", journal_to or "(none)")]
    short = [name for name, to in (("database", db_to), ("journal", journal_to))
             if window_to and (to is None or to < window_to[:19])]
    if short:
        lines.append("WARNING: the window runs to %s, past the local %s: later events are missing and "
                     "per-day figures are low. Run `ff local sync`, end the window earlier, or drop --local."
                     % (window_to[:19], " and ".join(short)))
    return dict(ends, short=short, lines=lines)


def emit(a, report, text_fn):
    if a.json:
        print(json.dumps(report, indent=1, sort_keys=False))
    else:
        print(text_fn(report))


# --- laptop-side facts -------------------------------------------------------

def git(*args):
    try:
        p = subprocess.run(["git", "-C", REPO] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=20)
        return p.stdout.decode("utf-8", "replace").strip() if p.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def release_info():
    tag, live = timeutil.latest_release(REPO)
    info = {"latest_release": tag, "live_from": timeutil.iso_z(live) if live else None}
    if tag:
        with open(timeutil.release_path(REPO, tag), encoding="utf-8") as f:
            m = re.search(r"Application commit: `([0-9a-f]{7,40})`", f.read())
        if m:
            info["commit"] = m.group(1)
            log = git("log", "--oneline", "%s..main" % m.group(1))
            commits = [l for l in log.splitlines() if l and "[skip ci]" not in l]
            info["unshipped_commits"] = commits
    return info


def release_of_image(image):
    m = re.search(r"sha256:[0-9a-f]{64}", image or "")
    if not m:
        return None
    for path in reversed(timeutil.release_files(REPO)):
        with open(path, encoding="utf-8") as f:
            if m.group(0) in f.read():
                return os.path.basename(path)[:-3]
    return None


def cmd_state(a):
    r = remote.run({"cmd": "state"}, host=a.host)
    r["repo"] = release_info()
    for st in (r.get("app_status") or {}).values():
        st["release"] = release_of_image(st.get("image"))
    if a.json:
        print(json.dumps(r, indent=1))
        return
    s = r.get("slots") or {}
    print("slots: live=%s draining=%s" % (s.get("live"), s.get("draining") or "-") if "live" in s else
          "slots: %s" % s.get("error"))
    for role, st in (r.get("app_status") or {}).items():
        print("  %s %s: %s (%s) release %s, %s games, %s seated, %s queued, since %s" % (
            role, st.get("slot"), st.get("status"), st.get("health"), st.get("release") or st.get("image"),
            st.get("games"), st.get("seated"), st.get("queued"), st.get("started_at")))
    h = r.get("host") or {}
    disk = (h.get("disk") or {}).get("/", {})
    print("host: up %sh, load %s, mem %s/%s MB free, disk %s%% used, reboot required %s, failed units: %s" % (
        h.get("uptime_hours"), " ".join(h.get("load") or []), h.get("mem_available_mb"), h.get("mem_total_mb"),
        disk.get("used_pct"), "YES" if h.get("reboot_required") else "no", ", ".join(h.get("failed_units") or []) or "none"))
    for c in h.get("containers") or []:
        print("  %-28s %s" % (c.get("name"), c.get("status")))
    ri = r["repo"]
    print("latest release: %s, live from %s (commit %s)" % (ri.get("latest_release"), ri.get("live_from"), ri.get("commit")))
    un = ri.get("unshipped_commits") or []
    print("unshipped commits on main: %d" % len(un))
    for c in un[:30]:
        print("  " + c)


def cmd_brief(a):
    w = window_of(a)
    r = call(a, {"cmd": "brief", "window": w.as_dict(), "health": not a.no_health})
    extra = list((r.get("local_copy") or {}).get("lines") or [])
    ri = release_info()
    extra.append("latest release %s live from %s; %d unshipped commit(s) on main" % (
        ri.get("latest_release"), ri.get("live_from"), len(ri.get("unshipped_commits") or [])))
    for role, st in (r.get("app_status") or {}).items():
        st["release"] = release_of_image(st.get("image"))
        extra.append("%s slot %s runs %s" % (role, st.get("slot"), st["release"] or st.get("image")))
    r["repo"] = ri
    watches = render.load_watches(REPO)
    if a.json:
        if watches and "error" not in watches:
            base_rows, watch_rows = render.watches_rows(r, watches)
            r["watches"] = {"baselines": [dict(zip(("name", "live", "baseline", "verdict"), b)) for b in base_rows],
                            "watches": [dict(zip(("id", "status", "release", "live", "title", "expect"), x))
                                        for x in watch_rows]}
        print(json.dumps(r, indent=1))
    else:
        print(render.brief(r, watches, extra))


def cmd_sql(a):
    text = sys.stdin.read() if a.file == "-" else open(a.file, encoding="utf-8").read()
    for warning in dbmod.lint(text):
        print("ff sql: warning: %s" % warning, file=sys.stderr)
    dbmod.check_user_sql(text)
    r = call(a, {"cmd": "sql", "sql": text})
    if a.json:
        print(json.dumps(r["rows"], indent=1))
    else:
        print(render.table(r["rows"]))


def cmd_logs(a):
    w = window_of(a)
    r = call(a, {"cmd": "logs", "window": w.as_dict(), "which": list(a.which or ("app",)), "grep": a.grep,
                 "normalize": a.normalize, "limit": a.limit})
    emit(a, r, render.logs)


def cmd_nginx(a):
    if a.action == "hits" and not a.needle:
        raise SystemExit("ff nginx hits needs a path substring, e.g. /play/QTRH")
    w = window_of(a)
    r = call(a, {"cmd": "nginx", "window": w.as_dict(), "mode": a.action, "needle": a.needle, "limit": a.limit})
    emit(a, r, render.nginx)


def cmd_game(a):
    r = call(a, {"cmd": "game", "ident": a.game, "taps": a.taps, "moves": a.moves})
    emit(a, r, render.game)


def cmd_visitor(a):
    w = window_of(a)
    r = call(a, {"cmd": "visitor", "prefix": a.prefix, "window": w.as_dict(), "verbose": a.verbose})
    emit(a, r, render.visitor)


def cmd_lobby(a):
    w = window_of(a)
    r = call(a, {"cmd": "lobby", "query": a.table, "window": w.as_dict()})
    emit(a, r, render.lobby)


def cmd_local(a):
    from ff_lib import localsync
    if not a.skip_db:
        print("restoring the newest snapshot from %s ..." % localsync.RESTIC_REPO, file=sys.stderr)
        info = localsync.restore_db()
        print("database: %s (%s bytes) from snapshot %s %s" % (info["path"], info["bytes"], info.get("snapshot"),
                                                               info.get("time")))
    if not a.skip_logs:
        print("indexing %s ..." % localsync.LOGS_DIR, file=sys.stderr)
        st = localsync.index_journal(days=a.days)
        print("journal index: %s" % json.dumps(st))


def cmd_since(a):
    print(timeutil.iso(timeutil.resolve_since(a.spec, repo=REPO)))


def cmd_security(a):
    text, status = remote.bigman_brief(a.host, as_json=a.json, agent=bool(os.environ.get("CLAUDECODE")))
    sys.stdout.write(text)
    return status


COMMANDS = {"state": cmd_state, "brief": cmd_brief, "security": cmd_security, "sql": cmd_sql, "logs": cmd_logs, "nginx": cmd_nginx,
            "game": cmd_game, "visitor": cmd_visitor, "lobby": cmd_lobby, "local": cmd_local, "since": cmd_since}


def main(argv=None):
    a = build_parser().parse_args(argv)
    try:
        status = COMMANDS[a.cmd](a)
        sys.stdout.flush()
    except (remote.RemoteError, dbmod.SQLError, ValueError, RuntimeError) as e:
        print("ff: %s" % e, file=sys.stderr)
        return 1
    except BrokenPipeError:
        # `ff ... | head`: the reader left; say nothing more.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        return 0
    return status or 0
