"""The composer's Apps pill reads in Telegram's language for VoiceOver (rc-1 QA, Russian interface).

Found on a2f961a130 (Russian): the pill's VoiceOver label is «Приложения, new» — the badge word stays English.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import open_bot_dm  # noqa: E402

META = {
    "id": "chat/apps-pill-voiceover-language",
    "title": "Apps pill VoiceOver label in one language",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F5"],
    "tags": ["chat", "regression", "a11y"],
    "bugs": ["CHAT-027"],
    "seed": [{"op": "app_push", "slug": "qa-composer-app", "name": "QA Notes",
              "files": {"index.html": "<!doctype html><title>QA Notes</title><h1>QA Notes</h1>"}},
             # A second app: with one the pill opens it at once and its menu never shows (rc-fix's person had one).
             {"op": "app_push", "slug": "qa-order-tracker", "name": "Order Tracker",
              "files": {"index.html": "<!doctype html><title>Order Tracker</title><h1>Order Tracker</h1>"}},
             {"op": "wait", "seconds": 2.0}],
}


def run(q):
    q.flow_begin("RU-F5", "the bot DM's composer, read by VoiceOver")
    open_bot_dm(q)
    pill = q.wait_for(id="relay-composer-apps", timeout=6)
    q.check(bool(pill), "the Apps pill is on screen")
    label = pill[0].label or ""
    q.shot("apps-pill")
    russian = "Приложения" in label
    other = re.search(r"[A-Za-z]{2,}", label) if russian else re.search(r"[А-Яа-яЁё]", label)
    q.check(not other, "the pill's VoiceOver label is in one language: %r" % label)
    q.tap(id="relay-composer-apps")
    q.see(("All Apps", "Все приложения"), ocr="only", timeout=6)
    q.key("escape")
