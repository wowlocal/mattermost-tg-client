#!/usr/bin/env python3
"""The cloud's address rule (service/netpolicy.py), without an engine: python tests/test_netpolicy.py"""
import asyncio
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "service"))
os.environ["RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS"] = "*.127.0.0.1.sslip.io, localtest.me"
import netpolicy as NP  # noqa: E402

CASES = [
    ("file:///run/secret", False), ("ftp://example.com/", False), ("javascript:alert(1)", False),
    ("http://127.0.0.1:8976/v1/status", False), ("http://localhost/", False), ("http://a.localhost/", False),
    ("http://host.docker.internal:8065/", False), ("http://169.254.169.254/latest/meta-data/", False),
    ("http://metadata.google.internal/", False), ("http://10.1.2.3/", False), ("http://192.168.1.1/", False),
    ("http://172.20.0.1/", False), ("http://100.100.1.1/", False), ("http://[::1]/", False), ("http://[fd00::1]/", False),
    ("http://[fe80::1]/", False), ("http://[::ffff:127.0.0.1]/", False), ("http://0.0.0.0/", False),
    ("http://2130706433/", False),                                       # 127.0.0.1 written as a number
    ("http://lab.127.0.0.1.sslip.io:8893/app/", True), ("https://127.0.0.1.sslip.io/", True),
    ("http://localtest.me/", True), ("http://x.localtest.me/", False),    # an exact entry is that host only
    ("http://8.8.8.8/", True), ("https://[2606:4700:4700::1111]/", True),
    ("blob:http://lab.127.0.0.1.sslip.io/3f2a", True), ("data:image/png;base64,AAAA", True), ("about:blank", True),
]


async def main():
    fails = 0
    for url, want in CASES:
        ok, why = await NP.check_url(url)
        if ok != want:
            fails += 1
            print(f"  FAIL {url}: {ok} ({why})")
        else:
            print(f"  ok   {url} {'allowed' if ok else 'refused: ' + why}")
    for host, want in [("lab.127.0.0.1.sslip.io", True), ("example.com", False), ("127.0.0.1", False)]:
        if NP.tls_errors_allowed(host) != want:
            fails += 1
            print(f"  FAIL tls {host}")
    print(f"{len(CASES) + 3 - fails} passed, {fails} failed")
    sys.exit(1 if fails else 0)


asyncio.run(main())
