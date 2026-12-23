"""Plain-text rendering of ff's reports (laptop side)."""
import json
import os

from ff_lib import analysis, findings


def load_watches(repo):
    path = os.path.join(repo, "docs", "ops", "watches.json")
    if not os.path.exists(path):
        return None
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        return {"error": "docs/ops/watches.json unreadable: %s" % e}


def _kv(d, sep=", "):
    if not d:
        return "none"
    return sep.join("%s %s" % (k, v) for k, v in d.items())


def _h(title):
    return "\n== %s ==" % title


def watches_rows(report, watches):
    """[(name, live, baseline, verdict)] and [(id, status, release, live, title)]."""
    if not watches or "error" in watches:
        return [], []
    base_rows = findings.baseline_rows(report, watches)
    live = analysis.watch_detectors(report)
    watch_rows = []
    for w in watches.get("watches") or []:
        watch_rows.append((w.get("id"), w.get("status"), w.get("release"), live.get(w.get("id"), "(no detector)"),
                           w.get("title"), w.get("expect")))
    return base_rows, watch_rows


def _more(items, shown, indent="    "):
    """The line that says a list was cut, or nothing."""
    n = len(items or []) - shown
    return ["%s(+%d more, not shown: add --json for all)" % (indent, n)] if n > 0 else []


def check(s, window, extra=(), security=None):
    """`findings.summary` as a page that can be passed on as it stands."""
    out = ["ff check  %s .. %s UTC  (%s, %.1f h)" % (window["from"], window["to"], window["label"], window["hours"]), "",
           "VERDICT  " + s["verdict"], "DATA     " + s["data"]]
    out.extend("NOTE     " + l for l in extra)
    out += ["", "WHAT PEOPLE DID"] + ["  - " + l for l in s["usage"]]
    words = {"FIX": "FIX (broken for players, or data being lost)", "LOOK": "LOOK (someone should decide or read further)",
             "OK": "FINE (looks odd, is harmless: do not report these as problems)"}
    n = 0
    for level in findings.LEVELS:
        found = [f for f in s["findings"] if f["level"] == level]
        out += ["", words[level]]
        if not found:
            out.append("  none")
        for f in found:
            if level == "OK":
                out.append("  - %s. %s" % (f["title"], f["means"][:1].upper() + f["means"][1:]))
                out.extend("      %s" % e for e in f["evidence"])
                continue
            n += 1
            out.append("  %d. %s" % (n, f["title"]))
            out.append("     Means: %s" % f["means"])
            out.extend("     Seen:  %s" % e for e in f["evidence"])
            if f["next"]:
                out.append("     Next:  %s" % f["next"])
    if security is not None:
        out += ["", "SERVER SECURITY (scripts/ff security; for the owner to judge)"] + ["  " + l for l in security]
    out += ["", "HOW THE DATA WAS CHECKED"]
    out.extend("  %-4s %s" % (c["status"], c["what"]) for c in s["checks"])
    for c in s["checks"]:
        if c["status"] == "note":
            out.append("       note: %s" % c["means"])
    out += ["", "Not visible from here: why someone left, what they thought, and visitors whose browser never ran the page.",
            "One game, table or person: scripts/ff trace <id>.  A word you do not know: scripts/ff explain <word>."]
    return "\n".join(out)


def security_lines(text, status):
    """The headline and the titles of bigman's page, without its details."""
    lines = [l.rstrip() for l in (text or "").splitlines()]
    head = next((l for l in lines if " High, " in l and " Review, " in l), None)
    out = [head.split(". Text in")[0].strip() + "." if head else "bigman's page could not be summarised: read scripts/ff security"]
    for i, l in enumerate(lines):
        if l.startswith(("[High]", "[Review]")):
            detail = next((x.strip() for x in lines[i + 1:i + 5] if x.strip().startswith(("file:", "packages:", "programs:"))), "")
            out.append("%s %s" % (l, detail))
    return out


