"""STRIP-F1/F5 with Telegram's minimized browser strip at the bottom: the agent's strip on top, the minimized browser at
the bottom, both whole; the chat list's bar between them covered by neither."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _strip_common import nav_not_covered, seed, strip  # noqa: E402

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "browser"))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "strip/with-minimized-browser",
    "title": "The strip and Telegram's minimized browser strip together",
    "spec": "docs/relay-agent-status-strip.md",
    "flows": ["STRIP-F5"],
    "tags": ["browser", "strip", "ipad"],
    "surfaces": ["relay-agent-status-bar"],
}


def run(q):
    open_browser(q)
    seed(q, "working")
    q.step("Minimize the browser to the chats")
    bar(q, "relay-browser-menu", "Menu", "Меню")
    if not q.wait_for(q.L("Minimize to Chat", "Свернуть в чат"), ocr="only", timeout=3):
        # iPad: Telegram's browser has no «minimize to chat» there (no minimized strip to stack with).
        q.log("no «minimize to chat» on this layout: the browser's own bar is checked instead")
        q.key("escape")
        nav_not_covered(q, ids=["relay-browser-address"], what="browser (no minimized strip here)")
        return
    q.tap_text(q.L("Minimize to Chat", "Свернуть в чат"))
    q.see(q.L("New Tab", "Новая вкладка"), ocr="only", timeout=5)
    top = strip(q)
    q.check(top.y <= 1, "the agent's strip is the status bar's (top %d)" % top.y)
    nav_not_covered(q, texts=[("Chats", "Чаты")], what="chat list with a minimized browser")
    q.shot("strip-with-minimized-browser")
