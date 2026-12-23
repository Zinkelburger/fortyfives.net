"""Does `ff check` say what is wrong, and nothing when nothing is?

Run: python3 test/scripts/test_ff_faults.py
Each fault of ops_world.FAULTS is planted in an ordinary day.
"""
import json
import os
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ops_world  # noqa: E402
from test_ff import ROOT, T  # noqa: E402
from ff_lib import analysis, collect, db, events, findings, integrity, nginx, remote, render, timeutil  # noqa: E402

WATCHES = json.load(open(os.path.join(ROOT, "docs", "ops", "watches.json"), encoding="utf-8"))
SPAN = timeutil.Window(T(ops_world.WINDOW[0]), T(ops_world.WINDOW[1]), "test")


def checked(plant=None):
    d = tempfile.mkdtemp(prefix="ff-fault-")
    try:
        w = ops_world.World()
        if plant:
            plant(w)
        source = w.write(d)
        report = remote.run_local({"cmd": "brief", "window": SPAN.as_dict()}, source)
        source.db().conn.close()
        return w, report, findings.summary(report, WATCHES)
    finally:
        shutil.rmtree(d, ignore_errors=True)


def loud(s):
    return [f for f in s["findings"] if f["level"] != "OK"]


class FaultTests(unittest.TestCase):
    def test_an_ordinary_day_has_nothing_to_report(self):
        _, report, s = checked()
        self.assertEqual([(f["level"], f["title"]) for f in loud(s)], [])
        self.assertEqual([c for c in s["checks"] if c["status"] != "ok"], [])
        self.assertEqual((s["verdict"], s["data_state"]), ("WORKING: nothing broken, nothing to look at", "ok"))
        self.assertEqual(report["anomalies"]["abandoned_games"]["by_why"], {"abandon": 4, "empty_wait": 4})
        page = render.check(s, SPAN.as_dict())
        self.assertIn("nothing broken, nothing to look at", page)

    def test_every_fault_has_a_reader_who_can_act(self):
        """Every loud finding says what it means and what to run next. (For
        badly formed times that is a grep in lib/, which its text says.)"""
        for name, (plant, _, _, _) in ops_world.FAULTS.items():
            for f in loud(checked(plant)[2]):
                self.assertTrue(f["means"], (name, f["title"]))
                self.assertTrue(f["next"] or "time in another format" in f["title"], (name, f["title"]))


def _case(name, plant, level, words):
    def test(self):
        _, _, s = checked(plant)
        found = [f for f in loud(s) if any(x in " ".join([f["title"]] + f["evidence"]) for x in words)]
        self.assertTrue(found, "%s not found in %s" % (words, [f["title"] for f in loud(s)]))
        self.assertEqual(found[0]["level"], level)
        # One fault is one finding, first in its list: no side effects that
        # name another culprit.
        self.assertEqual([f["title"] for f in loud(s)], [found[0]["title"]])
    test.__name__ = "test_" + name
    return test


for _name, (_plant, _level, _words, _) in ops_world.FAULTS.items():
    setattr(FaultTests, "test_" + _name, _case(_name, _plant, _level, _words))


def solo(evs, ended="abandoned"):
    doc = {"players": [{"seat": 0, "id": "p", "name": "Ann", "bot": False}], "events": evs}
    return events.how_ended(doc, ended)[0]


