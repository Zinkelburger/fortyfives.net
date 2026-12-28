"""From a brief's figures to conclusions: what is broken, what needs a
person, what only looks odd. Laptop side, a pure function of the report and
docs/ops/watches.json.

Written so that a reader who knows nothing of the site, or a small language
model, can pass the text on as it stands and be right. So each finding
carries its own meaning and its next command, everything harmless is named
as harmless, and what could not be checked is said rather than left out.

    FIX    broken for players, or data being lost: tell the owner first
    LOOK   someone should decide or read further
    OK     looks odd, has a known harmless cause: not a problem to report
"""
import json
import re

from ff_lib import analysis, integrity, timeutil

LEVELS = ("FIX", "LOOK", "OK")

# Every label the reports print, in one sentence. `ff explain WORD` and the
# findings both read this, so a word has one meaning everywhere.
GLOSSARY = {
    "abandoned": "game_logs.ended for any game nobody won. It does NOT mean someone pressed Abandon: ff game and "
                 "ff check say why it ended.",
    "finished": "game_logs.ended for a game played until a team won.",
    "abandon": "the player pressed Abandon (at the table, or on the lobby's card while the game stood paused).",
    "empty_wait": "everyone's page was closed; the game waited up to 30 minutes for them, then ended. Normal.",
    "idle_wait": "a player stopped answering on their turn; the game paused, waited up to 30 minutes, then ended. "
                 "Usually someone who put the phone down. Normal.",
    "paused_wait": "a player pressed Pause and did not come back within 30 minutes. Normal.",
    "away_wait": "at a friend table, a friend left on their turn and nobody pressed Resume with bot in 30 minutes.",
    "shutdown": "the server stopped the game: a deploy or restart.",
    "lifetime": "the game reached the longest a game may last (2 hours).",
    "deserted": "everyone had left the table, and it does not wait for them. Normal.",
    "unattended": "nobody was at the table for a minute, so it closed. Normal.",
    "left_to_bots": "every person's seat was played by a bot, so the game closed. Normal.",
    "public": "a game from the public side. That includes every one-tap game against bots, so it does NOT mean "
              "strangers met: look at how many people sat in it.",
    "leave": "a player's connection was lost. The server notices up to 60 s late: page_hidden or page_exit just "
             "before it is when they really went.",
    "taps": "taps on the game table. None are recorded for untracked (European) visitors, so 0 taps does not prove "
            "a machine: moves of their own do prove a person.",
    "stopped": "the game ended with nothing before it to say why: a deploy or restart, or (before v2.0.1.66, "
               "2026-12-15) everyone left, which ended a game at once.",
    "crash": "the game's process crashed. Always a bug.",
    "cannot_join": "someone opened a /game/ link they have no seat in and was sent to /play. Its class says who.",
    "closed_game": "a /game/ page opened within a day after that game ended (an old tab or link). Harmless.",
    "old_link": "a /game/ link to a game that ended over a day ago, or that never existed. Harmless.",
    "read_aloud": "Google's Read Aloud fetched the page for a player. Not a person. Harmless.",
    "meta_checker": "Facebook/Meta's link checker fetched the page. Not a person. Harmless.",
    "running_not_player": "someone without a seat opened a game that was being played (a shared link, or the "
                          "player's second device). Harmless.",
    "mid_hand_lockout": "a player lost their player id during their game and could not get back in. A bug: the "
                        "ff_seat cookie (v2.0.1.70) should make this impossible.",
    "seat_held": "a friend-table link was opened by a page that is not on screen (why=hidden) or by Meta's checker "
                 "(why=checker or similar), so it got no seat yet. A phone reopening old tabs does this too. Harmless.",
    "reopened_finished": "a player went back to the final scores of a finished game. Harmless.",
    "no_show": "a person was given a seat and their page never connected. Should be 0.",
    "zero_moves": "a person's seat that never bid or played a card.",
    "headless": "opened by a browser without a screen: one of our own release checks or tests, not a person.",
    "untracked": "a visitor in Europe or without location: a new a-... id on every page, so they are never counted as "
                 "people and never as returning.",
    "tracked": "a visitor with the 1-year cookie: one id is one browser, which is how ff counts people.",
    "refused": "a join, table or bot was refused by a limit (data.reason says which).",
    "client_error": "a JavaScript error in a visitor's browser. Real since v2.0.1.55.",
    "no_connect": "a page loaded but its live connection never came up.",
    "code_typed": "a tap on Join under \"enter a friend's code\": data.typed is what was typed, data.lobby the table they "
                  "were at, data.result what came of it: open or closed = went to that table (a closed one opens again); "
                  "own = the code of the table they were already at; not_a_code = not 4 letters a code can have; "
                  "blank = nothing typed; no_table = a code nobody has; rate_limited = too many wrong codes. "
                  "Not recorded for untracked (European) visitors, nor before the release after v2.0.1.74.",
    "signup_error": "the sign-up form showed an error (data.field; at=typing or submit).",
    "dead tap": "a tap on something that does nothing.",
    "failed meet-up": "two or more people opened one friend table and no game was played there.",
    "scanner": "An address probing for /.env, wp-login and the like. Every public site gets these. Harmless.",
    "101": "nginx's line for a websocket, written when it CLOSES: its time is the disconnect.",
    "rematch": "the same player in another game within 60 s of finishing one. Higher is better.",
    "failed units": "systemd services that stopped with an error. run-uNNN.service is a one-off command someone "
                    "started by hand with systemd-run, not part of the site.",
    "draining": "the old blue/green slot letting its games finish after a deploy.",
    "fortyfives-db-1": "the old Postgres container, stopped for good when the site moved to SQLite. Harmless.",
}

