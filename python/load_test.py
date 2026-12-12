"""Capacity test: scripted players against a local copy of the site.

Each player loads /play, joins the public queue over the LiveView socket,
adds three bots (--mode solo) or waits for three more players (--mode
four), follows the redirect to the game and sits at the table: it reads
every diff and sends a batch of taps every 30 s, as the table's tap log
does. It never plays a card, so after 30 s a bot plays its seat at
bot speed, which is more moves a second than people make. When its game
ends it queues again.

Run the image under test with the production box's 4 CPUs and 8 GB:

  podman run -d --name ff-load --cpus 4 --memory 8g \
    --ulimit nofile=65536:65536 -p 127.0.0.1:4020:4000 -v ff-load-data:/data:U \
    -e DATABASE_PATH=/data/load.db -e SECRET_KEY_BASE=$(openssl rand -hex 48) \
    -e PHX_SERVER=true -e AWS_ACCESS_KEY_ID=x -e AWS_SECRET_ACCESS_KEY=x \
    -e GOOGLE_CLIENT_ID=x -e GOOGLE_CLIENT_SECRET=x <image>
  python python/load_test.py --mode solo --steps 300,600

The script lifts the server's caps first (game, seated-player and bot caps,
and the 5 minutes an all-bot table is allowed), gives every player its own
address so the per-network limits do not apply, and prints one JSON line per
step: CPU cores used by the container, memory, and how long tap batches
(`chunk_ms`) and a no-op click took to be answered. `prod_cores` restates the
CPU in production-core seconds, from a short benchmark run during the step
(PROD_BENCH_MS is the same benchmark on the production box). Needs the
`websockets` package. Never point it at production.

Since commit 4a4c81d a person alone with three bots is paused after 2
minutes instead of a bot playing their seat, so on images after v2.0.1.42
use --mode four. Results and how to read them: docs/capacity.md.

Past about 600 players one process cannot keep up: run several with
different --offset, the first as above and the rest with --secondary, and
--timed so their measuring windows stay together. --ssh HOST reads the
container through `ssh HOST docker exec` when the copy under test runs on
another machine and --url names ssh tunnels to it (several, comma
separated). --engine docker is for clients running on that machine
itself, beside the container. docs/capacity.md has the whole recipe and
what it costs the machine.
"""
import argparse
import asyncio
import json
import random
import re
import shlex
import string
import subprocess
import time
import urllib.request

import websockets

HOST = "fortyfives.net"
MAIN = re.compile(
    r'<div id="(phx-[^"]+)" data-phx-main data-phx-session="([^"]+)" data-phx-static="([^"]+)"'
)
CSRF = re.compile(r'<meta name="csrf-token" content="([^"]+)"')

stats = {
    "diffs": 0,
    "bytes_in": 0,
    "chunks": 0,
    "chunk_ms": [],
    "probe_ms": [],
    "errors": 0,
    "games_started": 0,
    "games_ended": 0,
    "seated": 0,
    "refused": 0,
}
join_lock = None
ARGS = None


def base_url(ip):
    """--url may name several ways in (ssh tunnels to one server); a player
    keeps to one of them."""
    urls = ARGS.url.split(",")
    return urls[sum(int(part) for part in ip.split(".")) % len(urls)]


def fetch(path, ip, cookie):
    req = urllib.request.Request(base_url(ip) + path)
    req.add_header("Host", HOST)
    req.add_header("X-Forwarded-Proto", "https")
    req.add_header("X-Forwarded-For", ip)
    if ARGS.country:
        # Production logs the taps only of visitors Cloudflare places
        # outside Europe; with no CF-IPCountry header a player is
        # "untracked" and every batch is dropped unread
        # (Website45sV3Web.TrackingRegion).
        req.add_header("CF-IPCountry", ARGS.country)
    if cookie:
        req.add_header("Cookie", cookie)
    with urllib.request.urlopen(req, timeout=60) as res:
        body = res.read().decode()
        cookies = dict(cookie_pair(c) for c in (cookie or "").split("; ") if c)
        for header in res.headers.get_all("Set-Cookie") or []:
            name, value = cookie_pair(header.split(";")[0])
            cookies[name] = value
        return body, "; ".join(f"{k}={v}" for k, v in cookies.items()), res.url


