"""Shared steps for the Russian-interface scenarios (docs/relay-ru-locale.md). Files starting with _ are not scenarios."""


def ipad(q):
    q.screen()
    return q.screen_w >= 700


def tab_bar(q, en, ru):
    """A tab of the bar in either language; the iPad's bar has icons only (agent-control's helper finds them)."""
    q.screen()
    if q.find((ru, en), exact=True, ocr="only", below=q.screen_h - 160):
        q.tap_text((ru, en), exact=True, below=q.screen_h - 160)
        return
    import os
    import sys
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "agent-control"))
    from _qa_common import tab  # noqa: E402
    tab(q, en, ru)


def list_swipe(q, direction, distance):
    """A swipe on the list: the iPad's Settings is its left column (the centre is the empty detail column)."""
    q.swipe(direction, at=(0.18, 0.55) if ipad(q) else None, distance=distance)


def to_settings(q):
    """The tab bar's Settings tab, in either language."""
    tab_bar(q, "Settings", "Настройки")
    # Settings keeps its scroll between visits: after the Language row (at the bottom) the first rows sit under the bar
    # (rc-2: Home Screen Widgets made the list one row longer). Back to its top first.
    list_swipe(q, "down", 0.5)
    # «Мой профиль» is in the first rows for everybody; «Избранное» sat behind the tab bar on the iPhone 17 Pro once the
    # agent's rows (Модели, Память, Навыки) came above it.
    q.see(("Мой профиль", "My Profile"), ocr="only", timeout=6)


def open_language(q):
    """Settings → Язык / Language (scrolls down to the row Telegram puts under Power Saving)."""
    for _ in range(5):  # rc-2's Settings is longer (Home Screen Widgets, Agent): 3 swipes fell short on a phone
        # Above the floating tab bar (the iPad's 11-inch list had the row at y 1167, under the bar: the tap missed).
        if q.find(("Язык", "Language"), exact=True, ocr=True, above=q.screen_h - 130):
            break
        list_swipe(q, "up", 0.4)
    q.tap(("Язык", "Language"), exact=True, ocr=True, above=q.screen_h - 130)
    q.see("Русский", ocr="only", timeout=6)
    q.see("English", ocr="only")


def pick(q, name, title):
    """Tap a language in the list and wait for the screen's title in that language."""
    q.tap_text(name, exact=True)
    q.see(title, exact=True, ocr="only", timeout=10)
