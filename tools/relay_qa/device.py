"""The scenario API: drive Relay like a person, on a Mojo simulator, through tools/relay_qa/mojo_agent.py.

A scenario is a Python file with `META` and `run(q)` (see scenarios/README in docs/relay-pipeline.md). `q` is a `Q`:

    q.step("Open the tab overview")          # the person's action, in the log and the report
    q.tap("Вкладки")                         # touch the element whose VoiceOver label contains the text
    q.tap_text("Новая вкладка")              # touch recognized text (for what AXe does not see)
    q.type("dns-shop.ru"); q.key("return")
    q.see("Задачи агента"); q.not_see("Ошибка")
    q.expect_count("Закрыть вкладку", 3)
    q.shot("overview-two-tabs")              # a named state for the UX review and the visual baselines
    q.setup("bgtabs", do="open", ...)        # the debug remote: SETUP ONLY, never the action under test
    q.seed("hub_post", slug="x", ...)        # the bot's side through the dev server (seed.py): SEED, never the person
    q.net("offline")                          # the device's network (netcond.py): pass | offline | slow

Element lookups wait (default 8 s) and fail with a screenshot and the accessibility tree saved beside it.

Pace. The runner used to sleep a fixed `settle` after every input and then spend ~2 s more reaching the simulator, so
its first look at the result came `settle` + ~2 s after the finger lifted. Reading is fast now, and a look taken too
early can miss an error that shows late, or pass on the screen that was there before. So an input leaves a debt
(`Clock`): an assertion, an absence check, a count, a raw read and a named shot wait until that same moment.
A control to tap may be found early when it is new and stands still. With IDB a following key, swipe or launch
waits out the requested settle and any explicit sleep, without simulating an accessibility read before it.
"""
import base64
import hashlib
import http.client
import io
import queue
import tempfile
import subprocess
import json
import os
import re
import struct
import threading
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor

AGENT = os.environ.get("RELAY_QA_AGENT") or "http://127.0.0.1:%s" % os.environ.get("RELAY_QA_AGENT_PORT", "8871")
BUNDLE = "org.relaychat.Relay"


# What the old runner spent between an input's return and its first look, besides `settle` (measured 2026-12-27, iPhone Air:
# 0.6 s for the forward's new connection, ~1.2 s for AXe's new session before it read the tree).
LOOK_DELAY = 2.0
# A warm AXe 2.3 press takes ~0.3 s. After many hours on one simulator its touch-down alone
# can take over four seconds. A single short press in a 1.8 batch took ~1.1 s on the same host.
SLOW_PRESS = 2.0
INPUTS = {"tap", "touch", "taps", "swipe", "drag", "type", "paste", "key", "keyseq", "button", "openurl", "launch",
          "terminate", "appearance", "content_size", "language", "remote"}
_sleep = time.sleep


class QAError(AssertionError):
    pass


class NotRunnable(QAError):
    """The device or its test environment lacks an explicit prerequisite."""


SPENT = {}          # {what: [times, seconds]} of this process: every op, text recognition, cropping, waits


def spent(what, since):
    n = SPENT.setdefault(what, [0, 0.0])
    n[0] += 1
    n[1] += time.time() - since


class Clock:
    """When the next look or blind input may happen (see «Pace» above)."""

    def __init__(self, look_delay=LOOK_DELAY):
        self.look_delay = look_delay
        self.look_at = self.settle_at = 0.0
        self.fast_input = False
        self.waited = 0.0

    def owe(self, settle=0.0):
        self.settle_at = time.time() + settle
        self.look_at = self.settle_at + self.look_delay

    def slept(self, seconds):
        """A scenario's own sleep: it comes before the look, not instead of what is owed."""
        now = time.time()
        self.settle_at = max(self.settle_at, now) + seconds
        self.look_at = max(self.look_at, now) + seconds

    def pay(self, settle_only=False):
        left = (self.settle_at if settle_only else self.look_at) - time.time()
        if left > 0:
            self.waited += left
            _sleep(left)


class Pictures:
    """Brings kept pictures over while the lane goes on, also through the next scenarios: the forward takes 1-20 s for
    one (2026-12-27). qa.py's write_results says which never arrived."""

    def __init__(self, agent):
        self.agent, self.queue, self.thread, self.errors = agent, queue.Queue(), None, []

    def fetch(self, name, sha256, path):
        if self.thread is None:
            self.thread = threading.Thread(target=self._work, daemon=True)
            self.thread.start()
        self.queue.put((name, sha256, path))

    def _work(self):
        side = Device("-", agent=self.agent)
        while True:
            job = self.queue.get()
            if job is None:
                side.close()
                return
            for attempt in range(2):
                try:
                    raw = side.op("kept", name=job[0])["raw"]
                    if hashlib.sha256(raw).hexdigest() != job[1]:
                        raise IOError("the picture arrived damaged")
                    with open(job[2] + ".part", "wb") as f:
                        f.write(raw)
                    os.replace(job[2] + ".part", job[2])
                    break
                except Exception as e:  # noqa: BLE001
                    side.close()
                    if attempt:
                        self.errors.append("%s: %s" % (os.path.basename(job[2]), e))

    def finish(self, timeout=240):
        """Waits for what is still on its way; what could not be fetched."""
        if self.thread is not None:
            self.queue.put(None)
            self.thread.join(timeout)
            if self.thread.is_alive():
                self.errors.append("pictures still on their way after %d s" % timeout)
            self.thread = None
        errors, self.errors = self.errors, []
        return errors


