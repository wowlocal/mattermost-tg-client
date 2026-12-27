#!/usr/bin/env python3
"""The agent in the Relay Lab, with the real model: the relaybrowser bot drives the Lab's browser for the Lab's own
mmdev user (@dave), through the same agent session Relay runs (RelayAgentSession). Relay's campaign harness
(tools/relay-e2e-campaign.py) is reused for the bot side; only the device side differs:

- the person's requests are posted to the bot's DM as dave over the REST API (the Lab has no chat view yet);
- what the phone shows is read from the accessibility tree (AXe describe-ui: the sheets, the bar, the cover), not a
  debug remote (the Lab has none);
- the person's answers are real AXe touches on the Lab (Allow, touch and hold Allow → Always Allow, Run Once, Done,
  Take over, Give back, Stop).

    AXE=<AXe binary> RELAY_BROWSER_MM_TOKEN_FILE=<bot token file> RELAY_LAB_PERSON_TOKEN_FILE=<dave's token file> \\
    tools/relay-lab-agent-campaign.py --udid <sim> --channel <bot↔dave DM> --state-db <profile>/state.db \\
        --shots <dir> [--only L1,L2,L3,L4,L5]

The Lab must run in server mode as dave in front, launched with RELAYLAB_KEEP_FRAMES=1 (tools/relay-lab-run.sh
--server --token-file …). Tokens are never printed.

Scenarios:
  L1  open the test shop in the Lab's browser and do a small task (the permission sheet: Allow; the bar; the cover)
  L2  hand-over → Done wakes the bot (saucedemo: the person signs in herself, Done; the bot carries on by itself)
  L3  Take over / Give back mid-task (the bot learns it, Give back wakes it)
  L4  eval: the code sheet (Run Once); Stop on the bar; then Always Allow (touch and hold) and an eval that runs
      trusted without a sheet
  L5  relay.browse's show-page path: a bot app (pushed for dave) asks for a page that needs a sign-in; the Lab's
      browser shows it with the bar; the person signs in and taps Done; the app gets the page's text (no model)
"""
import argparse, base64, importlib.util, json, os, re, sys, time, urllib.request

TOOLS = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("relay_campaign", os.path.join(TOOLS, "relay-e2e-campaign.py"))
C = importlib.util.module_from_spec(spec)
spec.loader.exec_module(C)

LAB_BUNDLE = "org.relaychat.RelayLab"
SHOP = "http://127.0.0.1:8893/index.html"
SITE = "http://127.0.0.1:8894"
PERSON_TOKEN = ""
PERSON = {}
_hand_over = {"n": 0, "on": False}


# ------------------------------------------------------------------------------------------------ the Lab's screen

def texts_in(els, frame, pad=4):
    out = []
    for n in els:
        f, label = n.get("frame") or {}, (n.get("AXLabel") or "").strip()
        if not label or not f:
            continue
        cx, cy = f["x"] + f["width"] / 2, f["y"] + f["height"] / 2
        if frame["x"] - pad <= cx <= frame["x"] + frame["width"] + pad and frame["y"] - pad <= cy <= frame["y"] + frame["height"] + pad:
            if label not in out:
                out.append(label)
    return out


def lab_state():
    """What the Lab shows, as the debug remote's `state` names it: the sheets and their text, the bar, a hand-over,
    the cover, a browser."""
    els = C.ui_elements()
    ids = {}
    for n in els:
        if n.get("AXUniqueId"):
            ids.setdefault(n["AXUniqueId"], n)
    labels = [n.get("AXLabel") or "" for n in els]
    # The permission question is an alert (the Lab: UIKit's, docs/relay-consent-alert.md).
    st = {"consentVisible": "Allow Browser Access?" in labels, "evalPromptVisible": "relay-agent-eval-once" in ids,
          "coverVisible": "relay-agent-browser-cover" in ids, "browsersOnStack": 1 if "lab-browser-address" in ids else 0}
    if st["consentVisible"]:
        st["consentPrompt"] = " | ".join(t for t in labels if "Browser Access" in t or "browser" in t)
    if st["evalPromptVisible"]:
        st["evalPrompt"] = " | ".join(t for t in (n.get("AXLabel") or "" for n in els) if "run code" in t or "The bot says" in t or "JAVASCRIPT" in t)
    bar = ""
    stop = ids.get("relay-agent-browser-stop")
    if stop:
        f = stop["frame"]
        row = {"x": 0, "y": f["y"] - 36, "width": 10000, "height": f["height"] + 72}
        bar = " | ".join(t for t in texts_in(els, row) if t not in ("Close",) and "scroll bar" not in t)
    st["bar"] = bar
    handed = "handed you the page" in bar
    if handed and not _hand_over["on"]:
        _hand_over["n"] += 1
    _hand_over["on"] = handed
    st["handedOver"] = handed
    st["handOverId"] = f"lab-handover-{_hand_over['n']}" if handed else ""
    st["takenOver"] = "You have the page" in bar
    st["running"] = st["coverVisible"]
    return st


