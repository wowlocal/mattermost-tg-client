#!/usr/bin/env python3
"""Relay QA device agent: runs on Mojo, does device things only (docs/relay-pipeline.md, stage 3).

Started by `tools/relay_qa/qa.py up` in the Rex session `mojo-build-jobs`; listens on 127.0.0.1:8871 and is reached
from the mini through a Rex forward. Python 3.9, standard library only. It never receives a secret: bot/API steps
run on the mini.

  POST /op  {"op": "<name>", "udid": "...", ...}  ->  {"ok": true, ...} or {"ok": false, "error": "..."}

Ops: health, host, sims, boot, prepare, appearance, content_size, language, launch, terminate, openurl, install, installed,
tree, points, tap, touch, swipe, type, key, keyseq, button, shot, look (tree and picture in one call), ocr, remote, record_start, record_stop, crashes, adb (Android,
see docs). Paths are on Mojo. Screenshots come back base64-encoded.
"""
import base64
import fcntl
import glob
import json
import os
import re
import select
import shlex
import shutil
import struct
import subprocess
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOME = os.path.expanduser("~")
ROOT = os.path.join(HOME, "relay-builds", "relay-qa")
AXE = os.environ.get("AXE") or os.path.join(ROOT, "axe", "bundled", "axe")
# AXe 2.x with `axe serve` (one process and one automation session per simulator): a tree in 0.4 s instead of 1.6 s, a
# touch in 0.3 s instead of 1.8 s, a hit test in 0.007 s instead of 0.7 s (measured 2026-12-27). Without it every op
# takes the one-off path of AXE. Only reads and touches, and touches only with `--input-mode selected`: any
# other 2.x input starts `axe hid-broker`, and from then on the simulator has no hardware keyboard until it is booted
# again (the soft keyboard comes up, Cmd-V does nothing). Typing, keys, buttons, batches and swipes stay on 1.8.0.
# A 1.8 swipe defaults to 50 pt steps. Keep the existing gesture paths comparable and exercise small steps
# explicitly in the card slider regression. A finer trace also changes the measured distance of a short bar swipe.
AXE_SERVE = os.environ.get("AXE_SERVE") or os.path.join(ROOT, "axe2", "axe")
TOUCH_TOOL = os.environ.get("RELAY_QA_TOUCH_TOOL", os.path.join(ROOT, "bin", "relay-touch"))
# Named apart from the older agents' bin/relay-ocr, which knows no regions.
OCR = os.path.join(ROOT, "bin", "relay-ocr-regions")
OCR_SOURCE = os.path.join(ROOT, "relay-ocr-regions.swift")
INSTALLED = os.path.join(ROOT, "installed")
BUNDLE = "org.relaychat.Relay"
PORT = int(os.environ.get("RELAY_QA_PORT", "8871"))
DEVELOPER_DIR = os.path.join(HOME, "Applications", "Xcode.app", "Contents", "Developer")
KEYCODES = {"return": 40, "escape": 41, "delete": 42, "tab": 43, "space": 44, "forward-delete": 76}
KEPT = os.path.join(ROOT, "kept")   # pictures waiting to be fetched by the runner
_locks = {}
_records = {}
_leases = {}   # udid -> (owner, expires): one runner per device; other owners get an error until it expires
_contacts = {}  # udid -> one IDB input connection, no additional accessibility sessions


def lock_for(udid):
    return _locks.setdefault(udid, threading.Lock())


def run(cmd, input_bytes=None, timeout=120, check=True):
    env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR)
    p = subprocess.run([str(c) for c in cmd], input=input_bytes, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=timeout, env=env)
    if check and p.returncode != 0:
        raise RuntimeError("%s: %s" % (" ".join(str(c) for c in cmd[:4]),
                                       (p.stderr or p.stdout).decode("utf-8", "replace").strip()[-600:]))
    return p.stdout.decode("utf-8", "replace")


def simctl(*args, **kw):
    return run(["xcrun", "simctl"] + list(args), **kw)


def axe(*args, **kw):
    # «Timed out creating the simulator remote automation session»: AXe could not get a session while others (point
    # probes, other agents) held the simulator's automation; a retry after a pause gets one.
    for attempt in range(3):
        try:
            return run([AXE] + list(args), **kw)
        except RuntimeError as e:
            if "remote automation session" not in str(e) or attempt == 2:
                raise
            if attempt == 1 and "--udid" in args:
                # the simulator's testmanagerd died (launchctl shows it with a negative status, measured 2026-12-15
                # after many point probes): start it again inside that simulator only
                udid = args[list(args).index("--udid") + 1]
                simctl("spawn", udid, "launchctl", "kickstart", "-k", "user/foreground/com.apple.testmanagerd",
                       check=False, timeout=300)
            time.sleep(1.5 * (attempt + 1))


class ServeLost(RuntimeError):
    pass


class Serve:
    """One `axe serve` process for a simulator. Callers hold the device's lock."""

    def __init__(self, udid):
        env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR)
        self.p = subprocess.Popen([AXE_SERVE, "serve", "--udid", udid], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, env=env)
        self.buf = b""
        try:
            self.read(60)
        except Exception:
            self.close()
            raise

    def read(self, timeout):
        deadline = time.time() + timeout
        fd = self.p.stdout.fileno()
        while b"\n" not in self.buf:
            left = deadline - time.time()
            if left <= 0 or not select.select([fd], [], [], left)[0]:
                raise ServeLost("axe serve gave no answer in %.0f s" % timeout)
            chunk = os.read(fd, 1 << 20)
            if not chunk:
                raise ServeLost("axe serve ended")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)

    def call(self, args, timeout):
        line = " ".join(shlex.quote(str(a)) for a in args)
        if "\n" in line or "\r" in line:
            raise ValueError("a line break cannot go through axe serve")
        try:
            self.p.stdin.write(line.encode("utf-8") + b"\n")
            self.p.stdin.flush()
        except OSError:
            raise ServeLost("axe serve is gone")
        out = self.read(timeout)
        if out.get("didError"):
            raise RuntimeError("axe %s: %s" % (args[0], json.dumps(out.get("error") or out, ensure_ascii=False)[:600]))
        return (out.get("data") or {}).get("result")

    def close(self):
        try:
            self.p.kill()
            self.p.wait(5)
        except Exception:  # noqa: BLE001
            pass


