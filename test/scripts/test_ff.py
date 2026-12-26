"""Tests for scripts/ff (ff_lib). Run: python3 -m unittest test/scripts/test_ff.py

Everything runs on synthetic data: a temporary SQLite database with the
app's schema (priv/repo/migrations) and synthetic journald JSON lines. No
test opens ssh.
"""
import contextlib
import gzip
import io
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPTS = os.path.join(ROOT, "scripts")
sys.path.insert(0, SCRIPTS)

from ff_lib import analysis, collect, db, events, journal, localsync, nginx, remote, render, sanitize, sources, timeutil  # noqa: E402
from ff_lib import cli  # noqa: E402

UTC = timezone.utc


def T(s):
    return timeutil.parse_iso(s)


def us(s):
    return str(int(T(s).timestamp() * 1_000_000))


# ---------------------------------------------------------------------------
# fixtures

SCHEMA = """
CREATE TABLE users (id INTEGER PRIMARY KEY, username TEXT NOT NULL COLLATE NOCASE, email TEXT NOT NULL COLLATE NOCASE,
  hashed_password TEXT NOT NULL, confirmed_at TEXT, inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL,
  google_uid TEXT, username_pending INTEGER NOT NULL DEFAULT 0);
CREATE TABLE users_tokens (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, token BLOB NOT NULL, context TEXT NOT NULL,
  sent_to TEXT, inserted_at TEXT NOT NULL);
CREATE TABLE game_logs (id INTEGER PRIMARY KEY, player_usernames TEXT NOT NULL, inserted_at TEXT NOT NULL,
  updated_at TEXT NOT NULL, game_name TEXT, ended TEXT, duration_ms INTEGER, hands INTEGER, human_count INTEGER,
  winner TEXT, team1_score INTEGER, team2_score INTEGER, event_count INTEGER, events BLOB, queue TEXT, lobby TEXT);
CREATE TABLE replays (id INTEGER PRIMARY KEY, game_name TEXT NOT NULL, player_id TEXT NOT NULL, display_name TEXT,
  device TEXT, viewport_w INTEGER, viewport_h INTEGER, bytes INTEGER NOT NULL DEFAULT 0, chunk_count INTEGER NOT NULL DEFAULT 0,
  inserted_at TEXT NOT NULL, updated_at TEXT NOT NULL, raw_bytes INTEGER NOT NULL DEFAULT 0);
CREATE TABLE replay_clicks (id INTEGER PRIMARY KEY, replay_id INTEGER NOT NULL, at_ms INTEGER NOT NULL, data TEXT NOT NULL DEFAULT '{}');
CREATE TABLE site_events (id INTEGER PRIMARY KEY, visitor_id TEXT NOT NULL, player_id TEXT, name TEXT NOT NULL, path TEXT,
  game_name TEXT, referrer TEXT, device TEXT, viewport_w INTEGER, viewport_h INTEGER, data TEXT NOT NULL DEFAULT '{}',
  inserted_at TEXT NOT NULL, browser TEXT, os TEXT);
CREATE TABLE table_codes (code TEXT PRIMARY KEY, last_used_at TEXT NOT NULL);
"""

P1 = "11111111-1111-4111-8111-111111111111"
P2 = "22222222-2222-4222-8222-222222222222"
P2B = "2bbbbbbb-2222-4222-8222-222222222222"
P3 = "33333333-3333-4333-8333-333333333333"
P4 = "44444444-4444-4444-8444-444444444444"
P5 = "55555555-5555-4555-8555-555555555555"
V1, V2, V3, V4 = "v1aaaaaa-0000", "v2bbbbbb-0000", "v3cccccc-0000", "v4dddddd-0000"
GA, GA2, GB, GC, GD = "AAAA00000001", "AAAA00000002", "BBBB00000001", "CCCC00000001", "DDDD00000001"
WINDOW = ("2026-12-17T00:00:00", "2026-12-18T00:00:00")


def bots(start_seat=1):
    return [{"seat": s, "id": "bot_%d" % s, "name": "Bot%d" % s, "bot": True} for s in range(start_seat, 4)]


def doc(name, start, players, evs, ended="finished", winner=None, queue="public", lobby=None):
    return {"v": 1, "game": name, "started_at": start + ".123456Z", "players": players, "queue": queue,
            "lobby": lobby, "rematch_lobby": lobby, "ended": ended, "winner": winner, "events": evs}


def solo_finished(name, start, pid, pname, minutes=30):
    dur = minutes * 60000
    evs = [{"t": 7, "e": "pause", "phase": "Bidding", "empty": True},
           {"t": 300, "e": "join", "p": 0}, {"t": 410, "e": "unpause", "empty": True},
           {"t": 1000, "e": "deal", "hand": 1, "dealer": 3, "hands": []},
           {"t": 5000, "e": "bid", "p": 0, "v": 20, "s": "hearts", "b": False},
           {"t": 6000, "e": "bid", "p": 1, "v": 0, "b": True},
           {"t": 9000, "e": "play", "p": 0, "c": "5_hearts", "b": False},
           {"t": dur - 60000, "e": "score", "hand": 6, "d1": 30, "d2": 0, "t1": 120, "t2": 40, "win": "team1"},
           {"t": dur, "e": "end", "r": "normal"}]
    return doc(name, start, [{"seat": 0, "id": pid, "name": pname, "bot": False}] + bots(), evs, winner="team1"), dur


def build_db(path):
    conn = sqlite3.connect(path)
    conn.executescript(SCHEMA)

    def game(name, start, d, dur, ended, humans, queue="public", lobby=None, hands=3):
        end = T(start) + timedelta(milliseconds=dur)
        conn.execute(
            "INSERT INTO game_logs (player_usernames, inserted_at, updated_at, game_name, ended, duration_ms, hands, "
            "human_count, winner, team1_score, team2_score, event_count, events, queue, lobby) "
            "VALUES ('[]', ?, ?, ?, ?, ?, ?, ?, ?, 120, 40, ?, ?, ?, ?)",
            (timeutil.iso(end), timeutil.iso(end), name, ended, dur, hands, humans, d.get("winner"),
             len(d["events"]), gzip.compress(json.dumps(d).encode()), queue, lobby))

    # A: solo public finished; A2 the same player 20 s later (a rematch).
    d, dur = solo_finished(GA, "2026-12-17T11:00:00", P1, "Pat")
    game(GA, "2026-12-17T11:00:00", d, dur, "finished", 1)
    d, dur = solo_finished(GA2, "2026-12-17T11:30:20", P1, "Pat", minutes=20)
    game(GA2, "2026-12-17T11:30:20", d, dur, "finished", 1)
    # B: solo public, left mid-hand, the empty wait ran out (abandoned).
    evs = [{"t": 7, "e": "pause", "phase": "Bidding", "empty": True},
           {"t": 300, "e": "join", "p": 0}, {"t": 410, "e": "unpause", "empty": True},
           {"t": 5000, "e": "bid", "p": 0, "v": 15, "s": "clubs", "b": False},
           {"t": 60000, "e": "leave", "p": 0},
           {"t": 60010, "e": "pause", "phase": "Play", "empty": True},
           {"t": 1860010, "e": "end", "r": "empty"}]
    game(GB, "2026-12-17T10:00:00", doc(GB, "2026-12-17T10:00:00",
                                        [{"seat": 0, "id": P2, "name": "Ann", "bot": False}] + bots(), evs,
                                        ended="abandoned"), 1860010, "abandoned", 1)
    # C: friend table KWPX, two people, finished, an away pause they came back from.
    evs = [{"t": 5, "e": "pause", "phase": "Bidding", "empty": True},
           {"t": 200, "e": "join", "p": 0}, {"t": 250, "e": "join", "p": 2},
           {"t": 260, "e": "unpause", "empty": True},
           {"t": 4000, "e": "bid", "p": 0, "v": 20, "s": "spades", "b": False},
           {"t": 4500, "e": "bid", "p": 2, "v": 0, "b": False},
           {"t": 300000, "e": "pause", "p": 2, "phase": "Play", "away": True},
           {"t": 330000, "e": "unpause", "away": True},
           {"t": 600000, "e": "play", "p": 2, "c": "ace_hearts", "b": False},
           {"t": 1150000, "e": "score", "hand": 5, "d1": 25, "d2": 5, "t1": 125, "t2": 60, "win": "team1"},
           {"t": 1200000, "e": "end", "r": "normal"}]
    players = [{"seat": 0, "id": P3, "name": "Brian", "bot": False}, {"seat": 1, "id": "bot_1", "name": "Bot1", "bot": True},
               {"seat": 2, "id": P4, "name": "Gabi", "bot": False}, {"seat": 3, "id": "bot_3", "name": "Bot3", "bot": True}]
    game(GC, "2026-12-17T14:00:00", doc(GC, "2026-12-17T14:00:00", players, evs, winner="team1", queue="private",
                                        lobby="KWPX"), 1200000, "finished", 2, queue="private", lobby="KWPX")
    # D: a human seat that never connected and never moved.
    evs = [{"t": 3000, "e": "bid", "p": 0, "v": 0, "b": True}, {"t": 4000, "e": "play", "p": 0, "c": "2_clubs", "b": True},
           {"t": 900000, "e": "score", "hand": 4, "d1": 0, "d2": 30, "t1": 40, "t2": 120, "win": "team2"},
           {"t": 900001, "e": "end", "r": "normal"}]
    game(GD, "2026-12-17T16:00:00", doc(GD, "2026-12-17T16:00:00", [{"seat": 0, "id": P5, "name": "Anonymous", "bot": False}]
                                        + bots(), evs, winner="team2"), 900001, "finished", 1)

    def se(vid, pid, name, at, path=None, game=None, ref=None, device="mobile", data=None):
        conn.execute("INSERT INTO site_events (visitor_id, player_id, name, path, game_name, referrer, device, "
                     "viewport_w, viewport_h, data, inserted_at, browser, os) VALUES (?,?,?,?,?,?,?,390,844,?,?,?,?)",
                     (vid, pid, name, path, game, ref, device, json.dumps(data or {}), at, "safari", "ios"))

    se(V1, P1, "page_view", "2026-12-17T10:59:50", "/play", ref="google.com", device="desktop")
    se(V1, P1, "game_view", "2026-12-17T11:00:01", "/game/:id", GA, device="desktop")
    se(V1, P1, "next_game", "2026-12-17T11:30:10", "/game/:id", GA, device="desktop", data={"queue": "public"})
    se(V1, P1, "tap", "2026-12-17T10:59:55", "/play", device="desktop", data={"dead": True, "el": "p"})
    se(V1, P1, "tap", "2026-12-17T10:59:56", "/play", device="desktop", data={"dead": False, "el": "button"})
    # V2 loses their player id mid-hand of B (the ff_seat case).
    se(V2, P2, "page_view", "2026-12-17T09:59:50", "/play", ref="reddit.com")
    se(V2, P2, "game_view", "2026-12-17T10:00:01", "/game/:id", GB)
    se(V2, P2, "page_hidden", "2026-12-17T10:00:59", "/game/:id", GB)
    se(V2, P2, "page_shown", "2026-12-17T10:01:30", "/game/:id", GB, data={"hidden_ms": 31000})
    se(V2, P2B, "page_view", "2026-12-17T10:05:00", "/play")
    se(V2, P2B, "client_error", "2026-12-17T10:05:03", "/play", data={"message": "boom", "file": "/assets/app.js"})
    # V3 and V4 at friend table KWPX.
    se(V3, None, "private_created", "2026-12-17T13:58:00", "/play", data={"lobby": "KWPX"})
    se(V3, P3, "queue_join", "2026-12-17T13:58:01", "/play/:code", data={"lobby": "KWPX", "queue": "private"})
    se(V4, P4, "queue_join", "2026-12-17T13:59:30", "/play/:code", data={"lobby": "KWPX", "queue": "private"},
       ref="l.facebook.com")
    se(V3, P3, "next_game", "2026-12-17T14:20:05", "/game/:id", GC, data={"queue": "private"})
    se(V4, P4, "next_game", "2026-12-17T14:20:06", "/game/:id", GC, data={"queue": "private"})
    se(V4, None, "seat_held", "2026-12-17T13:59:00", "/play/:code", data={"why": "hidden", "lobby": "KWPX"})
    # Untracked page views, a sign-up error, and an older visit (V1 returns).
    se("a-0001", None, "page_view", "2026-12-17T08:00:00", "/rules")
    se("a-0002", None, "page_view", "2026-12-17T08:01:00", "/rules")
    se(V1, P1, "page_view", "2026-12-10T08:00:00", "/play", device="desktop")
    se(V2, P2, "signup_error", "2026-12-17T09:00:00", "/users/register", data={"field": "username", "at": "typing"})
    # Lobby JGTL: two people looked, no game (a failed meet-up).
    se(V1, P1, "queue_join", "2026-12-17T18:00:00", "/play/:code", data={"lobby": "JGTL"}, device="desktop")
    se(V2, P2B, "queue_join", "2026-12-17T18:00:30", "/play/:code", data={"lobby": "JGTL"})

    conn.execute("INSERT INTO users (username, email, hashed_password, inserted_at, updated_at, confirmed_at) "
                 "VALUES ('alice45', 'alice.smith@example.com', 'x', '2026-12-17T12:00:00', '2026-12-17T12:00:00', "
                 "'2026-12-17T12:30:00')")
    conn.execute("INSERT INTO users (username, email, hashed_password, inserted_at, updated_at, google_uid) "
                 "VALUES ('gwen', 'gwen@gmail.com', 'x', '2026-12-17T13:00:00', '2026-12-17T13:00:00', 'g-1')")
    conn.execute("INSERT INTO replays (id, game_name, player_id, display_name, device, viewport_w, viewport_h, "
                 "inserted_at, updated_at) VALUES (1, ?, ?, 'Pat', 'desktop', 1536, 700, ?, ?)",
                 (GA, P1, "2026-12-17T11:00:01", "2026-12-17T11:30:00"))
    base = int(T("2026-12-17T11:05:00").timestamp() * 1000)
    for i, dead in enumerate((False, True, False)):
        conn.execute("INSERT INTO replay_clicks (replay_id, at_ms, data) VALUES (1, ?, ?)",
                     (base + i * 1000, json.dumps({"el": "img#hand-card", "dead": dead, "phase": "Play"})))
    conn.execute("INSERT INTO table_codes (code, last_used_at) VALUES ('KWPX', '2026-12-17T13:58:00')")
    conn.commit()
    conn.close()


