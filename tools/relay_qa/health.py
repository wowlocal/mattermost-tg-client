"""Is a lane fit to judge the app? Before a queue starts on it, after every failure, and every few scenarios.

A dead text recognizer, an iOS question over the app or a client that is not signed in fails every scenario after it,
and none of those failures is about the app (2026-12-27: the location prompt of Relay's widgets sat over the iPhone 17 Pro
lane and 12 scenarios «failed»). The check launches Relay, so it runs between scenarios only.
"""
import base64
import io
import os
import time

import lanes
from device import Device, QAError, ocr_png

OCR_TEXT = "Relay 2468"


def ocr_problem(d):
    """The recognizer the run uses reads a picture whose text is known (a wedged Vision hangs or answers nothing)."""
    local = os.environ.get("RELAY_QA_LOCAL_OCR")
    try:
        if d.platform == "ios":
            from PIL import Image, ImageDraw, ImageFont
            im = Image.new("RGB", (900, 300), "white")
            ImageDraw.Draw(im).text((60, 90), OCR_TEXT, fill="black",
                                    font=ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 90))
            out = io.BytesIO()
            im.save(out, "PNG")
            if local:
                read = " ".join(t.label for t in ocr_png(local, out.getvalue(), 3.0))
            else:
                sent = base64.b64encode(out.getvalue()).decode("ascii")
                got = Device("-", agent=d.agent).op("read", timeout=60, png=sent, width=300)["lists"][0]
                read = " ".join(t["label"] for t in got)
            return None if OCR_TEXT in read else "text recognition read %r for %r" % (read, OCR_TEXT)
        return None if d.op("ocr", timeout=60)["texts"] else "text recognition sees nothing on the screen"
    except Exception as e:  # noqa: BLE001
        return "text recognition failed: %s" % str(e)[:160]


def look(d, dc):
    """(problems, prompt): the screen after a launch."""
    try:
        tree = d.elements()
        labels = [e.label for e in tree if e.label]
        prompt = lanes.os_prompt(labels) or lanes.os_prompt(labels + [t.label for t in d.texts()])
    except Exception as e:  # noqa: BLE001
        return ["the screen cannot be read: %s" % str(e)[:160]], None
    if prompt:
        return ["iOS asks: %s" % prompt[0]], prompt
    if not any(e.id == "relay-tabbar-accessory" for e in tree):
        return ["Relay's chat list did not come up after a launch"], None
    return [], None


def online(dc, name, wait=30.0):
    """The dev server has a client of the lane's person online (asked like a bot asks), or why not."""
    if not dc.get("person"):
        return None
    import seed
    seeder, deadline = seed.Seeder(name, dc), time.time() + wait
    while True:
        try:
            if dc.get("net_port"):
                seeder.net("pass")
            seeder.op("ui", action="ui_screen", args={}, timeout=10)
            return None
        except Exception as e:  # noqa: BLE001
            if time.time() > deadline:
                return "%s is not online %.0f s after the launch: %s" % (dc["person"], wait, str(e)[:120])
            time.sleep(2)


def check(d, dc, name, log=print):
    """(problems left, what was found and put right). One repair: a known question is answered as the scenarios answer it,
    anything else gets a fresh launch."""
    found, problems = [], []
    bad = ocr_problem(d)
    if bad:
        return [bad], found                 # nothing on the lane repairs that
    for attempt in range(2):
        try:
            d.op("button", name="home")
            # The Home animation can finish after a fast launch and send the new
            # process to the background. Keep the full Home interval here even
            # when the previous scenario used the low-latency input helper.
            d.clock.pay()
            d.op("launch", args=[])
            time.sleep(4)
        except (QAError, OSError) as e:
            problems = ["Relay does not start: %s" % str(e)[:160]]
            continue
        problems, prompt = look(d, dc)
        if prompt and prompt[1]:
            hits = [t for t in d.elements() + d.texts() if t.label.strip() == prompt[1]]
            if hits:
                d.op("tap", x=hits[-1].cx, y=hits[-1].cy, hold=0.12)
                log("  (health: answered «%s» to %s)" % (prompt[1], prompt[0]))
                time.sleep(2)
        if not problems:
            bad = online(dc, name)
            problems = [bad] if bad else []
        if not problems:
            break
        found += problems
    return problems, found