_serves = {}
_screens = {}      # udid -> the active screen's (id, UUID), for `hid`


def drop_serve(udid):
    _screens.pop(udid, None)
    s = _serves.pop(udid, None)
    if s:
        s.close()


def has_serve():
    return os.path.exists(AXE_SERVE)


def fast(udid, *args, **kw):
    """One AXe command through the simulator's `axe serve`. A `read=True` command (it changes nothing) is asked again,
    from a new process when the old one is lost. An input never is: it may have reached the screen, and a second touch
    would be one the scenario did not make; its error fails the scenario."""
    read, timeout = kw.pop("read", False), kw.pop("timeout", 60)
    for attempt in range(3):
        try:
            s = _serves.get(udid)
            if s is None or s.p.poll() is not None:
                drop_serve(udid)
                s = _serves[udid] = Serve(udid)   # nothing was sent yet: starting again is safe for inputs too
        except (ServeLost, ValueError):
            if attempt == 2:
                raise
            time.sleep(1.0)
            continue
        try:
            return s.call(args, timeout)
        except RuntimeError as e:
            if isinstance(e, ServeLost):
                drop_serve(udid)
            if not read or attempt == 2:
                raise
            time.sleep(0.5 * (attempt + 1))


def hid(udid, *args):
    """A touch. AXe 2.x names the screen it goes to (its UUID changes with every boot) and refuses before
    anything is sent when that is not the active one: only that refusal is tried again."""
    if not has_serve():
        return axe(*(list(args) + ["--udid", udid]))
    for attempt in range(2):
        if udid not in _screens:
            shown = run([AXE_SERVE, "displays", "--udid", udid])
            active = shown[shown.index("Active"):]
            m = re.search(r"\bid (\d+)\s+([0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12})", active)
            _screens[udid] = (m.group(1), m.group(2))
        sid, uuid = _screens[udid]
        try:
            return fast(udid, *(list(args) + ["--input-mode", "selected", "--screen-id", sid, "--screen-uuid", uuid]))
        except RuntimeError as e:
            _screens.pop(udid, None)
            if attempt or "rejectedBeforeInput" not in str(e):
                raise


class Contact:
    """Portrait phone input on a leased simulator. The agent already owns its accessibility reader.

    Starting a new automation session just to get orientation on every tap or swipe eventually
    exhausts testmanagerd on some runtimes. Use the existing tree for orientation and let AXe 1.8's
    IDB library deliver the same events. Each line is a complete gesture. Never retry a write.
    """

    def __init__(self, udid):
        env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR, RELAY_QA_CONTACT_UDID=udid)
        self.p = subprocess.Popen([TOUCH_TOOL, udid], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, env=env)
        try:
            self.expect("ready")
        except Exception:
            self.close()
            raise

    def expect(self, answer):
        if not select.select([self.p.stdout], [], [], 30)[0]:
            raise TimeoutError("no reply from the touch helper")
        got = self.p.stdout.readline(160).decode("utf-8", "replace").strip()
        if got != answer:
            raise RuntimeError("touch helper: %s" % (got or "connection closed"))

    def send(self, command):
        message = json.dumps(command, allow_nan=False).encode("utf-8") + b"\n"
        self.p.stdin.write(message)
        self.p.stdin.flush()
        self.expect("sent")

    def close(self):
        try:
            self.p.stdin.close()
        except OSError:
            pass
        try:
            self.p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.p.terminate()
            self.p.wait(timeout=5)
        self.p.stdout.close()


def drop_contact(udid):
    helper = _contacts.pop(udid, None)
    if helper:
        helper.close()


def phone_contact(udid, request):
    """None means the existing route is required, before any input. The device lock covers this whole call."""
    owner, until = _leases.get(udid, (None, 0))
    if not owner or until <= time.time() or not os.access(TOUCH_TOOL, os.X_OK) or not has_serve():
        return None
    app = next((e for e in tree(udid) if e["type"] == "Application"), None)
    if not app or not (0 < app["w"] < 700 and app["w"] < app["h"] and app["x"] == app["y"] == 0):
        return None
    kind = request["op"]
    step = None
    if kind == "swipe":
        points = [[request["x1"], request["y1"]], [request["x2"], request["y2"]]]
        step = float(request.get("max_step", 50))
        hold = request.get("duration", 0.35)
    elif kind == "taps":
        points = request["points"]
        hold = request.get("hold", 0.06)
    else:
        points = [[request["x"], request["y"]]]
        hold = request.get("hold", 0.12)
    command = dict(udid=udid, size=[app["w"], app["h"]], points=points,
                   hold=hold, gap=request.get("gap", 0.15), step=step)
    try:
        if udid not in _contacts:
            _contacts[udid] = Contact(udid)
        if time.time() >= until:
            raise RuntimeError("the simulator lease expired before input")
        _contacts[udid].send(command)
    except Exception:
        drop_contact(udid)
        raise
    response = {"input_route": "idb"}
    if step is not None and "max_step" in request:
        response["max_step"] = step
    return response


# --- accessibility tree -------------------------------------------------------------------------------------------

