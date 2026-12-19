"""Russian plurals (docs/relay-ru-locale.md RU-F6): a channel's profile reads «N участник/участника/участников» by
the Russian rule for its N (1, 21 → «участник»; 2–4, 22–24 → «участника»; 0, 5–20, 11–14 → «участников»).
The thread-reply half of RU-F6 («2 ответа») is not checked here: no seed op posts threaded replies yet."""
import re
import time

META = {
    "id": "locale/plurals-members",
    "title": "A channel's member count uses the Russian plural",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F6"],
    "tags": ["locale"],
}


def russian_form(n):
    if n % 10 == 1 and n % 100 != 11:
        return "участник"
    if 2 <= n % 10 <= 4 and not 12 <= n % 100 <= 14:
        return "участника"
    return "участников"


import os  # noqa: E402
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _locale_common import list_swipe  # noqa: E402


def run(q):
    q.flow_begin("RU-F6", "a channel's profile: «N участников» by the Russian rule")
    q.see("Чаты", exact=True, ocr="only", timeout=15)
    list_swipe(q, "down", 0.25)               # the search field hides when the list is scrolled (iPad: the list column)
    q.tap_text(("Search", "Поиск"))
    q.type("Town")
    q.tap_text("Town Square")
    q.see(("Message", "Сообщение"), ocr="only", timeout=10)
    q.tap_text("Town Square")                 # the title opens the channel's profile
    found = None
    for _ in range(10):
        for t in q.d.texts():
            m = re.search(r"(\d[\d\s ]*)\s+(участник\w*)", t.label)
            if m:
                found = (int(re.sub(r"\D", "", m.group(1))), m.group(2), t.label)
                break
        if found:
            break
        time.sleep(0.8)
    q.check(found is not None, "the profile shows a member count in Russian")
    n, word, label = found
    q.log("MEMBERS %r" % label)
    q.check(word == russian_form(n), "«%d %s» uses the Russian plural (expected «%s»)" % (n, word, russian_form(n)))
    q.shot("channel-profile")
    q.back()
    q.back()