# Warning and error lines whose meaning is known: (pattern, level, what it means, what next).
KNOWN_LINES = [
    (re.compile(r"GameController crashed"), "FIX", "A game crashed in front of its players.",
     "scripts/ff logs --since 24h --grep 'GameController crashed'"),
    (re.compile(r"log not saved"), "FIX", "A finished game could not be written to the database and is lost.",
     "scripts/ff logs --since 24h --grep 'log not saved'"),
    (re.compile(r"Could not send (confirmation|password reset|email-change)"), "FIX",
     "Someone did not get their e-mail.", "scripts/ff logs --since 24h --grep 'Could not send'"),
    (re.compile(r"Analytics writer"), "FIX", "Visitor data was dropped: usage figures are too low.",
     "scripts/ff logs --since 24h --grep 'Analytics writer'"),
    (re.compile(r"events over \d+ a second dropped"), "LOOK", "One page sent taps or clicks faster than a person can.",
     "scripts/ff logs --since 24h --grep 'a second dropped'"),
    (re.compile(r"(Tap log|Site event) budget|Tap log for game|site event not recorded"), "LOOK",
     "Some taps or visits were not recorded: usage figures are a little low.",
     "scripts/ff logs --since 24h --grep 'budget|Tap log|not recorded'"),
    (re.compile(r"Google sign-in (raised|broke)|sign-in could not be completed"), "FIX", "Someone could not sign in with Google.",
     "scripts/ff logs --since 24h --grep 'Google sign-in'"),
    (re.compile(r"Failed to start game"), "FIX", "Players were matched but their game did not start.",
     "scripts/ff logs --since 24h --grep 'Failed to start game'"),
    (re.compile(r"seat\(s\) .* not connected"), "LOOK", "A person was seated and their page never connected.",
     "scripts/ff game <the game named in the line>"),
    (re.compile(r"redirecting across live_sessions"), "OK",
     "A link made the browser load a full page instead of switching in place. The visitor sees nothing odd.", None),
    (re.compile(r"Replay for game .* stopped"), "OK", "A recording hit its size limit; the game itself was fine.", None),
    (re.compile(r"left empty, no place to wait"), "LOOK",
     "The 200 waiting places were full, so an unfinished game ended at once.", "scripts/ff brief --since 24h"),
]


# Bugs that a release ended: (release, when it went live). What happened
# before is history, in every report about a longer window.
FIXED = {"lockout": ("v2.0.1.70", "2026-12-17T19:33:33"), "push": ("v2.0.1.55", "2026-12-08T16:31:24")}
# Script errors of what a browser or its extensions put into the page.
_FOREIGN = re.compile(r"window\.ethereum|\bethereum\b|(chrome|moz|safari-web)-extension:|webkit\.messageHandlers|__gCrWeb")
_PUSH = re.compile(r"push hook event")
FEW = 20  # a share of fewer people than this says nothing


def _f(level, title, means, evidence=(), next_=None):
    return {"level": level, "title": title, "means": means, "evidence": [str(e) for e in evidence], "next": next_}


def _n(n, one, many=None):
    return "%s %s" % (n, one if n == 1 else (many or one + "s"))


def _some(items, n=5, total=None):
    items = list(items)
    more = max(total or 0, len(items)) - min(n, len(items))
    return items[:n] + (["(+%d more: scripts/ff brief --json)" % more] if more > 0 else [])


def _hm(ts):
    return (ts or "")[5:16].replace("T", " ")