def jline(ts, ident, msg, prio=6, seq=None):
    jline.n += 1
    return json.dumps({"__REALTIME_TIMESTAMP": us(ts), "SYSLOG_IDENTIFIER": ident, "MESSAGE": msg,
                       "PRIORITY": str(prio), "__SEQNUM_ID": "abc", "__SEQNUM": str(seq or jline.n)})


jline.n = 0

APP = "fortyfives-web-blue-1"
NG = "fortyfives-nginx-1"
META_IP = "2a03:2880:f800:1::1"
READ_IP = "203.0.113.9"
SCAN_IP = "198.51.100.7"
USER_IP = "192.0.2.10"


def ngl(ip, path, status, ua, ref="-", method="GET"):
    return '%s - - [17/Dec/2026:10:00:00 +0000] "%s %s HTTP/2.0" %d 123 "%s" "%s" "%s"' % (
        ip, method, path, status, ref, ua, ip)


CHROME = "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 Chrome/131.0 Mobile Safari/537.36"


def journal_lines():
    return [
        "-- Boot 8f3e2c1d --",
        jline("2026-12-17T10:05:02", APP, "10:05:02.120 [info] User %s cannot join game %s, redirecting to /play" % (P2B, GB)),
        jline("2026-12-17T11:45:00", APP, "11:45:00.000 [info] User %s cannot join game %s, redirecting to /play" % (P5, GA)),
        jline("2026-12-17T12:00:01", APP, "12:00:01.500 [info] User %s cannot join game %s, redirecting to /play" % (P4, GA)),
        jline("2026-12-17T12:10:00", APP, "2026-12-17 12:10:00.000 player=%s [info] User %s cannot join game ABCDEF123456, "
                                          "redirecting to /play" % (P4[:8], P4)),
        jline("2026-12-17T13:59:00", APP, "13:59:00.000 [info] Private lobby KWPX: 44444444 opened the link, no seat (hidden)"),
        jline("2026-12-17T11:00:00", APP, "11:00:00.000 request_id=F1abc [info] GET /rules"),
        jline("2026-12-17T11:00:01", APP, "2026-12-17 11:00:01.000 request_id=F1abc player=11111111 [info] Sent 200 in 812ms"),
        jline("2026-12-17T11:00:02", APP, "11:00:02.000 request_id=F2abc [info] Sent 200 in 912µs"),
        jline("2026-12-17T15:00:00", APP, "2026-12-17 15:00:00.000 game=%s [warning] Game %s: human seat(s) 0 not connected "
                                          "30s after the start" % (GD, GD), 4),
        jline("2026-12-17T15:00:00", APP, "  continuation of the warning"),
        jline("2026-12-17T15:10:00", APP, "15:10:00.000 [error] Could not send confirmation email to user 7: "
                                          "{:error, \"bob.jones@example.org from 192.0.2.44\"}", 3),
        jline("2026-12-17T15:20:00", APP, "15:20:00.000 [error] Could not send confirmation email to user 8: "
                                          "{:error, \"carol@example.org from 192.0.2.45\"}", 3),
        jline("2026-12-17T14:00:00", APP, "2026-12-17 14:00:00.000 lobby=KWPX [info] Game %s starting from the private queue KWPX: 2 human(s) "
                                          "[33333333, 44444444], 2 bot(s)" % GC),
        jline("2026-12-17T14:20:00", APP, "14:20:00.000 [info] Game %s (private KWPX) ended: finished after 5 hand(s), "
                                          "1200s, 2 human(s)" % GC),
        jline("2026-12-17T12:00:00", NG, ngl(READ_IP, "/game/" + GA, 302, CHROME + " Google-Read-Aloud")),
        jline("2026-12-17T13:58:30", NG, ngl(META_IP, "/play/KWPX", 200, CHROME, ref="http://m.facebook.com/")),
        jline("2026-12-17T13:58:31", NG, ngl("31.13.103.1", "/play/KWPX", 200, "facebookexternalhit/1.1")),
        jline("2026-12-17T09:00:00", NG, ngl(SCAN_IP, "/.env", 404, "Mozilla/5.0")),
        jline("2026-12-17T09:00:01", NG, ngl(SCAN_IP, "/wp-login.php", 404, "Mozilla/5.0")),
        jline("2026-12-17T09:00:02", NG, ngl(SCAN_IP, "/.git/config", 404, "Mozilla/5.0")),
        jline("2026-12-17T10:00:00", NG, ngl(USER_IP, "/play", 200, CHROME, ref="https://www.google.com/")),
        jline("2026-12-17T10:00:05", NG, ngl(USER_IP, "/play", 502, CHROME)),
        jline("2026-12-17T10:00:06", NG, ngl(USER_IP, "/live/websocket?-", 429, CHROME)),
        jline("2026-12-17T10:00:07", NG, ngl(USER_IP, "/game/" + GB, 200, CHROME)),
        jline("2026-12-17T10:00:08", NG, "2026/12/17 10:00:08 [error] 30#30: *1 connect() failed (111) while "
                                         "connecting to upstream, client: 192.0.2.10, server: fortyfives.net"),
        jline("2026-12-17T07:15:00", "fortyfives-quiet-reboot", "reboot required and no game running: rebooting"),
        jline("2026-12-17T08:30:00", "fortyfives-alert", "sent: fortyfives.net: 1 app error line(s)"),
        jline("2026-12-17T08:31:00", "systemd", "fortyfives-host-check.service: Deactivated successfully."),
        jline("2026-12-17T08:32:00", "systemd", "Started session-12.scope."),
        jline("2026-12-17T08:33:00", "sshd", "Accepted publickey for root from 192.0.2.99"),
        "-- cursor: s=abc;i=1",
    ]