def tree(udid):
    if has_serve():
        nodes = fast(udid, "describe-ui", read=True) or []
    else:
        raw = axe("describe-ui", "--udid", udid)
        start = raw.find("[")
        nodes = json.loads(raw[start:]) if start >= 0 else []
    out = []

    def walk(node, depth):
        frame = node.get("frame") or {}
        label = node.get("AXLabel") or ""
        value = node.get("AXValue")
        out.append({
            "type": node.get("type") or node.get("role") or "",
            "label": label,
            "value": "" if value is None else str(value),
            "id": node.get("AXUniqueId") or node.get("AXIdentifier") or "",
            "x": float(frame.get("x", 0)), "y": float(frame.get("y", 0)),
            "w": float(frame.get("width", 0)), "h": float(frame.get("height", 0)),
            "enabled": node.get("enabled", True),
            "depth": depth,
        })
        for child in node.get("children") or []:
            walk(child, depth + 1)

    for node in nodes:
        walk(node, 0)
    return out


def point(udid, x, y):
    """The element AXe's hit test finds at a screen point (`describe-ui --point`): for a Home Screen widget, its own
    elements, whose frames are in the widget's coordinates. None when AXe answers nothing."""
    if has_serve():
        try:
            node = fast(udid, "describe-ui", "--point", "%.1f,%.1f" % (x, y))
        except ServeLost:
            raise
        except RuntimeError:
            return None      # nothing accessible at the point
        if isinstance(node, list):
            node = node[0] if node else None
        if not node:
            return None
    else:
        raw = axe("describe-ui", "--point", "%.1f,%.1f" % (x, y), "--udid", udid, check=False)
        start = raw.find("{")
        if start < 0:
            return None
        try:
            node = json.loads(raw[start:])
        except ValueError:
            return None
    frame = node.get("frame") or {}
    value = node.get("AXValue")
    return {"type": node.get("type") or node.get("role") or "", "label": node.get("AXLabel") or "",
            "value": "" if value is None else str(value), "id": node.get("AXUniqueId") or "",
            "x": float(frame.get("x", 0)), "y": float(frame.get("y", 0)),
            "w": float(frame.get("width", 0)), "h": float(frame.get("height", 0)), "enabled": node.get("enabled", True),
            "depth": 0}


# --- screenshots and OCR ------------------------------------------------------------------------------------------

def shot_png(udid):
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "s.png")
        # Not `axe screenshot` (0.06 s instead of 0.44 s): its colours differ and it draws the Dynamic Island in black over
        # Relay's strip (compared 2026-12-27).
        simctl("io", udid, "screenshot", path)
        with open(path, "rb") as f:
            return f.read()


def crop_png(png, box):
    """`box` = x, y, w, h in pixels."""
    if box[0] == 0 and box[1] == 0:         # sips takes the offset 0 0 for «centred»: the top row goes instead
        box = (0, 1, box[2], max(1, box[3] - 1))
    with tempfile.TemporaryDirectory() as tmp:
        src, dst = os.path.join(tmp, "s.png"), os.path.join(tmp, "c.png")
        with open(src, "wb") as f:
            f.write(png)
        run(["sips", "-c", box[3], box[2], "--cropOffset", box[1], box[0], src, "--out", dst])
        with open(dst, "rb") as f:
            return f.read()


def ensure_ocr():
    if not os.path.exists(OCR) or (os.path.exists(OCR_SOURCE) and os.path.getmtime(OCR) < os.path.getmtime(OCR_SOURCE)):
        os.makedirs(os.path.dirname(OCR), exist_ok=True)
        run(["xcrun", "swiftc", "-O", "-o", OCR, OCR_SOURCE], timeout=300)


_last_read = {}     # udid -> (png, width in points): the picture `read` with `again` reads once more


def read(a):
    """The words on the screen, recognized here: a full picture takes ~3 s to the mini when that is busy, the words 0.1 s
    (2026-12-27). `regions` (x, y, w, h in points): each read as its own picture, one list per region. `width`: the
    screen's points (else from the tree). `again`: the same picture as the last read. `png`: this picture instead."""
    ensure_ocr()
    udid = a.get("udid") or "-"
    if a.get("again"):
        png, width = _last_read[udid]
    else:
        png = base64.b64decode(a["png"]) if a.get("png") else shot_png(udid)
        width = a.get("width")
        if not width:
            app = next((n for n in tree(udid) if n["type"] == "Application"), None)
            width = (app or {}).get("w") or struct.unpack(">I", png[16:20])[0] / 3.0
        _last_read[udid] = (png, width)
    w_px, h_px = struct.unpack(">II", png[16:24])
    scale = w_px / float(width)
    boxes = []
    for x, y, w, h in a.get("regions") or []:
        x0, y0 = min(w_px - 1, max(0, int(x * scale))), min(h_px - 1, max(0, int(y * scale)))
        x1, y1 = min(w_px, max(x0 + 1, int((x + w) * scale))), min(h_px, max(y0 + 1, int((y + h) * scale)))
        boxes.append([x0, y0, x1 - x0, y1 - y0])
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "s.png")
        with open(path, "wb") as f:
            f.write(png)
        found = json.loads(run([OCR, path, str(scale)] + [",".join(map(str, b)) for b in boxes], timeout=60))
    lists = [[{"type": "Text", "label": t["text"], "value": "", "x": t["x"], "y": t["y"], "w": t["w"], "h": t["h"]}
              for t in one] for one in (found if boxes else [found])]
    return {"lists": lists, "height": h_px / scale, "boxes": [[v / scale for v in b] for b in boxes]}


