"""game_logs.events: gzip JSON written by Website45sV3.Game.GameEvents.

    {"v": 1, "game": "4A542221E093", "started_at": "2026-12-17T19:40:01.123456Z",
     "players": [{"seat": 0, "id": "<uuid>", "name": "Alice", "bot": false}, ...],
     "variant": "team4", "queue": "public", "lobby": null, "rematch_lobby": null,
     "ended": "finished", "winner": "team1",
     "events": [{"t": 4210, "e": "bid", "p": 2, "v": 20, "s": "hearts", "b": false}, ...]}

`variant` is the game a private table chose (`Website45sV3.Game.Variant`):
ct2 to ct6 is everyone for themselves, team4 two teams of two (every public
game, and any without a variant), team6 three teams of two. A seat's team is
its number modulo the count of teams, plus 1.

`t` is milliseconds since the game started; `p` a seat; `b` true when bot
logic chose the move (for a human seat: they had idled out or left).

Every game logs an `empty` pause at t of a few ms until the first page
loads (median 0.4 s, at most 2 s): `EMPTY_GRACE_MS` drops it and the
unpause that ends it.
"""
import gzip
import json
import zlib
from datetime import timedelta

from ff_lib import timeutil

EMPTY_GRACE_MS = 5000
MOVES = ("bid", "discard", "play")


def decode(blob):
    """The document from a blob (bytes, or hex as `hex(events)` returns
    it), or None when absent or unreadable."""
    if blob is None or blob == "":
        return None
    try:
        if isinstance(blob, str):
            blob = bytes.fromhex(blob)
        try:
            raw = gzip.decompress(blob)
        except (OSError, EOFError):
            raw = zlib.decompress(blob)
        doc = json.loads(raw.decode("utf-8"))
    except (ValueError, OSError, EOFError, zlib.error, UnicodeDecodeError):
        return None
    return doc if isinstance(doc, dict) else None


def totals(score):
    """Every team's total after a `score` event: two teams in the usual
    game, up to six in a private table's (`variant`)."""
    return [score.get("t%d" % i) for i in range(1, 7) if i < 3 or score.get("t%d" % i) is not None]


def events_of(doc):
    return list((doc or {}).get("events") or [])


def is_startup_empty_pause(event):
    return event.get("e") == "pause" and event.get("empty") is True and (event.get("t") or 0) < EMPTY_GRACE_MS


def filtered(events):
    """Events without the start-up empty pause and the unpause that ends it.
    Only the first `empty` pause, before anyone's page came up, is start-up:
    a person can arrive and be gone again within 5 s."""
    out = []
    skip_unpause = arrived = seen_pause = False
    for e in events:
        if not arrived and not seen_pause and is_startup_empty_pause(e):
            skip_unpause = seen_pause = True
            continue
        if e.get("e") == "join":
            arrived = True
        if skip_unpause and e.get("e") == "unpause" and e.get("empty") is True:
            skip_unpause = False
            if (e.get("t") or 0) < EMPTY_GRACE_MS * 2:
                continue
        out.append(e)
    return out


def left_the_scores(e):
    """`abandon` is also what "Back to lobby" on the final scores writes: the
    game is over and nobody abandoned anything."""
    return e.get("e") == "abandon" and str(e.get("phase") or "").lower().replace("_", " ") == "final scoring"


def started_at(doc, inserted_at=None, duration_ms=None):
    """When the game started: the document's own clock, else the row's end
    minus its duration."""
    s = (doc or {}).get("started_at")
    if s:
        try:
            return timeutil.parse_iso(s)
        except ValueError:
            pass
    if inserted_at and duration_ms is not None:
        return timeutil.parse_iso(inserted_at) - timedelta(milliseconds=int(duration_ms))
    return None


def players(doc):
    return list((doc or {}).get("players") or [])


def human_seats(doc):
    return [p for p in players(doc) if not p.get("bot")]


def seat_stats(doc):
    """Per human seat: own/bot moves, whether it connected, when it first
    moved and its leaves, joins and pauses."""
    evs = filtered(events_of(doc))
    out = []
    for p in human_seats(doc):
        seat = p.get("seat")
        own = [e for e in evs if e.get("p") == seat]
        # Someone took the seat over: what came before was another player's.
        sat = [i for i, e in enumerate(own) if e.get("e") == "sit"]
        if sat:
            own = own[sat[-1]:]
        moves = [e for e in own if e.get("e") in MOVES]
        own_moves = sum(1 for e in moves if e.get("b") is False)
        bot_moves = sum(1 for e in moves if e.get("b") is True)
        first = next((e.get("t") for e in moves if e.get("b") is False), None)
        out.append({
            "seat": seat, "id": p.get("id"), "name": p.get("name"),
            "took_over": bool(sat),
            "connected": any(e.get("e") in ("join", "sit") for e in own),
            "own_moves": own_moves, "bot_moves": bot_moves,
            "redeals": sum(1 for e in own if e.get("e") == "redeal"),
            "bot_share": round(bot_moves / float(own_moves + bot_moves), 2) if own_moves + bot_moves else None,
            "first_move_ms": first,
            "leaves": sum(1 for e in own if e.get("e") == "leave"),
            "joins": sum(1 for e in own if e.get("e") == "join"),
            "idles": sum(1 for e in own if e.get("e") == "idle" or (e.get("e") == "pause" and e.get("idle"))),
            "abandoned": any(e.get("e") == "abandon" and not left_the_scores(e) for e in own),
            "last_t": own[-1].get("t") if own else None,
        })
    return out