def cookie_pair(text):
    name, _, value = text.partition("=")
    return name.strip(), value


def taps_payload():
    # What a table's page sends every 30 s in which its player tapped: here
    # nine taps, about 2 KB, which is more taps than people make. (Until
    # 2026-12-11 the page sent a film of itself, about 28 KB every 10 s;
    # `--film` sends batches of that size to a server built before then.)
    now = int(time.time() * 1000)
    taps = [
        {"ts": now - 3000 * i, "el": "button#card-button-5_hearts.card-button",
         "phx": None, "card": "5_hearts", "text": "", "dead": False, "phase": "Playing",
         "turn": True, "auto": False, "paused": False,
         "x": random.randint(0, 1279), "y": random.randint(0, 799)}
        for i in range(9)
    ]
    return {"taps": taps, "now": now, "device": "desktop", "w": 1280, "h": 800}


def film_payload(seq):
    events = []
    now = int(time.time() * 1000)
    for i in range(60):
        noise = "".join(random.choices(string.ascii_letters, k=70))
        events.append(
            {
                "type": 3,
                "timestamp": now + i,
                "data": {
                    "source": 0,
                    "adds": [{"parentId": 100 + i, "node": {"type": 2, "tagName": "div",
                              "attributes": {"class": "card-button player-hand table seat " * 4,
                                             "style": "transform: translate(12px, 40px)"},
                              "childNodes": [], "id": 2000 + i}, "x": noise}],
                    "texts": [], "attributes": [], "removes": [],
                },
            }
        )
    payload = {"seq": seq, "data": json.dumps(events), "clicks": [], "now": now}
    if seq == 0:
        payload.update({"device": "desktop", "w": 1280, "h": 800})
    return payload


class View:
    """One LiveView page: an HTTP load, then a socket joined to it."""

    def __init__(self, ip, cookie):
        self.ip, self.cookie = ip, cookie
        self.ws = None
        self.ref = 0
        self.topic = None
        self.pending = []

    async def open(self, path):
        body, self.cookie, final = await asyncio.to_thread(fetch, path, self.ip, self.cookie)
        main = MAIN.search(body)
        if not main:
            raise RuntimeError(f"no live view at {path} (landed on {final})")
        self.path = "/" + final.split("/", 3)[3] if final.count("/") >= 3 else path
        view_id, session, static = main.groups()
        csrf = CSRF.search(body).group(1)
        ws_url = f"ws://{HOST}/live/websocket?_csrf_token={csrf}&vsn=2.0.0"
        target = base_url(self.ip).split("//")[1]
        self.ws = await websockets.connect(
            ws_url,
            host=target.split(":")[0],
            port=int(target.split(":")[1]),
            additional_headers={
                "Origin": f"https://{HOST}",
                "Cookie": self.cookie,
                "X-Forwarded-For": self.ip,
                "X-Forwarded-Proto": "https",
            },
            max_size=None,
            open_timeout=60,
            ping_interval=None,
        )
        self.topic = f"lv:{view_id}"
        reply = await self.call(
            "phx_join",
            {
                "url": f"https://{HOST}{self.path}",
                "params": {"_csrf_token": csrf, "_mounts": 0, "_mount_attempts": 0},
                "session": session,
                "static": static,
                "sticky": False,
            },
        )
        if reply.get("status") != "ok":
            raise RuntimeError(f"join refused: {str(reply)[:200]}")
        return self

    async def send(self, event, payload):
        self.ref += 1
        ref = str(self.ref)
        await self.ws.send(json.dumps(["1", ref, self.topic, event, payload]))
        return ref

    async def call(self, event, payload, timeout=60):
        """Sends and reads until the reply; returns it. Messages that arrive
        meanwhile are kept in `pending`."""
        ref = await self.send(event, payload)
        deadline = time.monotonic() + timeout
        while True:
            raw = await asyncio.wait_for(self.ws.recv(), deadline - time.monotonic())
            msg = json.loads(raw)
            if msg[3] == "phx_reply" and msg[1] == ref:
                return msg[4]
            self.pending.append(msg)

    async def click(self, event, value=None):
        return await self.call("event", {"type": "click", "event": event, "value": value or {}})

    async def close(self):
        if self.ws:
            try:
                await self.ws.close()
            except Exception:
                pass


