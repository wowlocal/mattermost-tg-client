"""CONSENT-F5 (a): a second command of the same bot while its alert is up joins the same question; the alert then
names both sites, and one answer answers both (docs/relay-consent-alert.md). A second bot's question waiting behind
the first (F5 b) is pinned by the unit tests (one dev bot on mmdev)."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import (ALLOW, TITLE, alert_gone, alert_lines, ask, expect_outcome, open_bot_dm, reset,  # noqa: E402
                             see_alert, tap_button)

META = {
    "id": "browser/agent-consent-queue",
    "title": "Two commands of one bot: one alert naming both sites, one answer",
    "spec": "docs/relay-consent-alert.md",
    "flows": ["CONSENT-F5"],
    "tags": ["browser", "agent"],
}


def run(q):
    open_bot_dm(q)
    reset(q)
    q.flow_begin("CONSENT-F5", "the same bot asks twice while the alert is up")
    a = ask(q, url="http://127.0.0.1:8895/long.html", task="consent-a")
    title = see_alert(q)
    b = ask(q, url="http://localhost:8895/dns.html", task="consent-b")
    # The alert's own text (not the chat behind the dim) names both sites.
    body = ""
    for _ in range(10):
        body = " ".join(t.label for t in alert_lines(q, title))
        if "localhost" in body:
            break
    q.check("localhost" in body and "127.0.0.1" in body, "the alert names both sites: %r" % body[:200])
    titles = q.find(TITLE, ocr="only")
    q.check(len(titles) == 1, "one alert on screen: %d titles" % len(titles))
    q.shot("one-alert-two-sites")
    tap_button(q, ALLOW)
    alert_gone(q)
    expect_outcome(q, a, "ok")
    expect_outcome(q, b, "ok")
    q.not_see(TITLE, ocr="only", timeout=3)
    reset(q)
