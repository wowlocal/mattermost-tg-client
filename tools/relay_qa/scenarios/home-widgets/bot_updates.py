"""HOME-F4 — the bot updates a placed card: Relay in the foreground, then in the background, then terminated → the
bot's relay_home_widget_update(current=…) → the widget shows the new step; the footer time is the update's. The pass
bars (review, «Flows changed»): foreground within 5 s of the update request; background (update, then Home) within 2 min;
terminated at the next timeline — every delay is logged.
The extension asks for its next timeline after TIMELINE seconds here (DEBUG remote `home op=timeline`), not 30 min: the
same code fetches and draws, only the wait is shorter. iOS's own 30-min timelines are bot-updates-real's, run once per
release on one phone.
Also HOME-F19 (two widgets of one card both update)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _bot_updates import SHORT_WAIT, TIMELINE, set_timeline, updates  # noqa: E402

META = {
    "id": "home-widgets/bot-updates",
    # All pre-hook measurements included two real timelines. Until the first short pass, estimate
    # 12 minutes of placement and checks (the historical median less the hour) and two short waits.
    "timing_id": "home-widgets/bot-updates-short",
    "estimate_seconds": 12 * 60 + 2 * TIMELINE,
    "title": "The bot updates the card: foreground, background, terminated (delays logged); two widgets of one card",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F4", "HOME-F19"],
    "tags": ["home-widgets"],
}


def run(q):
    try:
        updates(q, TIMELINE, SHORT_WAIT)
    except BaseException:
        try:
            q.launch()
            set_timeline(q, 0)
        except Exception as e:  # noqa: BLE001 - the scenario's own failure is the one to report
            q.log("the short timelines could not be turned off: %s" % e)
        raise
    q.launch()
    set_timeline(q, 0)