class Device:
    """One simulator (or emulator) on Mojo."""

    def __init__(self, udid, platform="ios", agent=AGENT):
        self.udid = udid
        self.platform = platform
        self.agent = agent
        self.clock = Clock(LOOK_DELAY if platform == "ios" else 0.0)
        self.pictures = Pictures(agent)
        self.on_input = None           # Q's hook: called before an input is sent
        self.renew_lease = None
        self._conn = None
        self._used = 0.0
        self._conn_lock = threading.RLock()
        self._slow_presses = 0
        self._tap_mode = os.environ.get("RELAY_QA_TAP_MODE", "auto") if platform == "ios" else "single"
        if self._tap_mode not in ("auto", "single", "batch"):
            raise ValueError("RELAY_QA_TAP_MODE must be auto, single or batch")

    def _exchange(self, body, timeout):
        try:
            if self._conn is None:
                self._conn = http.client.HTTPConnection(urllib.parse.urlparse(self.agent).netloc, timeout=timeout)
                self._conn.connect()
            self._conn.sock.settimeout(timeout)
            self._conn.request("POST", "/op", body=body, headers={"Content-Type": "application/json"})
            r = self._conn.getresponse()
            data = r.read()
        except Exception:
            self.close()
            raise
        if r.will_close:               # an agent without keep-alive
            self.close()
        self._used = time.time()
        n = r.getheader("X-Json-Length")
        out = json.loads(data[:int(n)] if n else data)
        if n:
            out["raw"] = data[int(n):]
        return out

    def close(self):
        if self._conn is not None:
            self._conn.close()
            self._conn = None

    def op(self, _op, timeout=180, early=False, **kw):
        """One op on the agent, over one kept-open connection (a new one through the forward costs 0.6 s). An input waits
        for what is owed (Clock), unless `early`."""
        name = _op
        if self.renew_lease and name not in ("lease", "release"):
            self.renew_lease()
        is_input = name in INPUTS
        if is_input:
            if not early:
                # A key or another blind event needs the requested settle. There is no AX read to simulate here.
                following = name in ("type", "paste", "key", "keyseq", "launch", "terminate", "button", "swipe", "taps")
                self.clock.pay(settle_only=name == "remote" or (following and self.clock.fast_input))
            if self.on_input:
                self.on_input(name)
        # Choose the route before sending anything. Keep the more accurate hold timing for long presses.
        # A one-point batch is exactly one contact. Existing bursts, drags and Android keep their own paths.
        hold = float(kw.get("hold", 0.12)) if name == "tap" else 0
        batch = (name == "tap" and 0 < hold <= 0.25 and self._tap_mode == "batch"
                 and not kw.keys() - {"x", "y", "hold"})
        request = dict(op="taps", points=[[kw["x"], kw["y"]]], hold=hold) if batch else dict(kw, op=name)
        body = json.dumps(dict(request, udid=self.udid)).encode("utf-8")
        t0 = time.time()
        with self._conn_lock:
            if self._conn is not None and time.time() - self._used > 20:
                # Never find out with an input that an idle connection died: it would be unclear whether it arrived.
                try:
                    self._exchange(b'{"op": "health"}', 5)
                except Exception:  # noqa: BLE001 - closed; the op below opens a new one
                    pass
            started = time.monotonic()
            out = self._exchange(body, timeout)
            if name == "tap" and self._tap_mode == "auto" and out.get("input_route") != "idb":
                slow = time.monotonic() - started - hold >= SLOW_PRESS
                self._slow_presses = self._slow_presses + 1 if slow else 0
                if self._slow_presses >= 2 or (not out.get("ok") and "inputFailed" in str(out.get("error"))):
                    self._tap_mode = "batch"  # future short taps on this lane only, never replay the one just sent
        if name in ("tap", "touch", "swipe", "taps") and out.get("ok"):
            self.clock.fast_input = out.get("input_route") == "idb"
        route = "+idb" if out.get("input_route") == "idb" else "+batch" if batch else ""
        spent(name + route + ("+png" if kw.get("png") else "") + ("+crop" if kw.get("crop") else ""), t0)
        if is_input:
            self.clock.owe()
        if not out.get("ok"):
            raise QAError("device %s: %s failed: %s" % (self.udid[:8], name, out.get("error")))
        return out

    def look(self, png=False, tree=True, crop=None, width=None):
        """The tree (`elements`) and, with `png`, the picture (`raw`) in one call, now (the caller has paid)."""
        if self.platform != "ios":
            out = self.op("tree") if tree else {}
            if png:
                out["raw"] = base64.b64decode(self.op("shot")["png"])
                out["width_px"], out["height_px"] = struct.unpack(">II", out["raw"][16:24])
                if crop:
                    scale = out["width_px"] / float(width)
                    out["raw"], out["crop_px"] = crop_png(out["raw"], [v * scale for v in crop])
            return out
        return self.op("look", png=png, tree=tree, crop=crop, width=width)

    def elements(self):
        self.clock.pay()
        return [El(e) for e in self.op("tree")["elements"]]

    def texts(self):
        self.clock.pay()
        local = os.environ.get("RELAY_QA_LOCAL_OCR")
        if local:
            return self._texts_here(local)
        return self.read()[0] if self.platform == "ios" else [El(e) for e in self.op("ocr")["texts"]]

    def read(self, regions=None, width=None, again=False):
        """The words on the screen, recognized on the device's host now (the caller has paid): one list for the whole
        screen, or one per region (x, y, w, h in points). `again`: on the picture of the last read."""
        out = self.op("read", regions=regions, width=width, again=again)
        self.read_height, self.read_boxes = out["height"], out["boxes"]
        return [[El(e) for e in one] for one in out["lists"]]

    def strips(self, height=300.0, overlap=60.0):
        """The last read's picture once more, in strips (ocr_strips says why)."""
        tops = strip_tops(self.read_height, height, overlap)
        lists = self.read([[0, top, 1e6, height] for top in tops], again=True)
        return [t for one, (_, dy, _, h) in zip(lists, self.read_boxes)
                for t in inside_strip(one, dy, dy + h, self.read_height)]

    def _texts_here(self, binary):
        """OCR on this Mac (RELAY_QA_LOCAL_OCR=<relay-ocr built from tools/relay-ocr.swift>): the screenshot comes over,
        the text is read here. For when the device host's Vision is wedged (rc-1, 2026-12-15: Mojo's
        ANECompilerService spun for hours and every relay-ocr there hung or failed with e5rtError 13)."""
        got = self.look(png=True)
        return ocr_png(binary, got["raw"], points_scale(got))

    def texts_in(self, x, y, w, h):
        """OCR of one region (points), read on this Mac from a crop of the screenshot. Vision on the whole screen joins
        a row of two widgets into one line and garbles the right one (rc-2: «Чат с ботом» → «worog eh», «67%» →
        «%L9»); cropped, it reads them."""
        self.clock.pay()
        binary = os.environ.get("RELAY_QA_LOCAL_OCR")
        if not binary:
            return self.read([[max(0, x), max(0, y), w, h]])[0]
        app = next((e for e in self.look()["elements"] if e["type"] == "Application"), None)
        width = (app or {}).get("w") or None
        if width is None:
            got = self.look(png=True, tree=False)
            width = got["width_px"] / 3.0
        got = self.look(png=True, tree=False, crop=[max(0, x), max(0, y), w, h], width=width)
        scale = got["width_px"] / float(width)
        return ocr_png(binary, got["raw"], scale, got["crop_px"][0] / scale, got["crop_px"][1] / scale)

    def png(self):
        self.clock.pay()
        return self.look(png=True, tree=False)["raw"]