class Fixture(object):
    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="ff-test-")
        self.local_db = os.path.join(self.dir, "local.db")
        self.logs_db = os.path.join(self.dir, "logs.db")
        build_db(self.local_db)
        conn = localsync.open_index(self.logs_db)
        self.hasher = sanitize.Hasher(b"test-key")
        self.added = localsync.index_lines(conn, journal_lines(), self.hasher)
        conn.commit()
        conn.close()
        self.source = sources.LocalSource(self.local_db, self.logs_db)
        self.source.hasher = self.hasher
        self.window = timeutil.Window(T(WINDOW[0]), T(WINDOW[1]), "test")

    def close(self):
        shutil.rmtree(self.dir, ignore_errors=True)


# ---------------------------------------------------------------------------

class TimeTests(unittest.TestCase):
    def test_durations(self):
        self.assertEqual(timeutil.parse_duration("24h"), timedelta(hours=24))
        self.assertEqual(timeutil.parse_duration("7d"), timedelta(days=7))
        self.assertEqual(timeutil.parse_duration("30m"), timedelta(minutes=30))
        self.assertEqual(timeutil.parse_duration("90s"), timedelta(seconds=90))
        self.assertEqual(timeutil.parse_duration("2w"), timedelta(days=14))
        self.assertIsNone(timeutil.parse_duration("v2.0.1.70"))
        self.assertIsNone(timeutil.parse_duration("2026-12-17"))

    def test_parse_iso_forms(self):
        want = datetime(2026, 12, 17, 19, 33, 33, tzinfo=UTC)
        for s in ("2026-12-17T19:33:33", "2026-12-17 19:33:33", "2026-12-17T19:33:33Z",
                  "2026-12-17T19:33:33+00:00", "2026-12-17 19:33:33 UTC", "2026-12-17T20:33:33+01:00"):
            self.assertEqual(timeutil.parse_iso(s), want, s)
        self.assertEqual(timeutil.parse_iso("2026-12-17"), datetime(2026, 12, 17, tzinfo=UTC))
        self.assertEqual(timeutil.parse_iso("2026-12-17T19:33:33.1234567Z").microsecond, 123456)
        self.assertEqual(timeutil.parse_iso("2026-12-17T19:33").second, 0)
        with self.assertRaises(ValueError):
            timeutil.parse_iso("yesterday")

    def test_formats(self):
        dt = datetime(2026, 12, 17, 20, 33, 33, tzinfo=timezone(timedelta(hours=1)))
        self.assertEqual(timeutil.iso(dt), "2026-12-17T19:33:33")
        self.assertNotIn(" ", timeutil.iso(dt))
        self.assertEqual(timeutil.journal_ts(dt), "2026-12-17 19:33:33 UTC")
        self.assertEqual(timeutil.iso(datetime(2026, 1, 2, 3, 4, 5)), "2026-01-02T03:04:05")

    def test_release_time_formats(self):
        bg = ("Application commit: `5c5a272`. Deployed on 2026-12-17: started 19:33:09,\n"
              "live from 19:33:33, old slot stopped 19:33:49 UTC (blue/green).")
        self.assertEqual(timeutil.release_time(bg), T("2026-12-17T19:33:33"))
        old = "Deployed on 2026-10-15 from 17:34:41 to 17:34:58 UTC (1:34 p.m. Eastern),"
        self.assertEqual(timeutil.release_time(old), T("2026-10-15T17:34:58"))
        short = "Deployed on 2026-11-12 from 21:09 to 21:10:21 UTC with no games in progress."
        self.assertEqual(timeutil.release_time(short), T("2026-11-12T21:10:21"))
        at = "Deployed on 2026-10-03 at 00:57:15 UTC (October 2 at 8:57 p.m. Eastern)."
        self.assertEqual(timeutil.release_time(at), T("2026-10-03T00:57:15"))
        self.assertIsNone(timeutil.release_time("# Release v1\nNothing here."))

    def test_real_release_records(self):
        self.assertEqual(timeutil.release_start(ROOT, "v2.0.1.70"), T("2026-12-17T19:33:33"))
        self.assertEqual(timeutil.release_start(ROOT, "2.0.1.69"), T("2026-12-16T21:14:34"))
        tag, t = timeutil.latest_release(ROOT)
        self.assertTrue(tag.startswith("v"))
        self.assertIsNotNone(t)
        with self.assertRaises(ValueError):
            timeutil.release_start(ROOT, "v0.0.0.0")

    def test_release_sorting_is_numeric(self):
        d = tempfile.mkdtemp()
        try:
            os.makedirs(os.path.join(d, "docs", "releases"))
            for v, day in (("v2.0.1.9", "2026-11-01"), ("v2.0.1.10", "2026-11-02"), ("v2.0.1.100", "2026-11-03")):
                with open(os.path.join(d, "docs", "releases", v + ".md"), "w") as f:
                    f.write("Deployed on %s at 10:00:00 UTC." % day)
            self.assertEqual(timeutil.latest_release(d), ("v2.0.1.100", T("2026-11-03T10:00:00")))
        finally:
            shutil.rmtree(d)

    def test_windows(self):
        now = T("2026-12-18T12:00:00")
        w = timeutil.resolve_window(since="24h", now=now)
        self.assertEqual((w.start, w.end), (T("2026-12-17T12:00:00"), now))
        w = timeutil.resolve_window(from_="2026-12-17T00:00:00", to="2026-12-17T06:00:00", now=now)
        self.assertEqual(w.hours, 6)
        w = timeutil.resolve_window(since="6h", to="2026-12-17T06:00:00", now=now)
        self.assertEqual(w.start, T("2026-12-17T00:00:00"))
        w = timeutil.resolve_window(since="v2.0.1.70", repo=ROOT, now=now)
        self.assertEqual(w.start, T("2026-12-17T19:33:33"))
        w = timeutil.resolve_window(since_release=True, repo=ROOT, now=now + timedelta(days=3650))
        self.assertIn("since v", w.label)
        self.assertEqual(timeutil.Window.from_dict(w.as_dict()).start, w.start)
        with self.assertRaises(ValueError):
            timeutil.Window(now, now - timedelta(hours=1))
        self.assertTrue(w.contains(w.start))
        self.assertFalse(w.contains(w.end))


class SanitizeTests(unittest.TestCase):
    def test_meta_cidrs(self):
        for ip in ("2a03:2880:f800:1::1", "2a03:2881::5", "31.13.103.1", "157.240.1.1", "69.171.250.10",
                   "57.141.1.1", "::ffff:157.240.1.1"):
            self.assertTrue(sanitize.is_meta_ip(ip), ip)
        for ip in ("2a03:2890::1", "8.8.8.8", "192.0.2.10", "31.13.32.1", "not-an-ip", ""):
            self.assertFalse(sanitize.is_meta_ip(ip), ip)

    def test_cidrs_match_link_checkers_ex(self):
        with open(os.path.join(ROOT, "lib", "website_45s_v3", "link_checkers.ex")) as f:
            text = f.read()
        block = re.search(r"@meta ~w\((.*?)\)", text, re.S).group(1)
        self.assertEqual(sorted(block.split()), sorted(sanitize.META_CIDRS))

    def test_classify(self):
        self.assertEqual(sanitize.classify(ip="2a03:2880::1", ua=CHROME), "meta_as32934")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua="facebookexternalhit/1.1"), "meta_as32934")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua=CHROME + " Google-Read-Aloud"), "google_read_aloud")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua="BigCrawl/0.1 (public website catalog)"), "bot_ua")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua="curl/8.0"), "bot_ua")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua="Mozilla/5.0", path="/.env"), "scanner")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua="Mozilla/5.0", path="/wp-admin/x.php"), "scanner")
        self.assertEqual(sanitize.classify(ip="192.0.2.1", ua=CHROME, path="/play/KWPX"), "other")
        self.assertEqual(sanitize.stronger("other", "meta_as32934"), "meta_as32934")
        self.assertEqual(sanitize.stronger(None, "scanner"), "scanner")

    def test_hashing(self):
        h = sanitize.Hasher(b"k1")
        a = h.ip("192.0.2.10")
        self.assertRegex(a, r"^ip:[0-9a-f]{10}$")
        self.assertEqual(a, h.ip("192.0.2.10"))
        self.assertNotEqual(a, h.ip("192.0.2.11"))
        self.assertNotEqual(a, sanitize.Hasher(b"k2").ip("192.0.2.10"))
        self.assertEqual(h.ip("2a03:2880:0::1"), h.ip("2a03:2880::1"))  # canonical form
        self.assertNotIn("192", a)

    def test_mask_email(self):
        self.assertEqual(sanitize.mask_email("to alice.smith@example.com now"), "to a***@example.com now")
        self.assertEqual(sanitize.mask_email("x@y.org, Bob@Mail.Example.co.uk"), "x***@y.org, B***@Mail.Example.co.uk")
        self.assertEqual(sanitize.mask_email(None), None)

    def test_scrub(self):
        h = sanitize.Hasher(b"k")
        text = ("11:00:01.000 [info] from 192.0.2.10 and 2a03:2880:f800::1 at 19:33:09 for bob@example.org "
                "running v2.0.1.70 vsn 2.0.0 game 4A542221E093 user 049cbb52-268a-4f01-9aa5-633e289ecd48")
        out = sanitize.scrub(text, h)
        self.assertNotIn("192.0.2.10", out)
        self.assertNotIn("2a03:2880", out)
        self.assertNotIn("bob@", out)
        for keep in ("11:00:01.000", "19:33:09", "v2.0.1.70", "2.0.0", "4A542221E093",
                     "049cbb52-268a-4f01-9aa5-633e289ecd48", "b***@example.org"):
            self.assertIn(keep, out)
        self.assertEqual(out.count("ip:"), 2)
        self.assertEqual(sanitize.scrub_value({"a": ["x@y.com", 3], "b": "10.0.0.1"}, h)["a"][0], "x***@y.com")
        self.assertEqual(sanitize.scrub("WhatsApp/2.23.20.0 Chrome/131.0.6778.135", h),
                         "WhatsApp/2.23.20.0 Chrome/131.0.6778.135")
        self.assertNotIn("192.0.2.1", sanitize.scrub("http://192.0.2.1/x and ref=//192.0.2.1", h))


