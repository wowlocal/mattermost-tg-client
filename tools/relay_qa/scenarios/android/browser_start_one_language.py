"""Android: the browser's start page speaks the app's language (rc-1 QA, H7 on Android).

The app's own words (tab bar, «All Chats», the Apps drawer, the browser's address field and ⋮ menu) are English; the
start page's words were Russian: the section header «Недавние» and the empty-state line «Откройте сайт или попросите бота в чате что-нибудь сделать в браузере.»
One screen, two languages (the field above it reads «Search Google or type URL»).
"""
META = {
    "id": "android/browser-start-one-language",
    "title": "Android browser start page is in the app's language",
    "flows": ["TABS-F1"],
    "tags": ["android", "browser", "regression"],
    "bugs": ["BROW-039"],
    "platforms": ["android"],
}

def run(q):
    q.flow_begin("TABS-F1", "Apps → Browser on Android")
    q.see(("All Chats", "Все чаты"), timeout=20)
    english = bool(q.find("All Chats"))
    q.step("Tap Apps, then the Browser tile")
    q.tap("Apps", exact=True)
    q.tap("Browser", exact=True)
    q.see("Go back", exact=True, ocr=False, timeout=10)   # the browser sheet's ✕
    q.shot("start-page")
    if english:
        # Relay's own start-page words (the section header, the empty-state line), not the page titles it lists
        q.not_see(("Недавние", "Откройте сайт", "Избранное"), timeout=3, ocr="only")
    q.step("Close the start page (✕) so the run leaves no tab behind")
    q.tap("Go back", exact=True)