def known_ids(watches):
    """Games, tables and units that watches.json explains already."""
    text = " ".join("%s %s" % (a.get("what", ""), a.get("why", "")) for a in (watches or {}).get("known_test_artifacts") or [])
    text += " ".join(i.get("summary", "") for i in (watches or {}).get("explained_incidents") or [])
    return set(re.findall(r"\b[0-9A-F]{12}\b", text)) | set(re.findall(r"\b[B-DF-HJ-NP-TV-Z]{4}\b", text))


# --------------------------------------------------------------------------

def _host(r, out):
    host = r.get("host")
    s = r.get("slots") or {}
    if r.get("mode") == "host":
        if "live" not in s:
            out.append(_f("FIX", "cannot tell which app slot is live", str(s.get("error")), next_="scripts/ff state"))
        live = (r.get("app_status") or {}).get("live") or {}
        if live and (live.get("status") != "running" or live.get("health") not in ("healthy", None)):
            out.append(_f("FIX", "the live app container is %s/%s" % (live.get("status"), live.get("health")),
                          "The site may be down for everyone.", next_="scripts/ff state"))
        if live.get("rpc_error"):
            out.append(_f("LOOK", "the running app did not answer a status question", live["rpc_error"][:200],
                          next_="scripts/ff state"))
    if not host:
        return
    disk = ((host.get("disk") or {}).get("/") or {}).get("used_pct")
    if disk is not None and disk >= 85:
        out.append(_f("FIX" if disk >= 95 else "LOOK", "the server's disk is %s%% full" % disk,
                      "A full disk stops the database and with it the site.", next_="scripts/ff state"))
    total, free = host.get("mem_total_mb"), host.get("mem_available_mb")
    if total and free is not None and free < total * 0.07:
        out.append(_f("LOOK", "the server is short of memory (%s of %s MB free)" % (free, total),
                      "Containers may be killed.", next_="scripts/ff state"))
    units = host.get("failed_units") or []
    if units:
        by_hand = [u for u in units if re.match(r"run-(u\d+|r?[0-9a-f]+)\.", u)]
        ours = [u for u in units if u.startswith("fortyfives")]
        other = [u for u in units if u not in by_hand and u not in ours]
        if ours:
            out.append(_f("FIX", "a fortyfives service failed: %s" % ", ".join(ours), "Backups or checks may not run.",
                          next_="scripts/ff logs --host --since 24h --grep '%s'" % ours[0].split(".")[0]))
        if by_hand:
            out.append(_f("LOOK", "%s failed on the server: %s" % (_n(len(by_hand), "one-off command"), ", ".join(by_hand)),
                          "Started by hand with systemd-run, not part of the site; players are not affected. The daily "
                          "host-check e-mail repeats it until `systemctl reset-failed` is run, which is for the owner to do.",
                          next_="scripts/ff logs --host --since 48h --grep '%s'" % "|".join(
                              u.split(".")[0] for u in by_hand[:4])))
        if other:
            out.append(_f("LOOK", "failed services on the server: %s" % ", ".join(other),
                          "Not fortyfives units; the server also runs other sites. Players here are not affected.",
                          next_="scripts/ff logs --host --since 48h --grep 'Failed'"))
    if host.get("reboot_required"):
        out.append(_f("OK", "the server wants a reboot for updates",
                      "It reboots by itself at 07:15 UTC when nobody is playing."))


def _app(r, out):
    app = r.get("app") or {}
    crashes = (r.get("games") or {}).get("crashes")
    for g in app.get("problems") or []:
        if crashes and "GameController crashed" in g["example"]:
            continue  # told with the game, in _games
        line = "%dx %s, last %s UTC, for example: %s" % (g["count"], g["idents"][0] if g.get("idents") else "app", _hm(g["last"]),
                                            g["example"][:200])
        for pattern, level, means, next_ in KNOWN_LINES:
            if pattern.search(g["example"]):
                out.append(_f(level, "%s in the app log: %s" % (_n(g["count"], "line"), g["pattern"][:90]), means, [line], next_))
                break
        else:
            err = g["pattern"].startswith(("[error]", "[critical]", "[alert]", "[emergency]"))
            # The longest piece without a number or a name in it: in the
            # log and in the code it reads the same.
            pieces = re.split(r"<\w+>|\bN\b|[^A-Za-z ]+", g["pattern"].split("] ", 1)[-1])
            words = max((p.strip() for p in pieces), key=len)[:60].strip()
            out.append(_f("FIX" if err else "LOOK", "%s the app calls %s: %s" % (
                _n(g["count"], "line"), "an error" if err else "a warning", g["pattern"][:100]),
                "Nobody has written down yet what this line means. Read the code that writes it, then add it to "
                "KNOWN_LINES in scripts/ff_lib/findings.py.", [line],
                "scripts/ff logs --since 24h --grep '%s'   then: grep -rn '%s' lib/" % (words, words)))
    slow = app.get("slow_requests") or []
    if slow:
        worst = max(slow, key=lambda s: s["ms"])
        out.append(_f("LOOK" if len(slow) >= 5 or worst["ms"] >= 3000 else "OK",
                      "%s took over half a second (slowest %.1f s)" % (_n(len(slow), "request"), worst["ms"] / 1000.0),
                      "One or two is normal, often just after a deploy; many means the site felt slow.",
                      _some("%s UTC %.0f ms %s" % (_hm(s["ts"]), s["ms"], s.get("request") or s["line"][:60]) for s in slow),
                      "scripts/ff brief"))


