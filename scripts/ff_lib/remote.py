"""Running a command on the production host in ONE ssh call, with nothing
written there.

The whole ff_lib package goes over ssh's stdin as a single Python program:
a small loader that keeps the modules' sources in memory (a meta path
finder, no files, no __pycache__: `python3 -I -B -`), then
`collect.run(HostSource(), ARGS)`. The host prints one JSON document;
every string in it has been through `sanitize.scrub_value` (emails masked,
addresses hashed) before it is printed.

Nothing is uploaded as a file (no scp, no docker cp), and the program
never reads /proc/*/cmdline.
"""
import base64
import json
import os
import subprocess
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_HOST = os.environ.get("FF_HOST", "twic-vps")
# Shipped to the host; everything the host side imports.
REMOTE_MODULES = ("__init__", "timeutil", "sanitize", "journal", "nginx", "events", "db",
                  "analysis", "integrity", "sources", "collect", "remote")

_LOADER = r'''
import base64, json, sys, zlib, importlib.abc, importlib.util
_SRC = json.loads(zlib.decompress(base64.b64decode(%(blob)r)).decode("utf-8"))

class _FF(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    def find_spec(self, name, path=None, target=None):
        if name == "ff_lib":
            return importlib.util.spec_from_loader(name, self, is_package=True)
        if name.startswith("ff_lib.") and name[7:] in _SRC:
            return importlib.util.spec_from_loader(name, self, is_package=False)
        return None
    def create_module(self, spec):
        return None
    def exec_module(self, module):
        key = "__init__" if module.__name__ == "ff_lib" else module.__name__[7:]
        module.__file__ = "<ff_lib/%%s.py>" %% key
        if key == "__init__":
            module.__path__ = []
        exec(compile(_SRC[key], "<ff_lib/%%s.py>" %% key, "exec"), module.__dict__)

sys.dont_write_bytecode = True
sys.meta_path.insert(0, _FF())
from ff_lib import remote
remote.host_main(json.loads(%(args)r))
'''


def payload(args):
    """The program sent to the host's `python3 -I -B -`."""
    sources = {}
    for name in REMOTE_MODULES:
        with open(os.path.join(HERE, name + ".py"), encoding="utf-8") as f:
            sources[name] = f.read()
    blob = base64.b64encode(zlib.compress(json.dumps(sources).encode("utf-8"), 9)).decode("ascii")
    return _LOADER % {"blob": blob, "args": json.dumps(args)}


def to_json(value):
    def default(o):
        if hasattr(o, "isoformat"):
            from ff_lib import timeutil
            try:
                return timeutil.iso_z(o)
            except (AttributeError, TypeError, ValueError):
                return o.isoformat()
        if isinstance(o, (set, frozenset)):
            return sorted(o)
        if isinstance(o, bytes):
            return o.hex()
        return str(o)
    return json.dumps(value, default=default, separators=(",", ":"))


def host_main(args):
    """Runs on the host: one command, one JSON document on stdout."""
    import sys
    from ff_lib import collect, sanitize, sources
    src = sources.HostSource()
    try:
        result = collect.run(src, args)
        out = {"ok": True, "result": result}
    except Exception as e:  # reported to the laptop, not raised
        import traceback
        out = {"ok": False, "error": "%s: %s" % (type(e).__name__, e),
               "trace": traceback.format_exc()[-2000:]}
    text = to_json(out)
    # Last line of defence: every string through the scrubber again.
    clean = sanitize.scrub_value(json.loads(text), src.hasher)
    sys.stdout.write(json.dumps(clean, separators=(",", ":")))
    sys.stdout.flush()


class RemoteError(Exception):
    pass


def ssh_command(host):
    return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "-C", host, "python3 -I -B -"]


def run(args, host=None, timeout=600):
    """Runs `args` on the host over one ssh call; the command's result."""
    program = payload(args)
    try:
        p = subprocess.run(ssh_command(host or DEFAULT_HOST), input=program.encode("utf-8"),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise RemoteError("ssh %s timed out after %ds" % (host or DEFAULT_HOST, timeout))
    if p.returncode != 0 and not p.stdout:
        raise RemoteError("ssh %s failed (exit %d): %s" % (host or DEFAULT_HOST, p.returncode,
                                                           p.stderr.decode("utf-8", "replace").strip()[-800:]))
    try:
        out = json.loads(p.stdout.decode("utf-8", "replace"))
    except ValueError:
        raise RemoteError("unreadable answer from the host: %s %s" % (
            p.stdout.decode("utf-8", "replace")[:300], p.stderr.decode("utf-8", "replace")[-500:]))
    if not out.get("ok"):
        kind, _, said = (out.get("error") or "").partition(": ")
        if kind in ("ValueError", "SQLError"):  # about what was asked, not a fault of ff
            raise RemoteError(said)
        raise RemoteError("on the host: %s\n%s" % (out.get("error"), out.get("trace", "")))
    return out["result"]


def bigman_brief(host=None, as_json=False, agent=False, timeout=90):
    """The host's own `bigman brief`: its page and exit status (0 no findings,
    1 findings to review, 2 incomplete). It masks addresses itself. `agent`
    lets the host's usage log tell an AI agent's visit from the owner's."""
    host = host or DEFAULT_HOST
    # The host stops it too, so nothing is left there if this end goes away.
    command = "%stimeout -k 5 60 bigman brief%s" % ("env CLAUDECODE=1 " if agent else "",
                                                    " --json" if as_json else "")
    try:
        p = subprocess.run(ssh_command(host)[:-1] + [command], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise RemoteError("ssh %s timed out after %ds" % (host, timeout))
    text = p.stdout.decode("utf-8", "replace")
    if p.returncode not in (0, 1, 2) or not text.strip():
        raise RemoteError("bigman brief on %s failed (exit %d): %s" % (
            host, p.returncode, p.stderr.decode("utf-8", "replace").strip()[-800:]))
    return text, p.returncode


def run_local(args, source):
    """The same command against local copies, through the same JSON round
    trip (so local and remote results look alike)."""
    from ff_lib import collect
    return json.loads(to_json(collect.run(source, args)))
