"""The agent's page glow (`relay-agent-page-glow`, docs/relay-browser-v2.md 2.3: «on the web view, under the cover; it
never takes a touch») is a decoration, not a control: a person's tap on the page where it glows reaches the page, so
it does what a tap on the agent's page does (D4 «Touch pauses»): the page stays, the dock reads «Страница у вас» with
«Продолжить»; giving it back brings the glow back and the bot's next command runs on the same page. (rc-4 gate coverage: the glow's identifier is on the agent surfaces since the cloud-first scenarios
declared `relay-agent-`; PERF-004 changed when it animates.)"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _consent_common import expect_outcome, reset  # noqa: E402
from _sheet_common import AGENT_BAR, TASK, watch_agent_page_scrolled  # noqa: E402

META = {
    "id": "browser/agent-glow-takes-no-touch",
    "title": "A tap where the agent's page glows: the page and the agent's task stay, the next command runs",
    "spec": "docs/relay-browser-v2.md",
    "flows": [],
    "tags": ["browser", "agent"],
    "surfaces": ["relay-agent-page-glow"],
    "run_on": {"size": ["large", "small", "default"]},   # the phone's sheet, as the other agent-page scenarios
}


def run(q):
    watch_agent_page_scrolled(q)
    glow = q.see(id="relay-agent-page-glow", timeout=6)
    q.log("glow %s @%.0f,%.0f %.0fx%.0f" % (glow.label, glow.x, glow.y, glow.w, glow.h))
    q.shot("agent-page-glowing")
    q.step("A tap on the page where it glows (its lower part, clear of the dock)")
    q.tap_xy(glow.cx, glow.y + glow.h * 0.55, "the agent's page, inside the glow")
    q.tapped_ids.add("relay-agent-page-glow")
    time.sleep(1.5)
    q.see(id=AGENT_BAR, timeout=6)
    q.see(id="relay-agent-browser-give-back", timeout=6)   # the tap was not swallowed by the glow: D4's pause
    q.shot("after-tap")
    q.tap(id="relay-agent-browser-give-back")
    q.not_see(id="relay-agent-browser-give-back", timeout=6)
    q.step("The agent's next command still runs on its page (the bot's turn)")
    out = q.seed("agent_command", action="status", task=TASK, title="QA", timeout_ms=60000)
    expect_outcome(q, out["id"], "ok", wait=30)
    q.see(id="relay-agent-page-glow", timeout=6)
    reset(q)