def crop_png(png, box):
    """A part of a PNG; `box` = x, y, w, h in pixels. Returns (png, the box used)."""
    from PIL import Image
    t0 = time.time()
    im = Image.open(io.BytesIO(png))
    x0, y0 = min(im.width - 1, max(0, int(box[0]))), min(im.height - 1, max(0, int(box[1])))
    x1, y1 = min(im.width, max(x0 + 1, int(box[0] + box[2]))), min(im.height, max(y0 + 1, int(box[1] + box[3])))
    out = io.BytesIO()
    im.crop((x0, y0, x1, y1)).save(out, "PNG", compress_level=1)
    spent("(cropping)", t0)
    return out.getvalue(), [x0, y0, x1 - x0, y1 - y0]


def points_scale(got):
    app = next((e for e in got.get("elements", []) if e["type"] == "Application"), None)
    return got["width_px"] / ((app or {}).get("w") or got["width_px"] / 3.0)


def ocr_png(binary, png, scale, dx=0.0, dy=0.0):
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "s.png")
        with open(path, "wb") as f:
            f.write(png)
        t0 = time.time()
        out = subprocess.check_output([binary, path, str(scale)], text=True, timeout=60)
        spent("(recognition)", t0)
    return [El({"type": "Text", "label": t["text"], "value": "", "x": dx + t["x"], "y": dy + t["y"], "w": t["w"],
                "h": t["h"]}) for t in json.loads(out)]


def strip_tops(screen, height, overlap):
    tops, y = [], 0.0
    while True:
        tops.append(y)
        if y + height >= screen:
            return tops
        y += height - overlap


def inside_strip(texts, top, bottom, screen):
    """Without the lines a strip's edge cuts: the next strip holds them whole."""
    return [t for t in texts if (top <= 0 or t.y > top + 3) and (bottom >= screen - 1 or t.y + t.h < bottom - 3)]


def ocr_strips(binary, png, scale, height=300.0, overlap=60.0):
    """The screen read in strips. Vision on a whole iPhone Air screenshot takes the top for text upside down («Избранное» →
    «аоннedgeИ», smoke/saved-messages-send failed on every build); on a strip of the same picture it reads it. A line
    cut by a strip's edge is left out: the next strip holds it whole."""
    t0 = time.time()
    h_pt = struct.unpack(">II", png[16:24])[1] / scale
    tops = strip_tops(h_pt, height, overlap)

    def one(top):
        part, box = crop_png(png, [0, top * scale, 1e6, height * scale])
        dy, bottom = box[1] / scale, (box[1] + box[3]) / scale
        return inside_strip(ocr_png(binary, part, scale, 0.0, dy), dy, bottom, h_pt)
    with ThreadPoolExecutor(max_workers=3) as pool:
        out = [t for part in pool.map(one, tops) for t in part]
    spent("(strips, all of it)", t0)
    return out


class El:
    def __init__(self, d):
        self.__dict__.update(d)
        self.d = d

    @property
    def cx(self):
        return self.x + self.w / 2

    @property
    def cy(self):
        return self.y + self.h / 2

    def __repr__(self):
        v = (" [%s]" % self.value[:40]) if self.value else ""
        return '%s "%s"%s @%d,%d %dx%d' % (self.type, self.label[:60], v, self.x, self.y, self.w, self.h)


def _norm(s):
    return re.sub(r"\s+", " ", (s or "").replace(" ", " ")).strip().lower()


