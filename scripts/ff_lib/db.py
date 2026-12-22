"""Read-only SQLite, locally (Python's sqlite3) or in the live container
(its sqlite3 CLI through `docker exec`).

Read-only by construction, both ways:

* the database is opened as `file:<path>?mode=ro`;
* `PRAGMA query_only=1` runs before anything else;
* in the container, the CLI runs with `-safe` (no .shell/.system/.output/
  .import/.backup, no ATTACH, no writefile()) and dot-commands from a
  query are refused before it is sent;
* locally, an authorizer refuses ATTACH, DETACH and every write.

Blobs are read with `hex(col)` in the SQL so both ways return text.
"""
import json
import re
import sqlite3
import subprocess

SPLIT = "__FF_SPLIT_7c1e__"
_PARAM = re.compile(r"(?<![:\w]):([A-Za-z_]\w*)")


class SQLError(Exception):
    pass


def literal(value):
    """A value as an SQL literal."""
    if value is None:
        return "NULL"
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, (list, tuple, set)):
        items = list(value)
        return "(" + (", ".join(literal(v) for v in items) if items else "NULL") + ")"
    s = str(value).replace("\x00", "")
    return "'" + s.replace("'", "''") + "'"


def bind(sql, params=None):
    """`sql` with each `:name` that `params` has replaced by its literal.
    Text inside quotes is left alone."""
    if not params:
        return sql
    out = []
    pos = 0
    # Split on quoted strings so '%H:%M' and the like are never touched.
    for m in re.finditer(r"'(?:[^']|'')*'", sql):
        out.append(_bind_plain(sql[pos:m.start()], params))
        out.append(m.group(0))
        pos = m.end()
    out.append(_bind_plain(sql[pos:], params))
    return "".join(out)


def _bind_plain(chunk, params):
    def repl(m):
        name = m.group(1)
        if name in params:
            return literal(params[name])
        return m.group(0)
    return _PARAM.sub(repl, chunk)


def check_user_sql(sql):
    """Refuse what a read-only query never needs: dot-commands (the CLI's
    file and shell commands) and ATTACH/DETACH. Returns the SQL."""
    for line in sql.splitlines():
        if line.lstrip().startswith("."):
            raise SQLError("dot-commands are not allowed: %r" % line.strip()[:60])
    if re.search(r"\b(ATTACH|DETACH)\b", _strip_strings(sql), re.I):
        raise SQLError("ATTACH/DETACH are not allowed")
    return sql


def _strip_strings(sql):
    return re.sub(r"'(?:[^']|'')*'", "''", sql)


_SPACE_TS = re.compile(r"'\d{4}-\d\d-\d\d \d\d:\d\d")


def hint(error):
    """What to do about an SQL error, for a reader who does not know the
    tables; "" when there is nothing useful to add."""
    e = str(error)
    if "no such column" in e or "no such table" in e:
        return "\nThe tables and columns: scripts/ff schema. What they mean: docs/ops/README.md"
    if "readonly" in e or "not authorized" in e:
        return "\nff sql only reads: SELECT."
    return ""


def lint(sql):
    """Warnings about queries that silently return nothing: the app stores
    times as `2026-12-17T19:33:33`, so a bound with a space or a
    datetime() result (which has a space) compares wrong."""
    warnings = []
    low = sql.lower()
    if "inserted_at" in low or "confirmed_at" in low or "last_used_at" in low:
        if _SPACE_TS.search(sql):
            warnings.append("a timestamp literal uses a space; stored times use a T "
                            "(e.g. '2026-12-17T19:33:33'), so this comparison is wrong")
        if re.search(r"\bdatetime\s*\(", low):
            warnings.append("datetime() returns 'YYYY-MM-DD HH:MM:SS' with a space; compare with "
                            "strftime('%Y-%m-%dT%H:%M:%S', ...) instead")
    if len([x for x in _split_statements(sql) if x.strip()]) > 1:
        warnings.append("several statements: only the last one's rows are printed")
    if "site_events" in low and warnings and "T" not in "".join(_SPACE_TS.findall(sql)) and "time" in warnings[0]:
        warnings.append("site_events.inserted_at joins with a space-separated time return 0 rows")
    return warnings


_WRITE_ACTIONS = set(getattr(sqlite3, n) for n in (
    "SQLITE_ATTACH", "SQLITE_DETACH", "SQLITE_INSERT", "SQLITE_UPDATE", "SQLITE_DELETE",
    "SQLITE_CREATE_TABLE", "SQLITE_CREATE_INDEX", "SQLITE_CREATE_TRIGGER", "SQLITE_CREATE_VIEW",
    "SQLITE_DROP_TABLE", "SQLITE_DROP_INDEX", "SQLITE_DROP_TRIGGER", "SQLITE_DROP_VIEW",
    "SQLITE_ALTER_TABLE", "SQLITE_REINDEX", "SQLITE_ANALYZE", "SQLITE_CREATE_TEMP_TABLE",
    "SQLITE_CREATE_TEMP_INDEX", "SQLITE_CREATE_TEMP_TRIGGER", "SQLITE_CREATE_TEMP_VIEW",
    "SQLITE_DROP_TEMP_TABLE", "SQLITE_DROP_TEMP_INDEX", "SQLITE_DROP_TEMP_TRIGGER",
    "SQLITE_DROP_TEMP_VIEW", "SQLITE_CREATE_VTABLE", "SQLITE_DROP_VTABLE", "SQLITE_SAVEPOINT",
    "SQLITE_TRANSACTION") if hasattr(sqlite3, n))