class JournalTests(unittest.TestCase):
    def test_json_line(self):
        e = journal.parse_json_line(jline("2026-12-17T10:00:00", APP, "hi"))
        self.assertEqual(e["ts"], T("2026-12-17T10:00:00"))
        self.assertEqual((e["ident"], e["msg"], e["prio"]), (APP, "hi", 6))
        raw = json.dumps({"__REALTIME_TIMESTAMP": us("2026-12-17T10:00:00"), "SYSLOG_IDENTIFIER": "x",
                          "MESSAGE": list("héllo".encode("utf-8"))})
        self.assertEqual(journal.parse_json_line(raw)["msg"], "héllo")
        for sep in ("-- Boot 1234abcd --", "-- No entries --", "-- cursor: s=1", "", "not json"):
            self.assertIsNone(journal.parse_json_line(sep))

    def test_boot_separators_in_short_iso(self):
        text = ("2026-12-17T10:00:00+00:00 vmi2655145 fortyfives-web-blue-1[123]: 10:00:00.000 [info] a\n"
                "-- Boot 8f3e2c1d5b6a4c3d9e8f7a6b5c4d3e2f --\n"
                "2026-12-17T10:05:00+0000 vmi2655145 fortyfives-nginx-1[9]: b\n"
                "-- No entries --\n")
        entries = list(journal.parse_lines(text.splitlines(True)))
        self.assertEqual([e["msg"] for e in entries], ["10:00:00.000 [info] a", "b"])
        self.assertEqual(entries[1]["ts"], T("2026-12-17T10:05:00"))
        self.assertEqual(entries[0]["ident"], APP)
        mixed = ["-- Boot x --", jline("2026-12-17T10:00:00", APP, "j"), text.splitlines()[0]]
        self.assertEqual(len(list(journal.parse_lines(mixed))), 2)

    def test_app_parts(self):
        self.assertEqual(journal.app_parts("11:00:00.000 request_id=F1abc [info] GET /rules"),
                         ("info", "F1abc", "GET /rules"))
        self.assertEqual(journal.app_parts("11:00:00.000 [warning] x")[0], "warning")
        # What production prints since v2.0.1.71: the date first, more metadata.
        self.assertEqual(
            journal.app_parts("2026-12-20 13:13:21.614 request_id=GPL4 game=25853D40E05D player=38c3da69 [info] Sent 200 in 2ms"),
            ("info", "GPL4", "Sent 200 in 2ms"))
        self.assertEqual(journal.app_parts("2026-12-20 13:13:20.075 [info] Queue: 38c3da69 joined (1 waiting)")[2],
                         "Queue: 38c3da69 joined (1 waiting)")
        self.assertEqual(journal.app_parts("  Parameters: %{}"), (None, None, "  Parameters: %{}"))

    def test_normalize(self):
        a = journal.normalize("12:00:01.5 [info] User 049cbb52-268a-4f01-9aa5-633e289ecd48 cannot join game 4A542221E093, x")
        b = journal.normalize("09:10:11.0 [info] User 11111111-1111-4111-8111-111111111111 cannot join game BBBB00000001, x")
        self.assertEqual(a, b)
        self.assertIn("<uuid>", a)
        self.assertIn("<game>", a)
        self.assertEqual(journal.normalize("Queue: 42 left (3 waiting) ip:0123456789"), "Queue: N left (N waiting) <ip>")

    def test_group_and_key_lines(self):
        es = [{"ts": T("2026-12-17T10:00:0%d" % i), "ident": APP, "msg": "[warning] seat %d gone" % i} for i in range(3)]
        es.append({"ts": T("2026-12-17T10:00:09"), "ident": APP, "msg": "[error] other"})
        g = journal.group(es)
        self.assertEqual((g[0]["count"], g[0]["first"], g[0]["last"]), (3, "2026-12-17T10:00:00", "2026-12-17T10:00:02"))
        self.assertEqual(journal.key_line("User abc cannot join game 4A542221E093, redirecting")[0], "cannot_join")
        k, f = journal.key_line("Private lobby QTRH: 1234abcd opened the link, no seat (checker), page hidden")
        self.assertEqual((k, f["lobby"], f["why"], f["said"]), ("no_seat", "QTRH", "checker", ", page hidden"))
        self.assertEqual(journal.key_line("User u reopened finished game 41B9C69BBE72")[1]["game"], "41B9C69BBE72")
        k, f = journal.key_line("Private lobby FCXC: d55925c9 left game 1E4609168958, which nobody was at, for this table")
        self.assertEqual((k, f["lobby"], f["game"]), ("left_behind", "FCXC", "1E4609168958"))
        self.assertEqual(journal.duration_ms("Sent 200 in 812ms"), 812)
        self.assertEqual(journal.duration_ms("Replied in 912µs"), 0.912)
        self.assertEqual(journal.duration_ms("CONNECTED TO Phoenix.LiveView.Socket in 158µs"), 0.158)
        self.assertIsNone(journal.duration_ms("GET /play"))

    def test_app_summary(self):
        entries = list(journal.parse_lines(journal_lines()))
        app = journal.app_summary([e for e in entries if e["ident"] == APP])
        self.assertEqual(app["key_counts"]["cannot_join"], 4)
        self.assertEqual(app["key_counts"]["no_show"], 1)
        self.assertEqual(app["key_counts"]["email_failed"], 2)
        self.assertEqual(len(app["slow_requests"]), 1)
        self.assertEqual(app["slow_requests"][0]["request"], "GET /rules")
        self.assertEqual(app["levels"]["error"], 2)
        warn = [g for g in app["problems"] if "warning" in g["pattern"]][0]
        self.assertIn("continuation of the warning", warn["example"])
        err = [g for g in app["problems"] if "confirmation email" in g["pattern"]][0]
        self.assertEqual(err["count"], 2)  # grouped despite different users and emails
        self.assertEqual(len(app["game_starts"]), 1)
        self.assertEqual(app["game_ends"][0]["how"], "finished")

    def test_host_summary(self):
        entries = list(journal.parse_lines(journal_lines()))
        hs = journal.host_summary(entries)
        self.assertEqual(len(hs["alerts"]), 1)
        self.assertEqual(len(hs["reboots"]), 1)
        self.assertIn("systemd", hs["by_ident"])
        self.assertNotIn("sshd", hs["by_ident"])
        self.assertFalse(any("session-12" in l["msg"] for l in hs["lines"]))


class NginxTests(unittest.TestCase):
    def setUp(self):
        self.h = sanitize.Hasher(b"k")

    def test_parse_access_hides_ip(self):
        line = ('2a02:c207:2375:4759::1 - - [17/Dec/2026:07:19:18 +0000] "GET /robots.txt HTTP/1.1" 200 84 "-" '
                '"BigCrawl/0.1 (public website catalog)" "2a02:c207:2375:4759::1"')
        r = nginx.parse_access(line, self.h)
        self.assertEqual((r["method"], r["path"], r["status"], r["cls"]), ("GET", "/robots.txt", 200, "bot_ua"))
        self.assertTrue(sanitize.is_hashed(r["ip"]))
        self.assertNotIn("2a02", json.dumps(r))
        r = nginx.parse_access(ngl(META_IP, "/play/KWPX", 200, CHROME), self.h)
        self.assertEqual(r["cls"], "meta_as32934")
        r = nginx.parse_access(ngl("192.0.2.1", "/x", 200, CHROME).replace('"192.0.2.1"', '"157.240.1.1, 10.0.0.1"'), self.h)
        self.assertEqual(r["cls"], "meta_as32934")  # by X-Forwarded-For
        self.assertIsNone(nginx.parse_access("garbage", self.h))

    def test_hashed_line_with_hint(self):
        clean, cls = nginx.sanitize_line(ngl(META_IP, "/play/KWPX", 200, CHROME), self.h)
        self.assertEqual(cls, "meta_as32934")
        self.assertNotIn("2a03", clean)
        r = nginx.parse_access(clean, self.h, cls)
        self.assertEqual(r["cls"], "meta_as32934")
        self.assertTrue(sanitize.is_hashed(r["ip"]))
        self.assertEqual(r["ip"], self.h.ip(META_IP))

    def test_routes(self):
        self.assertEqual(nginx.route("/game/4A542221E093"), "/game/:id")
        self.assertEqual(nginx.route("/play/KWPX"), "/play/:code")
        self.assertEqual(nginx.route("/play"), "/play")
        self.assertEqual(nginx.route("/assets/app-123.js"), "/assets/*")
        self.assertEqual(nginx.route("/live/websocket?-"), "/live/websocket")

    def test_summary(self):
        entries = list(journal.parse_lines(journal_lines()))
        reqs, errors = nginx.requests_from([e for e in entries if e["ident"] == NG], self.h)
        s = nginx.summarize(reqs, errors)
        self.assertEqual(s["requests"], 10)
        self.assertEqual(s["status"]["404"], 3)
        self.assertEqual((s["5xx"][0]["key"], s["5xx"][0]["count"]), ("502 GET /play", 1))
        self.assertEqual(s["429"][0]["key"], "GET /live/websocket")
        self.assertEqual(s["404_scanners"][0]["count_404"], 3)
        self.assertEqual(s["404_scanners"][0]["cls"], "scanner")
        self.assertEqual(s["classes"]["meta_as32934"], {"requests": 2, "addresses": 2})
        self.assertEqual(s["classes"]["google_read_aloud"]["requests"], 1)
        self.assertEqual(len(s["errors"]), 1)
        dump = json.dumps(s)
        for ip in (META_IP, READ_IP, SCAN_IP, USER_IP):
            self.assertNotIn(ip, dump)
        self.assertEqual(len(nginx.hits(reqs, "/play/KWPX")), 2)


