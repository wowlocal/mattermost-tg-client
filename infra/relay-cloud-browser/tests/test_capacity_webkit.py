#!/usr/bin/env python3
"""Exercise concurrent Standard starts, isolation, overload and give-back using real Linux WebKit.

Run in an isolated test container with no external network. The only site is an in-process fixture.
There are no live accounts, service credentials or Mattermost calls.
"""
import asyncio
import json
import math
import os
import shutil
import time
from pathlib import Path

from aiohttp import web
from playwright.async_api import async_playwright

os.environ["RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS"] = "127.0.0.1"
from test_units import RC, make_cloud  # noqa: E402
from test_service import event  # noqa: E402

SITE = "127.0.0.1"
KEY = "bot1/tab"


async def fixture(request):
    owner = request.match_info["owner"]
    if request.cookies.get("owner") != owner:
        raise web.HTTPUnauthorized()
    return web.Response(content_type="text/html", text=f"""<!doctype html>
        <title>Tab {owner}</title><input id="note" name="note">
        <script>
        localStorage.setItem("user", "{owner}");
        sessionStorage.setItem("tab", "{owner}");
        document.getElementById("note").value = "{owner}";
        </script>""")


def percentile(values, p):
    return round(sorted(values)[math.ceil(len(values) * p / 100) - 1] * 1000)


async def exercise(cloud, origin, limit):
    t0 = time.monotonic()
    owners = {}
    elapsed = []

    async def route(user, site, epoch, to, device, tier, reason, failed=None):
        await asyncio.sleep(.005)
        assert owners.get(user, (1, "committed"))[0] == epoch
        if to == "cloud":
            # The plugin can tell the phone to release its WebView the moment the route changes.
            saved = cloud.store.get("ckpt", user, site)
            assert saved and KEY in saved["pages"] and saved["epoch"] == epoch + 1
        owners[user] = epoch + 1, to, failed
        return 200, {"route": {"state": to, "epoch": epoch + 1}}

    async def open_tab(i):
        user = f"u{i}"
        h = cloud.hold(user, SITE)
        cloud.adopt(h, {"epoch": 1, "cloud_first": True, "tasks": [{"bot": "bot1", "task": "tab"}], "fresh": [KEY]})
        h.jar = {"cookies": [{"domain": SITE, "path": "/", "name": "owner", "value": user,
                              "secure": False, "httpOnly": True, "hostOnly": True}], "origins": {}}
        await cloud.takeover(h, "need")
        if h.state == "idle":
            assert owners[user][1:] == ("phone", "cloud_full"), owners[user]
            return None
        assert h.state == "cloud"
        for action, args in [("open", {"url": f"{origin}/{user}"}), ("snapshot", {"structured": True})]:
            command = event(action, task="tab", **args)
            command["id"] = f"{user}-{action}"
            await cloud.run_command(h, command, h.epoch)
            result = cloud.plugin.results[command["id"]]
            assert result["ok"] and result.get("title") == f"Tab {user}", (action, result.get("error"))
        elapsed.append(time.monotonic() - t0)
        return h

    cloud.plugin.route = route
    opened = await asyncio.gather(*(open_tab(i) for i in range(limit + 4)))
    live = [h for h in opened if h is not None]
    assert cloud.live_pages() == cloud.occupied() == len(live) == limit
    # Neither a redirect nor a field whose purpose changed may receive an unsaved value.
    tab = live[0].pages[KEY]["es"]
    assert await tab.eval("return history.length;") == 1
    await tab.seed_origin(origin, {"sessionStorage": {"marker": "one"}}, replace=True)
    await tab.seed_origin(origin, {"sessionStorage": {"marker": "two"}}, replace=True)
    assert (await tab.goto(origin + "/" + live[0].user))["status"] == 200
    history = await tab.eval("return [history.length, document.referrer, sessionStorage.marker];")
    assert history == [2, "", "two"], history  # one real navigation after the initial page
    field = {"sel": "#note", "kind": "input", "value": "draft"}
    wrong = await tab.restore_state({"url": origin + "/different", "fields": [field]})
    assert wrong["fields"] == 0
    await tab.eval('document.querySelector("#note").type = "password";')
    protected = await tab.restore_state({"url": origin + "/" + live[0].user, "fields": [field]})
    assert protected["fields"] == 0
    start = time.monotonic()
    await asyncio.gather(*(cloud.give_back(h, "person") for h in live))
    assert cloud.occupied() == cloud.live_pages() == 0
    for h in live:
        assert owners[h.user][1:] == ("phone", None)
        mail = cloud.store.get("mail", h.user, SITE)
        assert [c["value"] for c in mail["cookies"] if c["name"] == "owner"] == [h.user]
        assert mail["origins"][origin]["localStorage"]["user"] == h.user
        assert mail["pages"][0]["url"] == origin + "/" + h.user
    metrics = {"attempts": len(opened), "accepted": len(live), "back_to_phone_full": opened.count(None),
               "isolated_returns": len(live), "protected_fields": True, "open_and_snapshot_p50_ms": percentile(elapsed, 50),
               "open_and_snapshot_p95_ms": percentile(elapsed, 95), "open_and_snapshot_max_ms": percentile(elapsed, 100),
               "all_givebacks_ms": round((time.monotonic() - start) * 1000)}
    peak = Path("/sys/fs/cgroup/memory.peak")
    if peak.exists():
        metrics["cgroup_peak_MiB"] = int(peak.read_text()) // (1024 * 1024)
    print("capacity", json.dumps(metrics))


async def main():
    app = web.Application()
    app.router.add_get("/{owner}", fixture)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    site = web.TCPSite(runner, SITE, 0)
    await site.start()
    origin = "http://%s:%d" % runner.addresses[0]
    c = make_cloud()
    try:
        async with async_playwright() as pw:
            c.engine = await RC.E.PlaywrightEngine(pw, "webkit").start()
            try:
                await exercise(c, origin, RC.CAP_PER_SERVICE)
            finally:
                await c.stop({})
                await c.engine.browser.close()
                await c.engine.egress.close()
    finally:
        await runner.cleanup()
        shutil.rmtree(Path(c.args.secret_file).parent)


if __name__ == "__main__":
    asyncio.run(main())