def ocr(udid):
    ensure_ocr()
    with tempfile.TemporaryDirectory() as tmp:
        png = os.path.join(tmp, "s.png")
        simctl("io", udid, "screenshot", png)
        width_px = int(run(["sips", "-g", "pixelWidth", png]).split()[-1])
        nodes = tree(udid)
        app = next((n for n in nodes if n["type"] == "Application"), None)
        width_pt = (app or {}).get("w") or width_px / 3.0
        out = run([OCR, png, str(width_px / width_pt)])
    return [{"type": "Text", "label": t["text"], "value": "", "x": t["x"], "y": t["y"], "w": t["w"], "h": t["h"]}
            for t in json.loads(out)]


# --- the app ------------------------------------------------------------------------------------------------------

def data_container(udid):
    return simctl("get_app_container", udid, BUNDLE, "data").strip()


def remote(udid, command, timeout=20.0):
    """The debug remote (tools/relay-remote.py), for setup only."""
    command = dict(command)
    command.setdefault("id", uuid.uuid4().hex)
    directory = os.path.join(data_container(udid), "Documents", "relay-debug")
    os.makedirs(directory, exist_ok=True)
    result_path = os.path.join(directory, "result.json")
    with open(os.path.join(directory, "command.json"), "w") as f:
        json.dump(command, f)
    simctl("spawn", udid, "notifyutil", "-p", "org.relaychat.Relay.debug")
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with open(result_path) as f:
                result = json.load(f)
            if result.get("id") == command["id"]:
                return result
        except (OSError, ValueError):
            pass
        time.sleep(0.2)
    raise RuntimeError("debug remote: no result within %.0f s (is a debug build running?)" % timeout)


def sha256(path):
    import hashlib
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def install(udid, ipa, commit, keep_data=True):
    """Whole-.app copy over the installed bundle (keeps the data container, so the login stays; CLAUDE.md), or a
    plain `simctl install` when the app is not there yet. Records the commit and the IPA's hash for the gate."""
    digest = sha256(ipa)
    stage = tempfile.mkdtemp(prefix="relay-qa-ipa.")
    try:
        run(["ditto", "-x", "-k", ipa, stage], timeout=600)  # keeps the executable bits, unlike zipfile
        apps = glob.glob(os.path.join(stage, "Payload", "*.app"))
        if not apps or not os.access(os.path.join(apps[0], "Telegram"), os.X_OK):
            raise RuntimeError("no Payload/*.app with an executable in %s" % ipa)
        src = apps[0]
        try:
            dest = simctl("get_app_container", udid, BUNDLE, "app").strip()
        except RuntimeError:
            dest = ""
        simctl("terminate", udid, BUNDLE, check=False)
        if dest and keep_data:
            shutil.rmtree(dest)
            run(["cp", "-Rp", src, dest])
        else:
            # `simctl install` over an installed app with the same build number keeps the old binary (CLAUDE.md)
            simctl("uninstall", udid, BUNDLE, check=False)
            simctl("install", udid, src, timeout=600)
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    os.makedirs(INSTALLED, exist_ok=True)
    record = {"udid": udid, "commit": commit, "ipa": os.path.basename(ipa), "sha256": digest,
              "installed_at": time.strftime("%Y-%m-%dT%H:%M:%S")}
    with open(os.path.join(INSTALLED, udid + ".json"), "w") as f:
        json.dump(record, f, indent=1)
    return record


def installed(udid):
    try:
        with open(os.path.join(INSTALLED, udid + ".json")) as f:
            return json.load(f)
    except OSError:
        return None


def crashes(since, udid=None):
    """Crash and hang reports of the app newer than `since` (epoch seconds), from this simulator only: the reports
    folder is shared by every simulator on Mojo (other agents' too), so the report's process path must name the
    device."""
    out = []
    for path in glob.glob(os.path.join(HOME, "Library", "Logs", "DiagnosticReports", "*")):
        name = os.path.basename(path)
        if not (name.startswith("Telegram") or name.startswith("Relay")):
            continue
        if os.path.getmtime(path) < since:
            continue
        if udid:
            try:
                with open(path, errors="replace") as f:
                    head = f.read(20000)
            except OSError:
                continue
            if udid not in head:
                continue
        out.append({"path": path, "name": name, "mtime": os.path.getmtime(path)})
    return sorted(out, key=lambda c: c["mtime"])


# --- Android (adb; the emulator on Mojo, docs/relay-pipeline.md stage 8) ---------------------------------------------

SDK = os.path.join(HOME, "Library", "Android", "sdk")
ADB = os.path.join(SDK, "platform-tools", "adb")
ANDROID_PACKAGE = os.environ.get("RELAY_ANDROID_PACKAGE", "org.relaychat.android.debug")


def adb(serial, *args, **kw):
    return run([ADB, "-s", serial] + list(args), **kw)


def android_boot(serial, avd):
    """`serial` is emulator-<port>; boots `avd` headless on that port when it is not running."""
    devices = run([ADB, "devices"])
    if serial not in devices:
        port = serial.split("-")[-1]
        env = dict(os.environ, ANDROID_AVD_HOME=os.path.join(HOME, "Android", "avd"), ANDROID_HOME=SDK,
                   ANDROID_SDK_ROOT=SDK)
        log = open(os.path.join(ROOT, "emulator-%s.log" % port), "ab")
        subprocess.Popen([os.path.join(SDK, "emulator", "emulator"), "-avd", avd, "-no-window", "-no-audio",
                          "-port", port, "-no-snapshot-save"], stdout=log, stderr=log, env=env, start_new_session=True)
    deadline = time.time() + 240
    while time.time() < deadline:
        out = run([ADB, "-s", serial, "shell", "getprop", "sys.boot_completed"], check=False, timeout=20).strip()
        if out == "1":
            return {"booted": True}
        time.sleep(3)
    raise RuntimeError("emulator %s did not boot in 240 s" % serial)


