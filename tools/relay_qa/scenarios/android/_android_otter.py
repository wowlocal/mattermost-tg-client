"""The floating otter on Android (docs/relay-otter.md, «Android»): helpers for scenarios/android/otter_*.py. The otter is
`relay-otter` (uiautomator resource-id), its content description «<agent name>, <mood>[, tucked]» (RU: «…, думает»;
EN: «…, thinking»), the badge `relay-otter-badge`, the settings switch `relay-settings-otter`. Setup goes through the
dev bot's `ui_*` commands (`q.seed("ui", ...)`, as the agent sends them); what the person does is real input. Files
starting with _ are not scenarios."""
import json
import os
import time

from _android_ac import BOT, expect  # noqa: F401

_DEVICES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "devices.json")


def agent_device(q):
    """This emulator's agent device id (devices.json `agent_device`): agentctl is also signed in on iOS lanes, so the
    bot's commands name the device to run them first (the plugin's args.origin_device), never another lane's."""
    name = (getattr(q, "variant", None) or {}).get("device") or "android-otter"
    with open(_DEVICES) as f:
        return json.load(f)["devices"].get(name, {}).get("agent_device")


def ui(q, action, **args):
    """The dev bot's `ui_*` command to this emulator (as _android_ac.ui, routed to agent_device)."""
    view = q.seed("ui", action=action, args=args, timeout=25, origin_device=agent_device(q))
    result = view.get("result") if isinstance(view.get("result"), dict) else None
    q.log("UI %s %s -> %s" % (action, json.dumps(args, ensure_ascii=False)[:100], json.dumps(result or view, ensure_ascii=False)[:300]))
    return result if result is not None else view


def screen(q):
    return ui(q, "ui_screen").get("screen") or {}


def setting(q, id):
    for s in ui(q, "ui_settings_get", ids=[id]).get("settings", []):
        if s.get("id") == id:
            return s.get("value")
    return None


def chat_list(q):
    """Back until the chat list is on top (the agent's sheet closed)."""
    for _ in range(5):
        kind = screen(q).get("kind")
        if kind == "chats":
            break
        if kind == "agent_sheet":
            q.tap(("Go back", "Назад"), exact=True)
        else:
            q.key("back")
        time.sleep(1.0)
    expect(q, screen(q).get("kind") == "chats", "could not get back to the chat list")

OTTER = "relay-otter"
BADGE = "relay-otter-badge"
SWITCH = "relay-settings-otter"
MOODS = {
    "idle": ("assistant", "ассистент"),
    "thinking": ("thinking", "думает"),
    "speaking": ("answering", "отвечает"),
    "needsYou": ("needs you", "нужны вы"),
    "done": ("done", "готово"),
}
MENU_ASK = ("Ask About This Screen", "Спросить про этот экран")
MENU_HIDE = ("Hide Otter", "Скрыть выдру")
MENU_SPEAK = ("Speak", "Сказать голосом")   # rc-4: the tab bar button's «hold to speak», now the otter's
MENU_SETTINGS = ("Settings", "Настройки")
HIDDEN_TOAST = ("Otter hidden", "Выдра спряталась")
UNDO = ("Undo", "Вернуть")
WHATS_HERE = ("What's on this screen?", "Что на этом экране?")
SETTING_ROW = ("Floating Otter", "Плавающая выдра")


def otter(q, timeout=6.0):
    found = q.wait_for(id=OTTER, timeout=timeout)
    return found[0] if found else None


def otters(q):
    return q.find(id=OTTER)


def ensure_on(q):
    """The otter on (the agent's setting, as Hermes sets it) and up on the chat list."""
    if setting(q, "relay.otter") is not True:
        ui(q, "ui_settings_set", id="relay.otter", value=True)
        time.sleep(1.5)
    o = otter(q, timeout=8)
    expect(q, o is not None, "no otter on screen (relay.otter on)")
    return o


def mood_of(q, o=None):
    o = o or otter(q)
    label = (o.label if o else "").lower()
    for mood, words in MOODS.items():
        if any(w in label for w in words):
            return mood
    return None


