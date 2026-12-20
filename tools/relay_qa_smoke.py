#!/usr/bin/env python3
"""Relay QA smoke (docs/relay-qa-checklist.md): the browser's most important flows, driven like a person drives them —
real taps, typing and Return through AXe, checked by what is on the screen (the accessibility tree a VoiceOver user
hears), not by the debug remote's state. It exists because the scripted v2/v3 checks (69/69 green) only ever walked the
happy path through the debug remote and «+» shipped replacing the page on screen.

No release without this run and its report (docs/relay-qa-checklist.md, "The rule").

    # on the simulator's host (Mojo), a debug or release build of Relay installed and logged in:
    tools/relay_qa_smoke.py --udid <sim> --axe <path to AXe> --out DIR

    # from the mini, the simulator on Mojo (device calls go through Rex; the dev bot's token never leaves the mini):
    set -a; . ~/.hermes/profiles/relaybrowser/.env; set +a
    tools/relay_qa_smoke.py --udid 50C89706-9F27-4A37-9142-71231DAF2529 --rex-host Mojo --rex-session mojo-build-jobs \\
        --sync --out ~/relay-builds/qa/smoke-<build> [--agent]

Flows (each a numbered row of the checklist; a FAIL names the row):
  S1  Apps → Browser: the start page, no keyboard, «Поиск или адрес»
  S8  typing «dns» over the start page lists «Сайты» and «Поиск»
  N1  an address typed and Go: the page opens (the fixture's «В корзину»), the bar shows its host
  N5  a second page, then ‹: back on the first; ‹ on the first page keeps the tab
  T1  ⧉ → «+»: a new start page, and ⧉ lists both tabs (the owner's bug: «+» replaced the page)
  T2  ⧉ → the other card: it comes forward, both still listed
  T3  ⧉ → the current card: the overview closes, the page stays
  T4  ✕ on the minimized card, then on the current one: «Вкладок нет», back to the chats, no strip left
  T10 a minimized start page: Telegram's strip reads «Новая вкладка», not about:blank
  N7  ⋯: one language in the menu (no "Close"/"Reload" beside «Свернуть в чат»)
  G*  (--agent, needs RELAY_BROWSER_MM_URL/_MM_TOKEN/_USER_ID/_CHANNEL_ID): the dev bot opens a page; the person allows
      it on the card; the island opens it; ⧉ → «+» keeps the agent's card; ✕ on a live agent card asks first
      (Отмена keeps it, Стоп stops it)

Needs the fixtures on the simulator host's 127.0.0.1:8895 (tools/relay-browser-v2-fixtures). Writes DIR/report.md,
DIR/report.json and one screenshot per step. Exit status 1 when a check fails.
"""
import argparse
import base64
import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import threading
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
RELAY = "org.relaychat.Relay"
FIXTURES = "http://127.0.0.1:8895"

# The remote side of a call through Rex: runs one program with the given argv, keeps stdout, stderr and the exit status
# in files the client copies back.
REMOTE = r'''
import base64, json, os, subprocess, sys
spec = json.loads(base64.b64decode(sys.argv[1]))
env = dict(os.environ, LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8", PYTHONIOENCODING="utf-8")
env.update({k: os.path.expanduser(v) for k, v in (spec.get("env") or {}).items()})
p = subprocess.run([os.path.expanduser(x) for x in spec["argv"]], capture_output=True, env=env, cwd=os.path.expanduser(spec["cwd"]), stdin=subprocess.DEVNULL)
open(spec["out"] + ".stdout", "wb").write(p.stdout)
open(spec["out"] + ".stderr", "wb").write(p.stderr)
open(spec["out"] + ".rc", "w").write(str(p.returncode))
'''