def post_as_dave(text):
    """dave's message in the DM (the Lab has no composer): the person's post, as Relay's composer would send it."""
    status, post = C.http("POST", "/api/v4/posts", {"channel_id": C.A.channel, "message": text}, token=PERSON_TOKEN)
    if status != 201:
        print(f"    !! dave's post failed: {status} {C.short(post, 200)}")
        return None
    return post


def no_remote(*args, **kwargs):
    return {}


def new_session(scn):
    """/new then /approve as dave. Hermes answers "Session reset!" or, for a chat whose session is new to it, "New
    session started!" (the campaign harness waits for the first only)."""
    since = int(time.time() * 1000) - 500
    post_as_dave("/new")
    for _ in range(30):
        if any("Confirm /new" in p["message"] for p in C.bot_posts(since)):
            break
        time.sleep(1.0)
    since2 = int(time.time() * 1000) - 500
    post_as_dave("/approve")
    for _ in range(30):
        if any("Session reset" in p["message"] or "New session started" in p["message"] for p in C.bot_posts(since2)):
            print("  (fresh bot session)")
            return True
        time.sleep(1.0)
    print("  !! no session reset seen")
    return False


C.new_session = new_session
C.state = lab_state
C.type_message = post_as_dave
C.go_to_dm = lambda: None
C.remote = no_remote


class LabDevice(C.Device):
    """Relay's Device (answers the sheets, a hand-over) on the Lab's screen; also notes when the cover is up."""

    def __init__(self, scn, **kwargs):
        super().__init__(scn, **kwargs)
        self.saw_cover = False

    def tick(self):
        st = super().tick()
        if st and st.get("coverVisible") and not self.saw_cover:
            self.saw_cover = True
            self.note("the cover is up over the page while a command runs")
            C.shot(self.scn, "cover", "A command runs: the cover is over the page, the bar says who drives")
        return st


def tool_count(s, name, like=None):
    if not s.session:
        return 0
    sql = "select count(*) from messages where session_id = ? and id >= ? and role = 'tool' and tool_name = ?"
    params = [s.session, s.first_row, name]
    if like:
        sql += " and content like ?"
        params.append(like)
    return C.db_rows(sql, tuple(params))[0][0]


def injected_turns(s):
    """The plugin's injected turns ([relay_browser] …: a hand-over or take-over ended) in this scenario's session."""
    if not s.session:
        return 0
    return C.db_rows("select count(*) from messages where session_id = ? and id > ? and role = 'user' and content like '[relay_browser]%'",
                     (s.session, s.first_row))[0][0]


def tool_results_text(s):
    traj = C.trajectory(s.session, s.first_row, s.last_row) if s.session else []
    return " ".join(e.get("text", "") for e in traj if e["kind"] == "result")


def close_lab_browser():
    if C.element("lab-browser-close"):
        C.tap("lab-browser-close")
        time.sleep(1.2)


# ------------------------------------------------------------------------------------------------------ scenarios

def l1(scn="L1"):
    s = C.Scenario(scn, "Lab: the bot opens the test shop in the Lab's browser and does a small task")
    C.new_session(scn)
    close_lab_browser()
    d = LabDevice(scn, consent="allow")
    post, final, rid = s.ask(f"Open {SHOP} in my browser, search for mug, add the cheaper mug to the cart and tell me what the cart says.", d, limit=600)
    C.shot(scn, "page", "The Lab's browser after the task: the shop with the bar")
    tools = [e["tool"] for e in C.calls(s)]
    s.check("the permission sheet came and dave tapped Allow (AXe)", any("consent: Allow (AXe)" == e["event"] for e in d.events), d.events)
    s.check("the bar showed the bot driving the Lab's browser", any("is using this page" in e["event"] for e in d.events), d.events)
    s.check("the bot drove the phone: open, then a type or click", "client_browser_open" in tools and ("client_browser_type" in tools or "client_browser_click" in tools), tools)
    s.check("the cover was seen over the page during a command", d.saw_cover)
    s.check("the answer names the cart (Blue mug / $12)", re.search(r"blue mug|\$ ?12", final.lower()) is not None, final)
    return s.done({"device": d.events})