def _deploys(r):
    """Whether a deploy explains the errors of this window (`releases` comes
    from the command line: the records are on the laptop)."""
    live = r.get("releases")
    if live is None:
        return "A few within a minute of a deploy are the switch-over."
    if not live:
        return "No release went live in this window, so it was not a deploy's switch-over."
    names = ", ".join("%s at %s UTC" % (tag, at) for tag, at in live)
    near = [_near(x, live) for x in (r.get("nginx") or {}).get("5xx") or []]
    if all(near):
        return "It was while a release went live (%s): the switch-over between slots." % names
    if not any(near):
        return "Not a deploy's switch-over: that was at another time (%s)." % names
    return "Some came while a release went live (%s): those are the switch-over, the others are not." % names


def _near(x, releases, seconds=120):
    """Did all of these errors come within two minutes of a release?"""
    if not (x.get("first") and x.get("last")):
        return False
    return any(all(abs((timeutil.parse_iso(x[end]) - timeutil.parse_iso(at)).total_seconds()) <= seconds
                   for end in ("first", "last")) for _, at in releases)


def _span(x):
    first, last = (x.get("first") or "")[:19], (x.get("last") or "")[:19]
    return "at %s UTC" % first if first[:16] == last[:16] else "%s to %s UTC" % (first, last)


def _web(r, out):
    n = r.get("nginx") or {}
    fivexx = n.get("5xx") or []
    if fivexx:
        during = all(_near(x, r.get("releases") or []) for x in fivexx)
        out.append(_f("LOOK" if during else "FIX", "%s failed with a server error (5xx)" % _n(sum(x["count"] for x in fivexx), "request"),
                      "Someone saw an error page. " + _deploys(r),
                      _some("%dx %s, %s" % (x["count"], x["key"], _span(x)) for x in fivexx),
                      "scripts/ff logs --nginx --since 24h --grep '^5\\d\\d '"))
    by = n.get("429_by_class") or {}
    if by.get("other"):
        out.append(_f("LOOK", "%s from ordinary browsers refused for asking too often (429)" % _n(by["other"], "request"),
                      "May be a real visitor behind a shared address.",
                      _some("%dx %s" % (x["count"], x["key"]) for x in n.get("429_visitors") or []),
                      "scripts/ff logs --nginx --since 24h --grep '^429 '"))
    scan = (n.get("classes") or {}).get("scanner")
    if scan:
        out.append(_f("OK", "%s from scanners" % _n(scan["requests"], "request"), GLOSSARY["scanner"]))


def _games(r, out, known):
    g = r.get("games") or {}
    a = r.get("anomalies") or {}
    if g.get("crashes"):
        out.append(_f("FIX", "%s crashed" % _n(len(g["crashes"]), "game"), GLOSSARY["crash"], g["crashes"][:8] + [
            "%s UTC %s" % (_hm(p["last"]), p["example"][:200]) for p in (r.get("app") or {}).get("problems") or []
            if "GameController crashed" in p["example"]],
                      "scripts/ff game %s" % g["crashes"][0]))
    shows = [s for s in g.get("no_show_seats") or [] if s["game"] not in known]
    if shows:
        out.append(_f("LOOK", "%s never connected to their game" % _n(len(shows), "seated person", "seated people"),
                      GLOSSARY["no_show"], ["%s seat %s %s" % (s["game"], s["seat"], s["name"]) for s in shows[:8]],
                      "scripts/ff game %s" % shows[0]["game"]))
    seats = [s for s in (a.get("bot_heavy_or_zero_move_seats") or {}).get("items") or []]
    ours = [s for s in seats if s.get("headless") or s["game"] in known]
    names = sorted(set(r.get("headless_games") or []) | set(s["game"] for s in ours))
    if names:
        out.append(_f("OK", "%s opened by our own checks: %s" % (_n(len(names), "game"), ", ".join(names)),
                      GLOSSARY["headless"] + " Leave them out of any count of players."))
    rest = [s for s in seats if s not in ours and s["connected"]]
    if rest:
        out.append(_f("OK" if len(rest) <= max(2, 0.1 * (g.get("human_seats") or 0)) else "LOOK",
                      "%s where the person hardly played" % _n(len(rest), "seat"),
                      "They made no move, or a bot made half or more of their moves: someone who left early or stopped "
                      "answering. Many of these means something stops people from playing.",
                      _some("%s seat %s %s: %s own moves, %s by a bot" % (s["game"], s["seat"], s["name"], s["own"], s["bot"])
                            for s in rest), "scripts/ff game %s" % rest[0]["game"]))
    ab = a.get("abandoned_games") or {}
    if ab.get("count"):
        from ff_lib import events
        why = ab.get("by_why") or {}
        ends = ["%d: %s" % (n, events.ENDINGS.get(k, k)) for k, n in sorted(why.items(), key=lambda kv: -kv[1])]
        stopped = [i for i in ab.get("items") or [] if i.get("why") == "stopped" and i["end"] >= "2026-12-15T18:00"]
        out.append(_f("OK", "%d of %s ended without a winner" % (ab["count"], _n(g.get("total"), "game")),
                      "People stop playing; %d of them came back afterwards. Each reason:" % ab.get("returned", 0), ends,
                      "scripts/ff game <id> for any one of them (ids: scripts/ff brief, section g)"))
        if stopped:
            out.append(_f("LOOK", "%s stopped with nothing in its log to say why" % _n(len(stopped), "game"),
                          "A deploy ends a slot's last games this way; otherwise find out.",
                          _some("%s ended %s UTC" % (i["game"], _hm(i["end"])) for i in stopped),
                          "scripts/ff game %s" % stopped[0]["game"]))


