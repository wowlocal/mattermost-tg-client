#!/usr/bin/env python3
"""The Standard tier's parity gate (docs/relay-cloud-handoff.md, "Tiers"): the same pages and bot commands through the
Mac tier (the phone's Swift executor in macwk_engine, MacWKEngine) and through executor_py on Playwright WebKit, and
how far they agree.

  - snapshot agreement: the element lists the bot reads (kind + name, first 60), multiset Jaccard, per page, as
    tools/relay-agent-driving-eval/agree.py measures the Mac against the simulator;
  - action outcomes: per command, the same ok and error, the same URL after it and the same page state (a probe).

PASS when the median snapshot agreement is at least 0.85 and the action outcomes agree on at least 95% of the steps.

    gate.py                      # macOS: Mac tier vs Playwright WebKit on this Mac; writes RESULTS.md
    gate.py --linux              # the Python side in the relay-cloud-browser container (Linux WPE WebKit)
    gate.py --structured --public 0  # also require structured indexes to match the text observations on local pages
    gate.py --only shop,fixtures # plans by id or group; --public N limits the public pages
    gate.py --serve-side         # (internal) the Python side over JSON lines, for --linux

Uses PLAYWRIGHT_BROWSERS_PATH (default ~/relay-builds/cloud-handoff/ms-playwright) and the Mac engine at
~/relay-builds/cloudhandoff-cloud/macwk_engine (built with macwk/build.sh when missing). Serves the local pages on
127.0.0.1 only. Prints no cookie or storage values: nothing here reads them.
"""
import argparse
import asyncio
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import threading
import time
import uuid
from collections import Counter
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
INFRA = HERE.parent
REPO = INFRA.parents[1]
sys.path.insert(0, str(INFRA / "service"))
os.environ.setdefault("PLAYWRIGHT_BROWSERS_PATH", str(Path.home() / "relay-builds/cloud-handoff/ms-playwright"))

FIXTURES = REPO / "tools/relay-agent-driving-eval/fixtures"
TESTPAGE = REPO / "tools/relay-agent-browser-testpage"
CORPUS = REPO / "tools/relay-agent-driving-eval/corpus.json"
VIEWPORT = {"width": 402, "height": 874}
WALL = re.compile(r"just a moment|captcha|access denied|verify you are human|pardon our interruption|press & hold|"
                  r"are you a robot|unusual traffic|enable javascript and cookies", re.I)
# Public pages of the driving corpus that are stable and not behind bot walls (checked again at run time).
PUBLIC = ["wikipedia-article", "wikipedia-portal", "hackernews", "github-repo", "github-swift", "npm-package",
          "stackoverflow-questions", "python-docs", "mdn-click", "arxiv-list", "craigslist-sf", "todomvc-react",
          "apple-dev-home", "apple-dev-docs-wkwebview", "apple-asc-help", "apple-design-resources", "apple-iphone",
          "mui-button", "mui-slider", "shadcn-combobox", "radix-dropdown", "shoelace-button", "aria-apg-menubutton",
          "aria-apg-combobox", "flatpickr", "choices-js", "openstreetmap", "bbc-news", "imdb-title", "realworld-conduit"]


# ------------------------------------------------------------------------------------------------ sides

class LocalSide:
    """One engine of engines.py in this process: `macwk` (the Mac tier) or `webkit` (Playwright, executor_py)."""

    def __init__(self, kind):
        self.kind, self.engine, self.pw, self.sessions = kind, None, None, {}

    async def start(self):
        import engines as E
        if self.kind == "macwk":
            self.engine = await E.MacWKEngine().start()
        else:
            from playwright.async_api import async_playwright
            self.pw = await async_playwright().start()
            self.engine = await E.PlaywrightEngine(self.pw, "webkit").start()
        return self

    async def open(self):
        s = await self.engine.open(None, dict(VIEWPORT), lambda ev: None)
        sid = uuid.uuid4().hex[:8]
        self.sessions[sid] = s
        return sid

    async def exec(self, sid, event, eval_state, timeout=90):
        return await self.sessions[sid].exec_command(event, eval_state, timeout=timeout)

    async def js(self, sid, code):
        return await asyncio.wait_for(self.sessions[sid].eval(code), 15)

    async def interrupt(self, sid, reason):
        await self.sessions[sid].interrupt(reason)

    async def info(self, sid):
        return await self.js(sid, "return {ua: navigator.userAgent, maxTouchPoints: navigator.maxTouchPoints || 0, "
                                  "touch: typeof TouchEvent === 'function' && typeof Touch === 'function'};")

    async def close(self, sid):
        s = self.sessions.pop(sid, None)
        if s:
            try:
                await asyncio.wait_for(s.close(), 30)
            except Exception:
                pass

    async def stop(self):
        for sid in list(self.sessions):
            await self.close(sid)
        if self.kind == "macwk" and self.engine and self.engine.proc:
            self.engine.proc.terminate()
        if self.engine and getattr(self.engine, "browser", None):
            try:
                await self.engine.browser.close()
            except Exception:
                pass
        if self.pw:
            await self.pw.stop()


