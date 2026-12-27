"""STRIP-F1/F5 across the app's surfaces: with an agent working (then needing the person) the strip shows above the
chat list, the Hub band, a chat, the Apps drawer (a sheet over a screen), the browser and Settings, covering nothing.
Screenshots of every surface for the UX review (run with --matrix rc-strip: light RU, dark EN, AX-XL RU, iPad)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import chat_list, nav_not_covered, open_bot_dm, seed, strip  # noqa: E402

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _common import open_browser  # noqa: E402

META = {
    "id": "strip/surfaces",
    "title": "The strip on every surface: chat list, Hub band, chat, Apps drawer, browser, Settings",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F1", "STRIP-F5"],
    "tags": ["browser", "strip", "ipad"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    chat_list(q)
    seed(q, "working")
    q.flow_begin("STRIP-F1", "every surface")
    strip(q)
    nav_not_covered(q, texts=[("Chats", "Чаты")], what="chat list")
    q.shot("surface-chatlist")
    if q.find(id="relay-hub-hint"):
        q.step("The Hub band from its hint")
        q.tap(id="relay-hub-hint")
        strip(q)
        nav_not_covered(q, what="Hub band")
        q.shot("surface-hub-band")
    open_bot_dm(q)
    nav_not_covered(q, what="chat")
    q.shot("surface-chat")
    q.back()
    chat_list(q)
    q.step("The Apps drawer, a sheet over the chat list")
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    strip(q)
    q.shot("surface-apps-drawer")
    q.swipe("down", at=q.see(("Apps", "Приложения"), ocr="only"), distance=0.4)
    q.step("Settings")
    if q.wait_for(("Settings", "Настройки"), ocr="only", timeout=3):
        q.tap_text(("Settings", "Настройки"))
        q.see(("My Profile", "Мой профиль"), ocr="only", timeout=8)
        strip(q)
        nav_not_covered(q, what="Settings")
        q.shot("surface-settings")
    else:
        # iPad: the tab bar has icons only (no text to find the Settings tab by).
        q.log("the Settings tab has no label on this layout: skipped here")
    open_browser(q)
    nav_not_covered(q, ids=["relay-browser-address"], what="browser")
    q.shot("surface-browser")
    seed(q, "needs")
    nav_not_covered(q, ids=["relay-browser-address"], what="browser, needs you")
    q.shot("surface-browser-needs")
