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

A Playwright engine also sends every connection of its pages through ``EgressProxy``: the proxy resolves the host,
applies the same rule to every address and connects to the address it checked. That covers what the engine's request
guard cannot see (the hops of a redirect chain the browser follows itself, workers, beacons) and a host that changes its
answer between the check and the connection (DNS rebinding). WebKit on macOS sends loopback addresses past a proxy
(Chromium is told not to: <-loopback>), so there the guard's first-URL check is all a loopback redirect hop meets. A
hosted tier should still run in a network without a route to private ranges (linux/entrypoint.sh).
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


async def vet_host(host):
    """(address, why): the address a cloud page may connect to for host, or None and why not. A lab host connects to
    what it resolves to (loopback); any other name must resolve only to public addresses, and the first is used, so the
    connection goes to an address that was checked."""
    h = (host or "").lower().rstrip(".").strip("[]")
    if not h:
        return None, "the address has no host"
    lab = allowlisted(h)
    if not lab:
        why = name_refused(h)
        if why:
            return None, why
    try:
        ipaddress.ip_address(h)
        why = "" if lab else ip_refused(h)
        return (None, f"{h} is {why}") if why else (h, "")
    except ValueError:
        pass
    addrs = await asyncio.get_running_loop().run_in_executor(None, _resolve_blocking, h)
    if not addrs:
        return None, f"{h} does not resolve"
    if not lab:
        for a in addrs:
            w = ip_refused(a)
            if w:
                return None, f"{h} resolves to {w}"
    return addrs[0], ""


class EgressProxy:
    """A local HTTP proxy (127.0.0.1, an ephemeral port) that every Playwright page connects through. CONNECT tunnels
    (https, wss) and plain http requests are let through only to an address vet_host allows; the browser's own requests,
    headers and TLS pass unchanged (a tunnel is opaque; a plain request only loses its Proxy-* headers and is sent
    Connection: close, so one client connection never carries a request for another host)."""

    HEAD_LIMIT = 64 << 10
    CONNECT_TIMEOUT = 15

    def __init__(self, on_refused=None):
        self.server, self.port, self.on_refused = None, 0, on_refused
        self.refused = []           # why connections were refused, the last 50

    async def start(self):
        self.server = await asyncio.start_server(self._client, "127.0.0.1", 0, limit=self.HEAD_LIMIT)
        self.port = self.server.sockets[0].getsockname()[1]
        return self

    @property
    def url(self):
        return f"http://127.0.0.1:{self.port}"

    async def close(self):
        if self.server:
            self.server.close()
            try:
                await self.server.wait_closed()
            except Exception:
                pass

    def _refuse(self, why):
        self.refused.append(why)
        del self.refused[:-50]
        if self.on_refused:
            try:
                self.on_refused(why)
            except Exception:
                pass

    @staticmethod
    def _target(method, target):
        """(host, port, origin-form path) of a proxy request line."""
        if method == "CONNECT":
            host, _, port = target.rpartition(":")
            return host.strip("[]"), int(port), None
        u = urlparse(target)
        if u.scheme != "http" or not u.hostname:
            raise ValueError("only absolute http:// requests")
        path = u.path or "/"
        if u.query:
            path += "?" + u.query
        return u.hostname, u.port or 80, path

    async def _client(self, reader, writer):
        upstream = None
        try:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 30)
            lines = head.decode("latin-1").split("\r\n")
            method, target, version = lines[0].split(" ", 2)
            host, port, path = self._target(method.upper(), target)
            if not 0 < port < 65536:
                raise ValueError("bad port")
            addr, why = await vet_host(host)
            if addr is None:
                self._refuse(why)
                writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                await writer.drain()
                return
            ur, uw = await asyncio.wait_for(asyncio.open_connection(addr, port), self.CONNECT_TIMEOUT)
            upstream = uw
            if method.upper() == "CONNECT":
                writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                await writer.drain()
            else:
                headers = [h for h in lines[1:] if h and not h.lower().startswith(("proxy-", "connection:", "keep-alive:"))]
                upgrade = any(h.lower().startswith("upgrade:") for h in headers)
                headers.append("Connection: Upgrade" if upgrade else "Connection: close")
                uw.write(("\r\n".join([f"{method} {path} {version}"] + headers) + "\r\n\r\n").encode("latin-1"))
                await uw.drain()
            await asyncio.gather(self._pipe(reader, uw), self._pipe(ur, writer))
        except Exception:
            try:
                if upstream is None and not writer.is_closing():
                    writer.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            except Exception:
                pass
        finally:
            for w in (writer, upstream):
                if w is not None:
                    try:
                        w.close()
                    except Exception:
                        pass

    @staticmethod
    async def _pipe(src, dst):
        try:
            while True:
                data = await src.read(65536)
                if not data:
                    break
                dst.write(data)
                await dst.drain()
        except Exception:
            pass
        finally:
            try:
                if dst.can_write_eof():
                    dst.write_eof()
            except Exception:
                pass