class Device:
    """The simulator: AXe, simctl and the debug remote, here or on another Mac through Rex."""

    def __init__(self, a):
        self.udid = a.udid
        self.rex_host = a.rex_host
        self.rex_session = a.rex_session
        self.remote_root = a.remote_root
        if self.rex_host:
            self.axe_bin = a.axe or f"{self.remote_root}/axe/bundled/axe"
            self.remote_py = f"{self.remote_root}/tools/relay-remote.py"
            self.env = {"AXE": self.axe_bin}
            if a.developer_dir:
                self.env["DEVELOPER_DIR"] = a.developer_dir
        else:
            self.axe_bin = a.axe or os.environ.get("AXE") or "axe"
            self.remote_py = os.path.join(HERE, "relay-remote.py")
            self.env = {}
        self.width = 402.0
        self.height = 874.0

    # Transport

    def run(self, argv, fetch=None):
        """(status, stdout) of argv on the simulator's host; `fetch` = (remote path, local path) copied back after."""
        if not self.rex_host:
            env = dict(os.environ, **self.env)
            p = subprocess.run(argv, capture_output=True, env=env)
            return p.returncode, p.stdout.decode("utf-8", "replace")
        job = f"/tmp/relay-qa-smoke-{uuid.uuid4().hex[:12]}"
        argv = [job + ".png" if x == "@PNG@" else x for x in argv]
        spec = base64.b64encode(json.dumps({"argv": argv, "out": job, "cwd": "~", "env": self.env}).encode()).decode()
        script = base64.b64encode(REMOTE.encode()).decode()
        rex = ["rex", "--timeout", "300s", "-S", self.rex_host]
        cmd = f"python3 -c \"import base64;exec(base64.b64decode('{script}'))\" {spec}"
        r = subprocess.run(rex + ["run", "-s", self.rex_session, "--focus=false", "--label", "relay-qa-smoke", "--json",
                                  "--wait", "--shell=none", "--", "/bin/bash", "-lc", cmd], capture_output=True, text=True)
        names = [job + ".stdout", job + ".rc"] + ([job + ".png"] if fetch else [])
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(rex + ["cp", "-s", self.rex_session] + [":" + n for n in names] + [d + "/"], capture_output=True)
            base = os.path.join(d, os.path.basename(job))
            out = open(base + ".stdout", "rb").read().decode("utf-8", "replace") if os.path.exists(base + ".stdout") else ""
            rc = open(base + ".rc").read().strip() if os.path.exists(base + ".rc") else "99"
            if fetch and os.path.exists(base + ".png"):
                os.replace(base + ".png", fetch)
        subprocess.Popen(rex + ["run", "-s", self.rex_session, "--focus=false", "--shell=none", "--", "/bin/sh", "-c", f"rm -f {job}.*"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            window = json.loads(r.stdout.splitlines()[0]).get("window_id", "")
            if window:
                subprocess.Popen(rex + ["window", "close", "-s", self.rex_session, window], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (ValueError, IndexError):
            pass
        return int(rc) if rc.lstrip("-").isdigit() else 99, out

    # The screen

    def elements(self):
        """Every labelled element on screen: type, label, value, frame (points)."""
        rc, raw = self.run([self.axe_bin, "describe-ui", "--udid", self.udid])
        start = raw.find("[")
        try:
            tree = json.loads(raw[start:]) if start >= 0 else []
        except ValueError:
            return []
        out = []

        def walk(node):
            frame = node.get("frame") or {}
            label, value = node.get("AXLabel"), node.get("AXValue")
            e = {"type": node.get("type") or "", "label": label or "", "value": "" if value is None else str(value), "id": node.get("AXUniqueId") or "",
                 "x": float(frame.get("x", 0)), "y": float(frame.get("y", 0)),
                 "w": float(frame.get("width", 0)), "h": float(frame.get("height", 0))}
            if e["type"] == "Application":
                self.width, self.height = e["w"] or self.width, e["h"] or self.height
            if label or value or e["id"]:
                cx, cy = e["x"] + e["w"] / 2, e["y"] + e["h"] / 2
                if 0 <= cx <= self.width and 0 <= cy <= self.height and e["w"] > 0 and e["h"] > 0:
                    out.append(e)
            for child in node.get("children") or []:
                walk(child)

        for node in tree:
            walk(node)
        return out

    def by_id(self, identifier, elements=None, prefix=False):
        """Elements with this accessibilityIdentifier (or starting with it)."""
        els = elements if elements is not None else self.elements()
        return [e for e in els if (e["id"].startswith(identifier) if prefix else e["id"] == identifier)]

    def tap_id(self, identifier):
        found = self.by_id(identifier)
        if not found:
            return None
        e = found[0]
        self.tap_xy(e["x"] + e["w"] / 2, e["y"] + e["h"] / 2)
        return e

    def wait_id(self, identifier, timeout=10.0, prefix=False):
        end = time.time() + timeout
        while True:
            found = self.by_id(identifier, prefix=prefix)
            if found or time.time() > end:
                return found
            time.sleep(0.6)

    def find(self, label, exact=False, type=None, below=None, above=None, elements=None):
        found = []
        for e in elements if elements is not None else self.elements():
            text = e["label"].lower()
            if (text != label.lower()) if exact else (label.lower() not in text):
                continue
            if type and e["type"].lower() != type.lower():
                continue
            cy = e["y"] + e["h"] / 2
            if below is not None and cy < below:
                continue
            if above is not None and cy > above:
                continue
            found.append(e)
        return found

    def text(self):
        """What the screen shows, read by OCR (web pages are not in the accessibility tree AXe reads): [(text, frame)]."""
        local = os.environ.get("RELAY_QA_LOCAL_OCR")
        if local and self.rex_host:
            # OCR on this Mac (see tools/relay_qa/device.py `_texts_here`): the device host's Vision may be wedged.
            return self._text_here(local)
        if self.rex_host:
            argv = ["python3", f"{self.remote_root}/tools/relay-axe.py", self.udid, "ocr"]
        else:
            argv = [sys.executable, os.path.join(HERE, "relay-axe.py"), self.udid, "ocr"]
        rc, out = self.run(argv)
        found = []
        for line in out.splitlines():
            m = re.match(r'Text "(.*)" @(-?\d+),(-?\d+) (\d+)x(\d+)', line.strip())
            if m:
                found.append({"type": "Text", "label": m.group(1), "value": "", "x": float(m.group(2)), "y": float(m.group(3)),
                              "w": float(m.group(4)), "h": float(m.group(5))})
        return found

    def _text_here(self, binary):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "s.png")
            self.shot(path)
            app = next((e for e in self.elements() if e.get("type") == "Application"), None)
            width_px = int(subprocess.check_output(["sips", "-g", "pixelWidth", path], text=True).split()[-1])
            width_pt = (app or {}).get("w") or width_px / 3.0
            out = subprocess.check_output([binary, path, str(width_px / width_pt)], text=True, timeout=60)
        return [{"type": "Text", "label": t["text"], "value": "", "x": t["x"], "y": t["y"], "w": t["w"], "h": t["h"]}
                for t in json.loads(out)]

    def wait_text(self, label, timeout=12.0):
        """Until OCR reads `label` on screen."""
        end = time.time() + timeout
        while True:
            found = [e for e in self.text() if label.lower() in e["label"].lower()]
            if found or time.time() > end:
                return found
            time.sleep(0.8)

    def tap_text(self, label, exact=True, below=None, above=None):
        """Touches text read by OCR (Telegram's alerts and action sheets are not in the accessibility tree)."""
        for e in self.text():
            text = e["label"].strip().lower()
            if (text != label.lower()) if exact else (label.lower() not in text):
                continue
            if below is not None and e["y"] < below or above is not None and e["y"] > above:
                continue
            self.tap_xy(e["x"] + e["w"] / 2, e["y"] + e["h"] / 2)
            return e
        return None

    def wait(self, label, timeout=12.0, **kw):
        end = time.time() + timeout
        while True:
            found = self.find(label, **kw)
            if found or time.time() > end:
                return found
            time.sleep(0.6)

    def gone(self, label, timeout=8.0, **kw):
        end = time.time() + timeout
        while True:
            if not self.find(label, **kw):
                return True
            if time.time() > end:
                return False
            time.sleep(0.6)

    def tap(self, label, index=0, **kw):
        found = self.find(label, **kw)
        if len(found) <= index:
            return None
        e = found[index]
        self.tap_xy(e["x"] + e["w"] / 2, e["y"] + e["h"] / 2)
        return e

    def tap_xy(self, x, y):
        self.run([self.axe_bin, "touch", "-x", "%.1f" % x, "-y", "%.1f" % y, "--down", "--up", "--delay", "0.12", "--udid", self.udid])

    def type(self, text):
        self.run([self.axe_bin, "type", text, "--udid", self.udid])

    def key(self, code):
        # A one-key sequence reaches every text field (relay-axe.py).
        self.run([self.axe_bin, "key-sequence", "--keycodes", str(code), "--udid", self.udid])

    def shot(self, path):
        if self.rex_host:
            self.run(["xcrun", "simctl", "io", self.udid, "screenshot", "@PNG@"], fetch=path)
        else:
            self.run(["xcrun", "simctl", "io", self.udid, "screenshot", path])

    def relaunch(self):
        self.run(["xcrun", "simctl", "terminate", self.udid, RELAY])
        time.sleep(1.0)
        self.run(["xcrun", "simctl", "launch", self.udid, RELAY])

    def debug(self, action, **kw):
        """The debug remote (debug builds only); {} on a release build."""
        rc, out = self.run(["python3", self.remote_py, self.udid, action] + [f"{k}={v}" for k, v in kw.items()])
        try:
            return json.loads(out)
        except ValueError:
            return {}


class Smoke:
    def __init__(self, a, device):
        self.a = a
        self.d = device
        self.results = []
        self.step = 0
        self.lang = "ru"
        os.makedirs(a.out, exist_ok=True)

    def check(self, row, name, ok, detail=""):
        self.step += 1
        shot = f"{self.step:02d}-{row}.png"
        self.d.shot(os.path.join(self.a.out, shot))
        self.results.append({"row": row, "name": name, "ok": bool(ok), "detail": str(detail)[:300], "shot": shot})
        print(("  ok   " if ok else "  FAIL ") + f"{row} {name}" + ("" if ok else f"  ({str(detail)[:160]})"), flush=True)
        return ok

    # Helpers that read like the person's actions

    BAR = {"Back": "relay-browser-back", "Адрес": "relay-browser-address", "Вкладки": "relay-browser-tabs", "Меню": "relay-browser-menu"}

    def L(self, en, ru):
        """Relay's words follow Telegram's language (pipeline CHAT-001): the text in the language the app shows."""
        return ru if self.lang == "ru" else en

    def detect_language(self):
        """Telegram's language, read off the bar's ⧉ (its label is Relay's word in it)."""
        tabs = self.d.by_id("relay-browser-tabs")
        if tabs:
            self.lang = "ru" if re.search("[А-Яа-яЁё]", tabs[0]["label"]) else "en"

    def bar_button(self, label):
        """The bottom bar's buttons, by their identifiers (Back, Address, Tabs, Menu)."""
        return self.d.tap_id(self.BAR[label])

    def open_tabs(self):
        self.bar_button("Вкладки")
        return self.d.wait_id("relay-tab-overview-done", timeout=6)

    def overview_cards(self, group=None):
        """The overview's cards (their picture buttons, `relay-tab-card-<group>-open`), optionally of one group."""
        els = self.d.elements()
        cards = [e for e in els if e["id"].startswith("relay-tab-card-") and e["id"].endswith("-open")]
        for c in cards:
            c["group"] = c["id"][len("relay-tab-card-"):-len("-open")]
        if group:
            cards = [c for c in cards if c["group"] == group]
        return cards, els

    def overview_gone(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            if not self.d.by_id("relay-tab-overview-done"):
                return True
            time.sleep(0.6)
        return False

    def heading(self, els, prefix):
        for e in els:
            if e["type"] == "Heading" and e["label"].upper().startswith(prefix.upper()):
                return e["label"]
        return ""

    def navigation(self):
        """(browsers on the navigation, minimized browsers, a watched agent page) from the debug remote; None on a
        release build. Telegram's minimized strip is hidden while a browser is shown, so the screen cannot say."""
        extra = self.d.debug("agent-browser", do="state").get("extra") or {}
        if "browsersOnStack" not in extra:
            return None
        return extra.get("browsersOnStack"), extra.get("browsersMinimized"), extra.get("watchedScreen")

    def strip(self):
        """The text of Telegram's minimized strip at the bottom of the chats (not in the accessibility tree)."""
        return [e["label"] for e in self.d.text() if e["y"] > self.d.height - 120]

    def plus(self):
        return self.d.tap_id("relay-tab-overview-new")

    def close_card(self, card):
        # A card's ✕ sits at its bottom right.
        els = self.d.elements()
        for e in [x for x in els if x["id"].startswith("relay-tab-card-close-")]:
            if card["x"] <= e["x"] + e["w"] / 2 <= card["x"] + card["w"] and card["y"] <= e["y"] <= card["y"] + card["h"] + 8:
                self.d.tap_xy(e["x"] + e["w"] / 2, e["y"] + e["h"] / 2)
                return True
        return False

    def start_page(self, timeout=8.0):
        """The start page is on screen (one of its sections, or its empty line)."""
        return self.d.wait_id("relay-browser-start-page", timeout=timeout)

    def go(self, address):
        self.bar_button("Адрес")
        time.sleep(0.8)
        # The field over the start page is empty; over a page it opens with the address selected, so typing replaces it.
        # (An 80-key clear left AXe unable to open its automation session for a minute on rc-3: N1..T4 read nothing.)
        self.d.type(address)
        self.d.key(40)
        time.sleep(1.5)

    # The flows

    def run(self):
        d = self.d
        print("setup: relaunch Relay (no browsers, no minimized strip)")
        d.relaunch()
        if not d.wait_id("relay-tabbar-accessory", timeout=40):
            self.check("S1", "Relay is up on the chats", False, "no Apps button")
            return
        # Keep the simulator drawing (debug builds): a headless simulator answers AXe and screenshots on a display
        # refresh, and since the otter rests when idle (rc-3 PERF-003) nothing moved on a still page; after the
        # address's long key sequence AXe timed out creating its automation session (N1..T4 read nothing).
        d.debug("agent-browser", do="frames", on="1")
        time.sleep(2.0)

        # S1: the start page from the Apps tab.
        d.tap_id("relay-tabbar-accessory")
        # The drawer's Browser tile in Telegram's language (the build bundles Russian since relay/ru-locale).
        browser = d.wait("Browser", exact=True, type="Button", timeout=8) or d.wait("Браузер", exact=True, type="Button", timeout=4)
        d.tap(browser[0]["label"] if browser else "Browser", exact=True, type="Button")
        hub = self.start_page(8)
        self.detect_language()
        print(f"  Telegram's language: {self.lang}")
        els = d.elements()
        field = [e for e in els if e["type"] == "TextField"]
        self.check("S1", "Apps → Browser opens the start page", bool(browser) and bool(hub), f"browser tile: {bool(browser)}, hub: {[e['label'] for e in (hub or [])][:2]}")
        self.check("S1", "no keyboard on open (no field being edited over the start page)", not d.find(self.L("Sites", "Сайты"), elements=els), "the typing view is up")

        # S8: typing over the start page.
        self.bar_button("Адрес")
        time.sleep(0.8)
        d.type("dns")
        sites = d.wait(self.L("Sites", "Сайты"), timeout=6)
        self.check("S8", "typing «dns» lists «Сайты» and «Поиск»", bool(sites) and bool(d.find(self.L("Search", "Поиск"))), "no suggestions")
        d.tap("Закрыть", exact=True, type="Button") or d.tap_xy(d.width - 37, d.height - 58)
        time.sleep(1.0)

        # N1/N3: an address and Go; a local one without a scheme opens over http as in Safari (QA B7).
        self.go(FIXTURES.replace("http://", "") + "/dns.html")
        page = d.wait_text("В корзину", timeout=15)
        # The bar's address button (relay-browser-address) carries the page's address as its value.
        field = d.by_id("relay-browser-address") or [e for e in d.elements() if e["type"] == "TextField"]
        self.check("N1", "an address + Go opens the page", bool(page), "the fixture's «В корзину» never showed")
        self.check("N1", "the bar shows the page's address", any("127.0.0.1" in e["value"] for e in field), [e["value"] for e in field])

        # N5: a second page, back, back on the first page.
        self.go(f"{FIXTURES}/long.html")
        second = d.wait_text("Статья 1", timeout=15)
        self.bar_button("Back")
        back = d.wait_text("В корзину", timeout=10)
        self.check("N5", "‹ goes back to the first page", bool(second) and bool(back), f"second page: {bool(second)}, back: {bool(back)}")
        # Safari's model: ‹ from a tab's first site goes back to its start page; the tab stays.
        self.bar_button("Back")
        start = self.start_page(8)
        self.check("N6", "‹ from the first site goes back to the tab's start page, the tab stays", bool(start) and bool(d.by_id("relay-browser-tabs")), "the tab went away")
        self.go(f"{FIXTURES}/dns.html")
        d.wait_text("В корзину", timeout=15)

        # T1: «+» keeps the page on screen as a tab.
        self.open_tabs()
        cards, els = self.overview_cards()
        self.check("T1", "⧉ lists the open page", len(cards) == 1 and cards[0]["group"] == "yours", [c["label"] for c in cards])
        self.plus()
        start = self.start_page(8)
        self.check("T1", "«+» opens a new start page", bool(start), "no start page after «+»")
        nav = self.navigation()
        if nav is not None:
            # The old «+» pushed the start page over the page: two browsers on the navigation, none minimized.
            self.check("T1", "the page went into Telegram's strip (1 on screen, 1 minimized), not under the new one", nav[0] == 1 and nav[1] == 1, f"on the navigation {nav[0]}, minimized {nav[1]}")
        self.open_tabs()
        cards, els = self.overview_cards()
        labels = [c["label"] for c in cards]
        self.check("T1", "⧉ after «+» lists both tabs (the page was not replaced)",
                   len(cards) == 2 and any("127.0.0.1" in l or "RTX" in l for l in labels) and any(self.L("New Tab", "Новая вкладка") in l for l in labels), labels)

        # T2: the other card comes forward, both stay.
        other = next((c for c in cards if "127.0.0.1" in c["label"] or "RTX" in c["label"]), None)
        if other:
            d.tap_xy(other["x"] + other["w"] / 2, other["y"] + other["h"] / 3)
        # The overview must be gone first: OCR would also read the card's own picture.
        left = self.overview_gone(6)
        back = left and d.wait_text("В корзину", timeout=10)
        self.check("T2", "a card brings its page forward", bool(back), "the overview stayed" if not left else "the DNS page did not come back")
        self.open_tabs()
        cards, els = self.overview_cards()
        self.check("T2", "both tabs still listed after switching", len(cards) == 2, [c["label"] for c in cards])

        # T3: the current card closes the overview.
        current = next((c for c in cards if "127.0.0.1" in c["label"] or "RTX" in c["label"]), None)
        if current:
            d.tap_xy(current["x"] + current["w"] / 2, current["y"] + current["h"] / 3)
        closed = self.overview_gone(5)
        self.check("T3", "the current card closes the overview, the page stays", closed and bool(d.wait_text("В корзину", timeout=6)), "")

        # T4: ✕ on the minimized card, then on the current one.
        self.open_tabs()
        cards, _ = self.overview_cards()
        blank = next((c for c in cards if self.L("New Tab", "Новая вкладка") in c["label"]), None)
        ok = blank is not None and self.close_card(blank)
        time.sleep(1.5)
        cards, els = self.overview_cards()
        self.check("T4", "✕ on the minimized tab closes it", ok and len(cards) == 1, [c["label"] for c in cards])
        if cards:
            self.close_card(cards[0])
        time.sleep(1.5)
        cards, els = self.overview_cards()
        self.check("T4", "✕ on the last tab: «Вкладок нет»", not cards and bool(d.find(self.L("No tabs", "Вкладок нет"), elements=els)), [c["label"] for c in cards])
        d.tap_id("relay-tab-overview-done")
        time.sleep(1.5)
        time.sleep(1.0)
        strip = self.strip()
        self.check("T4", "back on the chats with no browser and no minimized strip",
                   bool(d.by_id("relay-tabbar-accessory")) and not d.by_id("relay-browser-tabs") and not any(self.L("new tab", "вкладка") in t.lower() or "127.0.0.1" in t for t in strip), f"strip: {strip}")

        # T10: a minimized start page in Telegram's strip.
        d.tap_id("relay-tabbar-accessory")
        browser = d.wait("Browser", exact=True, type="Button", timeout=8) or d.wait("Браузер", exact=True, type="Button", timeout=4)
        d.tap(browser[0]["label"] if browser else "Browser", exact=True, type="Button")
        self.start_page(8)
        self.bar_button("Меню")
        time.sleep(1.2)
        menu = [e["label"] for e in d.elements() if e["type"] == "Button" and 100 < e["y"] < d.height - 60]
        # One script in the whole menu: Telegram's language (no Latin-only rows in Russian, no Cyrillic in English).
        foreign = [m for m in menu if (re.fullmatch(r"[A-Za-z .]+", m) if self.lang == "ru" else re.search("[А-Яа-яЁё]", m))]
        minimize = self.L("Minimize to Chat", "Свернуть в чат")
        self.check("N7", "⋯ is in one language", not foreign and minimize in menu, f"menu: {menu}")
        d.tap(minimize, exact=True)
        time.sleep(1.5)
        strip = self.strip()
        self.check("T10", "the minimized start page reads «Новая вкладка» in the strip", any(self.L("New Tab", "Новая вкладка") in s for s in strip) and not any("about:blank" in s for s in strip), strip)

        if self.a.agent:
            self.agent_flows()

    def agent_flows(self):
        """The dev bot opens a page; the person allows, watches it from the island, opens a new tab and asks to stop it."""
        d = self.d
        spec = importlib.util.spec_from_file_location("smoke", os.path.join(HERE, "relay-agent-browser-smoke.py"))
        smoke = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(smoke)
        base, token = os.environ["RELAY_BROWSER_MM_URL"], os.environ["RELAY_BROWSER_MM_TOKEN"]
        user, channel = os.environ["RELAY_BROWSER_USER_ID"], os.environ["RELAY_BROWSER_CHANNEL_ID"]
        task = "qa-smoke-" + uuid.uuid4().hex[:6]
        result = {}

        def open_page():
            result["open"] = smoke.command(base, token, user, channel, "open", {"url": f"{FIXTURES}/dns.html"}, timeout=60, task=task, title="DNS · корзина")

        job = threading.Thread(target=open_page)
        job.start()
        # The permission question (the first page of a bot the person has not always allowed): Telegram's alert since
        # BROW-050 (rc-2), which is not in the accessibility tree; the older card's button is.
        for _ in range(12):
            if d.tap(self.L("Allow", "Разрешить"), exact=True, type="Button") or d.tap_text(self.L("Allow", "Разрешить"), exact=True):
                break
            if not job.is_alive():
                break
            time.sleep(1.0)
        job.join(70)
        self.check("G1", "the bot's page opened", (result.get("open") or {}).get("ok"), result.get("open"))
        # The agent's state: Telegram's call-bar strip (rc-1, docs/relay-agent-status-strip.md), the island on older
        # builds. The strip's top is the system status bar, which takes no touches: touch its text line, at the bottom.
        island = d.wait("DNS · корзина", type="Button", timeout=8)
        if island:
            e = island[0]
            d.tap_xy(e["x"] + e["w"] / 2, e["y"] + e["h"] - min(12, e["h"] / 2))
        dock = d.wait_text("В корзину", timeout=10)
        self.check("I1", "the agent's strip opens its page", bool(island) and bool(dock), f"strip: {bool(island)}")
        self.open_tabs()
        self.plus()
        self.start_page(8)
        self.open_tabs()
        cards, els = self.overview_cards()
        agent_cards = [c for c in cards if c["group"] == "agent"]
        self.check("T6", "«+» over the agent's page keeps its card (the task goes on)", len(agent_cards) == 1 and len(cards) >= 2, [c["label"] for c in cards])
        nav = self.navigation()
        if nav is not None:
            self.check("T6", "the agent's page went back offscreen (not left under the new tab)", nav[2] is False and nav[0] == 1, f"on the navigation {nav[0]}, watched {nav[2]}")
        if agent_cards:
            self.close_card(agent_cards[0])
        # The question is Telegram's alert (not in the accessibility tree): read it.
        question = self.L("Stop “", "Остановить «")
        asked = d.wait_text(question, timeout=6) or d.wait_text(self.L("Stop", "Остановить"), timeout=2)
        self.check("T7", "✕ on a live agent card asks «Остановить «…»?»", bool(asked), "no question")
        d.tap_text(self.L("Cancel", "Отмена"))
        time.sleep(1.5)
        agent_cards, els = self.overview_cards("agent")
        self.check("T7", "Отмена keeps the task", len(agent_cards) == 1, [c["label"] for c in agent_cards])
        if agent_cards:
            self.close_card(agent_cards[0])
        d.wait_text(self.L("Stop", "Остановить"), timeout=6)
        d.tap_text(self.L("Stop", "Стоп"), below=250)
        time.sleep(2.0)
        agent_cards, els = self.overview_cards("agent")
        self.check("T7", "Стоп stops it: its card goes", not agent_cards, [c["label"] for c in agent_cards])
        d.tap_id("relay-tab-overview-done")

    def report(self):
        passed = sum(1 for r in self.results if r["ok"])
        lines = [f"# Relay QA smoke — {time.strftime('%Y-%m-%d %H:%M')}", "",
                 f"Simulator `{self.a.udid}`{' on ' + self.a.rex_host if self.a.rex_host else ''}; build: {self.a.build or '(not given)'}.",
                 f"**{passed}/{len(self.results)} checks passed.** Rows: docs/relay-qa-checklist.md." + ("" if self.a.agent else " **Agent flows not run** (no `--agent`): G1, I1, T6, T7 unchecked."), "",
                 "| # | Row | Check | Result | Screenshot |", "| --- | --- | --- | --- | --- |"]
        for i, r in enumerate(self.results, 1):
            result = "✅" if r["ok"] else "❌ " + r["detail"].replace("|", "/")
            lines.append(f"| {i} | {r['row']} | {r['name']} | {result} | [{r['shot']}]({r['shot']}) |")
        open(os.path.join(self.a.out, "report.md"), "w").write("\n".join(lines) + "\n")
        json.dump({"passed": passed, "total": len(self.results), "results": self.results}, open(os.path.join(self.a.out, "report.json"), "w"), ensure_ascii=False, indent=1)
        print(f"{passed}/{len(self.results)} checks passed. Report: {os.path.join(self.a.out, 'report.md')}")
        return passed == len(self.results)


def sync(a):
    """Copies the device-side tools (the debug remote) to the simulator's host."""
    rex = ["rex", "--timeout", "120s", "-S", a.rex_host]
    subprocess.run(rex + ["run", "-s", a.rex_session, "--focus=false", "--wait", "--shell=none", "--", "/bin/sh", "-c", 'mkdir -p "%s/tools"' % a.remote_root.replace("~", "$HOME")], capture_output=True)
    subprocess.run(rex + ["cp", "-s", a.rex_session] + [os.path.join(HERE, f) for f in ("relay-remote.py", "relay-axe.py", "relay-ocr.swift")] +
                   [":" + a.remote_root.replace("~/", "") + "/tools/"], check=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--axe", help="AXe on the simulator's host (default: $AXE or axe here; <remote-root>/axe/bundled/axe there)")
    ap.add_argument("--rex-host", help="the simulator's host as a Rex host label (Mojo); device calls go through Rex")
    ap.add_argument("--rex-session", default="mojo-build-jobs")
    ap.add_argument("--remote-root", default="~/relay-builds/qa-browser")
    ap.add_argument("--developer-dir", default="", help="DEVELOPER_DIR on the simulator's host")
    ap.add_argument("--sync", action="store_true", help="copy relay-remote.py to <remote-root>/tools first")
    ap.add_argument("--agent", action="store_true", help="also the dev bot's flows (env RELAY_BROWSER_MM_URL, _MM_TOKEN, _USER_ID, _CHANNEL_ID)")
    ap.add_argument("--build", default="", help="what is installed (a commit), for the report")
    a = ap.parse_args()
    if a.rex_host and not a.developer_dir:
        a.developer_dir = "/Users/mojo/Applications/Xcode.app/Contents/Developer" if a.rex_host.lower() == "mojo" else ""
    if a.sync and a.rex_host:
        sync(a)
    s = Smoke(a, Device(a))
    try:
        s.run()
    finally:
        s.d.debug("agent-browser", do="frames", on="0")
        ok = s.report()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
