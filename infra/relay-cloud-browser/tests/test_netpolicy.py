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
    proxy_fails, proxy_checks = await proxy_cases()
    fails += proxy_fails
    dev_fails, dev_checks = device_context_cases()
    fails += dev_fails
    print(f"{len(CASES) + 3 + proxy_checks + dev_checks - fails} passed, {fails} failed")
    sys.exit(1 if fails else 0)


def device_context_cases():
    """The phone's device profile gives the cloud context ordinary device emulation only: UA string, locale, timezone,
    screen, device scale factor. Anything else the profile carries (WebGL, CPU, memory, plugins, UA-CH) is dropped."""
    import engines as E
    full = {"ua": "Mozilla/5.0 (Linux; Android 16; Pixel 10) AppleWebKit/537.36 Chrome/143.0 Mobile Safari/537.36",
            "languages": ["ru-RU", "ru", "en"], "tz": "Europe/Moscow", "screen": {"width": 412, "height": 915}, "dpr": 2.625,
            "gl": {"vendor": "Qualcomm", "renderer": "Adreno"}, "hardwareConcurrency": 8, "deviceMemory": 8,
            "plugins": [{"name": "PDF"}], "uad": {"brands": [{"brand": "Chromium", "version": "143"}], "model": "Pixel 10"},
            "worker": {"hardwareConcurrency": 8}, "platform": "Linux armv81"}
    kw = E.device_context(full)
    checks = [
        ("device profile: only the allowed options", set(kw) == {"user_agent", "locale", "timezone_id", "screen", "device_scale_factor"}),
        ("device profile: values", kw.get("locale") == "ru-RU" and kw.get("timezone_id") == "Europe/Moscow"
         and kw.get("screen") == {"width": 412, "height": 915} and kw.get("device_scale_factor") == 2.625),
        ("device profile: an unknown timezone is dropped", "timezone_id" not in E.device_context({"ua": "UA", "tz": "Mars/Olympus_Mons"})),
        ("device profile: none gives Playwright's defaults", E.device_context(None) == {} and E.device_context("x") == {}),
        ("device profile: bad values dropped", E.device_context({"ua": "a\nb", "tz": "../x", "languages": ["<x>"],
                                                                "screen": {"width": 9, "height": 9}, "dpr": 40}) == {}),
    ]
    fails = 0
    for name, ok in checks:
        print(f"  {'ok  ' if ok else 'FAIL'} {name}")
        fails += 0 if ok else 1
    return fails, len(checks)


async def proxy_cases():
    """The egress proxy every Playwright page connects through: refused before connecting on a non-public address
    (the hops of a redirect chain the browser follows itself come here too), let through to a lab host, the plain http
    request sent on in origin form without the Proxy-* headers."""
    seen = []

    async def origin(reader, writer):
        try:
            head = await reader.readuntil(b"\r\n\r\n")
        except asyncio.IncompleteReadError:          # an empty tunnel (the CONNECT case) closes without a request
            writer.close()
            return
        seen.append(head.decode("latin-1"))
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        await writer.drain()
        writer.close()

    srv = await asyncio.start_server(origin, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    proxy = await NP.EgressProxy().start()

    async def ask(line, extra=""):
        r, w = await asyncio.open_connection("127.0.0.1", proxy.port)
        w.write((line + "\r\nHost: x\r\nProxy-Connection: keep-alive\r\n" + extra + "\r\n").encode())
        await w.drain()
        data = await asyncio.wait_for(r.read(4096), 5)
        w.close()
        return data.decode("latin-1")

    checks = []
    for line in (f"GET http://127.0.0.1:{port}/x HTTP/1.1", "CONNECT 10.1.2.3:443 HTTP/1.1",
                 "CONNECT 169.254.169.254:80 HTTP/1.1", f"GET http://localhost:{port}/ HTTP/1.1",
                 "CONNECT [::1]:443 HTTP/1.1", f"GET http://2130706433:{port}/ HTTP/1.1"):
        got = await ask(line)
        checks.append((f"proxy refuses {line}", got.startswith("HTTP/1.1 403")))
    checks.append(("nothing reached the private origin", not seen))
    saved = os.environ.get(NP.ENV, "")
    os.environ[NP.ENV] = saved + ", 127.0.0.1"
    try:
        got = await ask(f"GET http://127.0.0.1:{port}/lab?q=1 HTTP/1.1")
        checks.append(("proxy lets a lab host through", got.startswith("HTTP/1.1 200") and got.endswith("ok")))
        checks.append(("origin-form request line", bool(seen) and seen[-1].startswith("GET /lab?q=1 HTTP/1.1")))
        checks.append(("no Proxy-* header sent on", bool(seen) and "proxy-connection" not in seen[-1].lower()))
        got = await ask(f"CONNECT 127.0.0.1:{port} HTTP/1.1")
        checks.append(("CONNECT to a lab host is established", got.startswith("HTTP/1.1 200 Connection Established")))
    finally:
        os.environ[NP.ENV] = saved
    await proxy.close()
    srv.close()
    await asyncio.sleep(0.1)
    fails = 0
    for name, ok in checks:
        print(f"  {'ok  ' if ok else 'FAIL'} {name}")
        fails += 0 if ok else 1
    return fails, len(checks)


asyncio.run(main())