def redirect_of(msg):
    if msg[3] in ("redirect", "live_redirect"):
        return msg[4].get("to")
    if msg[3] == "phx_reply":
        response = msg[4].get("response") or {}
        for key in ("redirect", "live_redirect"):
            if isinstance(response, dict) and key in response:
                return response[key].get("to")
    return None


async def seat(ip, cookie):
    """Queues the player and returns (cookie, game path)."""
    view = await View(ip, cookie).open("/play")
    try:
        async with join_lock:
            reply = await view.click("join")
            target = redirect_of(["", "", "", "phx_reply", reply])
            if ARGS.mode == "solo" and not target:
                for _ in range(3):
                    reply = await view.click("request_bot")
                    target = redirect_of(["", "", "", "phx_reply", reply])
                    if target:
                        break
            for msg in view.pending:
                target = target or redirect_of(msg)
            deadline = time.monotonic() + (20 if ARGS.mode == "solo" else 600)
            while not target and ARGS.mode == "solo":
                msg = json.loads(await asyncio.wait_for(view.ws.recv(), deadline - time.monotonic()))
                target = redirect_of(msg)
        last_beat = time.monotonic()
        while not target:
            try:
                msg = json.loads(await asyncio.wait_for(view.ws.recv(), 20))
                target = redirect_of(msg)
            except asyncio.TimeoutError:
                pass
            if time.monotonic() - last_beat > 25:
                await view.ws.send(json.dumps([None, "hb", "phoenix", "heartbeat", {}]))
                last_beat = time.monotonic()
        return view.cookie, target
    finally:
        await view.close()


async def play(ip, cookie, path):
    view = await View(ip, cookie).open(path)
    stats["seated"] += 1
    sent = {}
    seq = 0
    next_chunk = time.monotonic() + random.uniform(0, 10 if ARGS.film else 30) if ARGS.chunks else float("inf")
    next_probe = time.monotonic() + random.uniform(5, 30)
    next_beat = time.monotonic() + 25
    try:
        while True:
            now = time.monotonic()
            if now >= next_chunk:
                batch = (
                    {"type": "hook", "event": "replay_chunk", "value": film_payload(seq)}
                    if ARGS.film
                    else {"type": "hook", "event": "taps", "value": taps_payload()}
                )
                ref = await view.send("event", batch)
                sent[ref] = ("chunk", now)
                seq += 1
                next_chunk = now + (10 if ARGS.film else 30)
            if now >= next_probe:
                ref = await view.send(
                    "event", {"type": "click", "event": "close_game_dialog", "value": {}}
                )
                sent[ref] = ("probe", now)
                next_probe = now + 30
            if now >= next_beat:
                await view.ws.send(json.dumps([None, "hb", "phoenix", "heartbeat", {}]))
                next_beat = now + 25
            wait = max(0.01, min(next_chunk, next_probe, next_beat) - time.monotonic())
            try:
                raw = await asyncio.wait_for(view.ws.recv(), wait)
            except asyncio.TimeoutError:
                continue
            stats["bytes_in"] += len(raw)
            msg = json.loads(raw)
            if msg[3] == "diff":
                stats["diffs"] += 1
            elif msg[3] == "phx_reply" and msg[1] in sent:
                kind, at = sent.pop(msg[1])
                ms = (time.monotonic() - at) * 1000
                if kind == "chunk":
                    stats["chunks"] += 1
                    stats["chunk_ms"].append(ms)
                else:
                    stats["probe_ms"].append(ms)
                if redirect_of(msg):
                    return
            elif msg[3] in ("phx_error", "phx_close") or redirect_of(msg):
                return
    finally:
        stats["seated"] -= 1
        stats["games_ended"] += 1
        await view.close()


