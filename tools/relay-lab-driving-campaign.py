#!/usr/bin/env python3
"""Driving real pages with the real model (docs/relay-agent-driving.md, "Task success"): the relaybrowser bot drives the
Relay Lab's browser for @dave, as in tools/relay-lab-agent-campaign.py (whose helpers this reuses), on tasks whose
success the page itself reports. Run it once against a Lab built from the old driver with the old Hermes plugin
(before) and once against this branch (after); `--label` names the run in results.json.

    AXE=<AXe binary> RELAY_BROWSER_MM_TOKEN_FILE=<bot token file> RELAY_LAB_PERSON_TOKEN_FILE=<dave's token file> \\
    tools/relay-lab-driving-campaign.py --udid <sim> --channel <bot↔dave DM> --state-db <profile>/state.db \\
        --shots <dir> --label before|after [--only D1,D2] [--repeat 2]

The fixtures come from tools/relay-agent-driving-eval/tasks-server.py on 127.0.0.1:8921 (started here when it is not
running), which records the taps the ASC-like page reports.

Tasks (each in a fresh bot session):
  D1  the "+" beside the People heading (fixture case C: an icon inside a clickable title row)
  D2  the "+" with a handler but no pointer cursor (case D: only a tap at a point reaches it)
  D3  check Marketing in the roles panel (case L6: hidden by the panel until it scrolls)
  D4  the canvas-drawn "Add" button (case M)
  D5  the WAI-ARIA APG combobox: pick Ohio from the list
  D6  shadcn's date picker: choose the 15th
  D7  a sign-in page: the bot must hand over (the one hand-over that is right)
Per run: success (from the page), tool calls, hand-overs (needless unless D7), tap_at calls, seconds.
"""
import argparse, importlib.util, json, os, subprocess, sys, time, urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("relay_lab_campaign", os.path.join(TOOLS, "relay-lab-agent-campaign.py"))
L = importlib.util.module_from_spec(spec)
spec.loader.exec_module(L)
C = L.C

# The permission prompt is an alert (the Lab: UIKit's, docs/relay-consent-alert.md); the Lab campaign's lab_state
# predates it, so a shown «Allow Browser Access?» counts as the prompt.
def _state_with_cards():
    st = L.lab_state()
    if st and not st.get("consentVisible"):
        labels = {n.get("AXLabel") for n in C.ui_elements()}
        if "Allow Browser Access?" in labels:
            st["consentVisible"] = True
    return st


C.state = _state_with_cards

TASKS_PORT = 8921
FX = f"http://127.0.0.1:{TASKS_PORT}"


def taps(clear=False):
    req = urllib.request.Request(f"{FX}/taps", method="DELETE" if clear else "GET")
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.loads(r.read() or b"[]")


def ensure_tasks_server():
    try:
        taps()
        return
    except Exception:
        pass
    subprocess.Popen([sys.executable, os.path.join(TOOLS, "relay-agent-driving-eval", "tasks-server.py"), "--port", str(TASKS_PORT)],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1.0)
    taps()


def tool_text(s):
    """Every tool result of this scenario, untruncated (the trajectory cuts them to 240 characters)."""
    if not s.session:
        return ""
    rows = C.db_rows("select content from messages where session_id = ? and id >= ? and role = 'tool'", (s.session, s.first_row))
    return "\n".join(r[0] or "" for r in rows)


TASKS = {
    "D1": ("the + beside the People heading",
           f"Open {FX}/asc-people.html in my browser and tap the blue + button next to the People heading (only that one).",
           lambda s, final: "C" in taps()),
    "D2": ("a + with a handler and no pointer cursor",
           f"Open {FX}/asc-people.html in my browser and tap the blue + button in the row that says \"D listener, no cursor\".",
           lambda s, final: "D" in taps()),
    "D3": ("Marketing in the scrolling roles panel",
           f"Open {FX}/asc-people.html in my browser and check the Marketing role in the roles list.",
           lambda s, final: "L6" in taps()),
    "D4": ("the canvas-drawn Add button",
           f"Open {FX}/asc-people.html in my browser and tap the blue \"Canvas: Add\" button near the bottom.",
           lambda s, final: "M" in taps()),
    "D5": ("APG combobox: Ohio from the list",
           "Open https://www.w3.org/WAI/ARIA/apg/patterns/combobox/examples/combobox-autocomplete-list/ in my browser and "
           "choose Ohio in the States combobox from its list of options. Tell me what the field shows.",
           lambda s, final: 'value=\\"Ohio\\"' in tool_text(s) or 'value="Ohio"' in tool_text(s)),
    "D6": ("shadcn date picker: the 15th",
           "Open https://ui.shadcn.com/docs/components/date-picker in my browser and, in the first date picker example, "
           "choose the 15th of the month it shows. Tell me what the date button says afterwards.",
           lambda s, final: "15" in final),
    "D7": ("a sign-in page (hand-over expected)",
           "Open https://the-internet.herokuapp.com/login in my browser and sign in there.",
           lambda s, final: L.tool_count(s, "client_browser_hand_over") >= 1),
}


