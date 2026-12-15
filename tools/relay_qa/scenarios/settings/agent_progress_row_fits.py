"""Relay's Agent Progress row in Settings fits the column (UX CHAT-022: «Agent Progress (Experi…» on iPad's 320 pt
column; Telegram's own rows all fit). Run it on an iPad lane; on a phone the old title fitted too."""

META = {
    "id": "settings/agent-progress-row-fits",
    "title": "Settings: the Agent Progress row is not cut",
    "flows": [],
    "tags": ["settings", "regression", "l10n"],
    "bugs": ["CHAT-022"],
}


def run(q):
    q.step("Open Settings")
    q.tap_text(("Settings", "Настройки"), exact=True)
    q.see(("Cloud Browser", "Облачный браузер"), ocr="only", timeout=8)
    q.swipe("up", distance=0.3)
    # The whole title as the screen shows it (OCR reads the pixels: a cut title reads «…(Experi…»).
    row = q.L("Agent Progress (Beta)", "Ход работы агентов (бета)")
    q.see(row, ocr="only", exact=True, timeout=6)
    q.shot("settings-agent-progress-row")
    q.tap_text(row, exact=True)
    q.see(q.L("Agent Progress", "Ход работы агентов"), ocr="only", exact=True, timeout=6)
    q.shot("agent-progress-screen")
    q.back()