def _seats(r, out):
    a = r.get("anomalies") or {}
    sc = a.get("session_id_changes") or {}
    cj = a.get("cannot_join_refusals") or {}
    locked = [i for i in cj.get("items") or [] if i["class"] == "mid_hand_lockout"]
    mid = [i for i in sc.get("items") or [] if i.get("mid_hand")]
    tag, since = FIXED["lockout"]
    all_mid = len(mid)
    old = [i for i in locked + mid if (i["ts"] or "")[:19] < since]
    if old:
        out.append(_f("OK", "%s lost a seat in the middle of a game before %s" % (
            _n(len(set(i.get("game") for i in old)), "player"), tag),
            "That release (live %s UTC) fixed it, so there is nothing to do." % since))
        locked, mid = [i for i in locked if i not in old], [i for i in mid if i not in old]
    if locked or mid:
        games = sorted(set([i["game"] for i in locked] + [i["game"] for i in mid if i.get("game")]))
        out.append(_f("FIX", "%s lost a seat in the middle of a game" % _n(len(games) or len(mid), "player"),
                      GLOSSARY["mid_hand_lockout"],
                      ["%s UTC game %s visitor %s: id %s became %s" % (_hm(i["ts"]), i.get("game"), i["visitor"], i["old"], i["new"])
                       for i in mid[:5]] + ["%s UTC game %s refused id %s" % (_hm(i["ts"]), i["game"], i["user"]) for i in locked[:5]],
                      "scripts/ff game %s" % games[0] if games else "scripts/ff visitor %s" % mid[0]["visitor"]))
    calm = {k: n for k, n in (cj.get("by_class") or {}).items() if k != "mid_hand_lockout"}
    if calm:
        out.append(_f("OK", "%s opened a game they have no seat in" % _n(sum(calm.values()), "visit"),
                      "They were sent to /play. By kind:",
                      ["%d %s: %s" % (n, k, GLOSSARY.get(k, "")) for k, n in sorted(calm.items(), key=lambda kv: -kv[1])]))
    if sc.get("changes") and sc["changes"] > all_mid:
        out.append(_f("OK", "%s came back with a new player id" % _n(sc["changes"] - all_mid, "visitor"),
                      "Their session had ended between visits. No game was lost."))


def _codes_at(codes, lobby):
    """What the people at one table typed into its code box."""
    at = [i for i in codes.get("items") or [] if i["at_table"] == lobby]
    return "; codes typed there: " + ", ".join("%s %s" % (json.dumps(i["typed"]), i["result"]) for i in at[:8]) + (
        " (+%d more)" % (len(at) - 8) if len(at) > 8 else "") if at else ""


