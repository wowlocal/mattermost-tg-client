"""Relay's Agent Progress row in Settings fits the column (UX CHAT-022: «Agent Progress (Experi…» on iPad's 320 pt
column; Telegram's own rows all fit). Run it on an iPad lane; on a phone the old title fitted too."""

META = {
    "id": "settings/agent-progress-row-fits",
    "title": "Settings: the Agent Progress row is not cut",
    "flows": [],
    "tags": ["settings", "regression", "l10n", "ipad"],
    "bugs": ["CHAT-022"],
}


def run(q):
    q.step("Open Settings")
    q.screen()
    if q.screen_w > 700:
        # iPad: the tab bar under the chat list column draws icons only (Chats, Activity, Settings, Apps); Settings is
        # the third, at a fixed place in the 320 pt column.
        q.tap_xy(204, q.screen_h - 45, "the Settings tab (iPad)")
    else:
        q.tap_text(("Settings", "Настройки"), exact=True)
    # The row is below the profile: on a phone it needs the list scrolled a little (iPad's column shows it at once).
    q.see(("My Profile", "Мой профиль"), ocr="only", timeout=8)
    q.swipe("up", distance=0.25)
    q.see(("Cloud Browser", "Облачный браузер"), ocr="only", timeout=6)
    # The whole title as the screen shows it (OCR reads the pixels: a cut title reads «…(Experi…»).
    # The row is the screen's name, like Telegram's rows (Telegram's iPad column has room for «Уведомления и звуки»).
    row = q.L("Agent Progress", "Ход работы агентов")
    q.see(row, ocr="only", exact=True, timeout=6)
    q.not_see(q.L("Agent Progress (", "Ход работы агентов ("), ocr="only", timeout=1)
    q.shot("settings-agent-progress-row")
    q.tap_text(row, exact=True)
    # The screen it opens, not Settings: the title alone proves nothing (the row itself carries the same words), so
    # assert the screen's own first section and that Settings' rows are gone (2026-12-15: the old check passed with
    # Settings still on screen).
    q.see(q.L("LIVE SUMMARY", "КРАТКАЯ СВОДКА НА ХОДУ"), ocr="only", timeout=6)
    q.see(q.L("Rules Only", "Только правила"), ocr="only", exact=True, timeout=3)
    if q.screen_w < 700:   # iPad: the screen opens in the detail column; Settings stays in the list column
        q.not_see(q.L("Cloud Browser", "Облачный браузер"), ocr="only", timeout=1)
    q.shot("agent-progress-screen")
    q.back()
    q.see(q.L("Cloud Browser", "Облачный браузер"), ocr="only", timeout=6)
