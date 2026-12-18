"""game_logs.events: gzip JSON written by Website45sV3.Game.GameEvents.

    {"v": 1, "game": "4A542221E093", "started_at": "2026-12-17T19:40:01.123456Z",
     "players": [{"seat": 0, "id": "<uuid>", "name": "Alice", "bot": false}, ...],
     "queue": "public", "lobby": null, "rematch_lobby": null,
     "ended": "finished", "winner": "team1",
     "events": [{"t": 4210, "e": "bid", "p": 2, "v": 20, "s": "hearts", "b": false}, ...]}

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


def events_of(doc):
    return list((doc or {}).get("events") or [])


def is_startup_empty_pause(event):
    return event.get("e") == "pause" and event.get("empty") is True and (event.get("t") or 0) < EMPTY_GRACE_MS


def filtered(events):
    """Events without the start-up empty pause and the unpause that ends it."""
    out = []
    skip_unpause = False
    for e in events:
        if is_startup_empty_pause(e):
            skip_unpause = True
            continue
        if skip_unpause and e.get("e") == "unpause" and e.get("empty") is True:
            skip_unpause = False
            if (e.get("t") or 0) < EMPTY_GRACE_MS * 2:
                continue
        out.append(e)
    return out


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
        moves = [e for e in own if e.get("e") in MOVES]
        own_moves = sum(1 for e in moves if e.get("b") is False)
        bot_moves = sum(1 for e in moves if e.get("b") is True)
        first = next((e.get("t") for e in moves if e.get("b") is False), None)
        out.append({
            "seat": seat, "id": p.get("id"), "name": p.get("name"),
            "connected": any(e.get("e") == "join" for e in own),
            "own_moves": own_moves, "bot_moves": bot_moves,
            "bot_share": round(bot_moves / float(own_moves + bot_moves), 2) if own_moves + bot_moves else None,
            "first_move_ms": first,
            "leaves": sum(1 for e in own if e.get("e") == "leave"),
            "joins": sum(1 for e in own if e.get("e") == "join"),
            "idles": sum(1 for e in own if e.get("e") == "idle" or (e.get("e") == "pause" and e.get("idle"))),
            "abandoned": any(e.get("e") == "abandon" for e in own),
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
    away unpauses, `resume` for a tap, `end` if the game ended paused)."""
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
        elif e.get("e") == "end" and open_ is not None:
            open_["end_t"] = e.get("t")
            open_["end"] = "end"
            open_ = None
    return out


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
        text = "Hand %s scored: team 1 %+d -> %s, team 2 %+d -> %s" % (
            e.get("hand"), e.get("d1") or 0, e.get("t1"), e.get("d2") or 0, e.get("t2"))
        if e.get("win"):
            text += ". %s WINS" % e.get("win")
    elif k == "idle":
        text = "%s timed out in %s; a bot takes over" % (n(p), e.get("phase"))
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
            text = "UNPAUSE: the away player is back"
        else:
            text = "UNPAUSE by %s" % n(p)
    elif k == "abandon":
        text = "%s ABANDONS in %s" % (n(p), e.get("phase"))
    elif k == "leave":
        text = "%s disconnected" % n(p)
    elif k == "join":
        text = "%s (re)connected" % n(p)
    elif k == "sit":
        text = "%s sits down" % n(p)
    elif k == "end":
        text = "Game ended (%s)" % e.get("r")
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
    for e in filtered(events_of(doc)):
        if skip_moves and e.get("e") in ("play", "trick", "discard", "play_start"):
            continue
        t = e.get("t") or 0
        at = start + timedelta(milliseconds=t) if start else None
        out.append((at, t, describe(e, names, bot_seats)))
    return out


def fmt_clock(ms):
    ms = max(int(ms or 0), 0)
    return "%02d:%04.1f" % (ms // 60000, (ms % 60000) / 1000.0)