def _people(r, out, known):
    a = r.get("anomalies") or {}
    items = (a.get("trouble_events") or {}).get("items") or []
    of = lambda name: [i for i in items if i["name"] == name]  # noqa: E731
    line = lambda i: "%s UTC visitor %s %s %s" % (  # noqa: E731
        _hm(i["ts"]), i.get("visitor"), i.get("path") or "", " ".join("%s=%s" % kv for kv in sorted((i.get("data") or {}).items()))[:160])
    said = lambda i: str((i.get("data") or {}).get("message"))  # noqa: E731
    errs = of("client_error")
    foreign = [i for i in errs if _FOREIGN.search(said(i))]
    lost = [i for i in errs if _PUSH.search(said(i)) and (i["ts"] or "")[:19] < FIXED["push"][1]]
    if foreign:
        out.append(_f("OK", "%s that the site did not cause" % _n(len(foreign), "script error"),
                      "A browser or an extension (a crypto wallet, for one) runs its own code in the page.", _some(map(line, foreign), 2)))
    if lost:
        out.append(_f("OK", "%s that %s stopped reporting" % (_n(len(lost), "script error"), FIXED["push"][0]),
                      "A page lost its connection while it sent something; it reconnected by itself."))
    errs = [i for i in errs if i not in foreign and i not in lost]
    if errs:
        out.append(_f("FIX", "%s in visitors' browsers" % _n(len(errs), "script error"), GLOSSARY["client_error"],
                      _some(map(line, errs)), "scripts/ff visitor %s" % errs[0].get("visitor")))
    ref = of("refused")
    if ref:
        out.append(_f("LOOK", "%s turned away by a limit" % _n(len(ref), "action"), GLOSSARY["refused"], _some(map(line, ref)),
                      "scripts/ff visitor %s" % ref[0].get("visitor")))
    nc = of("no_connect")
    if nc:
        out.append(_f("LOOK", "%s loaded without getting a live connection" % _n(len(nc), "page"), GLOSSARY["no_connect"], _some(map(line, nc)),
                      "scripts/ff visitor %s" % nc[0].get("visitor")))
    su = of("signup_error")
    if su:
        sent = [i for i in su if (i.get("data") or {}).get("at") == "submit"]
        out.append(_f("LOOK" if sent else "OK", "%s on the sign-up form" % _n(len(su), "error message"),
                      GLOSSARY["signup_error"], _some(map(line, su)), "scripts/ff visitor %s" % su[0].get("visitor")))
    held = of("seat_held")
    if held:
        out.append(_f("OK", "%s to a friend table waited without a seat" % _n(len(held), "visit"), GLOSSARY["seat_held"]))
    failed = [f for f in (a.get("friend_table_summary") or {}).get("failed_meetups") or [] if f["lobby"] not in known]
    codes = a.get("codes_typed") or {}
    if failed:
        out.append(_f("LOOK", "%s where people met and no game was played" % _n(len(failed), "friend table"),
                      "Friends tried to play together and could not, or changed their minds.",
                      ["%s: visitors %s, untracked pages %s%s" % (
                          f["lobby"], ", ".join(f["visitors"]) or "-", f.get("untracked_pages", 0), _codes_at(codes, f["lobby"]))
                       for f in failed[:6]], "scripts/ff lobby %s" % failed[0]["lobby"]))
    if codes.get("count"):
        stuck = codes.get("stuck") or []
        missed = [i for i in codes["items"] if i["result"] not in analysis.OPENED]
        opened = sum(n for k, n in codes["by_result"].items() if k in analysis.OPENED)
        out.append(_f("LOOK" if stuck else "OK", "%s on a friend's code: %d opened a table, %d did not%s" % (
            _n(codes["count"], "Join tap"), opened, codes["count"] - opened,
            "; %s never got in" % _n(len(stuck), "visitor") if stuck else ""), GLOSSARY["code_typed"],
            _some(["%s UTC visitor %s at %s typed %s: %s" % (
                _hm(i["ts"]), i["visitor"], i["at_table"] or "/play", json.dumps(i["typed"]), i["result"]) for i in missed]),
            "scripts/ff visitor %s" % stuck[0] if stuck else None))
    taps = (r.get("traffic") or {}).get("game_taps") or {}
    if taps.get("dead") and (taps.get("dead_pct") or 0) > 0.1:
        out.append(_f("LOOK", "%s on the game table did nothing (%s%% of taps)" % (_n(taps["dead"], "tap"), taps["dead_pct"]),
                      "Usually under 0.1%. People tap something they expect to work.",
                      _some(["%s UTC game %s %s on %s: %s" % (_hm(d["at"]), d["game"], d["who"], d["device"], d.get("el"))
                             for d in taps.get("dead_list") or []], total=taps["dead"]),
                      "scripts/ff game %s --taps" % (taps.get("dead_list") or [{"game": "<id>"}])[0]["game"]))


def _data(r, out):
    for c in r.get("integrity") or []:
        if c["status"] in ("bad", "warn"):
            out.append(_f("FIX" if c["status"] == "bad" else "LOOK", "DATA: " + c["what"], c["means"], c["examples"],
                          integrity.NEXT.get(c["id"])))