def android_tree(serial):
    import re
    import xml.etree.ElementTree as ET
    adb(serial, "shell", "uiautomator", "dump", "/sdcard/relay-qa-ui.xml", timeout=60)
    xml = adb(serial, "shell", "cat", "/sdcard/relay-qa-ui.xml")
    root = ET.fromstring(xml[xml.find("<"):])
    density = float(re.findall(r"(\d+)", adb(serial, "shell", "wm", "density"))[-1]) / 160.0
    out = []
    size = re.findall(r"(\d+)x(\d+)", adb(serial, "shell", "wm", "size"))[-1]
    out.append({"type": "Application", "label": ANDROID_PACKAGE, "value": "", "id": "", "x": 0, "y": 0,
                "w": int(size[0]) / density, "h": int(size[1]) / density, "enabled": True, "depth": 0})

    def walk(node, depth):
        b = re.findall(r"\d+", node.get("bounds", "[0,0][0,0]"))
        x1, y1, x2, y2 = [int(v) / density for v in b]
        cls = node.get("class", "").split(".")[-1]
        kind = "Button" if node.get("clickable") == "true" and cls not in ("EditText",) else (
            "TextField" if cls == "EditText" else ("StaticText" if cls == "TextView" else "Group"))
        out.append({"type": kind, "label": node.get("content-desc") or node.get("text") or "",
                    "value": node.get("text") if node.get("content-desc") else "",
                    "id": (node.get("resource-id") or "").split("/")[-1], "x": x1, "y": y1, "w": x2 - x1,
                    "h": y2 - y1, "enabled": node.get("enabled") == "true", "depth": depth, "_density": density})
        for child in node:
            walk(child, depth + 1)

    for child in root:
        walk(child, 1)
    return out


def android_density(serial):
    import re
    return float(re.findall(r"(\d+)", adb(serial, "shell", "wm", "density"))[-1]) / 160.0


ANDROID_KEYS = {"return": "66", "escape": "111", "delete": "67", "tab": "61", "space": "62", "back": "4", "home": "3"}


def handle_android(a):
    """The same ops as iOS, in dp (Android's points), for a serial `emulator-<port>`."""
    op, serial = a.get("op"), a.get("udid", "")
    if op == "boot":
        return android_boot(serial, a.get("avd", "relay-api36"))
    if op == "prepare":
        # The dev server and fixtures: the emulator's 127.0.0.1:<port> -> Mojo's (shared from the mini by Rex).
        for port in a.get("ports") or (8065, 8895, 8893):
            adb(serial, "reverse", "tcp:%d" % port, "tcp:%d" % port, check=False)
        for perm in ("POST_NOTIFICATIONS", "CAMERA", "RECORD_AUDIO", "READ_MEDIA_IMAGES"):
            adb(serial, "shell", "pm", "grant", ANDROID_PACKAGE, "android.permission." + perm, check=False)
        return {}
    if op == "tree":
        return {"elements": android_tree(serial)}
    if op in ("tap", "touch"):
        dn = android_density(serial)
        if a.get("hold", 0.12) > 0.5:
            x, y = int(a["x"] * dn), int(a["y"] * dn)
            adb(serial, "shell", "input", "swipe", x, y, x, y, int(a["hold"] * 1000))
        else:
            adb(serial, "shell", "input", "tap", int(a["x"] * dn), int(a["y"] * dn))
        return {}
    if op == "swipe":
        dn = android_density(serial)
        adb(serial, "shell", "input", "swipe", int(a["x1"] * dn), int(a["y1"] * dn), int(a["x2"] * dn),
            int(a["y2"] * dn), int(float(a.get("duration", 0.35)) * 1000))
        return {}
    if op == "drag":
        # a held drag (long press, then move): a launcher widget onto «Remove» (input draganddrop holds first;
        # `input swipe` starts moving at once and scrolls the page instead)
        dn = android_density(serial)
        adb(serial, "shell", "input", "draganddrop", int(a["x1"] * dn), int(a["y1"] * dn), int(a["x2"] * dn),
            int(a["y2"] * dn), int(float(a.get("duration", 2.0)) * 1000))
        return {}
    if op == "type":
        text = a["text"].replace(" ", "%s").replace("'", "\\'").replace("&", "\\&")
        adb(serial, "shell", "input", "text", text)
        return {}
    if op == "paste":
        adb(serial, "shell", "cmd", "clipboard", "set", "text", a["text"], check=False)
        adb(serial, "shell", "input", "keyevent", "279")
        return {}
    if op == "key":
        adb(serial, "shell", "input", "keyevent", ANDROID_KEYS[a["name"]])
        return {}
    if op == "button":
        adb(serial, "shell", "input", "keyevent", ANDROID_KEYS.get(a["name"], a["name"]))
        return {}
    if op == "shot":
        p = subprocess.run([ADB, "-s", serial, "exec-out", "screencap", "-p"], stdout=subprocess.PIPE, timeout=60)
        return {"png": base64.b64encode(p.stdout).decode("ascii")}
    if op == "launch":
        adb(serial, "shell", "am", "force-stop", ANDROID_PACKAGE, check=False)
        component = adb(serial, "shell", "cmd", "package", "resolve-activity", "--brief", "-c",
                        "android.intent.category.LAUNCHER", ANDROID_PACKAGE).strip().splitlines()[-1]
        adb(serial, "shell", "am", "start", "-W", "-n", component, timeout=60)
        return {"component": component}
    if op == "terminate":
        adb(serial, "shell", "am", "force-stop", ANDROID_PACKAGE, check=False)
        return {}
    if op == "openurl":
        adb(serial, "shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", a["url"])
        return {}
    if op == "appearance":
        adb(serial, "shell", "cmd", "uimode", "night", "yes" if a["mode"] == "dark" else "no")
        return {}
    if op == "content_size":
        adb(serial, "shell", "settings", "put", "system", "font_scale", "1.0" if a["size"] == "large" else "1.6")
        return {}
    if op == "language":
        adb(serial, "shell", "cmd", "locale", "set-app-locales", ANDROID_PACKAGE, "--locales",
            {"ru": "ru-RU", "en": "en-US"}.get(a["lang"], a["lang"]), check=False)
        return {"lang": a["lang"]}
    if op == "install":
        a["ipa"] = os.path.expanduser(a["ipa"])
        digest = sha256(a["ipa"])
        adb(serial, "install", "-r", a["ipa"], timeout=600)
        os.makedirs(INSTALLED, exist_ok=True)
        record = {"udid": serial, "commit": a["commit"], "ipa": os.path.basename(a["ipa"]), "sha256": digest,
                  "installed_at": time.strftime("%Y-%m-%dT%H:%M:%S")}
        with open(os.path.join(INSTALLED, serial + ".json"), "w") as f:
            json.dump(record, f, indent=1)
        return record
    if op == "installed":
        return {"installed": installed(serial)}
    if op == "crashes":
        out = adb(serial, "logcat", "-b", "crash", "-d", "-v", "epoch", check=False)
        since = float(a.get("since", 0))
        hits = [l for l in out.splitlines() if ANDROID_PACKAGE in l and l.strip()[:10].isdigit()
                and float(l.split()[0]) >= since]
        return {"crashes": [{"name": "logcat crash", "path": "", "line": h[:300]} for h in hits[:5]]}
    if op == "ocr":
        ensure_ocr()
        with tempfile.TemporaryDirectory() as tmp:
            png = os.path.join(tmp, "s.png")
            with open(png, "wb") as f:
                f.write(subprocess.run([ADB, "-s", serial, "exec-out", "screencap", "-p"], stdout=subprocess.PIPE,
                                       timeout=60).stdout)
            out = run([OCR, png, str(android_density(serial))])
        return {"texts": [{"type": "Text", "label": t["text"], "value": "", "x": t["x"], "y": t["y"], "w": t["w"],
                           "h": t["h"]} for t in json.loads(out)]}
    if op == "remote":
        raise RuntimeError("the debug remote is iOS-only; Android setup goes through adb or the server")
    raise RuntimeError("op %r not supported on Android yet" % op)