def win_ms(doc):
    for e in events_of(doc):
        if e.get("e") == "score" and e.get("win"):
            return e.get("t")
    return None


def pauses(doc):
    """[{kind, t, p, end_t, end}] for every pause after start-up: kind is
    empty / away / idle / button; end is how it ended (`back` for empty or
    away unpauses, `resume` for a tap or for watching the bots, `abandon`
    when Abandon was pressed while it stood, `end` if the wait ran out)."""
    evs = filtered(events_of(doc))
    out = []
    open_ = None
    for e in evs:
        if e.get("e") == "pause":
            kind = "empty" if e.get("empty") else "away" if e.get("away") else "idle" if e.get("idle") else "button"
            open_ = {"kind": kind, "t": e.get("t"), "p": e.get("p"), "phase": e.get("phase"),
                     "end_t": None, "end": None}
            out.append(open_)
        elif e.get("e") == "unpause" and open_ is not None:
            open_["end_t"] = e.get("t")
            open_["end"] = "back" if (e.get("empty") or e.get("away")) else "resume"
            if e.get("p") is not None:
                open_["by"] = e.get("p")
            open_ = None
        elif e.get("e") in ("end", "abandon", "watch") and open_ is not None:
            open_["end_t"] = e.get("t")
            open_["end"] = {"watch": "resume"}.get(e["e"], e["e"])
            open_ = None
    return out


ENDINGS = {
    "finished": "played to the end",
    "crash": "the game process crashed",
    "abandon": "the player pressed Abandon",
    "empty_wait": "everyone's page was closed and the wait ran out",
    "away_wait": "a friend was away and the wait ran out",
    "idle_wait": "a player stopped answering on their turn, the game paused, and the wait ran out",
    "paused_wait": "a player paused the game and the wait ran out",
    "shutdown": "the server stopped it (a deploy or restart)",
    "deserted": "everyone had left",
    "unattended": "nobody was at the table for a minute",
    "left_to_bots": "only bots were playing on",
    "lifetime": "it reached the longest a game may last",
    "stopped": "stopped while running (a deploy or restart, or everyone left)",
    "unknown": "no event log to say",
}


def how_ended(doc, ended=None):
    """(code of ENDINGS, seat or None, ms waited or None): why a game ended.
    `game_logs.ended` says "abandoned" of every game nobody won, whether or
    not anyone pressed Abandon, and the `end` event says "normal" of them
    all, so this reads what came before the end."""
    if ended == "crash":
        return "crash", None, None
    if ended == "finished":
        return "finished", None, None
    if not doc:
        return "unknown", None, None
    evs = [e for e in filtered(events_of(doc)) if not left_the_scores(e)]
    end_t = next((e.get("t") for e in reversed(evs) if e.get("e") == "end"), None)
    pause = abandon = None
    for e in evs:
        k = e.get("e")
        if k == "pause":
            pause, abandon = e, None
        elif k in ("unpause", "watch"):
            pause = None
        elif k == "abandon":
            abandon = e
        elif k == "join":
            abandon = None
    # Pressed last: also from the lobby card, while the game stood paused.
    if abandon is not None:
        return "abandon", abandon.get("p"), None
    if pause is not None:
        code = "empty_wait" if pause.get("empty") else "away_wait" if pause.get("away") else \
            "idle_wait" if pause.get("idle") else "paused_wait"
        waited = None if end_t is None else max(0, end_t - (pause.get("t") or 0))
        return code, pause.get("p"), waited
    # Written since the release after v2.0.1.74.
    why = next((e.get("r") for e in reversed(evs) if e.get("e") == "end"), None)
    return (why if why in ("shutdown", "lifetime", "deserted", "unattended", "left_to_bots") else "stopped"), None, None


def _cards(cs):
    return " ".join(str(c) for c in (cs or []))


