"""A card opened from the Apps drawer still closes after a slow short drag on it (APPS-001).

Owner, 2026-12-21: «иногда дедлочит rich виджет именно когда из apps открываем». The expanded card ("rich rect")
closes by a swipe down: the pan scrubs a paused close animator and, on release, continues it to the end or reverses
it. A slow short drag ended at 0 % («card swipe ended at 0% v=200 → stay» in the app log), and UIKit never completes
a paused animator reversed at 0: the card stayed `.closing`, so a tap outside it, another swipe and ⤢ did nothing
and the drawer under it was frozen (~17 s on the simulator). rc-4 46b08064d3 and rc-3 d8f0d3a1f7 alike.

Seed: an app whose widget opens as a card (tools/relay_qa/fixtures/apps-hang/card, a neutral copy of the shape of
the owner's «Морковск»: open_mode expand, card_height 520).
"""
import os

META = {
    "id": "apps/drawer-card-slow-drag",
    "title": "Drawer: a card still closes by a tap outside after a slow short drag on it",
    "spec": "docs/relay-apps-layout.md",
    "flows": ["APPS-CARD-DRAG"],
    "tags": ["hub", "apps", "drawer", "card", "regression", "ipad"],
    "bugs": ["APPS-001"],
    "surfaces": ["relay-tabbar-accessory"],
}

FIXTURE = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "fixtures", "apps-hang", "card")
TILE = "Карточка"  # the tile reads «Карточка QA» on two lines


def files():
    out = {}
    for name in sorted(os.listdir(FIXTURE)):
        with open(os.path.join(FIXTURE, name), encoding="utf-8") as f:
            out[name] = f.read()
    return out


def open_drawer(q):
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    q.swipe("up", distance=0.4)
    for _ in range(4):
        if q.find(TILE, ocr="only"):
            break
        q.swipe("up", distance=0.45)


def run(q):
    q.seed("app_push", slug="qa-card-drag", name="Карточка QA", files=files(), icon="🧪")
    q.seed("wait", seconds=3.0)
    q.flow_begin("APPS-CARD-DRAG", "a slow short drag down on the card, then a tap outside it closes the card")
    open_drawer(q)
    for attempt in range(2):
        q.tap_text(TILE)
        card = q.see(id="relay-app-card", timeout=6)
        q.shot("card-open-%d" % attempt)
        # From the card's top band (its grabber and title row), 70 pt down over a second, then lifted: too short and
        # slow to close it, so the card springs back.
        x = card.cx
        q.drag(x, card.y + 22, x, card.y + 92, "a slow short drag down on the card's top band", duration=1.0, settle=1.2)
        q.see(id="relay-app-card", timeout=2)
        q.shot("card-after-drag-%d" % attempt)
        q.tap_xy(x, max(120.0, card.y - 80.0), "outside the card (its dim): closes it", settle=0.6)
        q.not_see(id="relay-app-card", timeout=3.0)
        # The drawer under it answers again: the tile is there to open the card once more.
        q.see(TILE, ocr="only", timeout=4)
        q.shot("card-closed-%d" % attempt)
