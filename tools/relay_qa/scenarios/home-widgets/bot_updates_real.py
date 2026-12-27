"""HOME-F4 with iOS's own timelines: bot-updates without its short ones. Both waits take up to 30 min, about 70 min in
all, so it runs once per release on one phone (`qa.py queue --suite release`, or by its name)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _bot_updates import REAL_WAIT, updates  # noqa: E402

META = {
    "id": "home-widgets/bot-updates-real",
    "timing_id": "home-widgets/bot-updates",  # this was the original scenario before the debug hook
    "estimate_seconds": 70 * 60,
    "title": "The bot updates the card while Relay is suspended and terminated: iOS's own 30-min timelines",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F4", "HOME-F19"],
    "tags": ["release"],
    "run_on": {"size": ["large", "small", "default"]},
}


def run(q):
    updates(q, 0, REAL_WAIT)
