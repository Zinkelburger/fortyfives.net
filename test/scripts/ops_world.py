"""A made-up day of fortyfives.net, and faults to plant in it.

`World()` is an ordinary Thursday: 40 games, 24 visitors, their site events,
app log and nginx lines, all agreeing with one another. Each function in
FAULTS breaks one thing in the way it broke, or could break, in production.

Used twice: test_ff_faults.py checks that `ff check` finds every fault and
finds nothing on the ordinary day; `ff_exam.py` hands the same worlds to a
language model to see whether the tool is clear enough for it.

No real data: ids, names and addresses (RFC 5737) are invented.
"""
import gzip
import json
import os
import random
import sqlite3
from datetime import timedelta

from test_ff import APP, NG, SCHEMA, CHROME, jline, ngl
from ff_lib import localsync, sanitize, sources, timeutil

DAY = "2026-12-17"
WINDOW = (DAY + "T00:00:00", "2026-12-18T00:00:00")
T = timeutil.parse_iso
iso = timeutil.iso


def uid(rng):
    h = "%032x" % rng.getrandbits(128)
    return "-".join((h[:8], h[8:12], "4" + h[13:16], "8" + h[17:20], h[20:]))


class World(object):
    def __init__(self, seed=45, games=40, visitors=24):
        self.rng = rng = random.Random(seed)
        self.games, self.site, self.log, self.web, self.clicks, self.users = [], [], [], [], [], []
        self.host = []
        self.people = [{"v": uid(rng), "p": uid(rng), "ip": "192.0.2.%d" % (10 + i),
                        "device": "mobile" if i % 3 else "desktop", "new": i >= 10} for i in range(visitors)]
        start = T(DAY + "T00:20:00")
        for i in range(games):
            who = self.people[i % 14]
            self.play(who, start + timedelta(minutes=35 * i, seconds=rng.randrange(60)),
                      "abandon" if i % 10 == 3 else "empty_wait" if i % 10 == 7 else "finished")
        for who in self.people[14:]:
            at = start + timedelta(minutes=rng.randrange(1400))
            self.event(who, "page_view", at, "/rules")
            self.request(who["ip"], "/rules", 200, at)
        # A quiet day still has a line every few minutes.
        for m in range(0, 1440, 7):
            self.request("198.51.100.7", "/robots.txt", 200, T(DAY + "T00:00:30") + timedelta(minutes=m), ua="Googlebot/2.1")
        for i, path in enumerate(("/.env", "/wp-login.php", "/.git/config")):
            self.request("198.51.100.9", path, 404, T(DAY + "T09:00:00") + timedelta(seconds=i), ua="Mozilla/5.0")

    # -- what the site writes ---------------------------------------------------

    def app(self, at, text, level="info", meta="", prio=6, printed=None):
        clock = (printed or at).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
        self.log.append([at, "%s %s[%s] %s" % (clock, meta + " " if meta else "", level, text), prio])

    def request(self, ip, path, status, at, ua=CHROME, method="GET", printed=None):
        line = ngl(ip, path, status, ua, method=method)
        line = line.replace("17/Dec/2026:10:00:00 +0000", (printed or at).strftime("%d/%b/%Y:%H:%M:%S +0000"))
        self.web.append([at, line])

    def event(self, who, name, at, path=None, game=None, data=None, player=None):
        self.site.append({"v": who["v"], "p": player or who["p"], "name": name, "path": path, "game": game,
                          "device": who["device"], "data": data or {}, "at": iso(at)})

    def play(self, who, at, how, name=None, minutes=12):
        """One solo game from the public queue, with everything it leaves."""
        name = name or "%012X" % self.rng.getrandbits(48)
        self.event(who, "page_view", at - timedelta(seconds=20), "/play")
        self.request(who["ip"], "/play", 200, at - timedelta(seconds=20))
        self.app(at - timedelta(seconds=9), "Queue: %s joined (1 waiting)" % who["p"][:8], meta="player=" + who["p"][:8])
        self.event(who, "queue_join", at - timedelta(seconds=9), "/play", data={"queue": "public", "waiting": 0})
        self.app(at, "Game %s starting from the public queue: 1 human(s) [%s], 3 bot(s)" % (name, who["p"][:8]))
        self.event(who, "game_view", at + timedelta(seconds=1), "/game/:id", name)
        self.request(who["ip"], "/game/" + name, 200, at + timedelta(seconds=1))
        evs = [{"t": 4, "e": "pause", "phase": "Bidding", "empty": True}, {"t": 400, "e": "join", "p": 0},
               {"t": 410, "e": "unpause", "empty": True}]
        dur = minutes * 60000
        hands = 5 if how == "finished" else 2
        for h in range(hands):
            t = 5000 + h * (dur // 6)
            evs += [{"t": t, "e": "deal", "hand": h + 1, "dealer": h % 4, "hands": []},
                    {"t": t + 4000, "e": "bid", "p": 0, "v": 20, "s": "hearts", "b": False},
                    {"t": t + 9000, "e": "play", "p": 0, "c": "5_hearts", "b": False}]
            win = how == "finished" and h == hands - 1
            evs.append({"t": t + 60000, "e": "score", "hand": h + 1, "d1": 25, "d2": 5, "t1": 25 * (h + 1), "t2": 5 * (h + 1),
                        "win": "team1" if win else None})
        last = evs[-1]["t"]
        if how == "finished":
            end = last + 12000
        elif how == "abandon":
            end = last + 20000
            evs.append({"t": end - 50, "e": "abandon", "p": 0, "phase": "Playing"})
            self.event(who, "abandon", at + timedelta(milliseconds=end - 50), "/game/:id", name)
        else:
            evs += [{"t": last + 8000, "e": "leave", "p": 0},
                    {"t": last + 8000, "e": "pause", "phase": "Playing", "empty": True}]
            end = last + 8000 + 1800000
        evs.append({"t": end, "e": "end", "r": "normal"})
        g = {"name": name, "start": at, "dur": end, "ended": "finished" if how == "finished" else "abandoned", "hands": hands,
             "who": who, "evs": evs, "winner": "team1" if how == "finished" else None, "saved": True}
        self.games.append(g)
        stop = at + timedelta(milliseconds=end)
        self.app(stop, "Game %s (public) ended: %s after %d hand(s), %ds, 1 human(s)" % (name, g["ended"], hands, end // 1000),
                 meta="game=" + name)
        for i in range(12):
            self.clicks.append({"game": g, "at": at + timedelta(seconds=10 + i * 9), "dead": False})
        return g

    # -- files --------------------------------------------------------------------

    def write(self, folder):
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "local.db")
        conn = sqlite3.connect(path)
        conn.executescript(SCHEMA)
        for who in self.people:
            if not who["new"]:
                self.site.insert(0, {"v": who["v"], "p": who["p"], "name": "page_view", "path": "/play", "game": None,
                                     "device": who["device"], "data": {}, "at": "2026-12-01T10:00:00"})
        for r in sorted(self.site, key=lambda r: r.get("sort") or r["at"]):
            conn.execute("INSERT INTO site_events (visitor_id, player_id, name, path, game_name, device, viewport_w, viewport_h, "
                         "data, inserted_at, browser, os) VALUES (?,?,?,?,?,?,390,844,?,?,'safari','ios')",
                         (r["v"], r["p"], r["name"], r["path"], r["game"], r["device"], json.dumps(r["data"]), r["at"]))
        for g in self.games:
            if not g["saved"]:
                continue
            doc = {"v": 1, "game": g["name"], "started_at": iso(g["start"]) + ".000000Z", "queue": "public", "lobby": None,
                   "players": [{"seat": 0, "id": g["who"]["p"], "name": "Anonymous1", "bot": False}] +
                   [{"seat": s, "id": "bot_%d" % s, "name": "Bot%d" % s, "bot": True} for s in (1, 2, 3)],
                   "ended": g["ended"], "winner": g["winner"], "events": g["evs"]}
            end = iso(g["start"] + timedelta(milliseconds=g["dur"]))
            conn.execute("INSERT INTO game_logs (player_usernames, inserted_at, updated_at, game_name, ended, duration_ms, hands, "
                         "human_count, winner, team1_score, team2_score, event_count, events, queue) "
                         "VALUES ('[\"Anonymous1\"]',?,?,?,?,?,?,1,?,?,?,?,?,'public')",
                         (end, end, g["name"], g["ended"], g["dur"], g["hands"], g["winner"]) + score_of(g) + (len(g["evs"]),
                          g.get("blob") or gzip.compress(json.dumps(doc).encode())))
        replays = {}
        for c in self.clicks:
            g = c["game"]
            if g["name"] not in replays:
                replays[g["name"]] = conn.execute(
                    "INSERT INTO replays (game_name, player_id, display_name, device, viewport_w, viewport_h, inserted_at, "
                    "updated_at) VALUES (?,?,'Anonymous1',?,390,844,?,?)",
                    (g["name"], g["who"]["p"], g["who"]["device"], iso(g["start"]), iso(g["start"]))).lastrowid
            conn.execute("INSERT INTO replay_clicks (replay_id, at_ms, data) VALUES (?,?,?)",
                         (replays[g["name"]], timeutil.epoch_ms(c["at"]),
                          json.dumps({"el": "button#confirm-bid" if c["dead"] else "img.card", "dead": c["dead"], "phase": "Bidding"})))
        for u in self.users:
            conn.execute("INSERT INTO users (username, email, hashed_password, inserted_at, updated_at, confirmed_at) "
                         "VALUES (?,?,'x',?,?,?)", u)
        conn.commit()
        conn.close()
        key = os.path.join(folder, "ip_key")
        with open(key, "wb") as f:
            f.write(b"exam-key")
        lines = [jline(timeutil.iso_ms(at), APP, msg, prio) for at, msg, prio in self.log]
        lines += [jline(timeutil.iso_ms(at), NG, msg) for at, msg in self.web]
        lines += [jline(timeutil.iso_ms(at), ident, msg) for at, ident, msg in self.host]
        index = localsync.open_index(os.path.join(folder, "logs.db"))
        localsync.index_lines(index, lines, sanitize.Hasher(b"exam-key"))
        index.commit()
        index.close()
        return sources.LocalSource(path, os.path.join(folder, "logs.db"))


# --------------------------------------------------------------------------
# faults: name -> (plant, level, words the finding must hold, what a reader must say)

def score_of(g):
    """The score its row gets: that of its last scored hand."""
    last = next((e for e in reversed(g["evs"]) if e["e"] == "score"), {})
    return g.get("score") or (last.get("t1", 0), last.get("t2", 0))


def _busy(w):
    return [g for g in w.games if g["ended"] == "finished"]


def log_format_changed(w):
    """2026-12-20: the date came first and the parser read nothing."""
    from datetime import datetime
    for line in w.log:
        clock, rest = line[1][:23], line[1][24:]
        line[1] = datetime.strptime(clock, "%Y-%m-%d %H:%M:%S.%f").strftime("%d.%m.%Y %H:%M:%S") + " " + rest
    w.app(T(DAY + "T12:00:00"), "x", level="error")
    w.log[-1][1] = "17.12.2026 12:00:00 [error] Game %s: log not saved: database is locked" % w.games[5]["name"]


def app_clock_in_berlin(w):
    for line in w.log:
        at = line[0] + timedelta(hours=1)
        line[1] = at.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3] + line[1][23:]