def people(r):
    w = r["window"]
    rows = r["people"]
    out = ["%d people and player ids sat in %d games that ended %s .. %s UTC" % (len(rows), r["games"], w["from"], w["to"]),
           "v:... is a tracked visitor (one browser). p:... is a player id with no tracked visitor: Europe, or one of our",
           "own headless checks (0 moves). Trace one: scripts/ff trace <id without v: or p:>", "",
           "%-11s %5s %5s %-5s %-19s %-16s %-19s %s" % ("who", "games", "moves", "new", "first game (UTC)", "device", "names", "how the games ended")]
    for p in rows:
        out.append("%-11s %5d %5d %-5s %-19s %-16s %-19s %s" % (
            p["who"], p["games"], p["own_moves"], "new" if p["new"] else "", p["first"] or "?", p["device"][:16],
            ",".join(p["names"])[:19], _kv(p["ends"])))
    return "\n".join(out)


def schema(r):
    out = ["Times are UTC text with a T: '2026-12-17T19:33:33'. Meanings and traps: docs/ops/README.md"]
    for t in r["tables"]:
        out.append("%s: %s" % (t["table"], ", ".join(t["columns"])))
    return "\n".join(out)


def explain(word, hits):
    if not hits:
        return ("ff has no entry for %r. Every word it knows: scripts/ff explain. An app log line: grep its first words in "
                "lib/." % word)
    return "\n".join("%s: %s" % h for h in hits)


