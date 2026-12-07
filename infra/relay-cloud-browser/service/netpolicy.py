"""Where a cloud page may go (docs/relay-cloud-wire.md, "The cloud's address rule").

A cloud page loads only http(s) addresses of public hosts. Other schemes (file:, ftp:, …) and hosts that are or resolve
to loopback, private, link-local, shared (CGNAT), multicast or reserved addresses are refused, and so are names that
mean the host or its neighbours (localhost, *.localhost, *.internal, host.docker.internal, the metadata names). This
keeps a synced URL, a bot's open or a redirect from reaching the service's own files, the Mac or the container's
host, or a cloud metadata endpoint.

The lab and the test beds live on loopback (``*.127.0.0.1.sslip.io``, ``*.127.0.0.1.nip.io``, ``localtest.me``). They
are let through only when named in ``RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS`` (comma or space separated; ``*.suffix`` for a
domain and its subdomains, otherwise the exact host; empty by default). The same list is the only place a cloud
engine accepts a certificate it cannot verify (the lab's self-signed one).

The check runs before the engine resolves the name again, so a host that changes its answer between the two (DNS
rebinding) is not covered; a hosted tier should also run in a network without a route to private ranges.
"""
import asyncio
import ipaddress
import os
import socket
import time
from urllib.parse import urlparse

ENV = "RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS"
BLOCKED_NAMES = {"localhost", "host.docker.internal", "gateway.docker.internal", "kubernetes.docker.internal",
                 "metadata", "metadata.google.internal", "instance-data", "host.containers.internal"}
BLOCKED_SUFFIXES = (".localhost", ".internal", ".local", ".home.arpa")
CACHE_S = 30.0
_cache = {}          # host -> (t, verdict or None, why)


def allow_patterns(raw=None):
    raw = os.environ.get(ENV, "") if raw is None else raw
    return [p.strip().lower().rstrip(".") for p in raw.replace(",", " ").split() if p.strip()]


def allowlisted(host, patterns=None):
    """The host is one of the configured lab hosts."""
    h = (host or "").lower().rstrip(".").strip("[]")
    if not h:
        return False
    for p in allow_patterns() if patterns is None else patterns:
        if p.startswith("*."):
            base = p[2:]
            if h == base or h.endswith("." + base):
                return True
        elif p.startswith("."):
            if h == p[1:] or h.endswith(p):
                return True
        elif h == p:
            return True
    return False


def ip_refused(ip):
    """Why an address may not be reached from a cloud page ("" when it may)."""
    try:
        a = ipaddress.ip_address(ip.split("%")[0] if isinstance(ip, str) else ip)
    except ValueError:
        return "not an address"
    if isinstance(a, ipaddress.IPv6Address):
        if a.ipv4_mapped:
            a = a.ipv4_mapped
        elif a.sixtofour:
            a = a.sixtofour
    if a.is_loopback:
        return "a loopback address"
    if a.is_link_local:
        return "a link-local address"
    if a.is_private:
        return "a private address"
    if a.is_multicast or a.is_unspecified or a.is_reserved or not a.is_global:
        return "a non-public address"
    return ""


def name_refused(host):
    h = (host or "").lower().rstrip(".")
    if h in BLOCKED_NAMES or h.endswith(BLOCKED_SUFFIXES):
        return f"{h} is a local name"
    return ""


def scheme_ok(url):
    return urlparse(url or "").scheme in ("http", "https")


def static_verdict(url):
    """(ok, why, host) from the URL alone; ok None when the host must be resolved."""
    u = urlparse(url or "")
    if u.scheme in ("blob", "data", "about"):
        # in-page addresses: no network, nothing outside the page (blob: workers, data: images, about:blank frames)
        return True, "", ""
    if u.scheme not in ("http", "https"):
        return False, f"the cloud browser opens only http and https addresses (not {u.scheme or 'this'}:)", ""
    host = (u.hostname or "").lower().rstrip(".")
    if not host:
        return False, "the address has no host", ""
    if allowlisted(host):
        return True, "", host
    why = name_refused(host)
    if why:
        return False, why, host
    try:
        ipaddress.ip_address(host)
        why = ip_refused(host)
        return (False, f"{host} is {why}", host) if why else (True, "", host)
    except ValueError:
        return None, "", host


def _resolve_blocking(host):
    try:
        infos = socket.getaddrinfo(host, None, proto=socket.IPPROTO_TCP)
    except OSError:
        return None
    return sorted({i[4][0] for i in infos})


async def check_url(url):
    """(ok, why): whether a cloud page may load url. Resolves the host (cached 30 s)."""
    ok, why, host = static_verdict(url)
    if ok is not None:
        return ok, why
    hit = _cache.get(host)
    if hit and time.time() - hit[0] < CACHE_S:
        return hit[1], hit[2]
    addrs = await asyncio.get_running_loop().run_in_executor(None, _resolve_blocking, host)
    verdict, why = True, ""
    for a in addrs or []:
        w = ip_refused(a)
        if w:
            verdict, why = False, f"{host} resolves to {w}"
            break
    # an unresolvable name is left to the engine (it fails the same way); nothing private is reachable through it
    _cache[host] = (time.time(), verdict, why)
    if len(_cache) > 2000:
        for k in sorted(_cache, key=lambda k: _cache[k][0])[:1000]:
            _cache.pop(k, None)
    return verdict, why


def tls_errors_allowed(host):
    """A certificate the engine cannot verify is accepted only for the configured lab hosts."""
    return allowlisted(host)