_PRAGMA = getattr(sqlite3, "SQLITE_PRAGMA", 19)
_READ_PRAGMAS = {"query_only", "table_info", "table_xinfo", "index_list", "index_info",
                 "foreign_key_list", "integrity_check", "quick_check", "page_count",
                 "page_size", "freelist_count", "user_version", "schema_version", "journal_mode",
                 "compile_options", "database_list", "function_list", "pragma_list", "table_list"}
_SETTER_PRAGMAS = {"journal_mode", "user_version", "schema_version", "page_size"}


def _authorizer(action, arg1, arg2, dbname, source):
    if action in _WRITE_ACTIONS:
        return sqlite3.SQLITE_DENY
    if action == _PRAGMA:
        name = (arg1 or "").lower()
        if name == "query_only" and arg2 not in (None, "1", "on", "true", "yes"):
            return sqlite3.SQLITE_DENY
        if name not in _READ_PRAGMAS:
            return sqlite3.SQLITE_DENY
        if name in _SETTER_PRAGMAS and arg2 is not None:
            return sqlite3.SQLITE_DENY
    return sqlite3.SQLITE_OK


class LocalDB(object):
    """A database file on this machine, read-only."""

    def __init__(self, path, immutable=True):
        from urllib.parse import quote
        self.path = path
        # A restored copy never changes under us: immutable=1 also keeps
        # SQLite from making -wal/-shm files beside a WAL-mode copy.
        uri = "file:%s?mode=ro%s" % (quote(path), "&immutable=1" if immutable else "")
        self.conn = sqlite3.connect(uri, uri=True)
        self.conn.execute("PRAGMA query_only=1")
        self.conn.set_authorizer(_authorizer)
        self.conn.row_factory = sqlite3.Row

    def query(self, sql, params=None):
        try:
            cur = self.conn.execute(bind(sql, params))
        except sqlite3.Error as e:
            raise SQLError(str(e))
        rows = []
        for r in cur.fetchall():
            d = {}
            for k in r.keys():
                v = r[k]
                d[k] = v.hex() if isinstance(v, (bytes, bytearray, memoryview)) else v
            rows.append(d)
        return rows

    def query_many(self, items):
        return [self.query(sql, params) for sql, params in items]

    def script(self, sql):
        """A user's query (one or more statements): the last statement's rows."""
        check_user_sql(sql)
        statements = [s for s in _split_statements(sql) if s.strip()]
        rows = []
        for s in statements:
            rows = self.query(s)
        return rows


def _split_statements(sql):
    out, buf, quote = [], [], False
    for ch in sql:
        if ch == "'":
            quote = not quote
        if ch == ";" and not quote:
            out.append("".join(buf))
            buf = []
        else:
            buf.append(ch)
    out.append("".join(buf))
    return out


def container_command(container, runner="docker"):
    """The command that runs the container's sqlite3 read-only. $DATABASE_PATH
    is the container's own (expanded by its sh)."""
    return [runner, "exec", "-i", container, "sh", "-c",
            'exec sqlite3 -safe -json "file:$DATABASE_PATH?mode=ro"']


def container_script(statements):
    """The CLI input for several statements, each output split by a marker."""
    lines = ["PRAGMA query_only=1;", ".timeout 10000"]
    for i, sql in enumerate(statements):
        check_user_sql(sql)
        body = sql.strip().rstrip(";")
        lines.append(body + ";")
        lines.append(".print " + SPLIT)
    return "\n".join(lines) + "\n"


def parse_container_output(text, n):
    """The rows of each of `n` statements from the CLI's -json output."""
    parts = text.split(SPLIT)
    if len(parts) < n:
        raise SQLError("sqlite3 output had %d parts, expected %d" % (len(parts) - 1, n))
    out = []
    for chunk in parts[:n]:
        chunk = chunk.strip()
        if not chunk:
            out.append([])
            continue
        # One statement may print several arrays (a multi-statement user
        # query); the last one is its result.
        arrays = _json_arrays(chunk)
        out.append(arrays[-1] if arrays else [])
    return out


def _json_arrays(chunk):
    dec = json.JSONDecoder()
    pos, arrays = 0, []
    while pos < len(chunk):
        while pos < len(chunk) and chunk[pos].isspace():
            pos += 1
        if pos >= len(chunk):
            break
        try:
            value, pos = dec.raw_decode(chunk, pos)
        except ValueError:
            raise SQLError("unreadable sqlite3 output: %s" % chunk[pos:pos + 200])
        if isinstance(value, list):
            arrays.append(value)
    return arrays


class ContainerDB(object):
    """The live slot's database, through its container's sqlite3 CLI."""

    def __init__(self, container, runner="docker", timeout=300):
        self.container = container
        self.runner = runner
        self.timeout = timeout

    def query_many(self, items):
        statements = [bind(sql, params) for sql, params in items]
        script = container_script(statements)
        p = subprocess.run(container_command(self.container, self.runner), input=script.encode("utf-8"),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=self.timeout)
        err = p.stderr.decode("utf-8", "replace").strip()
        if p.returncode != 0 or err:
            raise SQLError("sqlite3 in %s: %s" % (self.container, err or "exit %d" % p.returncode))
        return parse_container_output(p.stdout.decode("utf-8", "replace"), len(statements))

    def query(self, sql, params=None):
        return self.query_many([(sql, params)])[0]

    def script(self, sql):
        check_user_sql(sql)
        return self.query_many([(sql, None)])[0]