class RemoteSide:
    """The Python side in the relay-cloud-browser container (Linux WPE WebKit), over `gate.py --serve-side`."""
    kind = "linux-webkit"

    def __init__(self):
        self.proc, self.seq, self.waiting = None, 0, {}

    async def start(self):
        browsers = Path.home() / "relay-builds/cloudhandoff-cloud/linux-ms-playwright"
        older = Path.home() / "relay-builds/cloud-handoff/linux-ms-playwright"     # the hand-off matrix's Linux cache
        if not any(browsers.glob("webkit-*")) and any(older.glob("webkit-*")):
            browsers = older
        browsers.mkdir(parents=True, exist_ok=True)
        cmd = ["docker", "run", "-i", "--rm", "--network", "host", "-v", f"{INFRA}:/w/infra/relay-cloud-browser:ro", "-v", f"{browsers}:/ms-playwright",
               "-e", "PLAYWRIGHT_BROWSERS_PATH=/ms-playwright", "-e", "RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS",
               "--entrypoint", "/bin/bash", "relay-cloud-browser:0.1", "-c",
               "playwright install webkit >/dev/null 2>&1; exec python -u /w/infra/relay-cloud-browser/parity/gate.py --serve-side"]
        self.proc = await asyncio.create_subprocess_exec(*cmd, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                                                         stderr=asyncio.subprocess.DEVNULL, limit=64 << 20)
        asyncio.ensure_future(self._read())
        await self.call("ping", timeout=600)
        return self

    async def _read(self):
        while True:
            line = await self.proc.stdout.readline()
            if not line:
                for f in self.waiting.values():
                    if not f.done():
                        f.set_exception(RuntimeError("the Linux side exited"))
                return
            try:
                m = json.loads(line)
            except Exception:
                continue
            f = self.waiting.pop(m.get("id"), None)
            if f and not f.done():
                f.set_result(m)

    async def call(self, op, timeout=120, **kw):
        self.seq += 1
        f = asyncio.get_running_loop().create_future()
        self.waiting[self.seq] = f
        self.proc.stdin.write((json.dumps({"id": self.seq, "op": op, **kw}) + "\n").encode())
        await self.proc.stdin.drain()
        m = await asyncio.wait_for(f, timeout)
        if "error" in m:
            raise RuntimeError(m["error"])
        return m.get("result")

    async def open(self):
        return await self.call("open")

    async def exec(self, sid, event, eval_state, timeout=90):
        return await self.call("exec", sid=sid, event=event, eval=eval_state, timeout=timeout + 30)

    async def js(self, sid, code):
        return await self.call("js", sid=sid, code=code, timeout=20)

    async def interrupt(self, sid, reason):
        await self.call("interrupt", sid=sid, reason=reason)

    async def info(self, sid):
        return await self.call("info", sid=sid)

    async def close(self, sid):
        try:
            await self.call("close", sid=sid, timeout=40)
        except Exception:
            pass

    async def stop(self):
        if self.proc:
            self.proc.stdin.close()
            try:
                await asyncio.wait_for(self.proc.wait(), 20)
            except Exception:
                self.proc.kill()


async def serve_side():
    side = await LocalSide("webkit").start()
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=64 << 20)
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    out = sys.stdout

    async def handle(m):
        try:
            op = m["op"]
            if op == "ping":
                r = "pong"
            elif op == "open":
                r = await side.open()
            elif op == "exec":
                r = await side.exec(m["sid"], m["event"], m.get("eval") or {})
            elif op == "js":
                r = await side.js(m["sid"], m["code"])
            elif op == "interrupt":
                r = await side.interrupt(m["sid"], m["reason"])
            elif op == "info":
                r = await side.info(m["sid"])
            elif op == "close":
                r = await side.close(m["sid"])
            else:
                raise ValueError(op)
            msg = {"id": m["id"], "result": r}
        except Exception as e:
            msg = {"id": m.get("id"), "error": f"{type(e).__name__}: {e}"[:300]}
        out.write(json.dumps(msg) + "\n")
        out.flush()

    while True:
        line = await reader.readline()
        if not line:
            break
        asyncio.ensure_future(handle(json.loads(line)))
    await side.stop()


# ------------------------------------------------------------------------------------------------ plans

def event(action, args=None, sites=None):
    return {"id": uuid.uuid4().hex, "action": action, "args": json.dumps(args or {}), "bot_user_id": "parity-bot",
            "bot_username": "parity", "bot_display_name": "Parity", "channel_id": "parity", "contract_version": 2,
            "deadline": (time.time() + 120) * 1000, "task": "", "eval_allowed_sites": sites or []}


