"""The widget image fetch (relay_browser/safe_fetch.py): https only, public addresses only (after DNS, on every
redirect), size and time limits. No network: DNS and the connection are faked."""
from __future__ import annotations

import socket
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import safe_fetch as F  # noqa: E402

PUBLIC = "93.184.216.34"


def addrinfo(table):
    def fake(host, port, *a, **kw):
        if host not in table:
            raise socket.gaierror(8, "nodename nor servname provided")
        return [(socket.AF_INET6 if ":" in ip else socket.AF_INET, socket.SOCK_STREAM, 6, "", (ip, port))
                for ip in table[host]]
    return fake


class FakeResponse:
    def __init__(self, status, headers=None, body=b""):
        self.status, self._headers, self._body = status, headers or {}, body

    def getheader(self, name, default=None):
        return self._headers.get(name, default)

    def read(self, n=-1):
        chunk, self._body = (self._body, b"") if n is None or n < 0 else (self._body[:n], self._body[n:])
        return chunk


def fake_connection(script, connected):
    """A _PinnedHTTPSConnection stand-in: the response for each (host, path) and the addresses connected to."""
    class Conn:
        def __init__(self, host, address, port, timeout):
            self.host, self.address, self.port, self.timeout = host, address, port, timeout
            connected.append((host, address, port))

        def request(self, method, path, headers=None):
            self.path = path

        def getresponse(self):
            return script[(self.host, self.path)]

        def close(self):
            pass
    return Conn


class AddressTests(unittest.TestCase):
    def test_non_public_addresses_are_refused(self):
        for ip in ("127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.0.50", "169.254.169.254", "100.64.0.1", "0.0.0.0",
                   "224.0.0.1", "::1", "fd00::1", "fe80::1", "::ffff:127.0.0.1", "::ffff:169.254.169.254",
                   "2002:7f00:1::1", "240.0.0.1", "64:ff9b::a9fe:a9fe", "64:ff9b::a00:1", "::a9fe:a9fe",
                   "::127.0.0.1"):
            self.assertTrue(F.address_refused(ip), ip)
        for ip in (PUBLIC, "8.8.8.8", "2606:4700:4700::1111", "64:ff9b::808:808"):
            self.assertEqual(F.address_refused(ip), "", ip)


