"""The server-side fetch of a widget's image (docs/relay-inline-widgets.md, §10.1): the only request the plugin makes
to an address the model chose, so it must not reach anything but a public web server.

- ``https`` only (no ``http``, no credentials in the URL);
- the host is resolved here and every address it resolves to must be public: loopback, private, link-local (the cloud
  metadata endpoint 169.254.169.254 among them), shared (CGNAT), multicast and reserved ranges are refused, IPv4
  written inside IPv6 too; the connection goes to the address that was checked (TLS still verifies the host name), so
  a name that changes its answer between the check and the connection (DNS rebinding) gets nowhere;
- redirects are followed here, at most ``MAX_REDIRECTS``, each hop checked the same way (https, public address);
- at most ``MAX_BYTES`` (Content-Length checked first, then the body as it streams) within ``TIMEOUT_S`` in all, no
  single wait longer than ``STEP_TIMEOUT_S``; the environment's proxies are not used.
"""
from __future__ import annotations

import concurrent.futures
import http.client
import ipaddress
import socket
import ssl
import time
from urllib.parse import urljoin, urlsplit

MAX_BYTES = 8 * 1024 * 1024
TIMEOUT_S = 15.0
STEP_TIMEOUT_S = 8.0
MAX_REDIRECTS = 3
USER_AGENT = "relay-widget-template/1"
_BLOCKED_NAMES = {"localhost", "metadata", "metadata.google.internal", "instance-data"}
_BLOCKED_SUFFIXES = (".localhost", ".internal", ".local", ".home.arpa")
_NAT64 = ipaddress.IPv6Network("64:ff9b::/96")


class FetchError(Exception):
    """Why the image was not fetched (said to the model as is)."""


def address_refused(ip: str) -> str:
    """Why the address may not be fetched from ("" when it may)."""
    try:
        a = ipaddress.ip_address(ip.split("%", 1)[0])
    except ValueError:
        return "not an address"
    if isinstance(a, ipaddress.IPv6Address):
        if a.ipv4_mapped:
            a = a.ipv4_mapped
        elif a.sixtofour:
            a = a.sixtofour
        elif a.teredo:
            a = a.teredo[1]
        elif a in _NAT64 or (int(a) >> 32 == 0 and int(a) > 1):
            # NAT64 (64:ff9b::/96) and IPv4-compatible (::a.b.c.d) addresses carry an IPv4 address in their last 32 bits
            a = ipaddress.IPv4Address(int(a) & 0xFFFFFFFF)
    if a.is_loopback:
        return "a loopback address"
    if a.is_link_local:
        return "a link-local address"
    if a.is_private:
        return "a private address"
    if a.is_multicast or a.is_unspecified or a.is_reserved or not a.is_global:
        return "a non-public address"
    return ""


_RESOLVER = concurrent.futures.ThreadPoolExecutor(max_workers=4, thread_name_prefix="relay-image-dns")


def _resolve(host: str, port: int, timeout: float = STEP_TIMEOUT_S) -> str:
    """The public address to connect to for host (every address it resolves to must be public)."""
    h = host.lower().rstrip(".")
    if h in _BLOCKED_NAMES or h.endswith(_BLOCKED_SUFFIXES):
        raise FetchError(f"{h} is a local name")
    try:
        infos = _RESOLVER.submit(socket.getaddrinfo, h, port, type=socket.SOCK_STREAM).result(timeout=max(timeout, 0.1))
    except concurrent.futures.TimeoutError:
        raise FetchError(f"{h} did not resolve within {timeout:.0f} s") from None
    except OSError as e:
        raise FetchError(f"{h} does not resolve ({e.strerror or e})") from None
    addrs = []
    for info in infos:
        ip = info[4][0]
        why = address_refused(ip)
        if why:
            raise FetchError(f"{h} resolves to {why}: only public web servers")
        if ip not in addrs:
            addrs.append(ip)
    if not addrs:
        raise FetchError(f"{h} does not resolve")
    return addrs[0]


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS to the checked address, with the URL's host for SNI, the certificate check and the Host header."""

    def __init__(self, host: str, address: str, port: int, timeout: float):
        super().__init__(host, port, timeout=timeout, context=ssl.create_default_context())
        self._address = address

    def connect(self):
        sock = socket.create_connection((self._address, self.port), self.timeout)
        try:
            self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
        except Exception:
            sock.close()
            raise


def _target(url: str) -> tuple[str, int, str]:
    u = urlsplit(url)
    if u.scheme != "https":
        raise FetchError("images are fetched over https only")
    if u.username or u.password:
        raise FetchError("an image URL may not carry a user name or password")
    host = u.hostname or ""
    if not host:
        raise FetchError("the image URL has no host")
    try:
        port = u.port or 443
    except ValueError:
        raise FetchError("the image URL has a bad port") from None
    path = (u.path or "/") + (f"?{u.query}" if u.query else "")
    return host, port, path


def fetch(url: str) -> bytes:
    """The bytes at an https URL of a public web server (FetchError otherwise)."""
    deadline = time.monotonic() + TIMEOUT_S
    for _hop in range(MAX_REDIRECTS + 1):
        host, port, path = _target(url)
        left = deadline - time.monotonic()
        if left <= 0:
            raise FetchError(f"the image took longer than {TIMEOUT_S:.0f} s")
        address = _resolve(host, port, min(STEP_TIMEOUT_S, left))
        left = deadline - time.monotonic()
        if left <= 0:
            raise FetchError(f"the image took longer than {TIMEOUT_S:.0f} s")
        conn = _PinnedHTTPSConnection(host, address, port, timeout=min(STEP_TIMEOUT_S, left))
        try:
            conn.request("GET", path, headers={"User-Agent": USER_AGENT, "Accept": "image/*,*/*;q=0.5"})
            resp = conn.getresponse()
            if resp.status in (301, 302, 303, 307, 308):
                location = resp.getheader("Location")
                if not location:
                    raise FetchError(f"HTTP {resp.status} without a Location")
                url = urljoin(url, location.strip())
                continue
            if resp.status != 200:
                raise FetchError(f"HTTP {resp.status}")
            length = resp.getheader("Content-Length")
            if length and length.isdigit() and int(length) > MAX_BYTES:
                raise FetchError(f"the image is over {MAX_BYTES // (1024 * 1024)} MB")
            chunks, total = [], 0
            while True:
                if time.monotonic() > deadline:
                    raise FetchError(f"the image took longer than {TIMEOUT_S:.0f} s")
                chunk = resp.read(64 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_BYTES:
                    raise FetchError(f"the image is over {MAX_BYTES // (1024 * 1024)} MB")
                chunks.append(chunk)
            return b"".join(chunks)
        except FetchError:
            raise
        except (OSError, http.client.HTTPException, ssl.SSLError) as e:
            raise FetchError(str(e)[:120] or type(e).__name__) from None
        finally:
            conn.close()
    raise FetchError(f"more than {MAX_REDIRECTS} redirects")