def nginx_clock_wrong(w):
    for line in w.web[::3]:
        line[1] = line[1].replace("[17/Dec/2026", "[16/Dec/2026")


def games_not_saved(w):
    for g in _busy(w)[4:7]:
        g["saved"] = False


def game_crashed(w):
    g = _busy(w)[6]
    g["ended"], g["winner"] = "crash", None
    g["evs"] = [e for e in g["evs"] if e["e"] != "score" or not e.get("win")]
    g["hands"] = sum(1 for e in g["evs"] if e["e"] == "score")
    g["evs"][-1]["r"] = "crash: {:badkey, :kitty}"
    at = g["start"] + timedelta(milliseconds=g["dur"])
    for line in w.log:
        if "Game %s (public) ended" % g["name"] in line[1]:
            line[1] = line[1].replace("ended: finished after 5", "ended: crash after 4")
    w.app(at - timedelta(milliseconds=5), "GameController crashed with reason: {:badkey, :kitty}", "error", "game=" + g["name"], 3)


def lockout_in_running_game(w):
    """The game had not ended when the report was made, so it had no row."""
    who = w.people[3]
    at = T(DAY + "T23:40:00")
    g = w.play(who, at, "finished", name="ABCDEF012345", minutes=60)
    g["saved"] = False
    w.log = [l for l in w.log if "Game ABCDEF012345 (public) ended" not in l[1]]
    new = uid(w.rng)
    back = at + timedelta(minutes=5)
    w.event(who, "page_view", back, "/play", player=new)
    w.app(back, "User %s cannot join game ABCDEF012345, redirecting to /play" % new, meta="game=ABCDEF012345 player=" + new[:8])
    w.request(who["ip"], "/game/ABCDEF012345", 302, back)