async def player(n):
    ip = f"11.{(n >> 16) & 255}.{(n >> 8) & 255}.{n & 255}"
    cookie = None
    while True:
        try:
            cookie, path = await seat(ip, cookie)
            if not path or not path.startswith("/game/"):
                stats["refused"] += 1
                await asyncio.sleep(5)
                continue
            stats["games_started"] += 1
            await play(ip, cookie, path)
        except asyncio.CancelledError:
            raise
        except Exception as error:  # noqa: BLE001
            stats["errors"] += 1
            if stats["errors"] <= 15:
                print(f"  player {n}: {type(error).__name__}: {str(error)[:160]}", flush=True)
            await asyncio.sleep(random.uniform(2, 6))


def in_container(args, container=None, timeout=120):
    """Runs a command in the server's container: podman here, or docker on
    the host named by --ssh."""
    command = ["exec", container or ARGS.container, *args]
    if ARGS.ssh:
        command = ["ssh", ARGS.ssh, " ".join(shlex.quote(a) for a in ["docker", *command])]
    else:
        command = [ARGS.engine, *command]
    out = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    return (out.stdout + out.stderr).strip()


def rpc(code, container=None):
    return in_container(["bin/website_45s_v3", "rpc", code], container)


def cpu_usec():
    out = in_container(["cat", "/sys/fs/cgroup/cpu.stat"], timeout=30)
    return int(re.search(r"usage_usec (\d+)", out).group(1))


# What every run needs out of the way: the day's budgets, the bot pool and
# the 5 minutes an all-bot table is allowed.
LIFT_BUDGETS = """
Application.put_env(:website_45s_v3, :max_concurrent_games, 100_000)
Application.put_env(:website_45s_v3, :game_timings, all_bot_timeout: 3_600_000)
analytics = Application.get_env(:website_45s_v3, Website45sV3.Analytics, [])
Application.put_env(:website_45s_v3, Website45sV3.Analytics, Keyword.merge(analytics, replay_daily_bytes: 1_000_000_000_000, site_event_daily_rows: 1_000_000_000))
:sys.replace_state(Website45sV3.Game.BotSupervisor, fn s -> %{s | max_children: :infinity} end)
"""

# --limits lifted: nothing refuses a game or stops a tap log, to find
# where the machine gives way. Since 2026-12-11 the image limits itself by
# the machine's CPU and memory (Website45sV3.Load); this puts it on a seat
# count nobody reaches.
LIFT_CAPS = LIFT_BUDGETS + """
Application.put_env(:website_45s_v3, :max_seated_players, 100_000)
if Code.ensure_loaded?(Website45sV3.Load), do: Website45sV3.Load.configure(source: :seats)
IO.puts("caps lifted")
"""

# --limits machine: the image's own limits stay, to see them work. The
# site limits nothing under 50 seated, so the figure is left alone.
KEEP_LIMITS = LIFT_BUDGETS + """
IO.puts("budgets lifted, limits by " <> inspect(Website45sV3.Load.reading()))
"""