class EndingTests(unittest.TestCase):
    """Why a game ended (all of these read "abandoned ... normal")."""
    LEFT = [{"t": 9000, "e": "leave", "p": 0}, {"t": 9000, "e": "pause", "empty": True}]

    def test_reasons(self):
        end = {"t": 1809000, "e": "end", "r": "normal"}
        self.assertEqual(solo(self.LEFT + [end]), "empty_wait")
        self.assertEqual(solo([{"t": 9000, "e": "pause", "p": 0, "idle": True}, {"t": 9900, "e": "leave", "p": 0}, end]), "idle_wait")
        self.assertEqual(solo([{"t": 9000, "e": "pause", "p": 0}, end]), "paused_wait")
        self.assertEqual(solo([end]), "stopped")
        self.assertEqual(solo([{"t": 9, "e": "end", "r": "shutdown"}]), "shutdown")

    def test_abandon_pressed_while_the_game_stood_paused(self):
        # F2D09D790038, 2026-12-22: read as "empty wait ran out (24:57.4)".
        evs = self.LEFT + [{"t": 1506000, "e": "abandon", "p": 0, "phase": "Discard"}, {"t": 1506050, "e": "end", "r": "normal"}]
        self.assertEqual(solo(evs), "abandon")
        self.assertEqual([p["end"] for p in events.pauses({"events": evs})], ["abandon"])

    def test_back_to_lobby_from_the_scores_is_not_an_abandon(self):
        doc = {"players": [{"seat": 0, "id": "p", "name": "Ann", "bot": False}],
               "events": [{"t": 1, "e": "join", "p": 0}, {"t": 50, "e": "abandon", "p": 0, "phase": "Final Scoring"}]}
        self.assertFalse(events.seat_stats(doc)[0]["abandoned"])
        self.assertIn("goes back to the lobby", events.timeline(doc)[1][2])

    def test_someone_who_left_within_five_seconds(self):
        evs = [{"t": 3, "e": "pause", "empty": True}, {"t": 300, "e": "join", "p": 0}, {"t": 310, "e": "unpause", "empty": True},
               {"t": 460, "e": "leave", "p": 0}, {"t": 460, "e": "pause", "empty": True}, {"t": 1800460, "e": "end", "r": "normal"}]
        self.assertEqual(solo(evs), "empty_wait")

    def test_a_seat_taken_over_starts_afresh(self):
        doc = {"players": [{"seat": 0, "id": "new", "name": "Bea", "bot": False}], "events": [
            {"t": 1, "e": "join", "p": 0}, {"t": 5, "e": "bid", "p": 0, "v": 20, "b": False}, {"t": 6, "e": "leave", "p": 0},
            {"t": 9, "e": "sit", "p": 0, "name": "Bea", "old_name": "Ann"}, {"t": 12, "e": "bid", "p": 0, "v": 0, "b": False}]}
        s = events.seat_stats(doc)[0]
        self.assertEqual((s["own_moves"], s["leaves"], s["took_over"]), (1, 0, True))
        self.assertIn("Bea sits down in Ann's seat", events.timeline(doc)[3][2])