def brief(report, watches=None, extra=None):
    out = []
    w = report["window"]
    out.append("ff brief (%s) %s .. %s UTC  [%s, %.1f h]" % (report["mode"], w["from"], w["to"], w["label"], w["hours"]))
    if extra:
        for line in extra:
            out.append("  " + line)

    if report.get("integrity"):
        s_ = findings.summary(report, watches)
        out.append("  VERDICT %s" % s_["verdict"])
        out.append("  DATA    %s" % s_["data"])
        for f in s_["findings"]:
            if f["level"] != "OK":
                out.append("    %-4s %s" % (f["level"], f["title"]))
        out.append("  (scripts/ff check explains each; the figures behind them follow)")

    out.append(_h("a) host & slots"))
    host = report.get("host")
    if host:
        disk = host.get("disk", {}).get("/", {})
        out.append("  uptime %sh, load %s, mem %s/%s MB free, disk / %s%% used (%s GB free)" % (
            host.get("uptime_hours"), " ".join(host.get("load") or []), host.get("mem_available_mb"),
            host.get("mem_total_mb"), disk.get("used_pct"), disk.get("free_gb")))
        out.append("  reboot required: %s%s; failed units: %s" % (
            "YES" if host.get("reboot_required") else "no",
            " (%s)" % ", ".join(host.get("reboot_pkgs") or []) if host.get("reboot_pkgs") else "",
            ", ".join(host.get("failed_units") or []) or "none"))
        for c in host.get("containers") or []:
            out.append("  %-28s %s" % (c.get("name"), c.get("status")))
    else:
        out.append("  (host status not available in %s mode)" % report["mode"])
    s = report.get("slots") or {}
    out.append("  slots: live=%s draining=%s" % (s.get("live"), s.get("draining") or "-") if "live" in s
               else "  slots: %s" % (s.get("error") or s.get("note")))
    for role, st in (report.get("app_status") or {}).items():
        out.append("  %s %s: %s/%s, %s games, %s seated, %s queued, image %s" % (
            role, st.get("slot"), st.get("status"), st.get("health"), st.get("games"), st.get("seated"),
            st.get("queued"), (st.get("image") or "")[-20:]))
    hj = report.get("host_journal") or {}
    out.append("  host journal: %s" % _kv(hj.get("by_ident")))
    for a in hj.get("alerts") or []:
        out.append("  ALERT %s %s" % (a["ts"], a["msg"][:200]))
    for r in hj.get("reboots") or []:
        out.append("  reboot-timer %s %s" % (r["ts"], r["msg"][:160]))

    if report.get("health_text"):
        out.append(_h("b) app Health.text"))
        out.extend("  " + l for l in report["health_text"].strip().splitlines())

    app = report.get("app") or {}
    out.append(_h("c) app log"))
    out.append("  %s lines; levels: %s; games started %s, ended %s" % (
        app.get("lines"), _kv(app.get("levels")), app.get("game_starts"), app.get("game_ends")))
    out.append("  key lines: %s" % _kv(app.get("key_counts")))
    for g in (app.get("problems") or [])[:15]:
        out.append("  %4dx %s .. %s  %s" % (g["count"], g["first"][5:16], g["last"][11:16], g["pattern"][:150]))
    out += _more(app.get("problems"), 15, "  ")
    if app.get("slow_requests"):
        out.append("  slow requests (>=500 ms): %d" % len(app["slow_requests"]))
        for s_ in app["slow_requests"][:8]:
            out.append("    %s %6.0f ms %s" % (s_["ts"], s_["ms"], s_.get("request") or s_["line"][:80]))

    n = report.get("nginx") or {}
    out.append(_h("d) nginx"))
    out.append("  %s requests; status: %s" % (n.get("requests"), _kv(n.get("status"))))
    out.append("  classes: %s" % ", ".join("%s %s req/%s addr" % (k, v["requests"], v["addresses"])
                                          for k, v in (n.get("classes") or {}).items()))
    for x in n.get("5xx") or []:
        out.append("  5xx %4d  %s  %s" % (x["count"], x["key"], findings._span(x) if x.get("first") else ""))
    if n.get("429_total"):
        out.append("  429 %d by class: %s; top paths:" % (n["429_total"], _kv(n.get("429_by_class"))))
        for x in n.get("429") or []:
            out.append("    429 %4d  %s (%d addresses)" % (x["count"], x["key"], x["addresses"]))
    if n.get("404_scanners"):
        out.append("  top 404 sources: " + "; ".join("%s %s %d" % (x["ip"], x["cls"], x["count_404"])
                                                     for x in n["404_scanners"][:6]))
    for x in n.get("errors") or []:
        out.append("  nginx %4d  %s" % (x["count"], x["key"][:140]))
    if n.get("notice_lines"):
        out.append("  (%d notice/info lines from nginx itself not shown)" % n["notice_lines"])

    t = report.get("traffic") or {}
    out.append(_h("e) traffic"))
    out.append("  tracked visitors %s (new %s, returning %s), %s/day; untracked page views %s; devices %s" % (
        t.get("tracked_visitors"), t.get("new"), t.get("returning"), t.get("per_day_avg"),
        t.get("untracked_page_views"), _kv(t.get("devices"))))
    if len(t.get("per_day") or {}) > 1:
        out.append("  per day: %s" % _kv(t.get("per_day")))
    out.append("  referrers: %s" % ", ".join("%s %s" % (r["key"], r["count"]) for r in t.get("referrers") or []))
    out.append("  pages: %s" % ", ".join("%s %s" % (r["key"], r["count"]) for r in (t.get("paths") or [])[:8]))
    lt = t.get("lobby_taps") or {}
    gt = t.get("game_taps") or {}
    out.append("  lobby taps %s (dead %s); game taps %s (dead %s, %s%%)" % (
        lt.get("total"), lt.get("dead"), gt.get("total"), gt.get("dead"), gt.get("dead_pct")))
    for d in (gt.get("dead_list") or [])[:6]:
        out.append("    dead tap %s %s %s %s %s" % (d["at"], d["game"], d["who"], d["device"], d.get("el")))
    out += _more(gt.get("dead_list"), 6)
    su = t.get("signups") or {}
    out.append("  sign-ups %s (Google %s, email %s); email confirmations in window %s" % (
        su.get("total"), su.get("google"), su.get("email"), su.get("email_confirmed_in_window")))
    for u in su.get("list") or []:
        # Two times: `at` is the sign-up, never the confirmation.
        out.append("    signed up %s %s %s%s" % (u["at"], u["username"], u["email"], " with Google" if u["google"] else (
            ", confirmed the e-mail at %s" % u["confirmed_at"] if u["confirmed_at"] else ", e-mail not confirmed")))

    g = report.get("games") or {}
    out.append(_h("f) games"))
    out.append("  %s games (%s/day): %s; queue %s; humans %s" % (
        g.get("total"), g.get("per_day_avg"), _kv(g.get("ended")), _kv(g.get("queue")), _kv(g.get("humans"))))
    out.append("  peak %s games / %s seated at once; human seats %s, no-shows %s; crashes %s" % (
        g.get("peak_games"), g.get("peak_seated"), g.get("human_seats"), len(g.get("no_show_seats") or []),
        ", ".join(g.get("crashes") or []) or "0"))
    if len(g.get("per_day") or {}) > 1:
        out.append("  per day: %s" % _kv(g.get("per_day")))
    rm = report.get("rematch") or {}
    pa = report.get("pauses") or {}
    out.append("  solo rematch within 60 s: %s of %s (%s%%)" % (rm.get("again_within_60s"), rm.get("solo_finished"), rm.get("pct")))
    pq = report.get("public_queue") or {}
    nc = pq.get("newcomers") or {}
    out.append("  public queue: %s joins by %s people, %s found someone waiting; join to game median %s s" % (
        pq.get("joins"), pq.get("people"), pq.get("found_waiting"), pq.get("join_to_game_median_s")))
    out.append("    left without a game: %s times (%s under 10 s) by %s people; never played: %s people; "
               "newcomers %s joined, %s left once, %s never played" % (
        pq.get("leaves"), pq.get("leaves_under_10s"), pq.get("people_left"), pq.get("people_no_game"),
        nc.get("joined"), nc.get("left"), nc.get("no_game")))
    for kind in ("empty", "away"):
        p = pa.get(kind) or {}
        out.append("  %s pauses: %s (back %s, resume %s, Abandon pressed %s, ran out %s)" % (
            kind, p.get("pauses"), p.get("back"), p.get("resume"), p.get("abandon"), p.get("ran_out")))

    a = report.get("anomalies") or {}
    out.append(_h("g) anomalies"))
    cj = a.get("cannot_join_refusals") or {}
    out.append("  cannot_join_refusals: %s %s" % (cj.get("count"), _kv(cj.get("by_class"))))
    for i in cj.get("items") or []:
        flag = "  <-- LOCKOUT" if i["class"] == "mid_hand_lockout" else ""
        if i.get("nginx"):
            flag += "  nginx: %s" % ",".join(sorted(set(n["cls"] for n in i["nginx"])))
        out.append("    %s %s user %s %-16s ended %s%s" % (i["ts"], i["game"], i["user"], i["class"],
                                                         "(still running)" if i.get("running") else i.get("game_ended"), flag))
    sc = a.get("session_id_changes") or {}
    out.append("  session_id_changes: %s changes, %s visitors, MID-HAND %s" % (
        sc.get("changes"), sc.get("visitors"), sc.get("mid_hand")))
    for i in sc.get("items") or []:
        out.append("    %s v:%s %s -> %s %s/%s %s%s" % (i["ts"], i["visitor"], i["old"], i["new"], i.get("device"),
                                                    i.get("browser"), i.get("event"),
                                                    "  MID-HAND game %s" % i["game"] if i["mid_hand"] else ""))
    bh = a.get("bot_heavy_or_zero_move_seats") or {}
    out.append("  bot_heavy_or_zero_move_seats: %s (zero moves %s)" % (bh.get("count"), bh.get("zero_move")))
    for i in (bh.get("items") or [])[:12]:
        out.append("    %s %s %s seat %s %s own %s bot %s%s" % (
            i["end"], i["game"], i["ended"], i["seat"], i["name"], i["own"], i["bot"],
            (" (headless: our own check)" if i.get("headless") else "") + ("" if i["connected"] else " NEVER CONNECTED")))
    out += _more(bh.get("items"), 12)
    ab = a.get("abandoned_games") or {}
    out.append("  abandoned_games: %s (%s with a return)" % (ab.get("count"), ab.get("returned")))
    for i in (ab.get("items") or [])[:15]:
        out.append("    %s %s %s%s %sh %s %s hands %s; %s%s" % (
            i["end"], i["game"], i["queue"], " " + i["lobby"] if i.get("lobby") else "", i["humans"],
            ",".join(i["names"]), i["duration"], i["hands"], i["how"],
            "; " + "; ".join(i["returned"]) if i["returned"] else ""))
    out += _more(ab.get("items"), 15)
    ft = a.get("friend_table_summary") or {}
    out.append("  friend tables: %s created, %s games (%s multi-human, 3+: %s); waits %s; next_game %s; start_now %s" % (
        ft.get("lobbies_created"), ft.get("games"), ft.get("multi_human_games"),
        ",".join(ft.get("three_plus_human_games") or []) or "0", _kv(ft.get("waits")), _kv(ft.get("next_game")),
        ft.get("start_now")))
    for tag, l in list((ft.get("lobbies") or {}).items())[:10]:
        out.append("    %s: %s games (%s finished), max %s humans, %s %s" % (
            tag, l["games"], l["finished"], l["max_humans"], ",".join(l["names"]),
            "%s tracked visitors, %s untracked page joins" % (l["visitors"], l.get("untracked_joins", 0))))
    out += _more(list(ft.get("lobbies") or {}), 10)
    for f in ft.get("failed_meetups") or []:
        out.append("    FAILED MEET-UP %s visitors %s, untracked pages %s" % (
            f["lobby"], ",".join(f["visitors"]) or "-", f.get("untracked_pages", 0)))
    for f in ft.get("short_or_failed_games") or []:
        out.append("    short/failed %s %s %sh %s %s" % (f["game"], f["lobby"], f["humans"], f["ended"], f["duration"]))
    ct = a.get("codes_typed") or {}
    if ct.get("count"):
        out.append("  friend codes typed: %s; %s" % (ct["count"], _kv(ct["by_result"])))
        for i in ct["items"][-12:]:
            out.append("    %s v:%s at %s typed %s: %s" % (i["ts"], i["visitor"], i["at_table"] or "/play", json.dumps(i["typed"]), i["result"]))
        out += _more(ct["items"], 12)
    te = a.get("trouble_events") or {}
    out.append("  trouble_events: %s" % _kv(te.get("by_name")))
    for i in (te.get("items") or [])[-12:]:
        out.append("    %s %s v:%s %s %s" % (i["ts"], i["name"], i.get("visitor"), i.get("path") or i.get("game") or "",
                                            json.dumps(i.get("data"), sort_keys=True)[:140]))
    out += _more(te.get("items"), 12)

    if report.get("integrity"):
        out.append(_h("data checks"))
        for c in report["integrity"]:
            out.append("  %-4s %-18s %s" % (c["status"], c["id"], c["what"]))

    out.append(_h("h) watches & baselines"))
    if watches is None:
        out.append("  (docs/ops/watches.json not found)")
    elif "error" in watches:
        out.append("  " + watches["error"])
    else:
        base_rows, watch_rows = watches_rows(report, watches)
        for name, v, shown, verdict in base_rows:
            out.append("  %-30s %-8s baseline %-22s %s" % (name, v, _kv(shown), verdict))
        for wid, status, rel, live, title, expect in watch_rows:
            out.append("  [%s] %s (%s): %s" % (status, wid, rel, live))
        if watches.get("explained_incidents"):
            out.append("  explained incidents (do not re-investigate): %s" % ", ".join(
                i.get("id", "?") for i in watches["explained_incidents"]))
    return "\n".join(out)