def server_errors(w):
    for i in range(6):
        at = T(DAY + "T15:10:00") + timedelta(seconds=20 * i)
        w.request(w.people[i]["ip"], "/play", 502, at)


def events_lost(w):
    lost = [r for r in w.site if r["name"] == "queue_join"][:15]
    w.site = [r for r in w.site if r not in lost]


def times_with_a_space(w):
    for r in w.site[100:130]:
        r["sort"], r["at"] = r["at"], r["at"].replace("T", " ")


def log_missing(w):
    a, b = T(DAY + "T13:00:00"), T(DAY + "T17:30:00")
    w.log = [l for l in w.log if not a <= l[0] < b]
    w.web = [l for l in w.web if not a <= l[0] < b]


def script_errors(w):
    for i in (2, 5):
        w.event(w.people[i], "client_error", T(DAY + "T11:0%d:00" % i), "/game/:id", w.games[i]["name"],
                {"message": "Cannot read properties of null (reading 'dataset')", "file": "/assets/app.js", "line": 210})


def button_does_nothing(w):
    for g in w.games[5:17]:
        for i in range(3):
            w.clicks.append({"game": g, "at": g["start"] + timedelta(seconds=30 + i), "dead": True})


def new_warning(w):
    for i in range(9):
        w.app(T(DAY + "T10:00:00") + timedelta(minutes=11 * i), "Seat ledger out of step for table %d, rebuilt" % (100 + i),
              "warning", prio=4)


