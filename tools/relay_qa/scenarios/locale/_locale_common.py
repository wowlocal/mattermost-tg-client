"""Shared steps for the Russian-interface scenarios (docs/relay-ru-locale.md). Files starting with _ are not scenarios."""


def to_settings(q):
    """The tab bar's Settings tab, in either language."""
    q.tap_text(("Настройки", "Settings"), exact=True)
    # Settings keeps its scroll between visits: after the Language row (at the bottom) the first rows sit under the bar
    # (rc-2: Home Screen Widgets made the list one row longer). Back to its top first.
    q.swipe("down", distance=0.5)
    q.see(("Сохранённые", "Saved Posts", "Избранное", "Saved Messages"), ocr="only", timeout=6)


def open_language(q):
    """Settings → Язык / Language (scrolls down to the row Telegram puts under Power Saving)."""
    for _ in range(5):  # rc-2's Settings is longer (Home Screen Widgets, Agent): 3 swipes fell short on a phone
        if q.find(("Язык", "Language"), exact=True, ocr=True):
            break
        q.swipe("up", distance=0.4)
    q.tap(("Язык", "Language"), exact=True, ocr=True)
    q.see("Русский", ocr="only", timeout=6)
    q.see("English", ocr="only")


def pick(q, name, title):
    """Tap a language in the list and wait for the screen's title in that language."""
    q.tap_text(name, exact=True)
    q.see(title, exact=True, ocr="only", timeout=10)