def _site_time(l):
    """Site events are stored to the second: `~` marks a time whose place
    within its second is not known."""
    t = (l["ts"] or "?")[11:23]
    return t + "~" if len(t) == 8 else t


def game(r):
    out = []
    if not r.get("found"):
        out.append("game %s: %s" % (r["query"], r.get("note")))
        out.extend("  " + l for l in r.get("summary") or [])
        if not any(r.get(k) for k in ("site_events", "journal", "nginx")):
            out.append("  Nothing mentions it. Check the id: 12 characters, 0-9 and A-F.")
            return "\n".join(out)
        for s in r.get("site_events") or []:
            out.append("  site %s %s %s" % (s.get("inserted_at"), s.get("name"), s.get("path")))
        for j in r.get("journal") or []:
            out.append("  log  %s %s" % (j["ts"], j["msg"][:200]))
        for h in r.get("nginx") or []:
            out.append("  nginx %s %s %s %s [%s %s] %s" % (h["ts"], h["status"], h["method"], h["path"], h["cls"],
                                                       h["ip"], h["ua"][:80]))
        return "\n".join(out)
    out.append("game %s (id %s), %s%s" % (r["game"], r["id"], r["queue"], " table " + r["lobby"] if r.get("lobby") else ""))
    out.append("SUMMARY")
    out.extend("  " + l for l in r.get("summary") or [])
    out.append("SEATS")
    for p in r["players"]:
        if p.get("bot"):
            out.append("  seat %s %s (bot)" % (p["seat"], p["name"]))
        else:
            out.append("  seat %s %s id %s: %s own moves, %s by a bot; lost connection: %s; ran out of time: %s%s%s%s%s" % (
                p["seat"], p["name"], p["id"], p.get("own_moves"), p.get("bot_moves"), p.get("leaves"),
                p.get("idles"), "; new deals asked for: %s" % p["redeals"] if p.get("redeals") else "", "; pressed ABANDON" if p.get("abandoned") else "",
                "; took this seat over during the game" if p.get("took_over") else "",
                "" if p.get("connected", True) else "; NEVER CONNECTED"))
    tp = r.get("taps") or {}
    out.append("  taps recorded %s (on nothing: %s)%s" % (
        tp.get("total"), tp.get("dead"), "; screens: %s" % "; ".join(tp["screens"]) if tp.get("screens") else
        ". None are recorded for European visitors: judge by their moves, not by this"))
    out.append("TIMELINE (UTC; `~` = known to the second only; site = page events, log = app log)")
    for l in r.get("timeline") or []:
        out.append("%-13s %-5s %s%s" % (_site_time(l), l["src"], ("[%s] " % l["t"]) if l.get("t") else "",
                                       l["text"][:240]))
    if r.get("later"):
        out.append("(%d more lines are the same people in other games, before or after: scripts/ff trace <their id>)" % r["later"])
    return "\n".join(out)


