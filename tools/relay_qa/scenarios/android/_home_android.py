"""Home Screen widgets on Android (docs/relay-home-widgets.md, HOME-A1…A8): the Pixel launcher's widgets are in the
UI Automator dump with their RemoteViews' resource ids (relay_home_*), so they are found and tapped like the app's own
views. The bot's side is `q.seed("home_*")`. Files starting with _ are not scenarios."""
import time

PARCEL = {"steps": ["Отправлена", "Сортировка", "В пути", "Доставлена"], "current": 2}


def home(q, find_widgets=True):
    """Home, then the launcher page that holds Relay's widgets (Home shows the first page; a pinned widget goes to
    the first page with room)."""
    q.d.op("button", name="home")
    q.real_inputs += 1
    q.log("HOME")
    time.sleep(1.5)
    if not find_widgets:
        return
    for _ in range(3):
        if q.find(id="relay_home_title") or q.find(id="relay_home_*"):
            return
        q.swipe("left", at=(0.85, 0.45), distance=0.7)
        time.sleep(1.0)
    q.d.op("button", name="home")
    time.sleep(1.5)


def pages(q):
    """{signature: [titles]} of the launcher's pages: Home, then four swipes left; a page is counted once (the last
    page repeats when there is nothing further to the right)."""
    home(q, find_widgets=False)
    out = {}
    for n in range(5):
        time.sleep(1.0)
        frames = q.find(id="relay_home_frame")
        titles = [(round(t.y), t.label) for t in q.find(id="relay_home_title")]
        icons = tuple(sorted((round(e.x), round(e.y)) for e in q.find(type="Button") if 150 < e.y < 700))
        out[(tuple(titles), icons, len(frames))] = [t for _, t in titles]
        q.swipe("left", at=(0.85, 0.45), distance=0.7)
        time.sleep(1.2)
    return list(out.items())


def count_all(q, text=None):
    """Relay widgets (showing `text`, when given) on every launcher page."""
    return sum(len([t for t in ts if text is None or text in t]) for _, ts in pages(q))


def goto_widget(q, text):
    """The launcher page with a Relay widget titled `text` (False when none)."""
    home(q, find_widgets=False)
    for _ in range(6):
        if q.find(text, id="relay_home_title"):
            return True
        q.swipe("left", at=(0.85, 0.45), distance=0.7)
        time.sleep(1.5)
    return False


def widgets(q):
    """Placed Relay widgets on the launcher page (their title views)."""
    return q.find(id="relay_home_title")


def open_chat(q, name="Agent Browser"):
    q.launch()
    time.sleep(2)
    q.tap(name, timeout=10, below=150)
    q.see(("Сообщение", "Message"), type="TextField", timeout=10)


def pin_from_chat(q):
    """The bot's «На экран «Домой»» button → the system's pin dialog → «Add to home screen»."""
    buttons = q.wait_for(q.L("Add to Home Screen", "На экран «Домой»"), type="Button", timeout=10)
    if not buttons:
        q.fail("no «На экран «Домой»» button under the bot's message")
    q.tap(q.L("Add to Home Screen", "На экран «Домой»"), type="Button", index=len(buttons) - 1)
    time.sleep(2.5)
    q.see(("Add to home screen", "Добавить на главный экран", "Add automatically", "Add"), ocr="only", timeout=10)
    q.shot("pin-dialog")
    found = q.find(("Add to home screen", "Добавить на главный экран"), ocr="only")
    q.tap_xy(found[-1].cx, found[-1].cy, "the pin dialog's «Add to home screen»")
    time.sleep(2.5)


def reset(q):
    q.seed("home_reset")
