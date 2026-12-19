"""Android, OTTER-F10 (the agent's task drives the mood): the dev bot asks the agent browser to open a page: while its
permission card waits the otter is `needsYou` (orange, «!»); allowed and working it is `thinking` (violet); the task
ends: `done` (✓), then `idle`. The bot's side is the plugin's real command (q.seed agent_command), the person's
answer a real tap.

Needs the lane's person to be signed in on this device only: the plugin offers a page command to the person's
active device and ignores args.origin_device for page commands (2026-12-16: with agentctl also on ac-1/ac-ipad the
command was `routed_elsewhere`). The command is cancelled at the end whatever happens."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import BADGE, agent_device, chat_list, ensure_on, expect, place_top_right, wait_mood  # noqa: E402

META = {
    "id": "android/otter-moods-task",
    "title": "Android: the otter mirrors the agent's task: needs you, thinking, done, idle",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F10"],
    "tags": ["android", "otter", "regression"],
    "bugs": ["OTTE-007"],
    "platforms": ["android"],
}

ALLOW = ("Allow", "Разрешить")


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    expect(q, wait_mood(q, "idle", timeout=10) == "idle", "the otter is not idle before the task")
    q.flow_begin("OTTER-F10", "the bot's command: the permission card, then the work")
    cmd = q.seed("agent_command", action="open", url="http://127.0.0.1:8895/dns.html", title="otter mood",
                 timeout_ms=60000, args={"origin_device": agent_device(q)})
    try:
        flow(q, cmd)
    finally:
        q.seed("agent_cancel", id=cmd["id"])


def flow(q, cmd):
    # rc-2's consent alert («Allow Browser Access?», relay-consent-alert) is a modal dialog in front of everything: the
    # otter steps aside under it (OTTER-F12), so its mood is read once the person has answered.
    deadline = time.time() + 20
    while time.time() < deadline:
        if q.find(("Allow Browser Access?", "Разрешить доступ к браузеру?", "Разрешить доступ браузеру?"), ocr="only"):
            q.shot("consent-alert")
            q.not_see(id="relay-otter", timeout=2)
            q.tap(ALLOW, exact=True, timeout=6)
            break
        if wait_mood(q, ("needsYou", "thinking"), timeout=2):
            break
    first = wait_mood(q, ("needsYou", "thinking"), timeout=25)
    expect(q, first is not None, "the otter did not react to the agent's task")
    if first == "needsYou":
        q.see(id=BADGE, timeout=3)
        q.shot("needs-you")
        q.tap(ALLOW, ocr="only", timeout=6)
    expect(q, wait_mood(q, "thinking", timeout=20) == "thinking", "the otter is not thinking while the agent works")
    q.shot("thinking")
    q.step("The task ends: done, then idle")
    q.seed("agent_result", id=cmd["id"], wait=40)
    q.seed("agent_cancel", id=cmd["id"])
    # The bot's turn ends as a real one does: its answer in the DM (the bridge's RelayAgentTurns ends the turn; without
    # it the page stays «Thinking about the next step» for the 3 min keep-awake gap). OTTE-007: on the bad build the
    # otter kept thinking under an idle page.
    q.seed("bot_post", message="The DNS page is open.")  # a plain answer: a progress-looking line confused agent-progress-language
    end = wait_mood(q, ("done", "idle"), timeout=40)
    expect(q, end is not None, "the otter did not come back from thinking")
    if end == "done":
        q.shot("done")
    expect(q, wait_mood(q, "idle", timeout=30) == "idle", "the otter did not return to idle")
    q.shot("idle-again")
