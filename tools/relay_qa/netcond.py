#!/usr/bin/env python3
"""The runner's network conditioner for one device (`q.net`): 127.0.0.1:<port> -> 127.0.0.1:8065 (mmdev), on the
mini, shared to Mojo by `qa.py up`. The device's account is logged in through <port>, so only that device is
affected. Mode file ~/relay-builds/qa/net/<port>.mode, read on every connection and chunk:
  pass     forward as is
  offline  refuse new connections and cut the open ones (as a dead network: the app gets no answer)
  slow     300 ms per chunk plus 16 KB/s
usage: netcond.py <port> [--target 127.0.0.1:8065]"""
import asyncio
import os
import sys

PORT = int(sys.argv[1])
TARGET = sys.argv[sys.argv.index("--target") + 1] if "--target" in sys.argv else "127.0.0.1:8065"
TH, TP = TARGET.rsplit(":", 1)
NET_DIR = os.path.join(os.environ.get("RELAY_QA_HOME", os.path.expanduser("~/relay-builds/qa")), "net")
MODE = os.path.join(NET_DIR, "%d.mode" % PORT)
conns = set()


def mode():
    try:
        return open(MODE).read().strip() or "pass"
    except OSError:
        return "pass"


async def pipe(reader, writer):
    try:
        while True:
            m = mode()
            if m == "offline":
                break
            data = await reader.read(4096 if m == "slow" else 65536)
            if not data:
                break
            if m == "slow":
                await asyncio.sleep(0.3 + len(data) / 16384.0)
            writer.write(data)
            await writer.drain()
    except Exception:  # noqa: BLE001
        pass
    finally:
        try:
            writer.close()
        except Exception:  # noqa: BLE001
            pass


async def handle(cr, cw):
    if mode() == "offline":
        cw.close()
        return
    try:
        sr, sw = await asyncio.open_connection(TH, int(TP))
    except Exception:  # noqa: BLE001
        cw.close()
        return
    conns.add((cw, sw))
    await asyncio.gather(pipe(cr, sw), pipe(sr, cw))
    conns.discard((cw, sw))


async def watcher():
    last = None
    while True:
        m = mode()
        if m != last and m == "offline":
            for cw, sw in list(conns):
                for w in (cw, sw):
                    try:
                        w.close()
                    except Exception:  # noqa: BLE001
                        pass
        last = m
        await asyncio.sleep(0.3)


async def main():
    os.makedirs(NET_DIR, exist_ok=True)
    if not os.path.exists(MODE):
        open(MODE, "w").write("pass\n")
    server = await asyncio.start_server(handle, "127.0.0.1", PORT)
    asyncio.create_task(watcher())
    async with server:
        await server.serve_forever()

asyncio.run(main())
