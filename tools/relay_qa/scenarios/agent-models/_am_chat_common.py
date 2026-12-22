"""Steps of AM-F3 / AM-F4: the model page opened from the agent sheet's ⋯, and questions to the real dev bot in its DM.
Real input only; dm_posts (SEED) reads which bot answer belongs to the question, then the screen must show it.
Files starting with _ are not scenarios.

The runner needs the Cloud.ru provider in the dev bot's config while these run (as pick_default)."""
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "agent-control"))
sys.path.insert(0, os.path.join(HERE, "..", "browser"))
sys.path.insert(0, HERE)
from _pixels import Pixels  # noqa: E402
from _qa_common import now_ms, open_sheet, send_text, to_root  # noqa: E402
from _am_common import BOT, MODEL  # noqa: E402

DEFAULT_MODEL = "GPT-6.2 Sol"
PAGE = ("Agent Model", "Модель агента")
CLEAR = ("Use Default", "Как по умолчанию")
CHAT_SCOPE = ("This Chat", "Для этого чата")
GIGA = re.compile(r"giga\s*chat[\s-]*4", re.I)
GPT = re.compile(r"gpt[\s-]*6\.2", re.I)
WORK_LINE = re.compile(r"^\W*\d+\s+(шаг|step)", re.I)


def sheet_menu(q, item):
    sheet = q.see(id="relay-agent-sheet", timeout=6)
    q.tap_xy(sheet.x + sheet.w - 38, sheet.y + 39, "the sheet's ⋯ (Telegram's bar button, unlabelled in the tree)")
    q.see(item, ocr="only", timeout=5)
    q.tap_text(item)
    time.sleep(1.5)


def open_model_page_from_sheet(q):
    """The agent sheet › ⋯ › «Модель агента», in the DM's own session: «Новая тема» first (the sheet may stand on an old
    thread; the dev bot answers flat, so its session is the DM's top level)."""
    open_sheet(q)
    sheet_menu(q, ("New Topic", "Новая тема"))
    sheet_menu(q, PAGE)
    q.see(CHAT_SCOPE, ocr="only", timeout=20)
    time.sleep(1.0)


def bring(q, label, tries=24):
    """The row between the navigation bar and the toast's place."""
    q.screen()
    for _ in range(tries):
        rows = q.find(label, exact=True, type="Button")
        if rows and 230 < rows[0].cy < q.screen_h - 170:
            return rows[0]
        q.swipe("down" if rows and rows[0].cy <= 230 else "up", distance=0.18)
    q.fail("could not bring the row %r on screen" % label)


def checked(q, label):
    """Telegram's blue checkmark left of the row's title (the tree has no «selected» for these rows)."""
    row = bring(q, label)
    time.sleep(0.8)
    px = Pixels(q.d.png(), q.screen_w, upto_pt=row.y + row.h)
    blue = 0
    for y in range(int(row.y) + 6, int(row.y + row.h) - 4, 1):
        for x in range(34, 64):
            r, g, b = px.rgb(x, y)
            if b > 200 and b - r > 90:
                blue += 1
    return blue >= 8


def leave_sheet(q):
    q.launch(settle=5.0)     # the page and the sheet are gone, as after any relaunch; the setting lives in the agent


def ask(q, text, timeout=120):
    """Writes `text` in the bot's DM and returns the bot's answer, once the screen shows it."""
    q.screen()
    to_root(q, "chats")
    q.tap_text(BOT, above=q.screen_h - 160)
    time.sleep(2.0)
    since = now_ms() - 1500
    send_text(q, text)
    deadline, answer, stable = time.time() + timeout, "", 0
    while time.time() < deadline:
        time.sleep(3.0)
        posts = [p for p in q.seed("dm_posts", n=12, since_ms=since).get("posts", [])
                 if (p.get("create_at") or 0) >= since and not p.get("mine")]
        texts = [p.get("message") or "" for p in posts if not WORK_LINE.match(p.get("message") or "")]
        now = "\n".join(t for t in texts if t.strip())
        stable = stable + 1 if now and now == answer else 0
        answer = now
        if stable >= 2:
            break
    q.log("the bot answered: %r" % answer[:200])
    q.check(bool(answer), "the bot did not answer %r in %d s" % (text, timeout))
    first = answer.split("\n")[0]
    words = re.findall(r"[A-Za-zА-Яа-я]{5,}", first) or re.findall(r"[\w.-]{4,}", first)   # «`gpt-6.2-sol`» alone
    q.check(bool(words), "the bot's answer has no text: %r" % answer[:120])
    q.see(words[0], ocr="only", timeout=10, below=q.screen_h * 0.2)
    return answer


def clear_if_set(q):
    """«Как по умолчанию», when the chat has a model of its own."""
    if q.find(CLEAR, ocr="only"):
        q.tap_text(CLEAR)
        time.sleep(4.0)
