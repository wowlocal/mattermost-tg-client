"""AC-NAV-F6: the person asks in the agent's DM, then goes back to the chat list before the command arrives → a banner
instead of a jump (they left the screen they asked from); swiping the banner away changes nothing."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (BOT, close_bar_if_any, expect, hold, mine_since, now_ms, screen, send_text, to_root,  # noqa: E402
                        ui)

META = {
    "id": "agent-control/nav-left-banner",
    "title": "Left the DM before the command: a banner, swipe away changes nothing",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F6"],
    "tags": ["agent-control", "navigation", "ipad"],
    "surfaces": ["relay-agent-nav-banner"],
}


def run(q):
    hold(q)
    to_root(q, "chats")
    close_bar_if_any(q)
    q.tap(BOT)
    time.sleep(1.8)
    t0 = now_ms()
    send_text(q, "Открой настройки оформления")
    asked = mine_since(q, t0 - 3000)
    expect(q, bool(asked), "the request did not reach the server")
    q.flow_begin("AC-NAV-F6", "the person leaves the DM before the agent answers")
    close = [e for e in q.screen() if q.screen_w > 700 and e.w == 44 and e.h == 44 and e.y < 100 and q.screen_w * 0.38 < e.x < q.screen_w * 0.6]
    if close:
        # iPad: the DM is the detail column's own screen; the person leaves it with Telegram's ✕ (no ‹ there).
        q.tap_xy(close[0].cx, close[0].cy, "✕ of the DM in the detail column (iPad)")
    else:
        q.back()
    time.sleep(1.2)
    expect(q, screen(q).get("kind") == "chats", "not on the chat list")
    out = ui(q, "ui_navigate", route={"to": "settings", "page": "appearance"}, origin_post=asked[0]["id"])
    expect(q, out.get("outcome") == "banner" and out.get("busy") == "left", "not a «left» banner: %s" % out)
    expect(q, screen(q).get("kind") == "chats", "the person was moved although they left the DM")
    banner = q.see(id="relay-agent-nav-banner", timeout=4)
    q.shot("left-banner")
    q.step("Swipe the banner away: nothing changes")
    # Up to the screen's top edge, not past it (the iPad's banner sits higher than 10 % of its height: AXe refused a
    # negative end y).
    q.swipe("up", at=(banner.cx, banner.cy + 15), distance=min(0.1, (banner.cy + 13) / float(q.screen_h)))
    time.sleep(1.2)
    # What the person sees: the banner's text is gone (its accessibility element may linger above the screen).
    q.not_see(q.L("Open: Appearance", "Открыть: Оформление"), ocr="only", timeout=2)
    expect(q, screen(q).get("kind") == "chats", "swiping the banner away moved the person")
    q.shot("banner-dismissed")
    hold(q, False)