def wait_mood(q, moods, timeout=20.0):
    """Waits until the otter's description says one of `moods`; returns it (or None)."""
    if isinstance(moods, str):
        moods = (moods,)
    deadline = time.time() + timeout
    while time.time() < deadline:
        m = mood_of(q)
        if m in moods:
            q.log("MOOD %s" % m)
            return m
        time.sleep(0.5)
    return None


def screen_size(q):
    q.screen()
    return q.screen_w, q.screen_h


def corner_of(q, o):
    """tl|tr|bl|br from where the window is (dp), or 'tucked-l'/'tucked-r' when it hangs off a side."""
    w, h = screen_size(q)
    if o.x < 0 or o.x + o.w > w + 1 or o.w < 60:
        return "tucked-" + ("l" if o.cx < w / 2 else "r")
    return ("t" if o.cy < h / 2 else "b") + ("l" if o.cx < w / 2 else "r")


def drag_to(q, o, x, y, duration=1.6):
    """The person drags the window by its middle to (x, y) (dp) and lets go (a slow drag: no fling)."""
    q.d.op("swipe", x1=o.cx, y1=o.cy, x2=x, y2=y, duration=duration)
    q.real_inputs += 1
    q.log("DRAG otter %.0f,%.0f -> %.0f,%.0f" % (o.cx, o.cy, x, y))
    time.sleep(1.2)


def fling(q, o, dx, dy):
    """A quick throw (the PiP's fling, ≥ 500 dp/s)."""
    q.d.op("swipe", x1=o.cx, y1=o.cy, x2=o.cx + dx, y2=o.cy + dy, duration=0.08)
    q.real_inputs += 1
    q.log("FLING otter by %.0f,%.0f" % (dx, dy))
    time.sleep(1.2)


def place_top_right(q):
    """Back to the default corner by real drags (untucks first)."""
    o = otter(q)
    if o is None:
        return None
    if corner_of(q, o).startswith("tucked"):
        q.tap(id=OTTER)
        time.sleep(1.0)
        o = otter(q)
    w, h = screen_size(q)
    if corner_of(q, o) != "tr":
        drag_to(q, o, w - 70, h * 0.25)
        o = otter(q)
    return o


def frame_hits(a, b):
    """Two elements' rects intersect (dp)."""
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h


def composer(q):
    """The chat's composer field (an EditText in the lower half: the chat list's search field is not one), or None."""
    q.screen()
    found = [e for e in q.find(type="TextField") if e.cy > q.screen_h * 0.4]
    return found[-1] if found else None


def tab_bar(q):
    """The round agent button left of the tabs (the bar's left end), or None."""
    found = q.find(("Ask ", "Спросить "))
    return found[0] if found else None


def tab(q, labels):
    """A tab of the bottom bar by its title (the bar's own text, not a chat row's)."""
    q.screen()
    return q.tap(labels, exact=True, below=q.screen_h * 0.85)


SETTINGS_TAB = ("Settings", "Настройки")
CHATS_TAB = ("Chats", "Чаты")


def open_agent_settings(q):
    """Settings › Agent Progress › Agent, by the person's taps (the agent's ui_navigate would only offer a banner
    while the person is elsewhere: agent control's never-yank rule)."""
    tab(q, SETTINGS_TAB)
    time.sleep(1.2)
    q.tap(("Agent Progress (beta)", "Agent Progress", "Ход работы агентов (бета)", "Ход работы агентов"), exact=True)
    time.sleep(1.5)
    for _ in range(3):
        if q.find(("Agent", "Агент"), exact=True, type="Group"):
            break
        q.swipe("up")
    q.tap(("Agent", "Агент"), exact=True, type="Group")
    time.sleep(1.5)


def open_town_square(q):
    """Town Square from the chat list. The list reorders when a chat gets a message (rc-4: a bot post moved «Agent
    Browser» under the tap and its DM opened): the chat's header must say Town Square, else back and once more."""
    for attempt in range(3):
        time.sleep(1.0)   # let the list settle before reading where the row is
        q.tap_text("Town Square", index=0)
        q.see(("Message", "Сообщение"), timeout=10)
        if q.find("Town Square", ocr="only", above=q.screen_h * 0.12):
            return
        q.step("Another chat opened (the list moved under the tap): back, once more")
        q.key("back")
    expect(q, False, "could not open Town Square")