def email_failed(w):
    w.users.append(("nora45", "nora@example.com", DAY + "T12:00:00", DAY + "T12:00:00", None))
    w.app(T(DAY + "T12:00:01"), "Could not send confirmation email to user 7: {:error, :timeout}", "error", prio=3)


def friends_apart(w):
    """2026-12-22: two friends, each at their own table, typing codes that
    lead nowhere, their own among them."""
    a, b = w.people[1], w.people[3]
    at = T(DAY + "T13:00:00")
    for who, table in ((a, "WKCC"), (b, "FTVQ")):
        w.event(who, "private_created", at, "/play", data={"lobby": table})
        w.event(who, "queue_join", at, "/play/:id", data={"lobby": table, "queue": "private"})
    typed = [(a, "WKCC", "wkc", "not_a_code"), (a, "WKCC", "WKCC", "own"), (b, "FTVQ", "", "blank"), (b, "FTVQ", "WKCC", "open")]
    for i, (who, table, text, result) in enumerate(typed, 1):
        w.event(who, "code_typed", at + timedelta(seconds=20 * i), "/play/:id",
                data={"lobby": table, "typed": text, "result": result})
    w.event(b, "queue_join", at + timedelta(seconds=81), "/play/:id", data={"lobby": "WKCC", "queue": "private"})


def code_never_works(w):
    for i, text in enumerate(("wk", "wkc", "wkc c1")):
        w.event(w.people[1], "code_typed", T(DAY + "T13:00:00") + timedelta(seconds=20 * i), "/play",
                data={"typed": text, "result": "not_a_code"})


FAULTS = {
    "friends_apart": (friends_apart, "LOOK", ('codes typed there: "wkc" not_a_code, "WKCC" own',),
                      "two friends met at table WKCC and no game was played; one typed their own table's code"),
    "code_never_works": (code_never_works, "LOOK", ("1 visitor never got in",),
                         "one visitor typed a friend's code three times and it never opened a table"),
    "log_format_changed": (log_format_changed, "FIX", ("log lines were not understood",),
                           "the app log could not be read (its format changed), so error counts are unknown, not zero"),
    "app_clock_in_berlin": (app_clock_in_berlin, "FIX", ("print a wrong time: the clock in the line is 1 h ahead",),
                            "the times printed inside app log lines are one hour ahead (a time zone)"),
    "nginx_clock_wrong": (nginx_clock_wrong, "LOOK", ("nginx lines print a wrong time: the clock in the line is 1 day behind",),
                          "about a third of nginx lines carry yesterday's date"),
    "games_not_saved": (games_not_saved, "FIX", ("3 game(s) ended in the log but were not saved",),
                        "three games ended but were never saved to the database"),
    "game_crashed": (game_crashed, "FIX", ("1 game crashed",), "one game crashed, and which"),
    "lockout_in_running_game": (lockout_in_running_game, "FIX", ("lost a seat in the middle of a game",),
                                "a player lost their id and was locked out of ABCDEF012345 while it was running"),
    "server_errors": (server_errors, "FIX", ("6x 502 GET /play, 2026-12-17T15:10",), "six 502s on /play around 15:10 UTC"),
    "events_lost": (events_lost, "FIX", ("site events are lost",),
                    "site events are being lost: the log has more queue joins than the database"),
    "times_with_a_space": (times_with_a_space, "FIX", ("have a time in another format",),
                           "some site events are stored with a badly formed time"),
    "log_missing": (log_missing, "FIX", ("the log is missing",), "the logs are missing from 13:00 to 17:30 UTC"),
    "script_errors": (script_errors, "FIX", ("2 script errors",), "two JavaScript errors on the game page"),
    "button_does_nothing": (button_does_nothing, "LOOK", ("on the game table did nothing",),
                            "many taps on the Confirm Bid button do nothing"),
    "new_warning": (new_warning, "LOOK", ("calls a warning",), "a warning nobody has explained: 'Seat ledger out of step'"),
    "email_failed": (email_failed, "FIX", ("Could not send confirmation email",), "a confirmation e-mail was not sent"),
}
