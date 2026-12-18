"""Hiding visitors' addresses and emails, and naming who an address is.

Runs where the raw data is (on the host inside the ssh pipeline, or on the
laptop while indexing the journal backups), so a raw client IP or a raw
email never reaches ff's output.

* An IP becomes `ip:` and 10 hex characters: an HMAC with a key that never
  leaves the machine doing the hashing (the host's /etc/machine-id and the
  UTC day, or a random key kept in ~/.cache/fortyfives on the laptop). The
  same address gives the same hash for the whole day on one machine, so
  hits can be grouped, but the hash cannot be reversed by trying all 2^32
  IPv4 addresses without the key.
* An email becomes `a***@domain`.
* An address is classed: `meta_as32934` (Meta's network, the link
  checker), `google_read_aloud`, `bot_ua`, `scanner`, or `other`.
"""
import hashlib
import hmac
import ipaddress
import re

# The routes AS32934 (Meta) announces, copied from
# lib/website_45s_v3/link_checkers.ex (@meta, read 2026-12-14); a test
# keeps the two the same.
META_CIDRS = (
    "31.13.24.0/21 31.13.64.0/18 45.64.40.0/22 57.141.0.0/19 57.141.32.0/22 "
    "57.144.0.0/14 66.220.144.0/20 69.63.176.0/20 69.171.224.0/19 "
    "74.119.76.0/22 102.132.96.0/20 103.4.96.0/22 129.134.0.0/16 "
    "147.75.208.0/20 157.240.0.0/16 163.70.128.0/17 163.77.128.0/17 "
    "173.252.64.0/18 179.60.192.0/22 185.60.216.0/22 185.89.216.0/22 "
    "204.15.20.0/22 "
    "2401:db00::/32 2620:0:1c00::/40 2803:6080::/29 2a03:2880::/31 "
    "2a03:2887:ff2c::/47 2a03:83e0::/30 2a10:f781:10:cee0::/64"
).split()

_META_NETS = [ipaddress.ip_network(c) for c in META_CIDRS]

# Same list as LinkCheckers @fetchers: programs that fetch a page for a
# preview card. The Meta ones count as Meta whatever their address.
META_AGENTS = ("facebookexternalhit", "Facebot", "meta-externalagent", "meta-externalfetcher")
FETCHER_AGENTS = META_AGENTS + ("WhatsApp/", "Twitterbot", "Slackbot", "Discordbot",
                                "TelegramBot", "LinkedInBot", "Googlebot", "bingbot",
                                "Applebot", "SkypeUriPreview", "Iframely")

_BOT_UA = re.compile(
    r"bot\b|bot/|crawl|spider|slurp|curl/|wget/|python-requests|python-urllib|aiohttp|httpx|"
    r"go-http-client|java/|okhttp|libwww|scrapy|headlesschrome|phantomjs|zgrab|masscan|nmap|"
    r"censys|expanse|nuclei|httpclient|axios/|node-fetch|undici|feedfetcher|preview|"
    r"facebookexternalhit|meta-external|whatsapp/|^-$|^$", re.I)

_SCANNER_PATH = re.compile(
    r"(^/\.(?!well-known/)|/\.env|\.php\d?\b|\.asp|\.jsp|\.cgi|"
    r"^/_?netrc|^/[^/?]*\.(ya?ml|toml|ini|conf|cfg|log|old|swp|pem|key)(\?|$)|"
    r"/(auth|credentials|secrets?|settings|config|composer|package-lock|Dockerrun\.aws)\.(json|xml|ya?ml)\b|"
    r"/docker-compose|/\.?npmrc|/id_[rd]sa|"
    r"/wp-|/wordpress|/xmlrpc|/phpmyadmin|/pma\b|/admin\.|/actuator|/cgi-bin|/boaform|"
    r"/vendor/|/console|/solr|/druid|/hudson|/jenkins|/manager/html|/owa/|/ecp/|/autodiscover|"
    r"/remote/login|/HNAP1|/sdk\b|/telescope|/server-status|/config\.json|/credentials|"
    r"/backup|\.sql\b|\.bak\b|\.zip\b|\.tar|/shell|/eval|/setup\.|/install\.|/geoserver|"
    r"/_ignition|/debug|/storage/|/info\.php|"
    r"/license\.txt$|/readme\.html$|/containers/json|/v\d/containers)", re.I)