class Q:
    """Scenario context. `variant` = {"device": name, "appearance": light|dark, "lang": en|ru, "size": ...}."""

    def __init__(self, device, out_dir, variant=None, log=print):
        self.d = device
        self.out = out_dir
        self.variant = variant or {}
        self.log_lines = []
        self.shots = []
        self.setup_calls = []
        self.started = time.time()
        self._log = log
        self.real_inputs = 0          # taps, typing, swipes, keys, buttons: what a person does
        self.assertions = 0
        self.seen_ids = set()         # accessibilityIdentifiers seen on screen (control coverage)
        self.tapped_ids = set()
        self.flow = None
        self.seeder = None            # seed.Seeder for the device (the runner sets it when devices.json names a person)
        self.seed_calls = []
        self.warnings = []            # what passed but must be read in the results (not only in the log)
        self.covered_parts = []       # parts only some lanes can run: run here, or why not
        self.not_covered_parts = {}
        self._tree = None             # the last tree read, and when
        self._tree_at = 0.0
        self._before = None           # the tree before the last input: a control to tap that it lacks is new
        self._input_at = 0.0
        self._launched_at = 0.0
        self._fleeting = False        # see at_once
        self._picture_sha = {}        # path -> sha256 of a picture still on its way from the device host
        self.failure_picture = None
        device.on_input = self._input
        os.makedirs(out_dir, exist_ok=True)

    # --- pace -------------------------------------------------------------------------------------------------
    def _input(self, name):
        """Before an input goes out: remember the screen it acts on."""
        if self.d.platform != "ios":
            return
        if name in ("launch", "terminate"):
            self._before = []          # the app starts over: nothing on screen is from before
        elif name == "remote":         # a setup or seed call: often a poll, not worth a read of the tree
            if self._tree_at <= self._input_at:
                self._before = None    # unknown: nothing counts as new
            else:
                self._before = self._tree
        elif self._tree_at <= self._input_at and (self._fleeting or (
                self.d.clock.fast_input and name in ("key", "keyseq", "paste", "type", "button"))):
            self._before = None        # no current tree: no early tap based on an unknown previous screen
        else:
            if self._tree_at <= self._input_at:
                self._read()
            self._before = self._tree
        self._fleeting = False
        self._input_at = time.time()

    def at_once(self):
        """What comes next lives for seconds only (a toast and its action): the look for it, and the input it leads to,
        do not wait out what the last input owes. For finding what appears; never before an absence check."""
        self._fleeting = True
        self.d.clock.look_at = self.d.clock.settle_at = 0.0

    def _settle(self, seconds):
        """After an input: what used to be a sleep is owed by the next look instead."""
        if self.d.platform == "ios":
            self.d.clock.owe(seconds)
        else:
            _sleep(seconds)

    def _rest(self, seconds):
        """The runner's own wait before a look or an input."""
        if self.d.platform == "ios":
            self.d.clock.slept(seconds)
        else:
            _sleep(seconds)

    def slept(self, seconds):
        """The scenario slept (qa.py hooks `time.sleep` while one runs)."""
        self.d.clock.slept(seconds)

    def _slack(self, ocr):
        """Each look took 2 s (4-6 s with OCR) and was not counted, so a short timeout meant one or two long looks."""
        return 0.0 if self.d.platform != "ios" else 4.0 if ocr else 2.0

    # --- logging ----------------------------------------------------------------------------------------------
    def log(self, line):
        stamp = "%6.1f" % (time.time() - self.started)
        self.log_lines.append("%s %s" % (stamp, line))
        self._log("    " + line)

    def step(self, text):
        self.log("STEP " + text)

    def flow_begin(self, flow_id, text=""):
        """Mark which spec flow (F<n>) the following steps exercise."""
        self.flow = flow_id
        self.log("FLOW %s %s" % (flow_id, text))

    def L(self, en, ru):
        """Relay's text in Telegram's in-app language, which Relay's words follow (pipeline CHAT-001), not iOS's.
        Relay bundles Russian since relay/ru-locale (docs/relay-ru-locale.md): with nothing picked in Settings ▸
        Language, Telegram's language is the iPhone's (the variant's `lang`), unless the variant names
        `telegram_lang`. Prefer identifiers where the app has them."""
        return ru if self.variant.get("telegram_lang", self.variant.get("lang", "ru")) == "ru" else en

    # --- finding ----------------------------------------------------------------------------------------------
    def screen(self):
        self.d.clock.pay()
        return self._read()

    def _read(self):
        els = [El(e) for e in self.d.look()["elements"]]
        self._tree, self._tree_at = els, time.time()
        app = next((e for e in els if e.type == "Application"), None)
        self.screen_w = app.w if app else 402.0
        self.screen_h = app.h if app else 874.0
        for e in els:
            if e.id and e.w > 0 and e.h > 0:
                self.seen_ids.add(e.id)
        return els

    def find(self, label=None, exact=False, type=None, value=None, below=None, above=None, ocr=False, id=None):
        """Elements on screen whose label (or value) contains `label`, or whose accessibilityIdentifier is `id` (a
        trailing `*` matches a prefix). With ocr=True, recognized text too (labels only)."""
        self.d.clock.pay()
        return self._find(label, exact=exact, type=type, value=value, below=below, above=above, ocr=ocr, id=id)

    def _find(self, label=None, ocr=False, els=None, confirm=False, **kw):
        """`find` without waiting for what is owed. `confirm`: any one match will do (`see`), so with ocr="only" a text the
        tree has is looked for on that part of the picture first."""
        labels = list(label) if isinstance(label, (list, tuple)) else [label]
        found = []
        if ocr != "only":
            els = self._read() if els is None else els
            for one in labels:
                found += self._match(els, one, **kw)
        if found or not ocr or label is None or kw.get("id") is not None:
            return found
        return self._find_text(labels, els, confirm, ocr, **kw)

    def _match(self, els, label=None, exact=False, type=None, value=None, below=None, above=None, id=None):
        want = _norm(label)
        found = []
        for e in els:
            if e.type == "Application" or e.w <= 0 or e.h <= 0:
                continue
            if not (0 <= e.cx <= self.screen_w and 0 <= e.cy <= self.screen_h):
                continue
            if id is not None:
                if not (e.id == id or (id.endswith("*") and e.id.startswith(id[:-1]))):
                    continue
                if label is None:
                    found.append(e)
                    continue
            if label is None:
                # By type (and position) alone: `q.tap(type="TextArea")` — an empty composer has no label or value
                # (rc-2: it matched only while an earlier run's draft filled the value).
                if type and e.type.lower() != type.lower():
                    continue
                if (below is not None and e.cy < below) or (above is not None and e.cy > above):
                    continue
                if type:
                    found.append(e)
                continue
            hay = [_norm(e.label), _norm(e.value)]
            if exact and want not in hay:
                continue
            if not exact and not any(want in h for h in hay if h):
                continue
            if type and e.type.lower() != type.lower():
                continue
            if below is not None and e.cy < below:
                continue
            if above is not None and e.cy > above:
                continue
            found.append(e)
        return found

    @staticmethod
    def _match_texts(texts, labels, exact=False, below=None, above=None, **_):
        found = []
        for one in labels:
            want = _norm(one)
            for e in texts:
                t = _norm(e.label)
                if (t == want) if exact else (want in t):
                    if below is not None and e.cy < below or above is not None and e.cy > above:
                        continue
                    found.append(e)
        return found

    def _find_text(self, labels, els, confirm, ocr, **kw):
        """Recognized text on the picture: the whole screen as before; when that has no match, in strips."""
        binary = os.environ.get("RELAY_QA_LOCAL_OCR")
        if self.d.platform != "ios":
            return self._match_texts([El(e) for e in self.d.op("ocr")["texts"]], labels, **kw)
        width = getattr(self, "screen_w", None)
        if ocr == "only" and confirm:
            els = self._read() if els is None else els
            place = {k: v for k, v in kw.items() if k in ("exact", "below", "above")}
            for e in [c for one in labels for c in self._match(els, one, **place)][:2]:
                if e.h > 200:
                    continue
                box = [max(0, e.x - 12), max(0, e.y - 14), e.w + 24, e.h + 28]
                if not binary:
                    hit = self._match_texts(self.d.read([box], width=width)[0], labels, **kw)
                    if hit:
                        return hit
                    continue
                got = self.d.look(png=True, tree=False, crop=box, width=self.screen_w)
                scale = got["width_px"] / float(self.screen_w)
                hit = self._match_texts(ocr_png(binary, got["raw"], scale, got["crop_px"][0] / scale,
                                                got["crop_px"][1] / scale), labels, **kw)
                if hit:
                    return hit
        if not binary:
            return (self._match_texts(self.d.read(width=width)[0], labels, **kw)
                    or self._match_texts(self.d.strips(), labels, **kw))
        got = self.d.look(png=True, tree=not hasattr(self, "screen_w"))
        scale = got["width_px"] / float(self.screen_w) if hasattr(self, "screen_w") else points_scale(got)
        return (self._match_texts(ocr_png(binary, got["raw"], scale), labels, **kw)
                or self._match_texts(ocr_strips(binary, got["raw"], scale), labels, **kw))

    def wait_for(self, label=None, timeout=8.0, **kw):
        return self._wait_for(label, timeout, **kw)

    def _wait_for(self, label=None, timeout=8.0, **kw):
        self.d.clock.pay()
        deadline = time.time() + timeout + self._slack(kw.get("ocr"))
        while True:
            found = self._find(label, **kw)
            if found:
                return found
            if time.time() > deadline:
                return []
            _sleep(0.3)

    def _wait_to_tap(self, label, index, timeout, **kw):
        """The control to tap: at once when it is new since the last input and stands still in two looks, else as
        `wait_for`. Returns (matches, early)."""
        ocr = kw.pop("ocr", False)
        if self.d.platform == "ios":
            labels = list(label) if isinstance(label, (list, tuple)) else [label]
            tree_kw = {k: v for k, v in kw.items() if not (ocr == "only" and k == "type")}
            last = None
            while self._before is not None and self.d.clock.look_at - time.time() > 0.3:
                els = self._read()
                now = [e for one in labels for e in self._match(els, one, **tree_kw)]
                old = [e for one in labels for e in self._match(self._before, one, **tree_kw)]
                if old:
                    break
                frame = [(e.x, e.y, e.w, e.h) for e in now]
                # index=-1 means the last matching control. Two empty frames are not a stable
                # target, and a tree hit does not guarantee its label is visible to OCR yet.
                if -len(now) <= index < len(now) and frame == last:
                    if ocr != "only":
                        return now, True
                    found = self._find(label, ocr=ocr, **kw)
                    if -len(found) <= index < len(found):
                        return found, True
                    break
                last = frame
                _sleep(0.1)
        return self._wait_for(label, timeout, ocr=ocr, **kw), False

    def save_failure(self):
        """One read after a failure, even for an uncertain input. Never touch the control again."""
        if self.failure_picture is None:
            self.failure_picture = self._save("fail-%d" % (len(self.shots) + 1))

    def fail(self, message):
        self.save_failure()
        self.log("FAIL " + message)
        raise QAError(message)

    def unavailable(self, reason):
        self.log("NOT RUN " + reason)
        raise NotRunnable(reason)

    # --- acting -----------------------------------------------------------------------------------------------
    def tap(self, label=None, index=0, timeout=8.0, hold=0.12, settle=0.8, **kw):
        """Touch an element by label (`q.tap("Готово")`) or, better across languages, by identifier
        (`q.tap(id="relay-tab-overview-new")`)."""
        found, early = self._wait_to_tap(label, index, timeout, **kw)
        what = label if label is not None else "id=" + str(kw.get("id"))
        if not -len(found) <= index < len(found):
            self.fail('no element "%s" to tap (%d found)' % (what, len(found)))
        e = found[index]
        self.d.op("tap", x=e.cx, y=e.cy, hold=hold, early=early)
        self.real_inputs += 1
        if getattr(e, "id", ""):
            self.tapped_ids.add(e.id)
        self.log("TAP %r%s" % (e, (" #" + e.id) if getattr(e, "id", "") else ""))
        self._settle(settle)
        return e

    def tap_text(self, text, index=0, timeout=8.0, settle=0.8, **kw):
        """Touch text as recognized on the screenshot (only what is visible: the accessibility tree also holds
        elements hidden under sheets and drawers)."""
        return self.tap(text, index=index, timeout=timeout, settle=settle, ocr="only", **kw)

    def long_press(self, label=None, hold=1.0, **kw):
        return self.tap(label, hold=hold, **kw)

    def drag(self, x1, y1, x2, y2, why, duration=1.2, settle=1.0, max_step=None):
        """A finger moved from one point to another over `duration` seconds and lifted (a floating window dragged:
        slow is a drag, under ~0.2 s a fling). Points in screen points."""
        options = {} if max_step is None else {"max_step": max_step}
        receipt = self.d.op("swipe", x1=x1, y1=y1, x2=x2, y2=y2, duration=duration, **options)
        if max_step is not None:
            if receipt.get("max_step") != max_step:
                raise QAError("The device agent did not confirm the requested drag step. Update the agent.")
            self.log("DRAG sample step %g pt" % max_step)
        self.real_inputs += 1
        self.log("DRAG %.0f,%.0f -> %.0f,%.0f in %.2fs (%s)" % (x1, y1, x2, y2, duration, why))
        self._settle(settle)

    def tap_xy(self, x, y, why, settle=0.8):
        """A raw point: only for things with no label and no text (say why; a missing label is itself a bug)."""
        self.d.op("tap", x=x, y=y)
        self.real_inputs += 1
        self.log("TAP-XY %.0f,%.0f (%s)" % (x, y, why))
        self._settle(settle)

    def quick_taps(self, points, why, gap=0.15, hold=0.06, settle=0.8):
        """A person's double (or triple) tap: every touch in one HID session, `gap` s apart plus AXe's own ~0.7 s
        (`tap_xy` calls are > 1 s apart on Mojo)."""
        self.d.op("taps", points=[tuple(p) for p in points], gap=gap, hold=hold)
        self.real_inputs += len(points)
        self.log("QUICK-TAPS %s, gap %.2f s (%s)" % (" ".join("%.0f,%.0f" % tuple(p) for p in points), gap, why))
        self._settle(settle)

    def type(self, text, settle=0.4, focus_wait=1.2, secret=False):
        # a just-focused field drops the first characters while the keyboard comes up (REGRESSION.md, driving tips)
        self._rest(focus_wait)
        self.d.op("type", text=text)
        self.real_inputs += 1
        self.log("TYPE %s" % ("(secret, %d characters)" % len(text) if secret else repr(text)))
        self._settle(settle)

    def person_login(self):
        """(server, username, password) of the device's person, for a scenario that logs in through the app's own
        screens (the password comes from the dev server's seed file on the mini and is never logged)."""
        if self.seeder is None:
            raise QAError("person_login: the device has no person in devices.json")
        return self.seeder.person_login()

    def paste(self, text, settle=0.5):
        """Put text on the pasteboard and press ⌘V (for Cyrillic and emoji, which AXe cannot type)."""
        self.d.op("paste", text=text)
        self.real_inputs += 1
        self.log("PASTE %r" % text)
        self._settle(settle)

    def key(self, name, settle=0.5):
        self.d.op("key", name=name)
        self.real_inputs += 1
        self.log("KEY " + name)
        self._settle(settle)

    def clear(self, count=60):
        for code in ("76", "42"):
            self.d.op("keyseq", codes=",".join([code] * min(count, 50)))
        self.log("CLEAR")

    def swipe(self, direction, at=None, distance=0.45, settle=0.8):
        """Swipe the screen (or from an element's centre, or a point `(x, y)` as screen fractions) up/down/left/right;
        `back` is an edge swipe right."""
        if self.d.clock.fast_input:
            self.d.clock.pay(settle_only=True)
            self._read()
        else:
            self.screen()
        w, h = self.screen_w, self.screen_h
        if direction == "back":
            x1, y1, x2, y2 = 2, h * 0.5, w * 0.7, h * 0.5
        else:
            if at is None:
                cx, cy = w / 2, h / 2
            elif isinstance(at, (tuple, list)):
                # A point as fractions of the screen (the hub's scenarios), or in points when beyond 1.
                cx, cy = (at[0] * w if at[0] <= 1 else at[0]), (at[1] * h if at[1] <= 1 else at[1])
            else:
                cx, cy = at.cx, at.cy
            dx = {"left": -1, "right": 1}.get(direction, 0) * w * distance
            dy = {"up": -1, "down": 1}.get(direction, 0) * h * distance
            x1, y1, x2, y2 = cx, cy, cx + dx, cy + dy
        self.d.op("swipe", x1=x1, y1=y1, x2=x2, y2=y2)
        self.real_inputs += 1
        self.log("SWIPE %s" % direction)
        self._settle(settle)

    def back(self):
        """The navigation bar's back button, else an edge swipe."""
        for label in ("Back", "Назад"):
            found = self.find(label, exact=True)
            if found:
                return self.tap(label, exact=True)
        if self.screen_w > 700:
            # iPad split view: the detail column's ‹ is not in the tree, and an edge swipe at x=0 lands on the chat
            # list column (rc-2 UX review). Swipe back from the detail column's own left edge, where Telegram's
            # interactive pop starts: the column is the left edge of the full-height content right of the list.
            edges = sorted({round(e.x) for e in self.screen() if 200 < e.x < self.screen_w * 0.6 and e.w > self.screen_w * 0.35
                            and e.h > self.screen_h * 0.5})
            if edges:
                x0 = edges[0]
                self.d.op("swipe", x1=x0 + 3, y1=self.screen_h * 0.5, x2=x0 + (self.screen_w - x0) * 0.7, y2=self.screen_h * 0.5)
                self.real_inputs += 1
                self.log("SWIPE back (detail column at x=%d)" % x0)
                self._settle(0.8)
                return
        self.swipe("back")

    def home(self):
        self.d.op("button", name="home")
        self.real_inputs += 1
        self.log("HOME")
        self._settle(1.0)

    def launch(self, args=None, settle=4.0):
        self.d.op("launch", args=args or [])
        self.log("LAUNCH")
        self._launched_at = time.time()
        self._settle(settle)

    def open_url(self, url, settle=2.0):
        self.d.op("openurl", url=url)
        self.log("OPENURL " + url)
        self._settle(settle)

    def setup(self, action, timeout=20.0, **kw):
        """The debug remote, for SETUP only (seed a task, a background tab). Never for the action under test."""
        command = dict(kw, action=action)
        result = self.d.op("remote", command=command, timeout=timeout)["result"]
        self.setup_calls.append(command)
        self.log("SETUP %s %s -> ok=%s" % (action, json.dumps(kw, ensure_ascii=False)[:120], result.get("ok")))
        return result

    def seed(self, op, **kw):
        """The bot's side (or the person's server-side state) through the dev server, on the mini (seed.py). For
        what a bot does in the story (posts a card while the band shows) and for the starting state; never for the
        person's action under test."""
        if self.seeder is None:
            raise QAError("seed %s: the device has no person in devices.json (nothing to seed for)" % op)
        self._outside()
        out = self._seed_online(op, kw)
        readonly = op in ("home_list", "home_person_list", "hub_list", "dm_posts", "server_time", "cloud_status") or (
            op == "ui" and kw.get("action") in ("ui_screen", "ui_settings_get"))
        if not self.d.clock.fast_input or not readonly:
            self.d.clock.owe()
        self.seed_calls.append(dict(kw, op=op))
        self.log("SEED %s %s -> ok=%s" % (op, json.dumps(kw, ensure_ascii=False)[:120], out.get("ok", True)))
        return out

    def _outside(self):
        """The bot, the server or the network is about to act: what was slept before it still comes before it."""
        self.d.clock.pay(settle_only=True)
        if self.d.platform == "ios":
            self._input("remote")

    def warn(self, text):
        """Not a failure, but not to be missed: in the result's `warnings`, the run's output and the queue's report."""
        self.warnings.append(text)
        self.log("WARNING " + text)

    def can(self, need):
        """Whether this lane can do what a part of a scenario needs: "net" (its account is behind the conditioner)."""
        assert need == "net", need
        return bool(self.seeder and self.seeder.cfg.get("net_port"))

    def covered(self, part):
        self.covered_parts.append(part)

    def not_covered(self, part, why):
        """The rest of the scenario passed, this part did not run: the result says so, and neither the queue nor the
        gate takes it for a pass until another lane's passing result covers the part."""
        self.not_covered_parts[part] = why
        self.log("NOT COVERED %s: %s" % (part, why))

    def _seed_online(self, op, kw):
        """A bot's command right after a launch: the server refuses it (409 «no Relay client online») until the app has
        reconnected, which took 4-10 s now and then. Sent again for up to 30 s after the launch; later than that it
        fails as before. The old runner failed at the first refusal, so any connection slower than that is a warning."""
        refused = 0
        while True:
            try:
                out = self.seeder.op(op, **kw)
                if refused:
                    self.warn("slow connection: Relay took %.0f s after the launch to come online (refused %d time(s); the "
                              "old runner asked once, ~4 s after the launch, and would have failed)"
                              % (time.time() - self._launched_at, refused))
                return out
            except AssertionError as e:      # seed.SeedError
                since = time.time() - self._launched_at
                if "no Relay client online" not in str(e) or since > 30:
                    raise
                refused += 1
                self.log("(%.0f s after the launch Relay is not online yet: the bot's command again)" % since)
                _sleep(1.0)

    def net(self, mode):
        """The device's network through the runner's conditioner: pass | offline | slow (devices.json net_port)."""
        if self.seeder is None:
            raise QAError("net %s: the device has no person/net_port in devices.json" % mode)
        self._outside()
        self.seeder.net(mode)
        self.d.clock.owe()
        self.log("NET %s" % mode)

    # --- asserting --------------------------------------------------------------------------------------------
    def see(self, label=None, timeout=8.0, **kw):
        kw.setdefault("ocr", label is not None and "id" not in kw)
        found = self._wait_for(label, timeout=timeout, confirm=True, **kw)
        if not found:
            self.fail('expected to see "%s"' % (label if label is not None else "id=%s" % kw.get("id"),))
        self.assertions += 1
        self.log("SEE %r" % found[0])
        return found[0]

    def not_see(self, label=None, timeout=2.0, **kw):
        """Absent from the tree and (for text) from the screen. Waits `timeout` and passes only if it stays absent
        for a moment, so an error that appears late is still caught within the window."""
        kw.setdefault("ocr", label is not None and "id" not in kw)
        self._rest(min(1.0, timeout / 2))
        self.d.clock.pay()
        deadline = time.time() + timeout + self._slack(kw.get("ocr"))
        while True:
            found = self._find(label, confirm=True, **kw)
            if not found:
                self.assertions += 1
                self.log("NOT-SEE %r" % (label if label is not None else kw.get("id"),))
                return
            if time.time() > deadline:
                self.fail('did not expect to see "%s": %r' % (label if label is not None else kw.get("id"), found[0]))
            _sleep(0.3)

    def count(self, label=None, **kw):
        return len(self.find(label, **kw))

    def expect_count(self, label=None, n=0, timeout=5.0, **kw):
        self.d.clock.pay()
        deadline = time.time() + timeout + self._slack(kw.get("ocr"))
        while True:
            c = self.count(label, **kw)
            if c == n:
                self.assertions += 1
                self.log("COUNT %r == %d" % (label if label is not None else kw.get("id"), n))
                return
            if time.time() > deadline:
                self.fail('expected %d × "%s", saw %d' % (n, label if label is not None else kw.get("id"), c))
            _sleep(0.3)

    def check(self, ok, message):
        if not ok:
            self.fail(message)
        self.assertions += 1
        self.log("CHECK " + message)

    # --- inside a Home Screen widget ----------------------------------------------------------------------------
    def widget_elements(self, w, step=(26, 18)):
        """The accessibility elements inside a placed widget `w` (a SpringBoard element). SpringBoard's tree shows a
        widget as one element; AXe's hit test at a point (`describe-ui --point`) reaches the widget's own elements
        (texts, buttons with their identifiers). Probes a grid over the frame; an answer counts only when the point is
        inside the element's frame (the hit test answers something for empty space too). Frames come back in screen
        points."""
        pts = []
        y = w.y + step[1] / 2.0
        while y < w.y + w.h - 18:               # the bottom ~18 pt is the icon's label under the widget
            x = w.x + step[0] / 2.0
            while x < w.x + w.w:
                pts.append((round(x, 1), round(y, 1)))
                x += step[0]
            y += step[1]
        found = {}
        for (px, py), node in zip(pts, self.d.op("points", points=pts, timeout=300)["elements"]):
            if not node:
                continue
            fx, fy, fw, fh = node["x"] + w.x, node["y"] + w.y, node["w"], node["h"]
            if not (fx - 0.5 <= px <= fx + fw + 0.5 and fy - 0.5 <= py <= fy + fh + 0.5):
                continue
            key = (node["type"], node["label"], round(fx), round(fy))
            found[key] = El(dict(node, x=fx, y=fy))
        out = sorted(found.values(), key=lambda e: (round(e.y), e.x))
        for e in out:
            if e.id:
                self.seen_ids.add(e.id)
        return out

    def widget_probe(self, w, points):
        """The widget's elements at given screen points only (a targeted `widget_elements`: ~0.7 s a point)."""
        out = []
        for (px, py), node in zip(points, self.d.op("points", points=[(round(x, 1), round(y, 1)) for x, y in points],
                                                     timeout=120)["elements"]):
            if not node:
                continue
            fx, fy = node["x"] + w.x, node["y"] + w.y
            if fx - 0.5 <= px <= fx + node["w"] + 0.5 and fy - 0.5 <= py <= fy + node["h"] + 0.5:
                e = El(dict(node, x=fx, y=fy))
                if e.id:
                    self.seen_ids.add(e.id)
                out.append(e)
        return out

    def widget_find(self, w, id=None, label=None, exact=False):
        out = []
        for e in self.widget_elements(w):
            if id is not None and not (e.id == id or (id.endswith("*") and e.id.startswith(id[:-1]))):
                continue
            if label is not None:
                hay = _norm(e.label)
                if (hay != _norm(label)) if exact else (_norm(label) not in hay):
                    continue
            out.append(e)
        return out

    def widget_tap(self, w, id=None, label=None, settle=0.6, els=None):
        """Touch an element inside a widget by its identifier (or label), found by `widget_elements`."""
        cands = [e for e in (els if els is not None else self.widget_elements(w))
                 if (id is None or e.id == id) and (label is None or _norm(label) in _norm(e.label))]
        if not cands:
            self.fail("no element %s inside the widget" % (id or label))
        e = cands[0]
        self.d.op("tap", x=e.cx, y=e.cy, hold=0.12)
        self.real_inputs += 1
        if e.id:
            self.tapped_ids.add(e.id)
        self.log("TAP (widget) %r%s" % (e, (" #" + e.id) if e.id else ""))
        self._settle(settle)
        return e

    def widget_taps(self, w, id, count=3, gap=0.15, els=None, settle=0.6):
        """`count` quick taps on one element inside a widget, `gap` s apart (one HID session on the agent: a `tap` op
        each takes ~2 s). For a person's quick repeated taps (rc-3 HOME-014: three «+» 0.15 s apart)."""
        cands = [e for e in (els if els is not None else self.widget_elements(w)) if e.id == id]
        if not cands:
            self.fail("no element %s inside the widget" % id)
        e = cands[0]
        self.d.op("taps", points=[(e.cx, e.cy)] * count, gap=gap)
        self.real_inputs += count
        self.tapped_ids.add(e.id)
        self.log("TAP×%d (widget, %.2f s apart) %r #%s" % (count, gap, e, e.id))
        self._settle(settle)
        return e

    # --- inventory: assert deltas, not just screens ---------------------------------------------------------
    def inventory(self, id_prefix):
        """What is on screen under an identifier prefix: {identifier: [labels]} (e.g. the tab overview's cards)."""
        inv = {}
        for e in self.find(id=id_prefix + "*"):
            inv.setdefault(e.id, []).append(e.label)
        return inv

    def expect_delta(self, before, after, id, delta, message):
        """`after` has exactly `delta` more (or fewer) elements with identifier `id` than `before`."""
        b, a = len(before.get(id, [])), len(after.get(id, []))
        self.check(a - b == delta, "%s: %s %d -> %d (expected %+d)" % (message, id, b, a, delta))

    # --- motion -------------------------------------------------------------------------------------------------
    def record(self, name, action, fps=30):
        """The screen recorded (simctl recordVideo on the device host) while `action()` runs the real input, as frames:
        a list of (seconds from the first frame, png path) under `<name>.<variant>-frames/`, the mp4 beside them. For what
        only shows during an animation (rc-3 AGEN-016: two titles for a few frames of a minimize)."""
        self.screen()
        self.d.op("record_start")
        try:
            action()
            # The last input's settle used to happen inside action(). A fast local connection
            # can otherwise stop the recording on finger-up, before the page even starts moving.
            self.d.clock.pay(settle_only=True)
        finally:
            out = self.d.op("record_stop", timeout=120)
        # Phone and tablet jobs can share self.out. Keep the decoded frames just
        # as isolated as the movies, including the tail of the longer recording.
        base = os.path.join(self.out, "%s.%s" % (name, self._variant_suffix()))
        mp4, frames_dir = base + ".mp4", base + "-frames"
        os.makedirs(frames_dir)
        with open(mp4, "xb") as f:
            f.write(base64.b64decode(out["mp4"]))
        ffmpeg = next((p for p in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg") if os.path.exists(p)), "ffmpeg")
        subprocess.check_call([ffmpeg, "-loglevel", "error", "-y", "-i", mp4, "-vf", "fps=%d" % fps,
                               os.path.join(frames_dir, "%04d.png")], timeout=120)
        files = sorted(f for f in os.listdir(frames_dir) if f.endswith(".png"))
        self.log("RECORD %s: %d frames at %d fps (%s)" % (name, len(files), fps, os.path.basename(mp4)))
        return [(i / float(fps), os.path.join(frames_dir, f)) for i, f in enumerate(files)]

    def frame_motion(self, frames, rect):
        """How much a region (x, y, w, h in points) of recorded frames differs from the last frame's, per frame: the mean
        absolute difference of its pixels (0–255). Something that passes through the region (a card shrinking into a
        button) shows as a peak; a region nothing touches stays near 0."""
        from PIL import Image, ImageChops, ImageStat
        if not hasattr(self, "screen_w"):
            self.screen()
        last = Image.open(frames[-1][1]).convert("L")
        scale = last.width / float(self.screen_w)
        box = tuple(int(v * scale) for v in (rect[0], rect[1], rect[0] + rect[2], rect[1] + rect[3]))
        ref = last.crop(box)
        out = []
        for t, path in frames:
            region = Image.open(path).convert("L").crop(box)
            out.append((t, ImageStat.Stat(ImageChops.difference(region, ref)).mean[0]))
        return out

    def frame_texts(self, path):
        """Text on a recorded frame (or any screenshot file), in screen points."""
        if not hasattr(self, "screen_w"):
            self.screen()
        binary = os.environ.get("RELAY_QA_LOCAL_OCR")
        if not binary:
            with open(path, "rb") as f:
                sent = base64.b64encode(f.read()).decode("ascii")
            lists = Device("-", agent=self.d.agent).op("read", png=sent, width=self.screen_w)["lists"]
            return [El(e) for e in lists[0]]
        width_px = int(subprocess.check_output(["sips", "-g", "pixelWidth", path], text=True).split()[-1])
        out = subprocess.check_output([binary, path, str(width_px / float(self.screen_w))], text=True, timeout=60)
        return [El({"type": "Text", "label": t["text"], "value": "", "x": t["x"], "y": t["y"], "w": t["w"], "h": t["h"]})
                for t in json.loads(out)]

    # --- evidence ---------------------------------------------------------------------------------------------
    def _variant_suffix(self):
        v = self.variant
        parts = [v.get("device", "dev"), v.get("appearance", "light"), v.get("lang", "ru")]
        if v.get("size") and v.get("size") != "default":
            parts.append(v["size"])
        return ".".join(parts)

    def _save(self, state):
        base = os.path.join(self.out, "%s.%s" % (state, self._variant_suffix()))
        try:
            if self.d.platform == "ios":
                got = self.d.op("look", png=True, keep=True)
                self.d.pictures.fetch(got["kept"], got["sha256"], base + ".png")
                self._picture_sha[base + ".png"] = got["sha256"]
            else:
                got = self.d.look(png=True)
                with open(base + ".png", "wb") as f:
                    f.write(got["raw"])
            with open(base + ".tree.json", "w") as f:
                json.dump(got["elements"], f, ensure_ascii=False, indent=0)
        except Exception as e:  # noqa: BLE001 - evidence is best effort on a failure path
            self.log("(could not save %s: %s)" % (state, e))
        return base + ".png"

    def shot(self, state, settle=0.6):
        self._rest(settle)
        self.d.clock.pay()
        path = self._save(state)
        self.shots.append({"state": state, "path": path, "sha256": self._picture_sha.get(path)})
        self.log("SHOT " + state)
        return path