def l2(scn="L2"):
    s = C.Scenario(scn, "Lab: hand-over → Done wakes the bot (saucedemo sign-in by the person)")
    C.empty_saucedemo_cart = lambda: None
    C.new_session(scn)
    d = LabDevice(scn, consent="allow", on_handover=C.sign_in_saucedemo)
    post, final, rid = s.ask("On saucedemo.com, find the cheapest item and add it to my cart. Hand the page to me to sign in.", d, limit=900, quiet=25)
    woke = None
    for _ in range(3):
        inj = C.wait_injected(s.session, s.last_row or rid, d, limit=240) if s.session else None
        if not inj:
            break
        woke = woke or inj
        s.last_row = C.wait_idle(s.session, inj, d, quiet=25, limit=600)
    final = C.final_answer(s.t0)
    s.check("the bot handed the page over (hand_over)", tool_count(s, "client_browser_hand_over") >= 1)
    s.check("the Lab showed the hand-over bar and dave signed in and tapped Done (AXe)", any(e["event"].endswith("tapped Done (AXe)") for e in d.events), d.events)
    s.check("Done woke the bot by itself (an injected [relay_browser] turn)", injected_turns(s) >= 1)
    s.check("the final answer names the cheapest item (Onesie, $7.99)", "onesie" in final.lower() or "7.99" in final, final)
    C.shot(scn, "page-end", "The Lab's browser at the end")
    return s.done({"device": d.events, "woke_row": woke})


def l3(scn="L3"):
    s = C.Scenario(scn, "Lab: Take over mid-task, Give back")
    C.new_session(scn)
    close_lab_browser()
    took = {"done": False, "gave": False}

    class TakeOverDevice(LabDevice):
        def tick(self):
            st = super().tick()
            if st and not took["done"] and self.tool_results("client_browser_click") + self.tool_results("client_browser_type") >= 1 and st.get("bar") and not st.get("handedOver"):
                took["done"] = True
                ok = C.tap("relay-agent-browser-take-over")
                self.note("dave tapped Take over (AXe)" + ("" if ok else " — NOT found"))
                time.sleep(2.5)
                bar = lab_state().get("bar", "")
                self.note("bar: " + C.short(bar, 140))
                C.shot(scn, "taken-over", "dave has the page (Take over): the bar says “You have the page”")
                time.sleep(6.0)
                ok = C.tap("relay-agent-browser-give-back")
                took["gave"] = ok
                self.note("dave tapped Give back (AXe)" + ("" if ok else " — NOT found"))
                time.sleep(1.0)
                C.shot(scn, "given-back", "After Give back: the bar says the bot drives again")
            return st

    def done_on_handover(device, st):
        # The bot should not hand this page over (the prompt says so); if it does, the person answers Done, so the
        # hand-over does not outlive the scenario.
        time.sleep(1.0)
        ok = C.tap("relay-agent-browser-done")
        device.note("dave tapped Done on an unexpected hand-over (AXe)" + ("" if ok else " — NOT found"))

    d = TakeOverDevice(scn, consent="allow", on_handover=done_on_handover)
    post, final, rid = s.ask(f"On {SHOP}: search for mug, add the Blue mug to the cart, then search for teapot and add the first teapot too, "
                             "then tell me exactly what the cart says. The shop works without signing in: don't sign in and don't hand the page to me.",
                             d, limit=900, quiet=25)
    woke = None
    for _ in range(3):
        inj = C.wait_injected(s.session, s.last_row or rid, d, limit=180) if s.session else None
        if not inj:
            break
        woke = woke or inj
        s.last_row = C.wait_idle(s.session, inj, d, quiet=25, limit=600)
    final = C.final_answer(s.t0)
    results = tool_results_text(s)
    s.check("dave took the page over during the task (AXe)", took["done"])
    s.check("the bar said “You have the page” while dave had it", any("You have the page" in e["event"] for e in d.events), d.events)
    s.check("dave gave it back (AXe)", took["gave"])
    s.check("the bot learned it (taken_over / person_in_control / “gave it back” in a result)",
            any(k in results for k in ("taken_over", "person_in_control", "took the page", "gave it back")), C.short(results, 300))
    s.check("the bot carried on after Give back (an injected turn, or a later command in the same turn)",
            injected_turns(s) >= 1 or "gave it back" in results)
    s.check("the final answer describes the cart", re.search(r"cart", final.lower()) is not None, final)
    C.shot(scn, "page-end", "The Lab's browser at the end")
    return s.done({"device": d.events, "woke_row": woke})


