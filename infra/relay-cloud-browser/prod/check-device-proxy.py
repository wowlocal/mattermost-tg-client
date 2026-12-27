#!/usr/bin/env python3
"""End-to-end check of the device routes through the plugin (docs/relay-cloud-browser-deploy.md, "Verification"):
a ticket from the plugin, then a real WebSocket sync and a mailbox read at the ticket's service_url, exactly as a phone
builds them ({service_url}/v1/...). Prints statuses only (never the ticket or the token).

    MM_URL=http://127.0.0.1:8065 MM_TOKEN=<a personal access token of an allowed person with the cloud browser on> \
      python prod/check-device-proxy.py

Expects the ticket's service_url to be the plugin's device path (CloudPublic*URL empty) and the service to answer.
"""
import asyncio
import json
import os
import sys

import aiohttp


async def main():
    mm, token = os.environ["MM_URL"].rstrip("/"), os.environ["MM_TOKEN"]
    device = os.environ.get("DEVICE_ID", "proxycheck-0001")
    async with aiohttp.ClientSession() as http:
        async with http.post(f"{mm}/plugins/org.relaychat.browser/v2/cloud/ticket", json={"device_id": device},
                             headers={"Authorization": f"Bearer {token}", "X-Requested-With": "XMLHttpRequest"}) as r:
            body = await r.json(content_type=None)
            print("ticket:", r.status, {k: v for k, v in body.items() if k != "ticket"})
            if r.status != 200:
                return 1
        svc, ticket = body["service_url"].rstrip("/"), body["ticket"]
        if "/plugins/org.relaychat.browser/v2/cloud/device/" not in svc:
            print("service_url is not the plugin's device path (CloudPublic*URL set?)")
        ws_url = ("wss" if svc.startswith("https") else "ws") + svc[svc.index(":"):] + "/v1/devices/ws"
        async with http.ws_connect(ws_url, params={"ticket": ticket}, heartbeat=15) as ws:
            await ws.send_str(json.dumps({"t": "hello", "device_id": device}))
            await ws.send_str(json.dumps({"t": "sync", "site": "example.com", "page": "proxycheck/t1", "seq": 1, "full": True,
                                          "d": {"url": "https://example.com/", "cookies_up": []}}))
            msg = await asyncio.wait_for(ws.receive(), 10)
            print("socket:", "synced" if '"synced"' in (msg.data or "") else f"unexpected {msg.type}")
        async with http.get(f"{svc}/v1/mailbox/example.com", headers={"X-Relay-Cloud-Ticket": ticket}) as r:
            print("mailbox:", r.status, "(404 = no mailbox, as expected)")
        async with http.get(f"{svc}/v1/mailbox/example.com", headers={"X-Relay-Cloud-Ticket": "v1.bad"}) as r:
            print("bad ticket:", r.status, "(401 expected)")
    return 0


sys.exit(asyncio.run(main()))