SNAPSHOT = """
m = :erlang.memory()
repo = Process.whereis(Website45sV3.Repo)
IO.puts(Jason.encode!(%{
  games: DynamicSupervisor.count_children(Website45sV3.Game.GameSupervisor).active,
  bots: DynamicSupervisor.count_children(Website45sV3.Game.BotSupervisor).active,
  procs: :erlang.system_info(:process_count),
  ports: :erlang.system_info(:port_count),
  total_mb: div(m[:total], 1048576),
  proc_mb: div(m[:processes], 1048576),
  bin_mb: div(m[:binary], 1048576),
  ets_mb: div(m[:ets], 1048576),
  runq: :erlang.statistics(:total_run_queue_lengths_all),
  sched_util: (try do
    {:total, u, _} = List.keyfind(:scheduler.utilization(2), :total, 0)
    Float.round(u * :erlang.system_info(:schedulers_online), 2)
  rescue _ -> nil catch _, _ -> nil end),
  queue_starter_q: elem(Process.info(Process.whereis(Website45sV3.Game.QueueStarter), :message_queue_len), 1),
  writer_q: (case Process.whereis(Website45sV3.Analytics.Writer) do
    nil -> nil
    pid -> elem(Process.info(pid, :message_queue_len), 1) + :sys.get_state(pid).count
  end),
  load: (if Code.ensure_loaded?(Website45sV3.Load) do
    Map.new(Website45sV3.Load.reading(), fn {k, v} -> {k, if(is_float(v), do: Float.round(v, 2), else: v)} end)
  end),
  recording: (cond do
    function_exported?(Website45sV3.Analytics, :log_taps?, 0) -> Website45sV3.Analytics.log_taps?()
    function_exported?(Website45sV3.Analytics, :record_replays?, 0) -> Website45sV3.Analytics.record_replays?()
    true -> nil
  end)
}))
"""


BENCH = """
data = Jason.encode!(for i <- 1..400, do: %{"type" => 3, "timestamp" => i, "data" => %{"x" => String.duplicate("card-button seat ", 8), "n" => Integer.to_string(i * 7919)}})
run = fn -> {t, _} = :timer.tc(fn -> :lists.foreach(fn _ -> Jason.encode!(Jason.decode!(data)) end, :lists.seq(1, 150)) end); div(t, 1000) end
IO.puts(Jason.encode!(for _ <- 1..4, do: run.()))
"""

# The same benchmark on the production box (2026-12-02, idle): 357-413 ms.
PROD_BENCH_MS = 383


def bench():
    try:
        return sorted(json.loads(rpc(BENCH, ARGS.bench_container).splitlines()[-1]))
    except Exception:
        return []


def pct(values, p):
    if not values:
        return 0
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * p))]