# --- ops ----------------------------------------------------------------------------------------------------------

def op_prepare(a):
    """Stable screenshots: 9:41, full battery, full bars."""
    udid = a["udid"]
    simctl("status_bar", udid, "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100",
           "--cellularMode", "active", "--cellularBars", "4", "--wifiBars", "3", "--dataNetwork", "wifi")
    # Typed text must arrive as typed: no autocorrect, capitalisation, smart punctuation or predictions.
    for key in ("KeyboardAutocorrection", "KeyboardAutocapitalization", "KeyboardPrediction", "KeyboardCheckSpelling",
                "SmartQuotesEnabled", "SmartDashesEnabled", "KeyboardShowPredictionBar"):
        simctl("spawn", udid, "defaults", "write", "-g", key, "-bool", "NO", check=False)
    # Permission prompts are their own flows; scenarios that are not about them start with access granted.
    if a.get("grant", True):
        for service in ("photos", "camera", "microphone", "contacts", "location"):
            simctl("privacy", udid, "grant", service, BUNDLE, check=False)
    return {}


def op_language(a):
    udid, lang = a["udid"], a["lang"]
    locale = {"ru": "ru_RU", "en": "en_US"}.get(lang, lang)
    simctl("spawn", udid, "defaults", "write", "-g", "AppleLanguages", "-array", lang)
    simctl("spawn", udid, "defaults", "write", "-g", "AppleLocale", "-string", locale)
    # AXe types HID key codes: keep the US layout active or "127.0.0.1" arrives as "127ю0ю0ю1" (Cyrillic text goes
    # through the pasteboard instead, op "paste").
    simctl("spawn", udid, "defaults", "write", "-g", "AppleKeyboards", "-array", "en_US@sw=QWERTY;hw=Automatic")
    simctl("spawn", udid, "defaults", "write", "-g", "AppleKeyboardsExpanded", "-int", "1")
    return {"lang": lang}


_swapouts = []      # the last reading: (time, pages written to swap since the start)


def swap():
    """GB of swap in use, and MB/s written to it since the last reading (over 2 s when that is old)."""
    def pages():
        return time.time(), int(re.search(r"Swapouts:\s*(\d+)", run(["/usr/bin/vm_stat"])).group(1))
    if not _swapouts or time.time() - _swapouts[0][0] > 120:
        _swapouts[:] = [pages()]
    if time.time() - _swapouts[0][0] < 2:
        time.sleep(2)
    (t0, n0), (t1, n1) = _swapouts[0], pages()
    _swapouts[:] = [(t1, n1)]
    used = re.search(r"used = ([\d.]+)M", run(["/usr/sbin/sysctl", "vm.swapusage"]))
    return float(used.group(1)) / 1024, (n1 - n0) * os.sysconf("SC_PAGE_SIZE") / 1048576.0 / (t1 - t0)


def host():
    """What the runner's guard looks at (lanes.py host_busy): the load, free memory (%), swap and the booted
    simulators."""
    out = run(["/usr/bin/memory_pressure", "-Q"], check=False)
    m = re.search(r"free percentage:\s*(\d+)", out)
    used, out_rate = swap()
    return {"load": os.getloadavg()[0], "swap": round(used, 1), "swapout": round(out_rate, 1), "cpus": os.cpu_count(), "free": int(m.group(1)) if m else None, "booted": booted()}


