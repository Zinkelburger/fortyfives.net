"""ff: read-only server and log analysis for fortyfives.net.

Pure Python 3 standard library. Modules here are also shipped to the
production host over ssh stdin (see `remote.py`), so they must run on the
host's own python3 (3.8 or later) and import nothing outside the stdlib and
this package.
"""