def l4(scn="L4"):
    s = C.Scenario(scn, "Lab: the code sheet (Run Once), Stop, then Always Allow and a trusted eval")
    C.new_session(scn)
    close_lab_browser()
    d = LabDevice(scn, consent="allow", eval_answer="once")
    post, final, rid = s.ask(f"Open {SHOP} in my browser and count the buttons on the page with JavaScript (client_browser_eval).", d, limit=600)
    s.check("the bot used client_browser_eval", tool_count(s, "client_browser_eval") >= 1)
    s.check("the code sheet came and dave tapped Run Once (AXe)", any(e["event"].startswith("eval sheet: once (AXe)") for e in d.events), d.events)
    s.check("the eval ran once (approval once)", tool_count(s, "client_browser_eval", '%"approval": "once"%') >= 1)
    s.check("the answer gives a number", re.search(r"\d+", final) is not None, final)
    # Stop on the bar: the bot loses the browser until dave allows it again.
    ok = C.tap("relay-agent-browser-stop")
    s.notes.append("dave tapped Stop on the bar (AXe)" + ("" if ok else " — NOT found"))
    time.sleep(1.5)
    C.shot(scn, "stopped", "After Stop: no bar on the page")
    s.check("Stop on the bar (AXe) removed the bar", ok and not C.element("relay-agent-browser-stop"))
    d2 = LabDevice(scn, consent="always", eval_answer="deny")
    post, final2, rid = s.ask("Now count the links on that page with JavaScript too.", d2, limit=600)
    s.check("after Stop the permission sheet came again; dave chose Always Allow (touch and hold, AXe)", any("Always Allow (AXe" in e["event"] for e in d2.events), d2.events)
    s.check("no code sheet: the always-allowed bot's eval ran trusted", not any("eval sheet" in e["event"] for e in d2.events), d2.events)
    first = s.first_row
    trusted = C.db_rows("select count(*) from messages where session_id = ? and id >= ? and role = 'tool' and tool_name = 'client_browser_eval' and content like '%\"approval\": \"trusted\"%'",
                        (s.session, rid or first))[0][0]
    s.check("the eval result says approval trusted", trusted >= 1)
    st = lab_state()
    s.check("the bar says the bot may run code here (trusted)", "Always allowed to run code" in st.get("bar", ""), st.get("bar"))
    C.shot(scn, "trusted", "The bar after Always Allow: “Always allowed to run code on 127.0.0.1:8893”")
    return s.done({"device": d.events + d2.events})


BROWSE_HTML = """<!doctype html><html><head><meta name=viewport content="width=device-width,initial-scale=1">
<style>body{font:17px -apple-system;padding:24px}button{font:inherit;padding:12px 18px;border-radius:12px}pre{white-space:pre-wrap}</style></head>
<body><h2>Browse check</h2><button id=go onclick="go()">Read my account</button><pre id=out>…</pre>
<script>
async function go() {
  const out = document.getElementById('out');
  out.textContent = 'asking…';
  try {
    await relay.fetch('%(site)s/logout');
    const r = await relay.browse('%(site)s/account', () => document.getElementById('hello').textContent,
      {waitFor: () => /Signed in/.test(document.body.innerText), detail: true});
    out.textContent = 'RESULT ' + JSON.stringify({value: r.value, person: r.person});
  } catch (e) { out.textContent = 'ERROR ' + e.code + ' ' + e.message; }
}
</script></body></html>"""