def _baselines(r, watches, out):
    explained = {"crashes", "no_shows", "http_5xx", "client_errors", "dead_tap_rate_pct"}  # findings of their own
    for name, v, shown, verdict in baseline_rows(r, watches):
        if name in explained or verdict not in ("LOW", "HIGH"):
            continue
        if name.startswith("newcomer") and ((r.get("newcomers") or {}).get("played") or 0) < FEW:
            continue
        lost = [c for c in r.get("integrity") or [] if c["status"] == "bad" and c["id"] in ("event-times", "events-vs-log")]
        if lost and name == "tracked_visitors_per_day" and verdict == "LOW":
            continue  # the lost rows are the finding
        out.append(_f("LOOK", "%s is %s, %s than usual (%s)" % (
            name.replace("_", " "), v, "lower" if verdict == "LOW" else "higher",
            "-".join(str(shown[k]) for k in ("min", "max", "value") if k in shown)),
            "One day out of the band is often chance, weekends and holidays included; a week of them is not.",
            next_="scripts/ff check --since 7d"))


def baseline_rows(report, watches):
    if not watches or "error" in watches:
        return []
    values = analysis.watch_values(report)
    hours = (report.get("window") or {}).get("hours")
    rows = []
    for name, base in (watches.get("baselines") or {}).items():
        v = values.get(name)
        shown = {k: base[k] for k in ("min", "max", "value") if k in base}
        rows.append((name, v, shown, analysis.judge(v, base, hours if name in analysis.PER_DAY else None)))
    return rows


def find(report, watches=None):
    """Every finding, FIX first."""
    out = []
    known = known_ids(watches)
    _data(report, out)
    _host(report, out)
    _app(report, out)
    _web(report, out)
    _games(report, out, known)
    _seats(report, out)
    _people(report, out, known)
    _baselines(report, watches, out)
    out.sort(key=lambda f: LEVELS.index(f["level"]))
    for f in out:
        f["next"] = aim(f["next"], report)
        f["evidence"] = [aim(e, report) if "scripts/ff" in e else e for e in f["evidence"]]
    return out