async def measure(label, seconds):
    for key in ("chunk_ms", "probe_ms"):
        stats[key] = []
    d0, c0, b0, t0 = stats["diffs"], stats["chunks"], stats["bytes_in"], time.monotonic()
    u0, p0 = await asyncio.to_thread(cpu_usec), time.process_time()
    await asyncio.sleep(seconds)
    dt = time.monotonic() - t0
    cores = (await asyncio.to_thread(cpu_usec) - u0) / 1e6 / dt
    client_cores = (time.process_time() - p0) / dt
    # Core speed while loaded (the laptop's clock rises with load), so CPU
    # time can be restated in production-core seconds.
    # A secondary process (one of several clients on one server) only
    # reports what its own players saw: every `rpc` starts a node in the
    # container, which would land in another client's CPU window.
    skip_bench = ARGS.secondary or ARGS.bench_container == "none"
    times = [] if skip_bench else await asyncio.to_thread(bench)
    bench_ms = times[len(times) // 2] if times else 0
    snap, mem = {}, ""
    if not ARGS.secondary:
        snap = await asyncio.to_thread(rpc, SNAPSHOT)
        try:
            snap = json.loads(snap.splitlines()[-1])
        except Exception:
            snap = {"raw": snap[:300]}
        mem = await asyncio.to_thread(in_container, ["cat", "/sys/fs/cgroup/memory.current"])
        mem = f"{int(mem) // 1048576} MB" if mem.isdigit() else mem[:80]
    row = {
        "step": label,
        "seated": stats["seated"],
        "cores": round(cores, 2),
        "bench_ms": bench_ms,
        "prod_cores": round(cores * PROD_BENCH_MS / bench_ms, 2) if bench_ms else None,
        "client_cores": round(client_cores, 2),
        "container_mem": mem,
        "diffs_per_s": round((stats["diffs"] - d0) / dt),
        "kb_in_per_s": round((stats["bytes_in"] - b0) / dt / 1024),
        "chunks_per_s": round((stats["chunks"] - c0) / dt, 1),
        "chunk_ms_p50": round(pct(stats["chunk_ms"], 0.5)),
        "chunk_ms_p95": round(pct(stats["chunk_ms"], 0.95)),
        "chunk_ms_max": round(max(stats["chunk_ms"] or [0])),
        "probe_ms_p50": round(pct(stats["probe_ms"], 0.5)),
        "probe_ms_p95": round(pct(stats["probe_ms"], 0.95)),
        "probe_ms_max": round(max(stats["probe_ms"] or [0])),
        "errors": stats["errors"],
        "refused": stats["refused"],
        **snap,
    }
    print(json.dumps(row), flush=True)


async def main():
    global join_lock
    join_lock = asyncio.Lock()
    per_game = 1 if ARGS.mode == "solo" else 4
    steps = [int(s) for s in ARGS.steps.split(",")]
    tasks = []
    if not ARGS.secondary:
        lift = LIFT_CAPS if ARGS.limits == "lifted" else KEEP_LIMITS
        print("# " + await asyncio.to_thread(rpc, lift), flush=True)
    await measure("idle", 10)
    for games in steps:
        want = games * per_game
        t0 = time.monotonic()
        while len(tasks) < want:
            tasks.append(asyncio.create_task(player(len(tasks) + ARGS.offset)))
            await asyncio.sleep(ARGS.spawn_gap)
        # --timed: every client process waits the same time, so their
        # measuring windows stay together whatever each one's players met.
        while (ARGS.timed or stats["seated"] < want * 0.97) and time.monotonic() - t0 < ARGS.ramp_timeout:
            await asyncio.sleep(1)
        print(f"# {games} games asked, {stats['seated']} seated after {time.monotonic() - t0:.0f}s", flush=True)
        await asyncio.sleep(ARGS.settle)
        await measure(str(games), ARGS.measure)
    for task in tasks:
        task.cancel()
    await asyncio.gather(*tasks, return_exceptions=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://127.0.0.1:4020")
    parser.add_argument("--container", default="ff-load")
    parser.add_argument("--mode", choices=["solo", "four"], default="solo")
    parser.add_argument("--steps", default="50,100")
    parser.add_argument("--settle", type=float, default=40)
    parser.add_argument("--measure", type=float, default=60)
    parser.add_argument("--spawn-gap", type=float, default=0.01)
    parser.add_argument("--ramp-timeout", type=float, default=300)
    parser.add_argument("--offset", type=int, default=1)
    parser.add_argument("--limits", choices=["lifted", "machine"], default="lifted",
                        help="machine: leave the image's own limits on (CPU and memory)")
    parser.add_argument("--chunks", type=int, default=1, help="0: no tap batches")
    parser.add_argument("--film", action="store_true",
                        help="send the 28 KB recording batches of a server from before "
                             "2026-12-11 instead of tap batches")
    parser.add_argument("--bench-container", default=None,
                        help="run the core-speed benchmark in this container (an idle copy "
                             "of the image) instead of the loaded one; 'none' skips it")
    parser.add_argument("--timed", action="store_true",
                        help="give every step exactly --ramp-timeout to seat its players")
    parser.add_argument("--country", default="US",
                        help="CF-IPCountry sent with each page load; '' for a visitor "
                             "whose taps the site does not log (as from Europe)")
    parser.add_argument("--ssh", default=None,
                        help="the server's container runs under docker on this ssh host "
                             "(reach its port through an ssh tunnel given as --url)")
    parser.add_argument("--engine", default="podman",
                        help="docker when the script runs on the machine whose docker "
                             "runs the container (the clients on the box itself)")
    parser.add_argument("--secondary", action="store_true",
                        help="one of several client processes: no caps, benchmark or snapshot")
    ARGS = parser.parse_args()
    asyncio.run(main())