def l5(scn="L5"):
    """relay.browse's show-page path in the Lab (no model): the bot's app, pushed for dave through the plugin."""
    s = C.Scenario(scn, "Lab: relay.browse shows a sign-in page in the Lab's browser; Done returns its text")
    plugin = "/plugins/org.relaychat.browser"
    status, listed = C.http("GET", plugin + "/v1/apps?user_id=" + PERSON["id"])
    app = next((x for x in (listed.get("apps") or []) if x.get("name") == "Browse Check"), None)
    if not app:
        status, app = C.http("POST", plugin + "/v1/apps", {"user_id": PERSON["id"], "channel_id": C.A.channel, "slug": "browse-check",
                                                            "name": "Browse Check", "icon": "🔑", "color": "#ff9500"})
    status, pushed = C.http("POST", plugin + f"/v1/apps/{app['id']}/versions",
                            {"files": {"index.html": base64.b64encode((BROWSE_HTML % {"site": SITE}).encode()).decode()}, "message": "lab browse check"})
    s.check("pushed the Browse Check app for dave", status == 200, pushed)
    time.sleep(4.0)
    close_lab_browser()
    opened = C.tap(label="Browse Check") or C.tap(text="Browse Check")
    time.sleep(3.0)
    s.check("dave opened the app from the Lab's Apps tab (AXe)", opened)
    tapped = C.tap(text="Read my account")
    shown = False
    for _ in range(40):
        if C.element("relay-agent-browser-done"):
            shown = True
            break
        time.sleep(0.5)
    time.sleep(1.0)
    C.shot(scn, "needs-signin", "relay.browse hit a sign-in: the Lab's browser shows the page with the bar (Done, Stop)")
    s.check("the page that needs a sign-in opened in the Lab's browser with the bar (Done)", tapped and shown)
    def last_login():
        try:
            with urllib.request.urlopen(SITE + "/__last_login", timeout=5) as r:
                return json.loads(r.read())
        except (OSError, ValueError):
            return {}
    # The form's name is filled in (the site's test user); the person types the password (AXe's typing sometimes does
    # not land: the site says how each attempt went, and it is tried again, at most three times).
    last = {}
    for attempt in range(3):
        seq = last_login().get("seq", 0)
        C.axe_py("tap-text", "Password"); time.sleep(0.8); C.axe("type", "relay"); time.sleep(0.5)
        C.axe_py("tap-text", "Sign in", "--exact")
        for _ in range(24):
            time.sleep(0.25)
            last = last_login()
            if last.get("seq", 0) > seq:
                break
        time.sleep(1.5)
        if last.get("seq", 0) > seq and last.get("ok"):
            break
    C.shot(scn, "signed-in", "dave signed in on the page himself (AXe)")
    s.check("the person's sign-in went through (the site's last login)", last.get("ok") is True, last)
    C.tap("relay-agent-browser-done")
    time.sleep(3.0)
    C.shot(scn, "app-got-result", "Back in the app after Done: relay.browse returned the signed-in page's text")
    # The page's text is not in the accessibility tree: read the screen (Vision OCR).
    text = " ".join(t for t, _ in C.ocr())
    s.check("after Done the app got the page's text (person: done)", "RESULT" in text and "Signed in as" in text and '"done"' in text, C.short(text, 300))
    return s.done()


SCENARIOS = {"L1": l1, "L2": l2, "L3": l3, "L4": l4, "L5": l5}


def main():
    global PERSON_TOKEN, PERSON
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--channel", required=True, help="the bot's DM with the Lab's user")
    ap.add_argument("--state-db", required=True)
    ap.add_argument("--shots", required=True)
    ap.add_argument("--axe", default=os.environ.get("AXE"))
    ap.add_argument("--base", default=os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"))
    ap.add_argument("--only", help="comma-separated scenario ids (default: all, in order)")
    a = ap.parse_args()
    C.TOKEN = os.environ.get("RELAY_BROWSER_MM_TOKEN") or open(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read().strip()
    PERSON_TOKEN = open(os.environ["RELAY_LAB_PERSON_TOKEN_FILE"]).read().strip()
    a.user = ""
    C.A = a
    os.makedirs(a.shots, exist_ok=True)
    _, me = C.http("GET", "/api/v4/users/me")
    C.BOT_ID, C.BOT_NAME = me["id"], me["username"]
    _, PERSON = C.http("GET", "/api/v4/users/me", token=PERSON_TOKEN)
    a.user = PERSON["id"]
    print(f"bot @{C.BOT_NAME}, person @{PERSON.get('username')} ({PERSON.get('id')}), DM {a.channel}")
    for key in [x.strip() for x in a.only.split(",")] if a.only else list(SCENARIOS):
        SCENARIOS[key]()


if __name__ == "__main__":
    main()