def describe(e, names, bot_seats):
    """One event as words (after the Elixir Timeline's wording)."""
    def n(seat):
        return names.get(seat, "seat %s" % seat)
    k = e.get("e")
    p = e.get("p")
    if k == "deal":
        text = "Hand %s dealt by %s" % (e.get("hand"), n(e.get("dealer")))
    elif k == "redeal":
        text = "%s redeals hand %s" % (n(p), e.get("hand"))
    elif k == "bid":
        text = "%s passes" % n(p) if e.get("v") == 0 else "%s bids %s %s" % (n(p), e.get("v"), e.get("s"))
    elif k == "kitty":
        text = "%s wins the bid at %s %s; kitty: %s" % (n(p), e.get("v"), e.get("s"), _cards(e.get("c")))
    elif k == "discard":
        text = "%s keeps %s" % (n(p), _cards(e.get("keep")))
    elif k == "play_start":
        text = "Play starts"
    elif k == "play":
        text = "%s plays %s" % (n(p), e.get("c"))
    elif k == "trick":
        text = "Trick %s won by %s with %s" % (e.get("n"), n(e.get("w")), e.get("c"))
    elif k == "score":
        text = "Hand %s scored: %s" % (e.get("hand"), ", ".join(
            "team %d %+d -> %s" % (i, e.get("d%d" % i) or 0, total) for i, total in enumerate(totals(e), 1)))
        if e.get("win"):
            text += ". %s WINS" % e.get("win")
    elif k == "idle":
        # Also written, at the very start, for a seat dealt in without its person.
        why = e.get("why") or ("held" if (e.get("t") or 0) < 100 else "idle")
        text = {"held": "%s is not here yet; a bot plays the seat" % n(p),
                "away": "%s is away; a bot takes over (Resume with bot)" % n(p)}.get(
            why, "%s timed out in %s; a bot takes over" % (n(p), e.get("phase")))
    elif k == "watch":
        text = "%s hands the seat to a bot to watch (%s)" % (n(p), e.get("phase"))
    elif k == "resume":
        text = "%s takes back control" % n(p)
    elif k == "pause":
        if e.get("idle"):
            text = "PAUSE: %s timed out in %s" % (n(p), e.get("phase"))
        elif e.get("empty"):
            text = "PAUSE: nobody at the table (%s)" % e.get("phase")
        elif e.get("away"):
            text = "PAUSE: %s away (%s)" % (n(p), e.get("phase"))
        else:
            text = "PAUSE: %s paused (%s)" % (n(p), e.get("phase"))
    elif k == "unpause":
        if e.get("empty"):
            text = "UNPAUSE: someone is back"
        elif e.get("away"):
            text = {"back": "UNPAUSE: the away player is back", "left": "UNPAUSE: the away player left for good"}.get(
                e.get("why"), "UNPAUSE: the away player is back, or left for good")
        else:
            text = "UNPAUSE by %s" % n(p)
    elif k == "abandon":
        text = "%s goes back to the lobby from the final scores" % n(p) if left_the_scores(e) else \
            "%s presses ABANDON in %s" % (n(p), e.get("phase"))
    elif k == "leave":
        text = "%s's connection is gone (noticed up to 60 s late)" % n(p)
    elif k == "join":
        text = "%s (re)connected" % n(p)
    elif k == "sit":
        text = "%s sits down%s" % (e.get("name") or n(p), " in %s's seat" % e["old_name"] if e.get("old_name") else "")
    elif k == "end":
        text = "The game ended" + ("" if e.get("r") in (None, "normal") else " (%s)" % e.get("r"))
    else:
        text = str(k)
    if e.get("b") is True and p is not None and p not in bot_seats and k in MOVES:
        text += " (bot for them)"
    return text


def timeline(doc, start=None, skip_moves=False):
    """[(datetime or None, t_ms, text)] for the game, start-up pause
    dropped. With `skip_moves`, card plays and tricks are left out."""
    start = start or started_at(doc)
    names = {}
    bot_seats = set()
    for p in players(doc):
        label = p.get("name") or "seat %s" % p.get("seat")
        if p.get("bot"):
            label += " (bot)"
            bot_seats.add(p.get("seat"))
        names[p.get("seat")] = label
    out = []
    same = None  # the redeal shown last: [text, how many it stands for, its place]
    for e in filtered(events_of(doc)):
        if skip_moves and e.get("e") in ("play", "trick", "discard", "play_start"):
            continue
        t = e.get("t") or 0
        at = start + timedelta(milliseconds=t) if start else None
        text = describe(e, names, bot_seats)
        # Some people redeal dozens of times for a better hand: one line, and
        # the bots' bids on the hands thrown away are left out.
        if skip_moves and e.get("e") == "redeal":
            if same and same[0] == text:
                same[1] += 1
                del out[same[2] + 1:]
                out[same[2]] = out[same[2]][:2] + ("%s, %d times in a row, until [%s]" % (text, same[1], fmt_clock(t)),)
                continue
            same = [text, 1, len(out)]
        elif not (e.get("e") == "bid" and e.get("p") in bot_seats):
            same = None
        out.append((at, t, text))
    return out


def fmt_clock(ms):
    ms = max(int(ms or 0), 0)
    return "%02d:%04.1f" % (ms // 60000, (ms % 60000) / 1000.0)