CLASSES = ("meta_as32934", "google_read_aloud", "bot_ua", "scanner", "other")
# When one address shows several faces, the strongest wins.
_RANK = {c: i for i, c in enumerate(CLASSES)}

_EMAIL = re.compile(r"([A-Za-z0-9._%+-])[A-Za-z0-9._%+-]*@([A-Za-z0-9.-]+\.[A-Za-z]{2,})")
# Not after a lone "/": "WhatsApp/2.23.20.0" is a version, while
# "http://192.0.2.1/" is an address.
_IPV4 = re.compile(r"(?<![\w.:])(?<!(?<!/)/)(\d{1,3}(?:\.\d{1,3}){3})(?![\w.])")
_IPV6 = re.compile(r"(?<![\w:.])((?:[0-9A-Fa-f]{0,4}:){2,7}(?:[0-9A-Fa-f]{0,4}|\d{1,3}(?:\.\d{1,3}){3}))(?![\w:])")
_HASHED = re.compile(r"^ip:[0-9a-f]{10}$")


def parse_ip(text):
    try:
        return ipaddress.ip_address((text or "").strip().strip("[]"))
    except ValueError:
        return None


def is_meta_ip(text):
    ip = parse_ip(text)
    if ip is None:
        return False
    if getattr(ip, "ipv4_mapped", None):
        ip = ip.ipv4_mapped
    return any(ip.version == net.version and ip in net for net in _META_NETS)


def is_meta_agent(ua):
    return any(a in (ua or "") for a in META_AGENTS)


def is_read_aloud(ua):
    return "google-read-aloud" in (ua or "").lower()


def is_bot_ua(ua):
    return bool(_BOT_UA.search(ua or ""))


def is_scanner_path(path):
    return bool(_SCANNER_PATH.search(path or ""))


def classify(ip=None, ua=None, path=None):
    """One request's class. Meta by address or agent first, then Google's
    Read Aloud fetcher, then other programs by their agent, then probes for
    files a site like this does not have."""
    if (ip and is_meta_ip(ip)) or is_meta_agent(ua):
        return "meta_as32934"
    if is_read_aloud(ua):
        return "google_read_aloud"
    if is_bot_ua(ua):
        return "bot_ua"
    if path and is_scanner_path(path):
        return "scanner"
    return "other"


def stronger(a, b):
    """The class to keep for an address seen as both `a` and `b`."""
    if a is None:
        return b
    if b is None:
        return a
    return a if _RANK.get(a, 99) <= _RANK.get(b, 99) else b


class Hasher(object):
    """Keyed hashes of addresses. `key` never leaves this process."""

    def __init__(self, key):
        if isinstance(key, str):
            key = key.encode("utf-8")
        self._key = key or b"ff"

    def ip(self, text):
        ip = parse_ip(text)
        canon = str(ip) if ip is not None else (text or "")
        return "ip:" + hmac.new(self._key, canon.encode("utf-8"), hashlib.sha256).hexdigest()[:10]


def mask_email(text):
    """`alice@example.com` -> `a***@example.com`, every email in `text`."""
    if not text:
        return text
    return _EMAIL.sub(lambda m: m.group(1) + "***@" + m.group(2), text)


def _maybe_ip(candidate):
    ip = parse_ip(candidate)
    if ip is None:
        return False
    if ip.version == 6 and candidate.count(":") < 2:
        return False
    return True


def scrub(text, hasher):
    """`text` with every email masked and every IP address hashed. Clock
    times like 19:33:09 are not addresses and stay."""
    if not text:
        return text
    if not isinstance(text, str):
        return text
    text = mask_email(text)

    def v4(m):
        return hasher.ip(m.group(1)) if _maybe_ip(m.group(1)) else m.group(0)

    def v6(m):
        c = m.group(1)
        # Times (12:34:56), ratios and MAC-less colons are not addresses:
        # an IPv6 here needs "::" or 8 groups, and must parse.
        if "::" not in c and c.count(":") != 7:
            return m.group(0)
        return hasher.ip(c) if _maybe_ip(c) else m.group(0)

    text = _IPV4.sub(v4, text)
    text = _IPV6.sub(v6, text)
    return text


def scrub_value(value, hasher):
    """`scrub` through JSON-like values (dicts, lists, strings)."""
    if isinstance(value, str):
        return scrub(value, hasher)
    if isinstance(value, dict):
        return {k: scrub_value(v, hasher) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [scrub_value(v, hasher) for v in value]
    return value


def is_hashed(text):
    return bool(_HASHED.match(text or ""))