class FetchTests(unittest.TestCase):
    def fetch(self, url, dns, script):
        connected = []
        with mock.patch.object(F.socket, "getaddrinfo", addrinfo(dns)), \
                mock.patch.object(F, "_PinnedHTTPSConnection", fake_connection(script, connected)):
            try:
                return F.fetch(url), connected
            except F.FetchError as e:
                return e, connected

    def test_a_public_https_image_is_fetched_from_the_checked_address(self):
        got, connected = self.fetch("https://img.example/a.png?x=1", {"img.example": [PUBLIC]},
                                    {("img.example", "/a.png?x=1"): FakeResponse(200, body=b"PNG")})
        self.assertEqual(got, b"PNG")
        self.assertEqual(connected, [("img.example", PUBLIC, 443)])

    def test_http_credentials_and_other_schemes_are_refused_before_any_lookup(self):
        for url in ("http://img.example/a.png", "ftp://img.example/a", "file:///etc/passwd",
                    "https://user:pw@img.example/a.png", "https:///a.png"):
            got, connected = self.fetch(url, {}, {})
            self.assertIsInstance(got, F.FetchError, url)
            self.assertEqual(connected, [], url)

    def test_names_and_answers_that_reach_private_ranges_are_refused(self):
        cases = {
            "https://127.0.0.1/a.png": {"127.0.0.1": ["127.0.0.1"]},
            "https://169.254.169.254/latest/meta-data/": {"169.254.169.254": ["169.254.169.254"]},
            "https://localhost/a.png": {"localhost": ["127.0.0.1"]},
            "https://metadata.google.internal/a": {"metadata.google.internal": ["169.254.169.254"]},
            # a name with one public and one private answer: refused (the connection could go to either)
            "https://mixed.example/a.png": {"mixed.example": [PUBLIC, "10.0.0.5"]},
            "https://rebind.example/a.png": {"rebind.example": ["192.168.0.50"]},
            "https://v6.example/a.png": {"v6.example": ["::ffff:10.0.0.1"]},
        }
        for url, dns in cases.items():
            got, connected = self.fetch(url, dns, {})
            self.assertIsInstance(got, F.FetchError, url)
            self.assertEqual(connected, [], url)

    def test_every_redirect_hop_is_checked(self):
        dns = {"img.example": [PUBLIC], "cdn.example": [PUBLIC], "internal.example": ["10.0.0.7"]}
        got, connected = self.fetch("https://img.example/a.png", dns, {
            ("img.example", "/a.png"): FakeResponse(302, {"Location": "https://cdn.example/b.png"}),
            ("cdn.example", "/b.png"): FakeResponse(301, {"Location": "https://internal.example/secret"})})
        self.assertIsInstance(got, F.FetchError)
        self.assertIn("private", str(got))
        self.assertEqual([c[0] for c in connected], ["img.example", "cdn.example"])
        got, connected = self.fetch("https://img.example/a.png", dns, {
            ("img.example", "/a.png"): FakeResponse(307, {"Location": "http://cdn.example/b.png"})})
        self.assertIsInstance(got, F.FetchError)
        self.assertIn("https only", str(got))
        got, _ = self.fetch("https://img.example/a.png", dns, {
            ("img.example", "/a.png"): FakeResponse(302, {"Location": "/c.png"}),
            ("img.example", "/c.png"): FakeResponse(200, body=b"OK")})
        self.assertEqual(got, b"OK")

    def test_redirect_loops_stop(self):
        got, connected = self.fetch("https://img.example/a.png", {"img.example": [PUBLIC]}, {
            ("img.example", "/a.png"): FakeResponse(302, {"Location": "/a.png"})})
        self.assertIsInstance(got, F.FetchError)
        self.assertLessEqual(len(connected), F.MAX_REDIRECTS + 1)

    def test_size_limits(self):
        dns = {"img.example": [PUBLIC]}
        got, _ = self.fetch("https://img.example/a.png", dns, {
            ("img.example", "/a.png"): FakeResponse(200, {"Content-Length": str(F.MAX_BYTES + 1)}, b"x")})
        self.assertIsInstance(got, F.FetchError)
        with mock.patch.object(F, "MAX_BYTES", 1000):
            got, _ = self.fetch("https://img.example/a.png", dns, {
                ("img.example", "/a.png"): FakeResponse(200, {}, b"x" * 1001)})
        self.assertIsInstance(got, F.FetchError)
        self.assertIn("over", str(got))

    def test_errors_and_the_deadline(self):
        dns = {"img.example": [PUBLIC]}
        got, _ = self.fetch("https://img.example/a.png", dns, {("img.example", "/a.png"): FakeResponse(404)})
        self.assertIsInstance(got, F.FetchError)
        got, _ = self.fetch("https://nowhere.example/a.png", dns, {})
        self.assertIsInstance(got, F.FetchError)
        with mock.patch.object(F, "TIMEOUT_S", -1.0):
            got, connected = self.fetch("https://img.example/a.png", dns, {})
        self.assertIsInstance(got, F.FetchError)
        self.assertEqual(connected, [])

    def test_the_connection_pins_the_checked_address_and_verifies_the_name(self):
        conn = F._PinnedHTTPSConnection("img.example", PUBLIC, 443, timeout=5)
        seen = {}

        class Ctx:
            def wrap_socket(self, sock, server_hostname=None):
                seen["sni"] = server_hostname
                return sock
        conn._context = Ctx()
        with mock.patch.object(F.socket, "create_connection", lambda addr, timeout: seen.setdefault("addr", addr) and object()):
            conn.connect()
        self.assertEqual(seen, {"addr": (PUBLIC, 443), "sni": "img.example"})


if __name__ == "__main__":
    unittest.main()