def booted():
    listed = json.loads(simctl("list", "devices", "booted", "-j"))["devices"]
    return [d["udid"] for devices in listed.values() for d in devices if d.get("state") == "Booted"]


def boot(udid, limits=None):
    """Boots a simulator, one at a time on this host for every agent (a file lock), and holds the next one back until
    the boot's own work has died down: three boots in a row took the load to 293 (2026-12-27). `limits`: also refuse
    when the host is busy at the moment of the boot (the runner waits and asks again)."""
    if udid in booted():
        simctl("bootstatus", udid, "-b", timeout=300)
        return {"booted": True, "note": "was booted"}
    with open(os.path.join(ROOT, "boot.lock"), "w") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return {"booted": False, "busy": "another simulator is booting"}
        if limits:
            # the runner's guard has just looked at everything; here only what another run's boot may have changed
            load, up = os.getloadavg()[0], len(booted())
            if load >= limits["start_load"]:
                return {"booted": False, "busy": "load %.0f" % load}
            if limits.get("sims") and up >= limits["sims"]:
                return {"booted": False, "busy": "%d simulator(s) already booted" % up}
        drop_serve(udid)
        state = simctl("boot", udid, check=False)
        simctl("bootstatus", udid, "-b", timeout=300)
        time.sleep(20)
        deadline = time.time() + 300
        while limits and os.getloadavg()[0] >= limits["start_load"] and time.time() < deadline:
            time.sleep(5)
        return {"booted": True, "note": state.strip()}