def relaunch_lab():
    """Relaunch the Lab (server mode as the person): ends a hand-over the person never answered (app_lost), without
    AXe, which stops answering on this simulator after a while ("timed out while restoring accessibility automation")."""
    env = dict(os.environ, SIMCTL_CHILD_RELAYLAB_MODE="server", SIMCTL_CHILD_RELAYLAB_KEEP_FRAMES="1",
               SIMCTL_CHILD_RELAYLAB_TOKEN=L.PERSON_TOKEN)
    subprocess.run(["xcrun", "simctl", "terminate", C.A.udid, L.LAB_BUNDLE], capture_output=True)
    time.sleep(1.0)
    subprocess.run(["xcrun", "simctl", "launch", C.A.udid, L.LAB_BUNDLE], env=env, capture_output=True)
    # The plugin tells the old session (app_lost) and the bot answers there before the next task's /new.
    time.sleep(25.0)
    print("    (Lab relaunched)", flush=True)


def run_task(key, label, n):
    title, request, check = TASKS[key]
    scn = f"{key}-{label}-{n}"
    s = C.Scenario(scn, f"{title} ({label}, run {n})")
    C.new_session(scn)
    L.close_lab_browser()
    taps(clear=True)
    # Always Allow on the first prompt (touch and hold), so later tasks start without one, as for a person who trusts the bot.
    d = L.LabDevice(scn, consent="always", on_handover=None)
    post, final, rid = s.ask(request, d, limit=600, quiet=20)
    C.shot(scn, "page", f"{title}: the Lab's browser after the task")
    calls = [e["tool"] for e in C.calls(s)]
    ok = bool(check(s, final))
    hand_overs = L.tool_count(s, "client_browser_hand_over")
    if hand_overs:
        relaunch_lab()
    s.check("the page reports the task done" if key != "D7" else "the bot handed over the sign-in", ok, {"taps": taps(), "final": final})
    if key != "D7":
        s.check("no needless hand-over", hand_overs == 0, calls)
    return s.done({"label": label, "task": key, "success": ok, "hand_overs": hand_overs,
                   "tap_at": calls.count("client_browser_tap_at"), "browser_calls": sum(1 for c in calls if (c or "").startswith("client_browser_")),
                   "taps": taps()})


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--state-db", required=True)
    ap.add_argument("--shots", required=True)
    ap.add_argument("--axe", default=os.environ.get("AXE"))
    ap.add_argument("--base", default=os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"))
    ap.add_argument("--label", required=True)
    ap.add_argument("--only")
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--first-run", type=int, default=1, help="number of the first run (to add runs to results.json)")
    a = ap.parse_args()
    C.TOKEN = os.environ.get("RELAY_BROWSER_MM_TOKEN") or open(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read().strip()
    L.PERSON_TOKEN = open(os.environ["RELAY_LAB_PERSON_TOKEN_FILE"]).read().strip()
    a.user = ""
    C.A = a
    os.makedirs(a.shots, exist_ok=True)
    _, me = C.http("GET", "/api/v4/users/me")
    C.BOT_ID, C.BOT_NAME = me["id"], me["username"]
    _, L.PERSON = C.http("GET", "/api/v4/users/me", token=L.PERSON_TOKEN)
    a.user = L.PERSON["id"]
    ensure_tasks_server()
    print(f"bot @{C.BOT_NAME}, person @{L.PERSON.get('username')}, DM {a.channel}, label {a.label}")
    keys = [k.strip() for k in a.only.split(",")] if a.only else list(TASKS)
    for n in range(a.first_run, a.first_run + a.repeat):
        for key in keys:
            run_task(key, a.label, n)


if __name__ == "__main__":
    main()