class EventsTests(unittest.TestCase):
    def setUp(self):
        self.doc, _ = solo_finished(GA, "2026-12-17T11:00:00", P1, "Pat")

    def test_decode(self):
        blob = gzip.compress(json.dumps(self.doc).encode())
        self.assertEqual(events.decode(blob)["game"], GA)
        self.assertEqual(events.decode(blob.hex())["game"], GA)
        self.assertEqual(events.decode(blob.hex().upper())["game"], GA)
        self.assertIsNone(events.decode(None))
        self.assertIsNone(events.decode(""))
        self.assertIsNone(events.decode(b"not gzip"))
        self.assertIsNone(events.decode("zz"))

    def test_startup_pause_filtered(self):
        f = events.filtered(self.doc["events"])
        self.assertFalse(any(e["e"] in ("pause", "unpause") for e in f))
        late = self.doc["events"] + [{"t": 70000, "e": "pause", "empty": True}, {"t": 80000, "e": "unpause", "empty": True}]
        f = events.filtered(late)
        self.assertEqual([e["t"] for e in f if e["e"] in ("pause", "unpause")], [70000, 80000])

    def test_seats_pauses_timeline(self):
        st = events.seat_stats(self.doc)
        self.assertEqual(len(st), 1)
        self.assertEqual((st[0]["own_moves"], st[0]["bot_moves"], st[0]["connected"]), (2, 0, True))
        self.assertEqual(events.pauses(self.doc), [])
        self.assertEqual(events.win_ms(self.doc), 30 * 60000 - 60000)
        tl = events.timeline(self.doc)
        self.assertEqual(tl[0][0], T("2026-12-17T11:00:00.123456") + timedelta(milliseconds=300))
        self.assertTrue(any("WINS" in t for _, _, t in tl))
        self.assertFalse(any("PAUSE" in t for _, _, t in tl))
        self.assertFalse(any("plays" in t for _, _, t in events.timeline(self.doc, skip_moves=True)))
        self.assertEqual(events.fmt_clock(61500), "01:01.5")

    def test_pause_outcomes(self):
        d = {"events": [{"t": 7, "e": "pause", "empty": True}, {"t": 9000, "e": "pause", "p": 1, "away": True},
                        {"t": 12000, "e": "unpause", "away": True}, {"t": 20000, "e": "pause", "p": 1, "idle": True},
                        {"t": 25000, "e": "unpause", "p": 2}, {"t": 30000, "e": "pause", "empty": True},
                        {"t": 90000, "e": "end", "r": "empty"}]}
        self.assertEqual([(p["kind"], p["end"]) for p in events.pauses(d)],
                         [("away", "back"), ("idle", "resume"), ("empty", "end")])

    def test_a_game_of_more_than_two_teams(self):
        score = {"t": 9000, "e": "score", "hand": 1, "d1": 5, "t1": 5, "d2": 0, "t2": 0, "d3": -20, "t3": -20, "win": None}
        self.assertEqual(events.totals(score), [5, 0, -20])
        self.assertIn("team 1 +5 -> 5, team 2 +0 -> 0, team 3 -20 -> -20", events.describe(score, {}, set()))
        self.assertEqual(events.totals({"t1": 40, "t2": 35}), [40, 35])
        doc = {"variant": "ct3", "players": [], "events": [score]}
        blob = gzip.compress(json.dumps(doc).encode()).hex()
        row = {"game_name": "G", "team1_score": 5, "team2_score": 0, "events_hex": blob}
        game = analysis.load_games([row])[0]
        self.assertEqual((game["variant"], game["score"]), ("ct3", [5, 0, -20]))
        self.assertEqual(analysis.load_games([dict(row, events_hex=None)])[0]["variant"], "team4")


class DBTests(unittest.TestCase):
    def setUp(self):
        self.f = Fixture()

    def tearDown(self):
        self.f.close()

    def test_bind(self):
        sql = "SELECT strftime('%H:%M:%S', x) FROM t WHERE a >= :from AND b IN :names AND c = :n AND d = ':from'"
        out = db.bind(sql, {"from": "2026-12-17T00:00:00", "names": ["A", "B'C"], "n": None})
        self.assertIn("a >= '2026-12-17T00:00:00'", out)
        self.assertIn("IN ('A', 'B''C')", out)
        self.assertIn("c = NULL", out)
        self.assertIn("d = ':from'", out)
        self.assertIn("'%H:%M:%S'", out)
        self.assertEqual(db.bind("x IN :e", {"e": []}), "x IN (NULL)")

    def test_user_sql_checks_and_lint(self):
        for bad in (".shell rm -rf /", "SELECT 1;\n.output /tmp/x", "ATTACH 'x.db' AS y", "detach y"):
            with self.assertRaises(db.SQLError):
                db.check_user_sql(bad)
        db.check_user_sql("SELECT 'attach' AS word")
        w = db.lint("SELECT * FROM site_events WHERE inserted_at >= '2026-12-17 00:00:00'")
        self.assertTrue(any("space" in x for x in w))
        self.assertTrue(db.lint("SELECT * FROM site_events WHERE inserted_at >= datetime('now','-1 day')"))
        self.assertEqual(db.lint("SELECT * FROM site_events WHERE inserted_at >= '2026-12-17T00:00:00'"), [])

    def test_local_db_is_read_only(self):
        before = os.path.getmtime(self.f.local_db), os.path.getsize(self.f.local_db)
        d = db.LocalDB(self.f.local_db)
        self.assertEqual(d.query("PRAGMA query_only")[0]["query_only"], 1)
        for stmt in ("INSERT INTO table_codes VALUES ('ZZZZ', 'x')", "DELETE FROM users", "DROP TABLE users",
                     "UPDATE users SET email = 'x'", "CREATE TABLE z (a)", "PRAGMA query_only=0",
                     "ATTACH '%s' AS other" % self.f.logs_db, "PRAGMA journal_mode=DELETE"):
            with self.assertRaises(db.SQLError, msg=stmt):
                d.script(stmt) if not stmt.startswith("ATTACH") else d.query(stmt)
        self.assertEqual(d.script("SELECT COUNT(*) AS n FROM game_logs; SELECT COUNT(*) AS m FROM users")[0], {"m": 2})
        self.assertTrue(d.query("PRAGMA table_info(site_events)"))
        self.assertTrue(d.query("SELECT hex(events) AS h FROM game_logs LIMIT 1")[0]["h"])
        self.assertEqual((os.path.getmtime(self.f.local_db), os.path.getsize(self.f.local_db)), before)

    def test_container_script_and_output(self):
        script = db.container_script(["SELECT 1 AS a", "SELECT 2 AS b;"])
        self.assertTrue(script.startswith("PRAGMA query_only=1;\n"))
        self.assertEqual(script.count(db.SPLIT), 2)
        self.assertIn("SELECT 2 AS b;\n", script)
        cmd = db.container_command("fortyfives-web-blue-1")
        self.assertIn('exec sqlite3 -safe -json "file:$DATABASE_PATH?mode=ro"', cmd)
        out = '[{"a":1}]\n%s\n%s\n[{"c":1}]\n[{"d":2},\n{"d":3}]\n%s\n' % (db.SPLIT, db.SPLIT, db.SPLIT)
        self.assertEqual(db.parse_container_output(out, 3), [[{"a": 1}], [], [{"d": 2}, {"d": 3}]])
        with self.assertRaises(db.SQLError):
            db.parse_container_output("[]", 2)
        with self.assertRaises(db.SQLError):
            db.container_script([".shell id"])


class AnalysisTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.f = Fixture()
        cls.report = remote.run_local({"cmd": "brief", "window": cls.f.window.as_dict()}, cls.f.source)

    @classmethod
    def tearDownClass(cls):
        cls.f.close()

    def test_index_contents(self):
        conn = sqlite3.connect(self.f.logs_db)
        idents = set(r[0] for r in conn.execute("SELECT DISTINCT ident FROM entries"))
        dump = "\n".join(r[0] for r in conn.execute("SELECT msg FROM entries"))
        conn.close()
        self.assertNotIn("sshd", idents)
        self.assertIn("fortyfives-alert", idents)
        for raw in (META_IP, READ_IP, SCAN_IP, USER_IP, "192.0.2.44", "bob.jones@", "carol@"):
            self.assertNotIn(raw, dump)
        self.assertIn("b***@example.org", dump)

    def test_no_raw_ip_or_email_in_report(self):
        dump = json.dumps(self.report)
        for raw in (META_IP, READ_IP, SCAN_IP, USER_IP, "192.0.2.44", "alice.smith@", "bob.jones@", "gwen@"):
            self.assertNotIn(raw, dump)
        self.assertIn("a***@example.com", dump)

    def test_traffic(self):
        t = self.report["traffic"]
        self.assertEqual(t["tracked_visitors"], 4)
        self.assertEqual((t["new"], t["returning"]), (3, 1))  # V1 was here on Dec 10
        self.assertEqual(t["untracked_page_views"], 2)
        self.assertEqual(t["lobby_taps"], {"total": 2, "dead": 1})
        self.assertEqual((t["game_taps"]["total"], t["game_taps"]["dead"]), (3, 1))
        self.assertEqual(t["signups"]["total"], 2)
        self.assertEqual(t["signups"]["google"], 1)
        self.assertEqual(t["signups"]["email_confirmed_in_window"], 1)
        refs = {r["key"]: r["count"] for r in t["referrers"]}
        self.assertEqual(refs, {"google.com": 1, "reddit.com": 1, "l.facebook.com": 1})

    def test_games(self):
        g = self.report["games"]
        self.assertEqual(g["total"], 5)
        self.assertEqual(g["ended"], {"finished": 4, "abandoned": 1})
        self.assertEqual(g["queue"], {"public": 4, "private": 1})
        self.assertEqual(g["humans"], {"1h": 4, "2h": 1})
        self.assertEqual(g["peak_games"], 1)  # no two of these games overlap
        self.assertEqual([n["game"] for n in g["no_show_seats"]], [GD])
        rm = self.report["rematch"]
        self.assertEqual((rm["solo_finished"], rm["again_within_60s"]), (3, 1))

    def test_peaks_edges(self):
        g = [{"start": T("2026-12-17T10:00:00"), "end": T("2026-12-17T11:00:00"), "human_count": 2},
             {"start": T("2026-12-17T11:00:00"), "end": T("2026-12-17T12:00:00"), "human_count": 1},
             {"start": T("2026-12-17T10:30:00"), "end": T("2026-12-17T10:40:00"), "human_count": 3}]
        self.assertEqual(analysis.peaks(g), (2, 5))

    def test_cannot_join_classes(self):
        cj = self.report["anomalies"]["cannot_join_refusals"]
        classes = {(i["game"], i["ts"][11:16]): i["class"] for i in cj["items"]}
        self.assertEqual(classes[(GB, "10:05")], "mid_hand_lockout")
        self.assertEqual(classes[(GA, "11:45")], "closed_game")
        self.assertEqual(classes[(GA, "12:00")], "read_aloud")
        self.assertEqual(classes[("ABCDEF123456", "12:10")], "old_link")
        self.assertEqual(cj["by_class"]["mid_hand_lockout"], 1)

    def test_session_changes(self):
        sc = self.report["anomalies"]["session_id_changes"]
        self.assertEqual(sc["changes"], 1)
        self.assertEqual(sc["mid_hand"], 1)
        item = sc["items"][0]
        self.assertEqual((item["visitor"], item["old"], item["new"], item["game"]), (V2[:8], P2[:8], P2B[:8], GB))

    def test_bot_heavy(self):
        bh = self.report["anomalies"]["bot_heavy_or_zero_move_seats"]
        self.assertEqual([(i["game"], i["zero_moves"], i["connected"]) for i in bh["items"]], [(GD, True, False)])

    def test_abandoned(self):
        ab = self.report["anomalies"]["abandoned_games"]
        self.assertEqual(ab["count"], 1)
        item = ab["items"][0]
        self.assertEqual(item["game"], GB)
        self.assertEqual((item["why"], item["how"]), ("empty_wait", "everyone's page was closed and the wait ran out (30:00.0)"))
        self.assertEqual(item["devices"], ["mobile"])
        # Ann's id P2 never came back, but her browser (V2) did, with a new id.
        self.assertEqual(item["returned"], ["Ann: back on the site at 18:00 with a NEW player id"])

    def test_friend_tables(self):
        ft = self.report["anomalies"]["friend_table_summary"]
        self.assertEqual(ft["lobbies_created"], 1)
        self.assertEqual(ft["games"], 1)
        self.assertEqual(ft["multi_human_games"], 1)
        self.assertEqual(ft["next_game"], {"private": 2, "public": 1})
        self.assertEqual(ft["lobbies"]["KWPX"]["names"], ["Brian", "Gabi"])
        self.assertEqual([f["lobby"] for f in ft["failed_meetups"]], ["JGTL"])
        self.assertEqual(ft["waits"]["back"], 1)
        pa = self.report["pauses"]
        self.assertEqual((pa["away"]["pauses"], pa["away"]["back"]), (1, 1))
        self.assertEqual((pa["empty"]["pauses"], pa["empty"]["ran_out"]), (1, 1))  # startup pauses skipped

    def test_public_queue(self):
        def ev(vid, pid, name, at, **data):
            return {"visitor_id": vid, "player_id": pid, "name": name, "inserted_at": at,
                    "data": json.dumps(dict(data, queue="public")) if name != "game_view" else "{}"}
        events = [
            # A newcomer leaves after 3 s, joins again and plays.
            ev("v-new", "p1", "queue_join", "2026-12-17T10:00:00", waiting=0),
            ev("v-new", "p1", "queue_leave", "2026-12-17T10:00:03", waited_ms=3000, hinted=False, reason="explicit"),
            ev("v-new", "p1", "queue_join", "2026-12-17T10:01:00", waiting=0),
            ev("v-new", "p1", "game_view", "2026-12-17T10:01:08"),
            # A returning visitor waits 40 s beside the hint and goes.
            ev("v-old", "p2", "queue_join", "2026-12-17T11:00:00", waiting=1),
            ev("v-old", "p2", "queue_leave", "2026-12-17T11:00:40", waited_ms=40000, hinted=True, reason="disconnect"),
            # A friend table's join and an untracked visitor's are not people here.
            {"visitor_id": "v-old", "player_id": "p2", "name": "queue_join", "inserted_at": "2026-12-17T12:00:00",
             "data": json.dumps({"queue": "private"})},
            ev("a-1", "p3", "queue_join", "2026-12-17T12:30:00", waiting=0),
        ]
        first = {"v-new": "2026-12-17T09:59:00", "v-old": "2026-12-01T00:00:00"}
        pq = analysis.public_queue(events, first, self.f.window)
        self.assertEqual((pq["joins"], pq["found_waiting"], pq["people"]), (4, 1, 2))
        self.assertEqual((pq["leaves"], pq["leaves_under_10s"], pq["leaves_hinted"]), (2, 1, 1))
        self.assertEqual((pq["people_left"], pq["people_no_game"]), (2, 1))
        self.assertEqual(pq["newcomers"], {"joined": 1, "no_game": 0, "left": 1})
        self.assertEqual(pq["join_to_game_median_s"], 8.0)
        self.assertIn("public queue:", render.brief(self.report, {}))

    def test_trouble(self):
        te = self.report["anomalies"]["trouble_events"]
        self.assertEqual(te["by_name"], {"client_error": 1, "seat_held": 1, "signup_error": 1, "no_show (log)": 1})

    def test_app_nginx_host_sections(self):
        self.assertEqual(self.report["app"]["key_counts"]["no_seat"], 1)
        self.assertEqual(self.report["nginx"]["status"]["429"], 1)
        self.assertEqual(len(self.report["host_journal"]["alerts"]), 1)
        self.assertIsNone(self.report["host"])

    def test_watches(self):
        watches = {"baselines": {"games_per_day": {"min": 35, "max": 55}, "crashes": {"value": 0},
                                 "http_5xx": {"value": 0}, "max_concurrent_games": {"value": 4}},
                   "watches": [{"id": "ff-seat-lockout", "release": "v2.0.1.70", "status": "open", "title": "t"},
                               {"id": "unknown-watch", "status": "open"}]}
        base, ws = render.watches_rows(self.report, watches)
        verdict = {b[0]: (b[1], b[3]) for b in base}
        self.assertEqual(verdict["games_per_day"], (5.0, "LOW"))
        self.assertEqual(verdict["crashes"], (0, "ok"))
        self.assertEqual(verdict["http_5xx"], (1, "HIGH"))
        self.assertEqual(verdict["max_concurrent_games"][1], "ok")
        self.assertIn("1 mid-hand", ws[0][3])
        self.assertEqual(ws[1][3], "(no detector)")
        text = render.brief(self.report, watches)
        for section in ("a) host", "c) app log", "d) nginx", "e) traffic", "f) games", "g) anomalies", "h) watches"):
            self.assertIn(section, text)
        self.assertIn("LOCKOUT", text)
        self.assertIn("(docs/ops/watches.json not found)", render.brief(self.report, None))
        real = render.load_watches(ROOT)
        if real is not None:
            render.brief(self.report, real)

    def test_cannot_join_cookieless_fetch_is_not_a_lockout(self):
        g = {"name": GB, "start": T("2026-12-17T10:00:00"), "end": T("2026-12-17T10:31:00"), "human_ids": [P2],
             "ended": "abandoned"}
        line = lambda user: {"kind": "cannot_join", "ts": "2026-12-17T10:05:02", "fields": {"user": user, "game": GB}}  # noqa
        se = [{"visitor_id": V2, "player_id": P2, "inserted_at": "2026-12-17T10:00:01"},
              {"visitor_id": V2, "player_id": P2B, "inserted_at": "2026-12-17T10:05:00"}]
        stranger = "77777777-7777-4777-8777-777777777777"
        r = analysis.cannot_join_refusals([line(P2B), line(stranger)], {GB: g}, [], se)
        self.assertEqual([i["class"] for i in r["items"]], ["mid_hand_lockout", "running_not_player"])
        meta = {"ts": "2026-12-17T10:05:01", "path": "/game/" + GB, "cls": "meta_as32934", "ip": "ip:0000000000",
                "status": 302, "ua": "x"}
        r = analysis.cannot_join_refusals([line(stranger)], {GB: g}, [meta], se)
        self.assertEqual(r["items"][0]["class"], "meta_checker")

    def test_nginx_quiet_levels_and_429_classes(self):
        h = sanitize.Hasher(b"k")
        entries = [{"ts": T("2026-12-17T10:00:00"), "ident": NG, "msg": m} for m in (
            "2026/12/17 10:00:00 [notice] 1#1: signal 1 (SIGHUP) received from 99, reconfiguring",
            '2026/12/17 10:00:00 [warn] 30#30: *5 limiting requests, excess: 5.1 by zone "per_addr_req", '
            'client: 198.51.100.7, server: fortyfives.net, request: "GET /.env HTTP/2.0"',
            '2026/12/17 10:00:01 [warn] 30#30: *6 limiting requests, excess: 6.2 by zone "per_addr_req", '
            'client: 198.51.100.7, server: fortyfives.net, request: "GET /.git/config HTTP/2.0"',
            ngl(SCAN_IP, "/.env", 429, "Mozilla/5.0"), ngl(SCAN_IP, "/.git/config", 429, "Mozilla/5.0"))]
        s = nginx.summarize(*nginx.requests_from(entries, h))
        self.assertEqual(s["notice_lines"], 1)
        self.assertEqual(len(s["errors"]), 1)
        self.assertEqual(s["errors"][0]["count"], 2)
        self.assertNotIn(SCAN_IP, json.dumps(s))
        self.assertEqual((s["429_total"], s["429_by_class"]), (2, {"scanner": 2}))

    def test_friend_table_untracked_pages(self):
        se = [{"visitor_id": "a-1", "name": "queue_join", "data": json.dumps({"lobby": "QCZG"})},
              {"visitor_id": "a-2", "name": "queue_join", "data": json.dumps({"lobby": "QCZG"})},
              {"visitor_id": "a-2", "name": "page_view", "data": json.dumps({"lobby": "QCZG"})}]
        ft = analysis.friend_tables([], self.f.window, se)
        self.assertEqual(ft["lobbies"]["QCZG"]["untracked_joins"], 2)
        self.assertEqual(ft["failed_meetups"][0]["untracked_pages"], 2)

    def test_judge(self):
        self.assertEqual(analysis.judge(None, {"value": 0}), "n/a")
        self.assertEqual(analysis.judge(0.2, {"max": 0.1}), "HIGH")
        self.assertEqual(analysis.judge(3, {"value": 4}), "ok")
        self.assertEqual(analysis.judge(40, {"min": 35, "max": 55}), "ok")


class CommandTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.f = Fixture()

    @classmethod
    def tearDownClass(cls):
        cls.f.close()

    def run_cmd(self, args):
        return remote.run_local(args, self.f.source)

    def test_game(self):
        r = self.run_cmd({"cmd": "game", "ident": GB.lower()})
        self.assertTrue(r["found"])
        self.assertEqual((r["ended"], r["start"]), ("abandoned", "2026-12-17T10:00:00Z"))
        srcs = set(l["src"] for l in r["timeline"])
        self.assertEqual(srcs, {"game", "site", "log", "nginx"})
        texts = [l["text"] for l in r["timeline"]]
        self.assertFalse(any("nobody at the table (Bidding)" in t for t in texts))  # start-up pause skipped
        self.assertTrue(any("nobody at the table (Play)" in t for t in texts))
        self.assertTrue(any("cannot join game" in t for t in texts))
        self.assertEqual(r["timeline"], sorted(r["timeline"], key=lambda l: l["ts"]))
        r = self.run_cmd({"cmd": "game", "ident": GA})
        self.assertEqual((r["taps"]["total"], r["taps"]["dead"]), (3, 1))
        self.assertEqual(sum(1 for l in r["timeline"] if l["src"] == "tap"), 1)
        r = self.run_cmd({"cmd": "game", "ident": GA, "taps": True, "moves": True})
        self.assertEqual(sum(1 for l in r["timeline"] if l["src"] == "tap"), 3)
        self.assertTrue(any("plays 5_hearts" in l["text"] for l in r["timeline"]))
        self.assertIn("google_read_aloud", self.run_cmd({"cmd": "game", "ident": GA})["nginx_classes"])
        self.assertFalse(self.run_cmd({"cmd": "game", "ident": "ABCDEF123456"})["found"])
        self.assertTrue(render.game(r))
        with self.assertRaises(ValueError):
            self.run_cmd({"cmd": "game", "ident": "../etc"})

    def test_visitor(self):
        w = self.f.window.as_dict()
        r = self.run_cmd({"cmd": "visitor", "prefix": V2[:6], "window": w})
        self.assertEqual(r["visitors"], 1)
        t = r["trails"][0]
        names = [l["name"] for l in t["lines"]]
        self.assertIn("PLAYER_ID CHANGED", names)
        self.assertIn("(background)", names)
        self.assertNotIn("page_hidden", names)
        self.assertEqual(t["player_ids"], [P2[:8], P2B[:8]])
        self.assertEqual(t["games"][0]["game"], GB)
        r = self.run_cmd({"cmd": "visitor", "prefix": V2[:6], "window": w, "verbose": True})
        self.assertIn("page_hidden", [l["name"] for l in r["trails"][0]["lines"]])
        self.assertTrue(render.visitor(r))
        with self.assertRaises(ValueError):
            self.run_cmd({"cmd": "visitor", "prefix": "a%'", "window": w})

    def test_lobby(self):
        w = self.f.window.as_dict()
        for q in ("KWPX", "kwpx", "https://fortyfives.net/play/KWPX"):
            r = self.run_cmd({"cmd": "lobby", "query": q, "window": w})
            self.assertEqual(r["tags"], ["KWPX"])
            self.assertEqual([g["game"] for g in r["games"]], [GC])
            self.assertEqual(r["table_code"]["code"], "KWPX")
            self.assertEqual(len(r["nginx"]), 2)
            self.assertEqual(set(h["cls"] for h in r["nginx"]), {"meta_as32934"})
            self.assertTrue(any("opened the link" in j["msg"] for j in r["journal"]))
            self.assertEqual(r["visitors"], sorted([V3[:8], V4[:8]]))
        self.assertTrue(render.lobby(r))
        with self.assertRaises(ValueError):
            self.run_cmd({"cmd": "lobby", "query": "AEIO", "window": w})

    def test_logs(self):
        w = self.f.window.as_dict()
        r = self.run_cmd({"cmd": "logs", "window": w, "which": ["app"], "grep": "cannot join"})
        self.assertEqual(r["total"], 4)
        r = self.run_cmd({"cmd": "logs", "window": w, "which": ["app"], "grep": "cannot join", "normalize": True})
        self.assertEqual(r["groups"][0]["count"], 4)
        r = self.run_cmd({"cmd": "logs", "window": w, "which": ["nginx"], "limit": 3})
        self.assertEqual(len(r["lines"]), 3)
        self.assertEqual(r["total"], 11)
        r = self.run_cmd({"cmd": "logs", "window": w, "which": ["host"]})
        self.assertEqual(set(l["ident"] for l in r["lines"]), {"alert", "quiet-reboot", "systemd"})
        self.assertTrue(render.logs(r))

    def test_nginx_and_sql(self):
        w = self.f.window.as_dict()
        r = self.run_cmd({"cmd": "nginx", "window": w})
        self.assertEqual(r["summary"]["requests"], 10)
        self.assertTrue(render.nginx(r))
        r = self.run_cmd({"cmd": "nginx", "window": w, "mode": "hits", "needle": "/play/KWPX"})
        self.assertEqual(len(r["hits"]), 2)
        self.assertTrue(render.nginx(r))
        r = self.run_cmd({"cmd": "sql", "sql": "SELECT username, email FROM users ORDER BY id"})
        self.assertEqual(r["rows"], [{"username": "alice45", "email": "a***@example.com"},
                                     {"username": "gwen", "email": "g***@gmail.com"}])
        self.assertIn("alice45", render.table(r["rows"]))
        with self.assertRaises(db.SQLError):
            self.run_cmd({"cmd": "sql", "sql": "DELETE FROM users"})

    def test_local_copy_ends_and_warning(self):
        from ff_lib import cli
        ends = self.f.source.copy_ends()
        self.assertRegex(ends["database_to"], r"^2026-12-\d\dT\d\d:\d\d:\d\d$")
        self.assertRegex(ends["journal_to"], r"^2026-12-\d\dT")
        inside = cli.local_copy({"database_to": "2026-12-20T00:55:30", "journal_to": "2026-12-20T05:15:01"},
                                "2026-12-20T00:00:00")
        self.assertEqual((inside["short"], len(inside["lines"])), ([], 1))
        past = cli.local_copy({"database_to": "2026-12-20T00:55:30", "journal_to": "2026-12-20T05:15:01"},
                              "2026-12-20T03:00:00")
        self.assertEqual(past["short"], ["database"])
        self.assertIn("WARNING", past["lines"][1])
        none = cli.local_copy({"database_to": None, "journal_to": None}, "2026-12-20T03:00:00")
        self.assertEqual(none["short"], ["database", "journal"])
        self.assertEqual(cli.local_copy({"database_to": None, "journal_to": None})["short"], [])  # no window: ff sql

    def test_state_local(self):
        r = self.run_cmd({"cmd": "state"})
        self.assertEqual(r["mode"], "local")


class LocalSyncTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="ff-sync-")

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_index_is_incremental_and_clean(self):
        logs = os.path.join(self.dir, "logs")
        os.makedirs(logs)
        lines = journal_lines()
        with gzip.open(os.path.join(logs, "journal-20261217T060000Z.jsonl.gz"), "wt") as f:
            f.write("\n".join(lines[:15]) + "\n")
        with gzip.open(os.path.join(logs, "journal-20261218T060000Z.jsonl.gz"), "wt") as f:
            f.write("\n".join(lines[10:]) + "\n")  # overlaps 5 entries
        idx = os.path.join(self.dir, "logs.db")
        h = sanitize.Hasher(b"k")
        now = T("2026-12-18T12:00:00")
        s1 = localsync.index_journal(logs, idx, days=30, hasher=h, now=now)
        self.assertEqual(s1["files_indexed"], 2)
        conn = sqlite3.connect(idx)
        n = conn.execute("SELECT COUNT(*) FROM entries").fetchone()[0]
        conn.close()
        expected = sum(1 for l in lines if l.startswith("{") and json.loads(l)["SYSLOG_IDENTIFIER"] not in ("sshd",)
                       and not (json.loads(l)["SYSLOG_IDENTIFIER"] == "systemd" and "fortyfives-" not in json.loads(l)["MESSAGE"]))
        self.assertEqual(n, expected)
        s2 = localsync.index_journal(logs, idx, days=30, hasher=h, now=now)
        self.assertEqual((s2["files_indexed"], s2["entries_added"], s2["entries"]), (0, 0, n))
        s3 = localsync.index_journal(logs, idx, days=0.5, hasher=h, now=now)
        self.assertEqual(s3["entries"], 0)  # everything is older than 12 h before `now`
        self.assertGreater(s3["pruned"], 0)

    def test_restore_db_with_fake_restic(self):
        calls = []
        snapshot_db = os.path.join(self.dir, "snap.db")
        build_db(snapshot_db)

        class P(object):
            def __init__(self, out=b"", rc=0):
                self.stdout, self.stderr, self.returncode = out, b"", rc

        def fake(cmd, **kw):
            calls.append(cmd)
            if "snapshots" in cmd:
                return P(json.dumps([{"short_id": "abcd1234", "time": "2026-12-18T06:00:00Z",
                                      "tags": ["fortyfives-20261218.db"]}]).encode())
            target = cmd[cmd.index("--target") + 1]
            d = os.path.join(target, "home", "x", ".partial")
            os.makedirs(d)
            shutil.copy(snapshot_db, os.path.join(d, "fortyfives.db"))
            return P()

        dest = os.path.join(self.dir, "cache", "local.db")
        info = localsync.restore_db(repo="/repo", dest=dest, runner=fake)
        self.assertEqual(info["snapshot"], "abcd1234")
        self.assertTrue(os.path.exists(dest))
        self.assertEqual(oct(os.stat(dest).st_mode & 0o777), "0o600")
        self.assertIn("--insecure-no-password", calls[1])
        self.assertEqual([p for p in os.listdir(os.path.dirname(dest))], ["local.db"])  # temp dir removed
        self.assertEqual(db.LocalDB(dest).query("SELECT COUNT(*) AS n FROM game_logs")[0]["n"], 5)