def handle(a):
    op = a.get("op")
    udid = a.get("udid", "")
    if udid.startswith("emulator-") and op not in ("health", "quit", "sims", "file"):
        return handle_android(a)
    if op == "health":
        import hashlib
        with open(os.path.abspath(__file__), "rb") as f:
            version = hashlib.sha256(f.read()).hexdigest()[:12]
        return {"axe": os.path.exists(AXE), "touch_tool": os.access(TOUCH_TOOL, os.X_OK),
                "root": ROOT, "pid": os.getpid(), "version": version, "time": time.time()}
    if op == "host":
        return host()
    if op == "lease":
        owner, ttl = a["owner"], float(a.get("ttl", 900))
        held = _leases.get(udid)
        if held and held[0] != owner and held[1] > time.time() and not a.get("force"):
            raise RuntimeError("device %s is leased by %s for %.0f s more" % (udid, held[0], held[1] - time.time()))
        if held and (held[0] != owner or held[1] <= time.time()):
            drop_contact(udid)
        _leases[udid] = (owner, time.time() + ttl)
        return {"owner": owner}
    if op == "release":
        if _leases.get(udid, ("",))[0] == a.get("owner"):
            _leases.pop(udid, None)
            drop_contact(udid)
        return {}
    if op == "quit":
        threading.Timer(0.3, lambda: os._exit(0)).start()
        return {"bye": True}
    if op == "sims":
        return {"devices": json.loads(simctl("list", "devices", "-j"))["devices"]}
    if op == "boot":
        return boot(udid, a.get("limits"))
    if op == "prepare":
        return op_prepare(a)
    if op == "appearance":
        simctl("ui", udid, "appearance", a["mode"])
        return {}
    if op == "content_size":
        simctl("ui", udid, "content_size", a["size"])
        return {}
    if op == "language":
        return op_language(a)
    if op == "launch":
        args = a.get("args") or []
        simctl("terminate", udid, BUNDLE, check=False)
        out = simctl("launch", udid, BUNDLE, *args)
        return {"out": out.strip()}
    if op == "terminate":
        simctl("terminate", udid, BUNDLE, check=False)
        return {}
    if op == "openurl":
        simctl("openurl", udid, a["url"])
        return {}
    if op == "install":
        return install(udid, os.path.expanduser(a["ipa"]), a["commit"], a.get("keep_data", True))
    if op == "installed":
        return {"installed": installed(udid)}
    if op == "tree":
        return {"elements": tree(udid)}
    if op in ("tap", "touch", "taps", "swipe"):
        result = phone_contact(udid, a)
        if result is not None:
            return result
    if op in ("tap", "touch"):
        hold = float(a.get("hold", 0.12))
        if has_serve():
            # AXe 2.x holds for `--delay` exactly, long presses too (1.8.0 needed a separate down and up)
            hid(udid, "touch", "-x", "%.1f" % a["x"], "-y", "%.1f" % a["y"], "--down", "--up", "--delay", str(hold))
        elif hold > 0.4:
            # a long press: `touch --down --up --delay` does not hold (it acted as a tap); a swipe that does not move
            # nor does a still swipe; a separate down and up do
            axe("touch", "-x", "%.1f" % a["x"], "-y", "%.1f" % a["y"], "--down", "--udid", udid)
            time.sleep(hold)
            axe("touch", "-x", "%.1f" % a["x"], "-y", "%.1f" % a["y"], "--up", "--udid", udid)
        else:
            axe("touch", "-x", "%.1f" % a["x"], "-y", "%.1f" % a["y"], "--down", "--up", "--delay", str(hold),
                "--udid", udid)
        return {}
    if op == "taps":
        # Quick taps in one AXe HID session (`axe batch`): a person's double or triple tap, `gap` s apart (one `tap` op
        # per touch takes ~2 s here, rc-3 HOME-014).
        steps = []
        for i, (x, y) in enumerate(a["points"]):
            if i:
                steps += ["--step", "sleep %.3f" % float(a.get("gap", 0.15))]
            steps += ["--step", "touch -x %.1f -y %.1f --down --up --delay %.3f" % (x, y, float(a.get("hold", 0.06)))]
        axe("batch", "--udid", udid, *steps)
        return {}
    if op == "points":
        if has_serve():
            return {"elements": [point(udid, p[0], p[1]) for p in a["points"]]}
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=2) as pool:
            return {"elements": list(pool.map(lambda p: point(udid, p[0], p[1]), a["points"]))}
    if op == "swipe":
        # A default swipe in AXe 1.8 can jump over both the back swipe and a control's drag threshold.
        step = a.get("max_step")
        if step is not None and not 0 < float(step) <= 50:
            raise ValueError("the drag step must be in (0, 50]")
        options = [] if step is None else ["--delta", step]
        axe("swipe", "--start-x", a["x1"], "--start-y", a["y1"], "--end-x", a["x2"], "--end-y", a["y2"],
            "--duration", a.get("duration", 0.35), *options, "--udid", udid)
        return {} if step is None else {"max_step": step}
    if op == "type":
        axe("type", "--stdin", "--udid", udid, input_bytes=a["text"].encode("utf-8"))
        return {}
    if op == "paste":
        run(["xcrun", "simctl", "pbcopy", udid], input_bytes=a["text"].encode("utf-8"))
        axe("key-combo", "--modifiers", "227", "--key", "25", "--udid", udid)  # cmd-V
        return {}
    if op == "key":
        axe("key-sequence", "--keycodes", KEYCODES[a["name"]], "--udid", udid)
        return {}
    if op == "keyseq":
        axe("key-sequence", "--keycodes", a["codes"], "--delay", a.get("delay", 0.02), "--udid", udid)
        return {}
    if op == "button":
        axe("button", a["name"], "--udid", udid)
        return {}
    if op == "shot":
        return {"png": base64.b64encode(shot_png(udid)).decode("ascii")}
    if op == "look":
        # The tree and, with `png`, the screenshot taken right after it, in one call. `crop` (x, y, w, h in points;
        # `width` = the screen's points): only that part (the forward to the mini carries ~1.5 MB/s).
        out = {"elements": tree(udid)} if a.get("tree", True) else {}
        if a.get("png"):
            png = shot_png(udid)
            w_px, h_px = struct.unpack(">II", png[16:24])
            out.update(width_px=w_px, height_px=h_px)
            if a.get("crop"):
                scale = w_px / float(a["width"])
                x, y, w, h = [v * scale for v in a["crop"]]
                x0, y0 = min(w_px - 1, max(0, int(x))), min(h_px - 1, max(0, int(y)))
                box = (x0, y0, max(1, min(w_px, int(x + w)) - x0), max(1, min(h_px, int(y + h)) - y0))
                png = crop_png(png, box)
                out["crop_px"] = box
            if a.get("keep"):        # fetched later with "kept", while the scenario goes on
                import hashlib
                os.makedirs(KEPT, exist_ok=True)
                for old in glob.glob(os.path.join(KEPT, "*.png")):
                    if os.path.getmtime(old) < time.time() - 3600:
                        os.remove(old)
                out["kept"] = uuid.uuid4().hex + ".png"
                out["sha256"] = hashlib.sha256(png).hexdigest()
                with open(os.path.join(KEPT, out["kept"]), "wb") as f:
                    f.write(png)
            else:
                out["_raw"] = png
        return out
    if op == "read":
        return read(a)
    if op == "ocr":
        return {"texts": ocr(udid)}
    if op == "remote":
        return {"result": remote(udid, a["command"], a.get("timeout", 20.0))}
    if op == "record_start":
        path = os.path.join(ROOT, "recordings", "%s-%d.mp4" % (udid[:8], time.time()))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        env = dict(os.environ, DEVELOPER_DIR=DEVELOPER_DIR)
        proc = subprocess.Popen(["xcrun", "simctl", "io", udid, "recordVideo", "--codec", "h264", "--force", path],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        _records[udid] = (proc, path)
        time.sleep(0.8)
        return {"path": path}
    if op == "record_stop":
        proc, path = _records.pop(udid)
        proc.send_signal(2)
        proc.wait(timeout=30)
        with open(path, "rb") as f:
            data = f.read()
        return {"path": path, "mp4": base64.b64encode(data).decode("ascii")}
    if op == "crashes":
        return {"crashes": crashes(float(a.get("since", 0)), udid or None)}
    if op == "file":
        with open(os.path.expanduser(a["path"]), "rb") as f:
            return {"data": base64.b64encode(f.read()).decode("ascii")}
    raise RuntimeError("unknown op %r" % op)


class Handler(BaseHTTPRequestHandler):
    # Keep-alive: a new connection through the Rex forward costs 0.6 s, a request on an open one a few ms.
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def log_message(self, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        try:
            a = json.loads(self.rfile.read(length) or b"{}")
            udid = a.get("udid") or "-"
            if a.get("op") == "kept":      # no device involved: never behind a device's lock
                path = os.path.join(KEPT, os.path.basename(a["name"]))
                with open(path, "rb") as f:
                    result = {"_raw": f.read()}     # swept later (`look`): a broken transfer is asked for again
            else:
                with lock_for(udid):
                    result = handle(a)
            body = dict(result, ok=True)
            raw = body.pop("_raw", None)
        except Exception as e:  # noqa: BLE001 - reported to the client
            raw = None
            body = {"ok": False, "error": "%s: %s" % (type(e).__name__, e)}
        data = json.dumps(body).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        if raw is not None:      # the JSON, then the picture's bytes
            self.send_header("X-Json-Length", str(len(data)))
            data += raw
        self.send_header("Content-Length", str(len(data)))
        self._headers_buffer.append(b"\r\n")
        self.wfile.write(b"".join(self._headers_buffer) + data)   # one write: no wait between head and body
        self._headers_buffer = []


def main():
    os.makedirs(ROOT, exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print("relay-qa agent on 127.0.0.1:%d (pid %d)" % (PORT, os.getpid()), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