def visitor(r):
    out = ["visitor %s: %d match(es) in %s .. %s UTC%s" % (
        r["prefix"], r["visitors"], r["window"]["from"], r["window"]["to"], " (matched by %s)" % r["by"] if r.get("by") else "")]
    if not r["visitors"]:
        out.append("Nothing in this window. Try a longer one (--since 30d); a visitor or player id needs its first 4+ characters.")
    if r["visitors"] > len(r["trails"]):
        out.append("Only the first %d are shown: give more of the id." % len(r["trails"]))
    for t in r["trails"]:
        out.append("\nVisitor %s%s · %s · %s on %s · %s · from %s · player ids %s" % (
            t["visitor"], "" if t["tracked"] else " (untracked)", t["device"], t["browser"], t["os"], t["screen"],
            t["referrer"], ", ".join(t["player_ids"])))
        for l in t["lines"]:
            out.append("  %s  %-14s %-18s %s%s" % (l["ts"][5:19], l["name"], l.get("path") or "",
                                                 "game=%s " % l["game"] if l.get("game") else "", l.get("text") or ""))
        for g in t.get("games") or []:
            seat = "; ".join("%s: %s own moves, %s by a bot%s" % (x["name"], x["own"], x["bot"], ", pressed Abandon" if x["abandoned"] else "")
                             for x in g["seat"])
            out.append("  game %s ended %s, %s, %s with people in %s seat(s), %s: %s. %s" % (
                g["game"], g["end"], g["queue"], g["duration"], g["humans"], g["ended"], g.get("why") or "?", seat))
    return "\n".join(out)