class ReaderTests(unittest.TestCase):
    def test_a_fault_in_the_data_is_not_called_broken_for_players(self):
        for name, start, data in (("app_clock_in_berlin", "DATA FAULT: 1 fault", "the figures are right"),
                                  ("log_missing", "DATA FAULT: 1 fault", "PARTLY WRONG OR MISSING"),
                                  ("server_errors", "BROKEN: 1 thing", "agree")):
            _, _, s = checked(ops_world.FAULTS[name][0])
            self.assertTrue(s["verdict"].startswith(start), s["verdict"])
            self.assertIn(data, s["data"])

    def test_an_unknown_warning_is_searched_by_words_that_are_in_the_code(self):
        _, _, s = checked(ops_world.new_warning)
        self.assertIn("--grep 'Seat ledger out of step for table'", loud(s)[0]["next"])
        self.assertIn("grep -rn 'Seat ledger out of step for table' lib/", loud(s)[0]["next"])

    def test_a_saved_score_that_is_not_the_last_hands(self):
        def plant(w):
            next(g for g in w.games if g["ended"] == "finished")["score"] = (5, 25)
        _, _, s = checked(plant)
        self.assertIn("whose saved score is not that of their last hand", " ".join(f["title"] for f in loud(s)))

    def test_the_next_command_reads_the_same_window(self):
        report = {"mode": "local", "generated_at": "2026-12-22T10:00:00Z", "window": SPAN.as_dict()}
        span = "--from %s --to %s" % ops_world.WINDOW
        self.assertEqual(findings.aim("scripts/ff logs --nginx --since 24h --grep '^5'", report),
                         "scripts/ff logs --local --nginx %s --grep '^5'" % span)
        self.assertEqual(findings.aim("scripts/ff visitor ab12", report), "scripts/ff visitor --local ab12 " + span)
        self.assertEqual(findings.aim("scripts/ff game ABC", report), "scripts/ff game --local ABC")
        now = dict(report, mode="host", generated_at=SPAN.as_dict()["to"], window=dict(SPAN.as_dict(), hours=168.0))
        self.assertEqual(findings.aim("scripts/ff logs --since 24h", now), "scripts/ff logs --since 168h")

    def test_errors_are_blamed_on_a_deploy_only_when_there_was_one(self):
        _, report, _ = checked(ops_world.server_errors)
        means = lambda r: next(f["means"] for f in findings.find(r, WATCHES) if "5xx" in f["title"])  # noqa: E731
        self.assertIn("No release went live", means(dict(report, releases=[])))
        self.assertIn("switch-over between slots", means(dict(report, releases=[("v2.0.1.72", "2026-12-17T15:10:00")])))
        self.assertIn("Not a deploy's", means(dict(report, releases=[("v2.0.1.70", "2026-12-17T19:33:33")])))

    def test_redeals_are_one_line_and_are_counted(self):
        deals = [{"t": 1000 * i, "e": "redeal", "p": 0, "hand": 1} for i in range(1, 17)]
        # The bots bid on every hand that is thrown away.
        bids = [{"t": 1000 * i + 500, "e": "bid", "p": 1, "v": 15, "s": "hearts", "b": True} for i in range(1, 16)]
        evs = sorted([{"t": 1, "e": "join", "p": 0}] + deals + bids, key=lambda e: e["t"])
        doc = {"players": [{"seat": 0, "id": "p", "name": "Ann", "bot": False}, {"seat": 1, "id": "b", "name": "Bot1", "bot": True}],
               "events": evs}
        lines = events.timeline(doc, skip_moves=True)
        self.assertEqual(len(lines), 2)
        self.assertIn("Ann redeals hand 1, 16 times in a row", lines[1][2])
        self.assertEqual(events.seat_stats(doc)[0]["redeals"], 16)

    def test_a_fixed_bug_is_history(self):
        item = lambda ts: {"ts": ts, "game": "A" * 12, "visitor": "v", "old": "a", "new": "b", "mid_hand": True}  # noqa: E731
        for ts, level in (("2026-12-16T01:11:00", "OK"), ("2026-12-18T01:11:00", "FIX")):
            out = []
            findings._seats({"anomalies": {"session_id_changes": {"changes": 1, "items": [item(ts)]}}}, out)
            self.assertEqual([(f["level"], "in the middle of a game" in f["title"]) for f in out], [(level, True)])

    def test_script_errors_that_are_not_the_sites(self):
        item = lambda ts, message: {"ts": ts, "name": "client_error", "visitor": "v", "path": "/", "data": {"message": message}}  # noqa: E731
        for ts, message, level in (
                ("2026-12-20T05:00:00", "undefined is not an object (evaluating 'window.ethereum.selectedAddress = undefined')", "OK"),
                ("2026-12-07T05:00:00", "Failed to push hook event: push timeout", "OK"),
                ("2026-12-20T05:00:00", "Failed to push hook event: push timeout", "FIX"),
                ("2026-12-20T05:00:00", "x is null", "FIX")):
            out = []
            findings._people({"anomalies": {"trouble_events": {"items": [item(ts, message)]}}}, out, set())
            self.assertEqual([f["level"] for f in out], [level], message)

    def test_visitors_a_day_over_a_week(self):
        """The same ten people every day are ten a day, not ten in seven."""
        week = timeutil.Window(T("2026-12-10T12:00:00"), T("2026-12-17T12:00:00"))
        rows = [{"name": "page_view", "visitor_id": "%08d-x" % v, "inserted_at": "2026-12-%dT13:00:00" % d, "path": "/"}
                for d in range(10, 17) for v in range(10)]
        t = analysis.traffic(rows, {}, [], week)
        self.assertEqual((t["tracked_visitors"], t["per_day_avg"]), (10, 10.0))

    def test_a_probe_is_not_a_visitor_refused(self):
        req = lambda path, ip: {"status": 429, "cls": "other", "ip": ip, "method": "GET", "path": path, "ua": "Mozilla"}  # noqa: E731
        s = nginx.summarize([req("/Procfile", "a"), req("/logs/access.log", "a"), req("/play?start=bots", "b"), req("/", "c")])
        self.assertEqual(s["429_by_class"], {"scanner": 2, "other": 2})
        self.assertEqual(sum(x["count"] for x in s["429_visitors"]), 2)

    def test_clocks_are_told_as_ahead_or_behind(self):
        self.assertEqual(integrity._off(3600), "1 h ahead: a time zone, as Berlin is in winter, not a slow clock")
        self.assertEqual(integrity._off(-3600), "1 h behind: a time zone, not a slow clock")
        self.assertEqual(integrity._off(-86400), "1 day behind: a wrong date")
        self.assertEqual(integrity._off(12), "12 s ahead")

    def test_a_refusal_after_the_win_is_not_a_lockout(self):
        g = {"name": "A" * 12, "start": T("2026-12-17T10:00:00"), "end": T("2026-12-17T10:31:00"),
             "win_at": T("2026-12-17T10:20:00"), "human_ids": ["old"], "ended": "finished"}
        se = [{"visitor_id": "v1", "player_id": p, "inserted_at": "2026-12-17T10:00:01"} for p in ("old", "new")]
        line = lambda at: {"kind": "cannot_join", "ts": at, "fields": {"user": "new", "game": "A" * 12}}  # noqa: E731
        r = analysis.cannot_join_refusals([line("2026-12-17T10:10:00"), line("2026-12-17T10:25:00")], {"A" * 12: g}, [], se)
        self.assertEqual([i["class"] for i in r["items"]], ["mid_hand_lockout", "closed_game"])

    def test_a_double_tap_on_join_is_not_giving_up(self):
        ev = lambda name, at, **d: {"visitor_id": "v1", "player_id": "p1", "name": name, "inserted_at": at,  # noqa: E731
                                    "data": json.dumps(dict(d, queue="public"))}
        q = analysis.public_queue([ev("queue_join", "2026-12-17T10:00:00"), ev("queue_leave", "2026-12-17T10:00:00", waited_ms=329),
                                   ev("queue_join", "2026-12-17T10:00:02")], {}, SPAN)
        self.assertEqual((q["leaves"], q["leaves_rejoined"], q["leaves_under_10s"], q["people_left"]), (0, 1, 0, 0))

    def test_the_sign_up_time_is_not_the_confirmation_time(self):
        """2026-12-22: "12:48:02 Lshade confirmed" of an address confirmed at 14:54."""
        users = [{"username": "nora45", "email": "n***@example.com", "google": 0, "inserted_at": "2026-12-17T12:48:02",
                  "confirmed_at": "2026-12-17T14:54:10"}]
        _, report, _ = checked()
        report["traffic"]["signups"] = analysis.traffic([], {}, users, SPAN)["signups"]
        text = render.brief(report, WATCHES)
        self.assertIn("signed up 2026-12-17T12:48:02 nora45", text)
        self.assertIn("confirmed the e-mail at 2026-12-17T14:54:10", text)
        self.assertIn("e-mail confirmed at 12-17 14:54", " ".join(findings.usage(report, WATCHES)))

    def test_a_short_window_is_not_a_slow_day(self):
        base = {"min": 35, "max": 55, "more_is_good": True}
        self.assertEqual(analysis.judge(5, base, 13), "n/a (only 13 h)")
        self.assertEqual(analysis.judge(5, base, 24), "LOW")
        self.assertEqual(analysis.judge(90, base, 24), "ok (above usual)")

    def test_no_list_is_cut_in_silence(self):
        r = {"total": 9, "window": SPAN.as_dict(), "lines": [{"ts": "2026-12-17T10:00:00", "ident": "a", "msg": "m"}] * 4}
        self.assertIn("ONLY THE LAST 4 ARE SHOWN", render.logs(r))
        self.assertTrue(render.table([{"c": "x" * 500}]).splitlines()[2].endswith("\u2026"))
        self.assertEqual(render._more([1] * 9, 9), [])
        self.assertIn("+3 more", render._more([1] * 12, 9)[0])

    def test_every_label_is_explained(self):
        for word in ("closed_game", "old_link", "read_aloud", "meta_checker", "running_not_player", "mid_hand_lockout", "refused",
                     "client_error", "no_connect", "signup_error", "seat_held", "code_typed") + tuple(events.ENDINGS):
            if word != "unknown":
                self.assertTrue(findings.explain(word), word)
        line = "10:00:00.000 [error] GameController crashed with reason: :boom"
        self.assertIn("log line (FIX)", findings.explain(line)[0][0])
        self.assertEqual(findings.explain("zebra"), [])

    def test_host_clock(self):
        a, b = T("2026-12-17T10:00:00"), T("2026-12-17T10:00:08")
        self.assertEqual(integrity.host_clock(T("2026-12-17T10:00:05"), a, b)["status"], "ok")
        off = integrity.host_clock(T("2026-12-17T11:00:05"), a, b)
        self.assertEqual(off["status"], "warn")
        self.assertIn("1 h ahead: a time zone", off["what"])

    def test_sql_errors_say_what_to_do(self):
        self.assertIn("ff schema", db.hint(db.SQLError("no such column: nope")))
        self.assertTrue(any("only the last" in w for w in db.lint("SELECT 1; SELECT 2")))


class TraceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.d = tempfile.mkdtemp(prefix="ff-trace-")
        cls.w = ops_world.World()
        ops_world.lockout_in_running_game(cls.w)
        cls.source = cls.w.write(cls.d)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.d, ignore_errors=True)

    def test_kinds(self):
        from ff_lib import cli
        for what, kind in (("ABCDEF012345", ("game", "ABCDEF012345")), ("https://fortyfives.net/game/ABCDEF012345", ("game", "ABCDEF012345")),
                           ("KWPX", ("lobby", "KWPX")), ("https://fortyfives.net/play/kwpx?x=1", ("lobby", "kwpx")),
                           ("Lynn", ("visitor", "Lynn")), ("v:51253812", ("visitor", "51253812")), ("7117", ("game", "7117"))):
            self.assertEqual(cli.kind_of(what), kind)

    def test_sql_in_place(self):
        from ff_lib import cli
        self.assertEqual(cli.sql_text("SELECT 1"), "SELECT 1")
        with self.assertRaises(ValueError) as e:
            cli.sql_text("nofile.sql")
        self.assertIn("Give the query itself", str(e.exception))

    def test_a_person_by_player_id_or_name(self):
        who = self.w.people[2]
        for text, by in ((who["v"][:8], "visitor id"), (who["p"][:8], "player id"), ("Anonymous1", "name")):
            r = collect.visitor(self.source, text, SPAN)
            self.assertEqual(r["by"], by)
            self.assertTrue(r["visitors"])

    def test_a_game_reads_as_sentences(self):
        g = next(g for g in self.w.games if g["ended"] == "abandoned" and g["dur"] > 1800000)
        text = render.game(collect.game(self.source, g["name"]))
        self.assertIn("Why it ended: everyone's page was closed and the wait ran out (30:00.0)", text)
        self.assertIn("Nobody pressed Abandon", text)

    def test_a_running_game_in_an_old_copy(self):
        w = ops_world.World()
        d = tempfile.mkdtemp(prefix="ff-run-")
        try:
            g = w.games[-1]
            g["saved"] = False
            w.log = [l for l in w.log if not (g["name"] in l[1] and " ended: " in l[1])]
            text = render.game(collect.game(w.write(d), g["name"]))
        finally:
            shutil.rmtree(d, ignore_errors=True)
        self.assertIn("STILL RUNNING", text)

    def test_people(self):
        r = collect.people(self.source, SPAN)
        self.assertEqual(sum(p["games"] for p in r["people"]), r["games"])
        self.assertIn("how the games ended", render.people(r))


if __name__ == "__main__":
    unittest.main()