def local_plans(fx, shop, pages):
    """Command sequences over the local pages. A step names its element by what the bot reads (kind, text), resolved
    in each side's own last observation, so each side uses its own indexes."""
    probe = lambda sel: f"var e = document.querySelector({json.dumps(sel)}); return e ? (e.value !== undefined && e.tagName !== 'BUTTON' ? String(e.value) : e.textContent.trim()) : null;"
    trusted = {"trusted": True}
    plans = [
        {"id": "shop-search", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "snapshot"},
            {"do": "type", "target": {"placeholder": "Search products"}, "args": {"text": "mug"}, "state": probe("#q")},
            {"do": "click", "target": {"kind": "button", "text": "Search"}, "state": probe("#results")},
            {"do": "click", "target": {"kind": "button", "text": "Add to cart"}, "state": probe("#cart")},
            {"do": "type", "target": {"placeholder": "Search products"}, "args": {"text": "teapot", "submit": True}, "state": probe("#results")},
            {"do": "snapshot", "args": {"full": True}},
        ]},
        {"id": "shop-form", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "type", "target": {"placeholder": "Email"}, "args": {"text": "ana@example.com"}, "state": probe("#email")},
            {"do": "type", "target": {"placeholder": "Password"}, "args": {"text": "not-a-real-secret"}},
            {"do": "select", "target": {"kind": "select"}, "args": {"value": "Large"}, "state": probe("#size")},
            {"do": "select", "target": {"kind": "select"}, "args": {"value": "Huge"}},
            {"do": "set_checked", "target": {"kind": "checkbox"}, "args": {"checked": True},
             "state": "return document.getElementById('news').checked;"},
            {"do": "set_checked", "target": {"kind": "checkbox"}, "args": {"checked": False},
             "state": "return document.getElementById('news').checked;"},
            {"do": "click", "target": {"kind": "button", "text": "Sign in"}, "state": probe("#status")},
        ]},
        {"id": "shop-editors", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "scroll_to", "target": {"text": "Notes"}},
            {"do": "type", "target": {"text": "Notes"}, "args": {"text": "leave at the door"}, "state": probe("#notes-text")},
            {"do": "type", "target": {"text": "Strict editor"}, "args": {"text": "strict words"}, "state": probe("#strict-text")},
        ]},
        {"id": "shop-hover-scroll", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "snapshot", "args": {"full": True}},
            {"do": "scroll_to", "target": {"kind": "button", "text": "Categories"}},
            {"do": "hover", "target": {"kind": "button", "text": "Categories"},
             "state": "return document.getElementById('categories').classList.contains('open');"},
            {"do": "click", "target": {"kind": "link", "text": "Teapots"}, "state": probe("#menu-picked")},
            {"do": "scroll", "args": {"direction": "right"}, "state": "return Math.round(document.getElementById('carousel').scrollLeft) > 0;"},
            {"do": "scroll", "target": {"kind": "button", "text": "View "}, "args": {"direction": "right"}},
            {"do": "scroll", "args": {"direction": "left"}},
            {"do": "scroll", "args": {"direction": "top"}, "state": "return Math.round(scrollY);"},
            {"do": "scroll", "args": {"direction": "down"}},
            {"do": "scroll", "args": {"direction": "bottom"}},
            {"do": "scroll", "args": {"direction": "down"}},
            {"do": "scroll", "args": {"direction": "up"}},
            {"do": "scroll", "args": {"direction": "sideways"}},
            {"do": "snapshot", "args": {"full": True}},
            {"do": "click", "target": {"kind": "button", "text": "View Glass jar"}, "state": probe("#viewed")},
        ]},
        {"id": "shop-screenshot", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "tap_at", "args": {"x": 100, "y": 100}},
            {"do": "screenshot", "args": {"annotate": True}},
            {"do": "tap_at", "at": "#go"},
            {"do": "screenshot"},
            {"do": "tap_at", "at": "#q", "state": "return document.activeElement && document.activeElement.id;"},
            {"do": "screenshot"},
            {"do": "tap_at", "args": {"x": 5000, "y": 5000}},
            {"do": "tap_at", "args": {"x": 10}},
        ]},
        {"id": "shop-navigation", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "navigate", "args": {"url": f"{shop}/article.html"}},
            {"do": "back"},
            {"do": "forward"},
            {"do": "reload"},
            {"do": "back"},
            {"do": "back"},
            {"do": "forward"},
            {"do": "extract"},
            {"do": "status"},
            {"do": "wait", "args": {"seconds": 1}},
            {"do": "wait", "args": {"seconds": 6}, "interrupt_after": 1.0},
            {"do": "press", "args": {"key": "Tab"}},
            {"do": "console"},
            {"do": "frobnicate"},
            {"do": "click"},
            {"do": "open", "args": {"url": "javascript:alert(1)"}},
            {"do": "hand_over", "args": {"reason": "Please sign in"}},
            {"do": "close"},
        ]},
        {"id": "shop-eval", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}},
            {"do": "eval", "args": {"code": "return document.title", "purpose": "read the title", "world": "page"},
             "sites": ["127.0.0.1"], "eval": trusted, "value": True},
            {"do": "eval", "args": {"code": "return [1, 'two', {three: 3}]", "purpose": "a value"},
             "sites": ["127.0.0.1"], "eval": trusted, "value": True},
            {"do": "eval", "args": {"code": "return window.relayTestShop && window.relayTestShop.name", "purpose": "site state",
                                    "world": "isolated"}, "sites": ["127.0.0.1"], "eval": trusted, "value": True,
             "known": "no isolated world on the Python side: page globals are visible"},
            {"do": "eval", "args": {"code": "return 1", "purpose": "no site list"}, "sites": [], "eval": trusted},
            {"do": "eval", "args": {"code": "return 1", "purpose": "not approved"}, "sites": ["127.0.0.1"], "eval": {}},
            {"do": "eval", "args": {"code": "return location.host", "purpose": "site grant"}, "sites": ["127.0.0.1:*", "127.0.0.1"],
             "eval": {"origins": ["@origin"]}},
            {"do": "eval", "args": {"code": "throw new Error('boom')", "purpose": "a throw"}, "sites": ["*"], "eval": trusted},
            {"do": "eval", "args": {"code": "return (", "purpose": "a syntax error"}, "sites": ["*"], "eval": trusted},
            {"do": "eval", "args": {"code": "await new Promise(() => {})", "purpose": "never resolves", "timeout_ms": 400},
             "sites": ["*"], "eval": trusted},
            {"do": "eval", "args": {"code": "console.log('hi', {a: 1}); return 5", "purpose": "console"}, "sites": ["*"], "eval": trusted,
             "value": True},
            {"do": "eval", "args": {"code": "", "purpose": "empty"}, "sites": ["*"], "eval": trusted},
            {"do": "eval", "args": {"code": "return 1", "purpose": "\n"}, "sites": ["*"], "eval": trusted},
            {"do": "eval", "args": {"code": "return 1", "purpose": "x", "world": "main"}, "sites": ["*"], "eval": trusted},
        ]},
        {"id": "pointer-probe", "group": "shop", "steps": [
            {"do": "open", "args": {"url": f"{shop}/pointer-probe.html"}},
            *[{"do": "click", "target": {"kind": "button", "text": f"p{n} "},
               "state": f"var p = document.getElementById('p{n}'); var m = p.querySelector('.menu'); "
                        f"return m ? m.classList.contains('open') : p.querySelector('.out').textContent;"} for n in range(1, 8)],
        ]},
        {"id": "form", "group": "pages", "steps": [
            {"do": "open", "args": {"url": f"{pages}/form.html"}},
            {"do": "click", "target": {"kind": "button", "text": "Pay now"}, "state": probe("#err")},
            {"do": "type", "target": {"placeholder": "Full name"}, "args": {"text": "Ana Lima"}},
            {"do": "select", "target": {"kind": "select"}, "args": {"value": "Spain"}, "state": probe("#country")},
            {"do": "select", "target": {"kind": "radio", "text": "Express"}, "args": {"value": "on"},
             "state": "return document.querySelector('input[value=exp]').checked;"},
            {"do": "type", "target": {"placeholder": "Delivery notes"}, "args": {"text": "ring twice\nthen wait"}},
            {"do": "click", "target": {"kind": "button", "text": "Apply coupon"}},
            {"do": "scroll", "target": {"kind": "button", "exact": "Address 1"}, "args": {"direction": "down"}},
            # The first address has scrolled away. A substring search for it used to hit Address 10
            # on macOS, where more rows fit than in WPE. Pick a newly visible row on both tiers.
            {"do": "click", "target": {"kind": "button", "exact": "Address 7"}, "state": probe("#picked"),
             "expected_state": "Picked: Address 7"},
            {"do": "click", "target": {"kind": "button", "text": "Pay now"}, "state": probe("#summary")},
            {"do": "back"},
            {"do": "snapshot"},
        ]},
        {"id": "freeze", "group": "pages", "steps": [
            {"do": "open", "args": {"url": f"{pages}/freeze.html"}},
            {"do": "click", "target": {"kind": "button", "text": "Plain button"}, "state": probe("#out")},
            {"do": "click", "target": {"kind": "button", "text": "Freeze"}},
        ]},
        {"id": "fx-asc-people", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{fx}/asc-people.html"}}, {"do": "snapshot"},
            {"do": "screenshot", "args": {"annotate": True}}, {"do": "snapshot", "args": {"full": True}}]},
        {"id": "fx-pointer-everywhere", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{fx}/pointer-everywhere.html"}}, {"do": "snapshot"}]},
        {"id": "fx-calib", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{fx}/calib.html"}}, {"do": "snapshot"}, {"do": "scroll", "args": {"direction": "down"}},
            {"do": "snapshot"}]},
        {"id": "fx-calib-wide", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{fx}/calib-wide.html"}}, {"do": "snapshot"}, {"do": "scroll", "args": {"direction": "right"}}]},
        {"id": "shop-page", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{shop}/index.html"}}, {"do": "snapshot"}]},
        {"id": "shop-article", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{shop}/article.html"}}, {"do": "snapshot"}]},
        {"id": "shop-offscreen-probe", "group": "fixtures", "page": True, "steps": [
            {"do": "open", "args": {"url": f"{shop}/offscreen-probe.html"}}, {"do": "snapshot"}]},
    ]
    return plans


def public_plans(limit):
    corpus = {e["id"]: e for e in json.loads(CORPUS.read_text())}
    plans = []
    for pid in PUBLIC[:limit]:
        e = corpus[pid]
        steps = [{"do": "open", "args": {"url": e["url"]}}]
        if e.get("wait"):
            steps.append({"do": "wait", "args": {"seconds": e["wait"]}})
        steps += [{"do": "snapshot"}, {"do": "scroll", "args": {"direction": "down"}}, {"do": "scroll", "args": {"direction": "up"}}]
        plans.append({"id": pid, "group": "public", "page": True, "public": True, "steps": steps})
    return plans


# ------------------------------------------------------------------------------------------------ running

# A textarea's value can contain line breaks. Parse whole numbered elements so that the
# text observation and the structured response refer to the same set of controls.
ELEMENT = re.compile(r"^\*?\[(\d+)\]<([^\s>]+)((?: [^>]*)?)>(.*?)</\2>$", re.MULTILINE | re.DOTALL)


def elements_of(observation):
    out = []
    for m in ELEMENT.finditer(observation or ""):
        attrs = m.group(3)
        hint = re.search(r'hint="([^"]*)"', attrs)
        ph = re.search(r'placeholder="([^"]*)"', attrs)
        out.append({"index": int(m.group(1)), "kind": m.group(2), "label": m.group(4), "attrs": attrs,
                    "hint": hint.group(1) if hint else "", "placeholder": ph.group(1) if ph else ""})
    return out


def agreement(a, b):
    key = lambda els: Counter((e["kind"], (e["label"] if e["label"] != e["placeholder"] or not e["placeholder"] else "")
                               .strip().lower()[:30] or e["hint"].strip().lower()[:30]) for e in els[:60])
    ka, kb = key(a), key(b)
    union = sum((ka | kb).values())
    return sum((ka & kb).values()) / union if union else 1.0


def resolve(target, els):
    for e in els:
        if target.get("kind") and e["kind"] != target["kind"]:
            continue
        if target.get("exact") and e["label"] != target["exact"]:
            continue
        if target.get("placeholder") and target["placeholder"].lower() not in e["placeholder"].lower():
            continue
        if target.get("text") and target["text"].lower() not in (e["label"] + " " + e["hint"]).lower():
            continue
        return e["index"]
    return None


def norm_url(u):
    return (u or "").replace("host.docker.internal", "127.0.0.1").rstrip("/")


async def run_step(side, sid, step, ctx):
    """One step on one side: the command built from that side's last observation; the result and the state after."""
    args = dict(step.get("args") or {})
    rec = {"do": step["do"]}
    if step.get("target"):
        idx = resolve(step["target"], ctx["els"])
        if idx is None:
            rec.update({"ok": None, "error": "target_not_found"})
            return rec
        args["index"] = idx
        rec["index"] = idx
    if step.get("at"):
        try:
            pt = await side.js(sid, "var r = document.querySelector(" + json.dumps(step["at"]) + ").getBoundingClientRect(); "
                                    "return [Math.round(r.left + r.width / 2), Math.round(r.top + r.height / 2)];")
            args["x"], args["y"] = pt
        except Exception as e:
            rec.update({"ok": None, "error": f"probe_failed {type(e).__name__}"})
            return rec
    ev = step.get("eval") or {}
    if ev.get("origins") == ["@origin"]:
        ev = {"origins": [ctx["origin"]]}
    t = time.time()
    try:
        task = asyncio.ensure_future(side.exec(sid, event(step["do"], args, step.get("sites")), ev))
        if step.get("interrupt_after"):
            await asyncio.sleep(step["interrupt_after"])
            await side.interrupt(sid, "the person took the page over")
        r = await task
    except Exception as e:
        r = {"ok": False, "error": f"exec_failed {type(e).__name__}", "outcome": str(e)[:200]}
    rec["ms"] = int((time.time() - t) * 1000)
    rec["ok"], rec["error"] = r.get("ok"), r.get("error")
    if isinstance(rec["error"], dict):
        rec["error"] = "(eval error)"
    rec["outcome"] = (r.get("outcome") or "")[:400]
    rec["url"] = r.get("url")
    for k in ("blockers", "image_width", "image_height", "approval", "world", "type", "timed_out", "handover_kind"):
        if k in r:
            rec[k] = r[k]
    if "value" in r and step.get("value"):
        rec["value"] = r["value"]
    rec["keys"] = sorted(r)
    if r.get("observation"):
        rec["observation"] = r["observation"]
        ctx["els"] = elements_of(r["observation"])
        rec["elements"] = ctx["els"]
        if args.get("structured"):
            data = r.get("observation_data") or {}
            rows = data.get("elements")
            rec["structured_ok"] = (data.get("version") == 1 and isinstance(rows, list) and
                                    [el.get("index") for el in rows] == [el["index"] for el in ctx["els"]])
        m = re.match(r"URL: (\S+)", r["observation"])
        if m:
            u = m.group(1).split("://", 1)
            if len(u) == 2:
                ctx["origin"] = u[0] + "://" + u[1].split("/", 1)[0]
    if step.get("state"):
        try:
            rec["state"] = await side.js(sid, step["state"])
        except Exception as e:
            rec["state"] = f"(probe failed: {type(e).__name__})"
    return rec


async def run_plan(sides, plan):
    """The plan on every side at once (step by step together, so live pages change as little as possible between
    them)."""
    sids = await asyncio.gather(*(s.open() for s in sides))
    ctxs = [{"els": [], "origin": ""} for _ in sides]
    out = {"id": plan["id"], "group": plan["group"], "page": plan.get("page", False), "steps": []}
    try:
        for step in plan["steps"]:
            recs = await asyncio.gather(*(run_step(s, sid, step, c) for s, sid, c in zip(sides, sids, ctxs)))
            out["steps"].append({"step": {k: v for k, v in step.items() if k != "state"}, "sides": recs})
            if step["do"] == "click" and step.get("target", {}).get("text") == "Freeze":
                await asyncio.sleep(16)          # let the busy loop end before the sessions close
    finally:
        await asyncio.gather(*(s.close(sid) for s, sid in zip(sides, sids)))
    return out


def compare_step(st):
    a, b = st["sides"]
    why = []
    if "expected_state" in st["step"] and any(side.get("state") != st["step"]["expected_state"] for side in (a, b)):
        why.append(f"expected {st['step']['expected_state']}")
    if a.get("ok") != b.get("ok"):
        why.append(f"ok {a.get('ok')} vs {b.get('ok')}")
    if a.get("error") != b.get("error"):
        why.append(f"error {a.get('error')} vs {b.get('error')}")
    if not a.get("structured_ok", True) or not b.get("structured_ok", True):
        why.append("missing structured observation or inconsistent indexes")
    if norm_url(a.get("url")) != norm_url(b.get("url")):
        why.append(f"url {a.get('url')} vs {b.get('url')}")
    if "state" in a or "state" in b:
        if a.get("state") != b.get("state"):
            why.append(f"state {json.dumps(a.get('state'))[:80]} vs {json.dumps(b.get('state'))[:80]}")
    return why


def walled(plan_result):
    for st in plan_result["steps"]:
        for r in st["sides"]:
            obs = r.get("observation") or ""
            if WALL.search(obs[:3000]) or "captcha" in (r.get("blockers") or []):
                return True
    return False


def report(results, names, infos, started, args, duration=None):
    page_rows, step_rows, diffs, known, agreements, skipped = [], [], [], [], [], []
    steps_total = steps_agree = 0
    for pr in results:
        if pr.get("public") and walled(pr):
            skipped.append(pr["id"])
            continue
        snaps = [st for st in pr["steps"] if st["step"]["do"] in ("snapshot",) and all(r.get("elements") is not None for r in st["sides"])]
        if pr["page"] and snaps:
            first = snaps[0]
            ea, eb = first["sides"][0]["elements"], first["sides"][1]["elements"]
            ag = agreement(ea, eb)
            agreements.append(ag)
            page_rows.append((pr["id"], pr["group"], len(ea), len(eb), ag))
        for n, st in enumerate(pr["steps"]):
            why = compare_step(st)
            steps_total += 1
            if not why:
                steps_agree += 1
            else:
                diffs.append((pr["id"], n, st["step"]["do"], why, [r.get("outcome", "")[:160] for r in st["sides"]]))
            if st["step"].get("known") or ("value" in st["sides"][0] and st["sides"][0].get("value") != st["sides"][1].get("value")):
                known.append((pr["id"], n, st["step"].get("known") or "eval value differs",
                              [json.dumps(r.get("value"))[:80] for r in st["sides"]]))
    median = statistics.median(agreements) if agreements else 0.0
    rate = steps_agree / steps_total if steps_total else 0.0
    passed = median >= 0.85 and rate >= 0.95
    lines = [f"# Standard tier parity gate: {names[0]} vs {names[1]}", "",
             f"Run {time.strftime('%Y-%m-%d %H:%M', time.localtime(started))}, "
             f"{int(duration if duration is not None else time.time() - started)} s, "
             f"`parity/gate.py {' '.join(args)}`".rstrip(), "",
             f"**VERDICT: {'PASS' if passed else 'FAIL'}** — median snapshot agreement {median:.2f} over {len(agreements)} pages "
             f"(gate ≥ 0.85); action outcomes agree on {steps_agree}/{steps_total} steps = {rate:.1%} (gate ≥ 95%).", "",
             "## Engines", ""]
    for nm, inf in zip(names, infos):
        lines.append(f"- **{nm}**: maxTouchPoints {inf.get('maxTouchPoints')}, Touch/TouchEvent constructors "
                     f"{'yes' if inf.get('touch') else 'no'} → the page script's tap path is "
                     f"**{'a finger (touch events)' if inf.get('maxTouchPoints') and inf.get('touch') else 'the mouse'}**; UA `{inf.get('ua')}`")
    lines += ["", "## Snapshot agreement (kind + name, first 60, multiset Jaccard)", "",
              f"| page | group | {names[0]} listed | {names[1]} listed | agreement |", "|---|---|---|---|---|"]
    for pid, grp, na, nb, ag in sorted(page_rows, key=lambda r: r[4]):
        lines.append(f"| {pid} | {grp} | {na} | {nb} | {ag:.0%} |")
    if agreements:
        lines.append(f"\n{len(agreements)} pages: median {median:.0%}, {sum(1 for x in agreements if x >= 0.95)} at 95% or more, "
                     f"{sum(1 for x in agreements if x >= 0.85)} at 85% or more.")
    if skipped:
        lines.append(f"\nSkipped (a bot wall on either side): {', '.join(skipped)}.")
    lines += ["", "## Action outcomes", "", f"{steps_agree} of {steps_total} steps agree (ok, error, URL after, page state probe).", ""]
    if diffs:
        lines += ["| plan | step | action | difference | outcomes |", "|---|---|---|---|---|"]
        for pid, n, do, why, outs in diffs:
            o = " / ".join(x.replace("|", "\\|").replace("\n", " ") for x in outs)
            lines.append(f"| {pid} | {n} | {do} | {'; '.join(why).replace('|', '/')} | {o} |")
    if known:
        lines += ["", "## Known differences (reported, not gating)", "", "| plan | step | what | values |", "|---|---|---|---|"]
        for pid, n, what, vals in known:
            lines.append(f"| {pid} | {n} | {what} | {' vs '.join(v.replace('|', '/') for v in vals)} |")
    lines += ["", "## Notes", "",
              "- Both sides run the phone's page scripts (js/agent, checked against the Swift sources by sync_js.py before "
              "the run); the Python side runs them in the page's main world under a random namespace (no isolated world).",
              "- eval on the Python side always runs in the page's world: its results say `world: \"page\"`, "
              "`world_requested` and a `note` when the bot asked for the isolated one (the known difference above).",
              "- Tap path: the page script copies a finger only where navigator.maxTouchPoints > 0 and Touch/TouchEvent "
              "exist. Every engine measured here reports maxTouchPoints 0 (Playwright's has_touch does not raise it), so all "
              "take the mouse path, as the Mac tier does; the phone itself takes the finger path.",
              "- A Playwright page starts with an about:blank history entry that a WKWebView lacks: `back` onto it is "
              "answered \"cannot go back: no history\" and the page goes forward again (a reload of that page).",
              "- Snapshot lists differ where layout differs: fonts (Linux has no Apple system fonts, so less fits in the "
              "viewport), and live pages that changed between the two loads. Steps whose target is not on one side's screen "
              "count as differences.",
              "- Public pages behind a bot wall on either side are skipped; local pages are run one at a time, public ones "
              "three at a time, each step on both sides at once."]
    return "\n".join(lines) + "\n", passed, median, rate


# ------------------------------------------------------------------------------------------------ main

class FixtureHandler(SimpleHTTPRequestHandler):
    def handle(self):
        try:
            super().handle()
        except (ConnectionResetError, BrokenPipeError):
            # Closing the browser context also closes speculative and unfinished requests.
            pass

    def parse_request(self):
        if not super().parse_request():
            return False
        # With an HTTP proxy configured, macOS WebKit can send an absolute-form request
        # directly to the loopback origin. http.server treats the scheme as a directory.
        if self.path.startswith("http://"):
            url = urlsplit(self.path)
            if url.netloc != f"127.0.0.1:{self.server.server_port}":
                self.send_error(400, "unexpected fixture origin")
                return False
            self.path = (url.path or "/") + ("?" + url.query if url.query else "")
        return True

    def log_message(self, fmt, *args):
        pass


def serve_dir(path):
    # Bind before returning so concurrent runs cannot share a port or another checkout's pages.
    server = ThreadingHTTPServer(("127.0.0.1", 0), partial(FixtureHandler, directory=str(path)))
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True).start()
    return server


async def main_async(a):
    started = time.time()
    if subprocess.run([sys.executable, str(HERE / "sync_js.py"), "--check"]).returncode != 0:
        raise SystemExit("js/agent is out of sync with the Swift sources: run parity/sync_js.py")
    import engines as E
    if not E.MacWKEngine.BIN.exists():
        subprocess.run([str(INFRA / "macwk/build.sh")], check=True)
    servers = [serve_dir(folder) for folder in (FIXTURES, TESTPAGE, HERE / "pages")]
    plans = local_plans(*(f"http://127.0.0.1:{server.server_port}" for server in servers))
    plans += public_plans(a.public)
    if a.structured:
        from executor_py import STRUCTURED_ACTIONS
        for plan in plans:
            for step in plan["steps"]:
                if step["do"] in STRUCTURED_ACTIONS:
                    step.setdefault("args", {})["structured"] = True
    if a.only:
        want = set(a.only.split(","))
        plans = [p for p in plans if p["id"] in want or p["group"] in want]
    mac = await LocalSide("macwk").start()
    py = await (RemoteSide().start() if a.linux else LocalSide("webkit").start())
    names = ["Mac tier (Swift executor, macOS WKWebView)",
             "Linux Playwright WebKit (WPE), executor_py" if a.linux else "Playwright WebKit on macOS, executor_py"]
    sides = [mac, py]
    infos = []
    try:
        for s in sides:
            sid = await s.open()
            try:
                infos.append(await s.info(sid))
            except Exception as e:
                infos.append({"ua": f"(failed: {type(e).__name__})"})
            await s.close(sid)
        # local plans one at a time (their timing is the point), public pages a few at a time
        sems = {False: asyncio.Semaphore(1), True: asyncio.Semaphore(a.concurrency)}
        results = []

        async def one(plan):
            async with sems[bool(plan.get("public"))]:
                t = time.time()
                try:
                    r = await asyncio.wait_for(run_plan(sides, plan), 600)
                except Exception as e:
                    r = {"id": plan["id"], "group": plan["group"], "page": plan.get("page", False), "steps": [],
                         "error": f"{type(e).__name__}: {e}"[:200]}
                r["public"] = plan.get("public", False)
                agree = sum(1 for st in r["steps"] if not compare_step(st))
                print(f"{plan['id']:28s} {agree}/{len(r['steps'])} steps agree  {int(time.time() - t)} s", flush=True)
                results.append(r)
        await asyncio.gather(*(one(p) for p in plans if not p.get("public")))
        await asyncio.gather(*(one(p) for p in plans if p.get("public")))
    finally:
        for s in sides:
            try:
                await s.stop()
            except Exception:
                pass
        for server in servers:
            server.shutdown()
            server.server_close()
    order = {p["id"]: n for n, p in enumerate(plans)}
    results.sort(key=lambda r: order[r["id"]])
    raw = Path(a.raw or (Path.home() / "relay-builds/cloudhandoff-cloud/parity"))
    raw.mkdir(parents=True, exist_ok=True)
    tag = "linux" if a.linux else "macos"
    (raw / f"results-{tag}.json").write_text(json.dumps({"names": names, "infos": infos, "plans": results, "started": started,
                                                         "duration": time.time() - started, "args": sys.argv[1:]}, indent=1))
    text, passed, median, rate = report(results, names, infos, started, sys.argv[1:])
    out = Path(a.md) if a.md else HERE / ("RESULTS-linux.md" if a.linux else "RESULTS.md")
    out.write_text(text)
    print(text.split("\n")[4])
    print(f"wrote {out} and {raw / f'results-{tag}.json'}")
    return 0 if passed else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--serve-side", action="store_true")
    ap.add_argument("--linux", action="store_true")
    ap.add_argument("--structured", action="store_true")
    ap.add_argument("--only")
    ap.add_argument("--public", type=int, default=len(PUBLIC))
    ap.add_argument("--concurrency", type=int, default=3)
    ap.add_argument("--md")
    ap.add_argument("--raw")
    ap.add_argument("--report", help="write the markdown again from a results JSON (no run)")
    a = ap.parse_args()
    if a.serve_side:
        asyncio.run(serve_side())
        return
    if a.report:
        d = json.loads(Path(a.report).read_text())
        text, passed, _, _ = report(d["plans"], d["names"], d["infos"], d.get("started", Path(a.report).stat().st_mtime),
                                    d.get("args", ["--report", Path(a.report).name]), d.get("duration", 0))
        Path(a.md or HERE / "RESULTS.md").write_text(text)
        print(text.split("\n")[4])
        sys.exit(0 if passed else 1)
    sys.exit(asyncio.run(main_async(a)))


if __name__ == "__main__":
    main()