def lobby(r):
    out = ["table %s (tags %s) %s .. %s" % (r["query"], ",".join(r["tags"]), r["window"]["from"], r["window"]["to"])]
    if r.get("code"):
        out.append("  table_codes: %s" % (r.get("table_code") or "not remembered"))
    out.append("  tracked visitors: %s" % ", ".join(r.get("visitors") or []))
    for g in r.get("games") or []:
        out.append("  game %s %s..%s %s %sh %s hands %s score %s win %s%s" % (
            g["game"], g["start"], (g["end"] or "")[11:], g["ended"], g["humans"], ",".join(g["names"]), g["hands"],
            g["score"], g["win_at"], " -> lobby %s" % g["rematch_lobby"] if g.get("rematch_lobby") else ""))
    lines = []
    for s in r.get("site_events") or []:
        lines.append((s["ts"], "site  v:%s %s %s %s %s" % (s["visitor"], s["name"], s.get("path") or "",
                                                         "game=%s" % s["game"] if s.get("game") else "", s["text"])))
    for j in r.get("journal") or []:
        lines.append((j["ts"][:19], "log   %s" % j["msg"][:220]))
    for h in r.get("nginx") or []:
        lines.append((h["ts"], "nginx %s %s %s [%s %s] %s" % (h["status"], h["method"], h["path"], h["cls"], h["ip"],
                                                            h["ua"][:80])))
    for ts, text in sorted(lines):
        out.append("  %s %s" % (ts[5:19], text))
    return "\n".join(out)


