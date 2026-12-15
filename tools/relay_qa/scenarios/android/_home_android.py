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