class RemotePayloadTests(unittest.TestCase):
    def test_live_conf(self):
        text = ("# Written by deploy/contabo/slots.sh.\n# live=green draining=blue\n"
                'map "$ff_slot_header:$cookie_ff_slot" $ff_upstream {\n    default web-green;\n}\n')
        self.assertEqual(sources.parse_live_conf(text), {"live": "green", "draining": "blue"})
        self.assertEqual(sources.parse_live_conf("# live=blue draining=-\n"), {"live": "blue", "draining": None})
        self.assertIsNone(sources.parse_live_conf("default web-blue;"))
        d = tempfile.mkdtemp()
        try:
            p = os.path.join(d, "live.conf")
            with open(p, "w") as f:
                f.write(text)
            hs = sources.HostSource(live_conf=p)
            self.assertEqual(hs.slots()["live"], "green")
            self.assertEqual(sources.container_of("green"), "fortyfives-web-green-1")
        finally:
            shutil.rmtree(d)

    def test_payload_runs_from_stdin_without_files(self):
        """The ssh program, run here with python3 -I -B - in an empty
        directory: it loads ff_lib from memory and answers in JSON."""
        program = remote.payload({"cmd": "no-such-command"})
        d = tempfile.mkdtemp()
        try:
            p = subprocess.run([sys.executable, "-I", "-B", "-"], input=program.encode(), cwd=d,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
            out = json.loads(p.stdout.decode())
            self.assertFalse(out["ok"])
            self.assertIn("unknown command", out["error"])
            self.assertEqual(os.listdir(d), [])
        finally:
            shutil.rmtree(d)

    def test_payload_never_touches_cmdline_or_copies(self):
        for name in remote.REMOTE_MODULES:
            with open(os.path.join(SCRIPTS, "ff_lib", name + ".py")) as f:
                src = f.read()
            code = "\n".join(l for l in src.splitlines() if not l.strip().startswith("#"))
            code = re.sub(r'"""(.*?)"""', "", code, flags=re.S)
            self.assertNotIn("cmdline", code, name)
            self.assertNotIn("docker cp", code, name)
            self.assertNotRegex(code, r"[\"']scp[\"']", name)
            self.assertIsNone(re.search(r"open\([^)]*['\"][wa]b?['\"]|fdopen", code), name)
        self.assertNotIn("localsync", remote.REMOTE_MODULES)

    def test_ssh_command(self):
        cmd = remote.ssh_command("twic-vps")
        self.assertEqual(cmd[-2:], ["twic-vps", "python3 -I -B -"])
        self.assertIn("BatchMode=yes", cmd)

    def test_journalctl_bounds(self):
        hs = sources.HostSource(live_conf="/nonexistent")
        captured = {}

        class FakePopen(object):
            def __init__(self, cmd, **kw):
                captured["cmd"] = cmd
                self.stdout = io.BytesIO(("-- Boot abc --\n" + jline("2026-12-17T10:00:00", APP, "ip 192.0.2.10") + "\n"
                                          + jline("2026-12-18T10:00:00", APP, "outside") + "\n").encode())

            def wait(self):
                return 0

        real = sources.subprocess.Popen
        sources.subprocess.Popen = FakePopen
        try:
            w = timeutil.Window(T("2026-12-17T00:00:00"), T("2026-12-18T00:00:00"))
            got = list(hs.journal(w, journal.APP_IDENTS + journal.NGINX_IDENTS))
        finally:
            sources.subprocess.Popen = real
        cmd = captured["cmd"]
        self.assertEqual(cmd[cmd.index("--since") + 1], "2026-12-17 00:00:00 UTC")
        self.assertEqual(cmd[cmd.index("--until") + 1], "2026-12-18 00:00:00 UTC")
        self.assertIn("--utc", cmd)
        self.assertNotIn("fortyfives-nginx-1", cmd)
        self.assertEqual(len(got), 1)
        self.assertNotIn("192.0.2.10", got[0]["msg"])


class SecurityTests(unittest.TestCase):
    """`ff security` runs the host's own `bigman brief` and passes its page on."""

    def run_with(self, returncode, out, **kw):
        calls = []

        def fake(cmd, **options):
            calls.append((cmd, options))
            return subprocess.CompletedProcess(cmd, returncode, out, b"why")
        real = remote.subprocess.run
        remote.subprocess.run = fake
        try:
            return remote.bigman_brief("twic-vps", **kw), calls[0][0][-1]
        finally:
            remote.subprocess.run = real

    def test_page_and_status_are_passed_on(self):
        (text, status), command = self.run_with(1, b"Findings to review\n")
        self.assertEqual((text, status), ("Findings to review\n", 1))
        self.assertEqual(command, "timeout -k 5 60 bigman brief")
        _, command = self.run_with(0, b"{}", as_json=True, agent=True)
        self.assertEqual(command, "env CLAUDECODE=1 timeout -k 5 60 bigman brief --json")

    def test_a_brief_that_did_not_run_is_an_error(self):
        for returncode, out in ((127, b""), (124, b"half a page"), (255, b""), (2, b"")):
            with self.assertRaises(remote.RemoteError):
                self.run_with(returncode, out)


class CliTests(unittest.TestCase):
    FF = os.path.join(SCRIPTS, "ff")

    def ff(self, *args):
        return subprocess.run([sys.executable, self.FF] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=60, env=dict(os.environ, FF_HOST="ff-test-no-such-host.invalid"))

    def test_help(self):
        self.assertTrue(os.access(self.FF, os.X_OK))
        p = self.ff("--help")
        self.assertEqual(p.returncode, 0)
        self.assertIn(b"read-only", p.stdout.lower())
        for sub in ("check", "trace", "people", "explain", "schema", "state", "brief", "sql", "logs", "nginx", "game", "visitor", "lobby", "local", "since"):
            p = self.ff(sub, "--help")
            self.assertEqual(p.returncode, 0, sub)
            self.assertIn(b"usage: ff " + sub.encode(), p.stdout)

    def test_since(self):
        p = self.ff("since", "v2.0.1.70")
        self.assertEqual(p.stdout.decode().strip(), "2026-12-17T19:33:33")
        p = self.ff("since", "24h")
        self.assertRegex(p.stdout.decode().strip(), r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d$")
        self.assertEqual(self.ff("since", "v0.0.0.1").returncode, 1)

    def test_sql_lint_and_refusal_before_ssh(self):
        p = subprocess.run([sys.executable, self.FF, "sql", "-"], input=b".shell id\n", stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=60)
        self.assertEqual(p.returncode, 1)
        self.assertIn(b"dot-commands are not allowed", p.stderr)

    def test_local_commands_with_fixture(self):
        f = Fixture()
        try:
            env = dict(os.environ, FF_CACHE=f.dir, FF_HOST="ff-test-no-such-host.invalid")
            with open(os.path.join(f.dir, "ip_key"), "wb") as k:
                k.write(b"test-key")
            run = lambda *a, **kw: subprocess.run([sys.executable, self.FF] + list(a), stdout=subprocess.PIPE,  # noqa
                                                  stderr=subprocess.PIPE, timeout=120, env=env, **kw)
            p = run("brief", "--local", "--from", WINDOW[0], "--to", WINDOW[1])
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn(b"g) anomalies", p.stdout)
            p = run("brief", "--local", "--from", WINDOW[0], "--to", WINDOW[1], "--json")
            self.assertEqual(json.loads(p.stdout)["games"]["total"], 5)
            p = run("sql", "--local", "-", input=b"SELECT COUNT(*) AS n FROM site_events WHERE inserted_at >= '2026-12-17 00:00:00'")
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn(b"warning", p.stderr)
            p = run("game", GB, "--local")
            self.assertIn(b"PAUSE: nobody at the table (Play)", p.stdout)
            p = run("lobby", "KWPX", "--local", "--from", WINDOW[0], "--to", WINDOW[1])
            self.assertIn(GC.encode(), p.stdout)
            p = run("visitor", V2[:6], "--local", "--from", WINDOW[0], "--to", WINDOW[1])
            self.assertIn(b"PLAYER_ID CHANGED", p.stdout)
            p = run("logs", "--local", "--nginx", "--from", WINDOW[0], "--to", WINDOW[1])
            self.assertNotIn(USER_IP.encode(), p.stdout)
            self.assertIn(b"meta_as32934", p.stdout)
            p = run("nginx", "hits", "/play/KWPX", "--local", "--from", WINDOW[0], "--to", WINDOW[1])
            self.assertEqual(p.returncode, 0, p.stderr)
        finally:
            f.close()


if __name__ == "__main__":
    unittest.main()