def aim(command, report):
    """The command for this report's window and source: "--since 24h" copied
    from a report about last week reads the wrong day."""
    w = report.get("window")
    if not command or not w:
        return command
    end, read = timeutil.parse_iso(w["to"]), timeutil.parse_iso(report.get("generated_at") or w["to"])
    past = (read - end).total_seconds() > 600
    hours = max(1, int(-(-(w.get("hours") or 24) // 1)))
    span = "--from %s --to %s" % (w["from"], w["to"]) if past else None
    command = re.sub(r"--since (24|48)h", lambda m: span or "--since %dh" % max(hours, int(m.group(1))), command)
    if past and " --from " not in command:
        command = re.sub(r"scripts/ff (brief\b|(?:visitor|lobby) \S+)", lambda m: "%s %s" % (m.group(0), span), command)
    if report.get("mode") == "local":
        command = re.sub(r"scripts/ff (brief|logs|game|visitor|lobby|check|people)\b", r"scripts/ff \1 --local", command)
    return command


def usage(r, watches=None):
    """What people did, as sentences."""
    t, g, w = r.get("traffic") or {}, r.get("games") or {}, r.get("window") or {}
    people = [p for p in r.get("people") or []]
    headless = set(r.get("headless_games") or [])
    ended = g.get("ended") or {}
    base = {b[0]: b for b in baseline_rows(r, watches)}

    def against(name):
        b = base.get(name)
        if not b or b[3] == "n/a":
            return ""
        return " [usual %s-%s a day: %s]" % (b[2].get("min"), b[2].get("max"), b[3])
    out = ["%s ended in these %.0f h: %d won, %d without a winner, %d crashed%s" % (
        _n(g.get("total"), "game"), w.get("hours") or 0, ended.get("finished", 0), ended.get("abandoned", 0),
        ended.get("crash", 0), against("games_per_day"))]
    if (w.get("hours") or 0) > 30:
        out[0] += "; %s a day" % g.get("per_day_avg")
    if headless:
        out.append("%s of those games %s a headless browser's (our own checks), not a person's: %s" % (
            len(headless), "was" if len(headless) == 1 else "were", ", ".join(sorted(headless))))
    run = r.get("running_games") or []
    if run:
        out.append("%s still being played when this was read: %s" % (_n(len(run), "game"), ", ".join(x["game"] for x in run[:5])))
    known = [p for p in people if p["who"].startswith("v:")]
    if known:
        top = known[0]
        out.append("%s played (tracked visitors), %d of them new; the busiest, %s, sat in %s" % (
            _n(len(known), "person", "people"), sum(1 for p in known if p["new"]), top["who"], _n(top["games"], "game")))
    other = [p for p in people if not p["who"].startswith("v:") and p["own_moves"] and not set(p["game_ids"]) <= headless]
    if other:
        out.append("%s more played untracked (Europe or no cookie): %s" % (
            _n(len(other), "player id"), ", ".join("%s (%d)" % ("/".join(p["names"]), p["games"]) for p in other[:6])))
    out.append("%s, %s new, %s seen before%s; plus %s by untracked visitors" % (
        _n(t.get("tracked_visitors"), "tracked visitor"), t.get("new"), t.get("returning"),
        against("tracked_visitors_per_day"), _n(t.get("untracked_page_views"), "page view")))
    h = g.get("humans") or {}
    more = h.get("2h", 0) + h.get("3+h", 0)
    out.append("people at a table: %d games with one person and bots, %d with two or more people" % (h.get("1h", 0), more))
    q = r.get("public_queue") or {}
    if q.get("joins"):
        out.append("public queue: %s, %s found another person waiting, %s ended without a game" % (
            _n(q["joins"], "join"), q.get("found_waiting"), q.get("leaves")))
    su = t.get("signups") or {}
    if su.get("total"):
        out.append("%s: %s" % (_n(su["total"], "sign-up"), ", ".join(
            "%s at %s UTC%s" % (u["username"], _hm(u["at"]), " with Google" if u.get("google") else
                                ", e-mail confirmed at %s" % _hm(u["confirmed_at"]) if u.get("confirmed_at") else
                                ", e-mail not confirmed (it is optional)")
            for u in su.get("list") or [])))
    return out


def _figures_hold(report):
    """Is a wrong clock inside the log lines the only thing bad?"""
    return set(c["id"] for c in report.get("integrity") or [] if c["status"] == "bad") <= {"app-clock"}


def summary(report, watches=None):
    """The whole check as data: {"verdict", "usage", "findings", "checks"}."""
    found = find(report, watches)
    count = {l: sum(1 for f in found if f["level"] == l) for l in LEVELS}
    state = integrity.verdict(report.get("integrity"))
    faults = sum(1 for f in found if f["level"] == "FIX" and f["title"].startswith("DATA"))
    if count["FIX"] > faults:
        verdict = "BROKEN: %s to fix" % _n(count["FIX"] - faults, "thing")
        if faults:
            verdict += ", and %s in the logs or records themselves" % _n(faults, "fault")
        if count["LOOK"]:
            verdict += "; %d to look at" % count["LOOK"]
    elif faults:
        verdict = "DATA FAULT: %s to fix in the logs or records themselves%s. Nothing seen that is broken for players%s" % (
            _n(faults, "fault"), ", %d to look at" % count["LOOK"] if count["LOOK"] else "",
            "" if _figures_hold(report) else ", but part of what happened cannot be seen")
    elif count["LOOK"]:
        verdict = "WORKING: nothing broken for players; %s to look at" % _n(count["LOOK"], "thing")
    else:
        verdict = "WORKING: nothing broken, nothing to look at"
    data = {"ok": "the logs and the database were read in full and agree",
            "warn": "mostly good; see the DATA findings before quoting a figure they name",
            "bad": "PARTLY WRONG OR MISSING; the DATA findings say which figures not to use"}[state]
    if state == "ok" and (report.get("local_copy") or {}).get("short"):
        data = "the logs and the database agree, up to where this laptop's copy ends (see NOTE)"
    if state == "bad" and _figures_hold(report):
        data = "the figures are right, but the time printed inside the log lines is wrong: see the DATA finding"
    return {"verdict": verdict, "counts": count, "data": data, "data_state": state,
            "usage": usage(report, watches), "findings": found, "checks": report.get("integrity") or []}


def explain(word):
    """[(term, meaning)] for a word, a label or a pasted log line."""
    w = (word or "").strip().lower()
    if not w:
        return sorted(GLOSSARY.items())
    norm = lambda s: re.sub(r"[\s_-]+", " ", s.lower())  # noqa: E731
    hits = [(k, v) for k, v in GLOSSARY.items() if norm(k) == norm(w)]
    if not hits:
        hits = [(k, v) for k, v in GLOSSARY.items() if re.search(r"(?<![a-z0-9])%s(?![a-z0-9])" % re.escape(norm(k)), norm(w))]
    if not hits:
        hits = [(k, v) for k, v in GLOSSARY.items() if norm(w) in norm(k)]
    for pattern, level, means, next_ in KNOWN_LINES:
        if pattern.search(word):
            hits.insert(0, ("log line (%s)" % level, means + (" Next: " + next_ if next_ else "")))
    return hits