def logs(r):
    shown = len(r["groups"] if "groups" in r else r["lines"])
    out = ["%s line(s) %s .. %s UTC" % (r["total"], r["window"]["from"], r["window"]["to"])]
    if "groups" not in r and shown < r["total"]:
        out[0] += "; ONLY THE LAST %d ARE SHOWN (--limit N for more)" % shown
    if not r["total"]:
        out.append("Nothing matched. Check the window (UTC) and which log: --app (default), --nginx, --host or --all.")
    if "groups" in r:
        for g in r["groups"]:
            out.append("%5dx %s..%s %s" % (g["count"], g["first"][5:16], g["last"][11:16], g["pattern"][:200]))
    else:
        for l in r["lines"]:
            out.append("%s %-8s %s" % (l["ts"][:23], l["ident"][:8], l["msg"]))
    return "\n".join(out)


def nginx(r):
    if "hits" in r:
        total = r.get("total", len(r["hits"]))
        out = ["%d hit(s) on %r %s .. %s UTC%s" % (total, r["needle"], r["window"]["from"], r["window"]["to"],
                                                "; ONLY THE LAST %d ARE SHOWN (--limit N for more)" % len(r["hits"])
                                                if total > len(r["hits"]) else "")]
        for h in r["hits"]:
            out.append("%s %s %s %s [%s %s] ref=%s %s" % (h["ts"], h["status"], h["method"], h["path"], h["cls"],
                                                       h["ip"], h.get("ref") or "-", h["ua"][:100]))
        return "\n".join(out)
    s = r["summary"]
    out = ["nginx %s .. %s: %s requests" % (r["window"]["from"], r["window"]["to"], s["requests"]),
           "status: %s" % _kv(s["status"])]
    for k, v in s["classes"].items():
        out.append("class %-18s %6d requests %5d addresses" % (k, v["requests"], v["addresses"]))
    for title, key in (("5xx", "5xx"), ("404 paths", "404_paths")):
        for x in s[key]:
            out.append("%s %5d %s" % (title, x["count"], x["key"]))
    for x in s["429"]:
        out.append("429 %5d %s (%d addresses)" % (x["count"], x["key"], x["addresses"]))
    for x in s["404_scanners"]:
        out.append("404 source %s %s %d: %s" % (x["ip"], x["cls"], x["count_404"], ", ".join(x["sample_paths"])))
    for x in s["agents"]:
        out.append("agent %-17s %5d %s" % (x["cls"], x["count"], x["ua"]))
    for x in s["errors"]:
        out.append("error %5d %s" % (x["count"], x["key"]))
    return "\n".join(out)


CELL = 160


def _fit(text, w):
    return text.ljust(w) if len(text) <= w else text[:w - 1] + "\u2026"


def table(rows):
    if not rows:
        return "(no rows)"
    cols = list(rows[0].keys())
    widths = [min(CELL, max(len(str(c)), *(len(_cell(r.get(c))) for r in rows))) for c in cols]
    out = [" | ".join(str(c).ljust(w) for c, w in zip(cols, widths)),
           "-+-".join("-" * w for w in widths)]
    for r in rows:
        out.append(" | ".join(_fit(_cell(r.get(c)), w) for c, w in zip(cols, widths)))
    out.append("(%d row%s)" % (len(rows), "" if len(rows) == 1 else "s"))
    return "\n".join(out)


def _cell(v):
    return "NULL" if v is None else str(v).replace("\n", " ")
