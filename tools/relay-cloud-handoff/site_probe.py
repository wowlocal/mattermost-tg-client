#!/usr/bin/env python3
"""A local, synthetic storefront for Relay hand-off checks. Run in a Linux
container published on loopback. A file named switch/<case> selects a second
loopback source address for traffic to this one private origin. There are no
forwarding destinations supplied by clients and no forwarded IP headers.
"""
import argparse
import asyncio
import hashlib
import json
from pathlib import Path
import re
import secrets
import time

from aiohttp import web


NAME = re.compile(r"[a-z0-9-]{1,60}")
PAGE = Path(__file__).with_name("site_probe.html").read_text(encoding="utf-8")
COOKIE = "verify_session"


def storefront(records):
    sessions = {}

    def authenticated(req):
        value = req.cookies.get(COOKIE)
        return bool(value) and value == sessions.get(req.match_info["name"])

    def record(req, what, **extra):
        # Compare the complete cookie header. Never record cookie values,
        # authorization, URL query strings, or arbitrary request bodies.
        cookie = req.headers.get("Cookie", "")
        headers = [(name.decode("ascii"), value.decode("latin1")) for name, value in req.raw_headers
                   if name.lower() not in (b"cookie", b"authorization", b"proxy-authorization")]
        item = {"t": round(time.time(), 3), "route": req.path, "what": what, "peer": req.remote,
                "request": dict(headers), "order": [name.decode("ascii") for name, _ in req.raw_headers],
                "wire": hashlib.sha256(json.dumps(headers).encode()).hexdigest(),
                "http": f"{req.version.major}.{req.version.minor}",
                "same_cookie_key": hashlib.sha256(cookie.encode()).hexdigest() if cookie else "",
                "auth": authenticated(req), **extra}
        with records.open("a", encoding="utf-8") as out:
            out.write(json.dumps(item, ensure_ascii=False) + "\n")

    @web.middleware
    async def case_name(req, handler):
        if not NAME.fullmatch(req.match_info.get("name", "health")):
            raise web.HTTPBadRequest()
        return await handler(req)

    async def enter(req):
        name = req.match_info["name"]
        record(req, "entered")
        sessions[name] = secrets.token_urlsafe(24)
        go = web.HTTPFound("/app/" + name)
        go.set_cookie(COOKIE, sessions[name], httponly=True, path="/", samesite="Lax", max_age=7200)
        go.headers["Cache-Control"] = "no-store"
        raise go

    async def page(req):
        selected = ("User-Agent", "Accept", "Accept-Language", "Accept-Encoding", "Referer",
                    "Sec-Fetch-Dest", "Sec-Fetch-Mode", "Sec-Fetch-Site", "Upgrade-Insecure-Requests",
                    "Cache-Control", "Sec-CH-UA", "Sec-CH-UA-Mobile", "Sec-CH-UA-Platform", "Priority")
        record(req, "loaded", headers={k: req.headers.get(k) for k in selected})
        name = req.match_info["name"]
        if authenticated(req):
            html = PAGE.replace("NAME", name)
        else:
            html = f'<!doctype html><title>Login</title><h1>Signed out</h1><a href="/start/{name}">Sign in</a>'
        return web.Response(text=html, content_type="text/html", headers={"Cache-Control": "no-store"})

    async def observe(req):
        data = await req.json()
        if not isinstance(data, dict):
            raise web.HTTPBadRequest()
        record(req, "observe", stage=req.match_info["stage"], data=data)
        return web.Response(status=204)

    async def audit(req):
        record(req, "action", step=req.match_info["step"])
        return web.Response(status=204)

    async def health(_):
        return web.json_response({"ok": True})

    async def logout(_):
        response = web.Response(text="Signed out")
        response.del_cookie(COOKIE, path="/")
        return response

    async def reconnect(_, response):
        # Force each measurement to establish a TCP connection after the switch.
        response.force_close()
        response.headers["Connection"] = "close"

    app = web.Application(client_max_size=16 * 1024, middlewares=[case_name])
    app.router.add_get("/start/{name}", enter)
    app.router.add_get("/app/{name}", page)
    app.router.add_post("/observe/{name}/{stage:load|check}", observe)
    app.router.add_post("/audit/{name}/{step:phone|cloud|add|tea}", audit)
    app.router.add_get("/health", health)
    app.router.add_get("/logout", logout)
    app.on_response_prepare.append(reconnect)
    return app


async def serve(host, state):
    switches = state / "switch"
    switches.mkdir(parents=True, exist_ok=True)
    records = state / "records" / "fixture.jsonl"
    records.parent.mkdir(parents=True, exist_ok=True)
    runner = web.AppRunner(storefront(records), access_log=None, keepalive_timeout=0.15)
    await runner.setup()
    origin = web.TCPSite(runner, "127.0.0.1", 18981)
    await origin.start()

    async def pump(src, dest):
        while chunk := await src.read(65536):
            dest.write(chunk)
            await dest.drain()

    async def forward(reader, writer):
        upstream = None
        try:
            line = await asyncio.wait_for(reader.readline(), 10)
            fields = line.decode("latin1").split(" ")
            if len(fields) != 3:
                return
            parts = fields[1].split("/")
            name = parts[2] if len(parts) > 2 else ""
            other = NAME.fullmatch(name) and (switches / name).is_file()
            source = "127.0.0.3" if other else "127.0.0.2"
            replies, upstream = await asyncio.open_connection("127.0.0.1", 18981, local_addr=(source, 0))
            upstream.write(line)
            pipe = asyncio.create_task(pump(reader, upstream))
            try:
                await asyncio.wait_for(pump(replies, writer), 30)
            finally:
                pipe.cancel()
                await asyncio.gather(pipe, return_exceptions=True)
        except (ValueError, OSError, asyncio.TimeoutError):
            pass
        finally:
            if upstream:
                upstream.close()
            writer.close()

    try:
        async with await asyncio.start_server(forward, host, 18978) as server:
            await server.serve_forever()
    finally:
        await runner.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", default=Path.cwd(), type=Path)
    parser.add_argument("--container", action="store_true", help="Publish port 18978 only on the host's loopback")
    opts = parser.parse_args()
    asyncio.run(serve("0.0.0.0" if opts.container else "127.0.0.1", opts.state))
