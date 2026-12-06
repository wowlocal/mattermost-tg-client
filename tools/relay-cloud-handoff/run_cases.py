#!/usr/bin/env python3
"""The cloud browser hand-off on the integrated stack (docs/relay-cloud-handoff.md, "Tests"): the prototype's case matrix
(~/Developer/relay-cloud-handoff/server/cases_lab.py, cases_real.py) driven through the real path.

A test bot sends browser commands through the plugin (contract v2) to the person's Relay on a simulator; the person
hides Relay (AXe home) and opens it again (simctl launch); the cloud browser holds the page meanwhile; the lab's
server-side ground truth judges (which calls were authorised in which phase, refresh-token family revocations).

    run_cases.py --udid 7571F6BD-… --person-id <user id> --channel <DM id> [--only cookie,local] [--dir pcp|cpc|both]
                 [--out results.json]

  pcp (phone → cloud → phone): the bot signs in on the phone (its task page), Relay is hidden, the bot's next command
      (the case's mutation) waits until the cloud takes the site over (by need, ≥ 10 s after the hide) and runs there
      (runs_on: cloud), Relay is opened and the site brought back (DEBUG cloud-bringback), the bot checks on the phone.
  cpc (cloud → phone → cloud): Relay is hidden first; the bot opens the site (a new task while the phone is away: the
      cloud), finds it signed out and hands over; the page comes back to the phone; the person signs in there (the
      case's login steps, run as the person through the DEBUG remote) and taps Done; Relay is hidden; the bot's next
      command runs in the cloud, signed in.

Env: RELAY_BROWSER_MM_URL (default http://127.0.0.1:8065), RELAY_BROWSER_MM_TOKEN_FILE (the test bot's token file),
RELAY_CLOUD_PERSON_TOKEN_FILE (the person's session token file: their routes),
AXE (the AXe binary). Never prints tokens, cookies or storage values.
"""
import argparse
import json
import os
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

PROTO = Path(os.environ.get("RELAY_CLOUD_PROTOTYPE", Path.home() / "Developer/relay-cloud-handoff/server"))
sys.path.insert(0, str(PROTO))
import cases_lab  # noqa: E402

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
PLUGIN = "/plugins/org.relaychat.browser"
BID = os.environ.get("RELAY_BUNDLE_ID", "org.relaychat.Relay")
AXE = os.environ.get("AXE", str(Path.home() / "relay-builds/axe/pkg/package/bundled/axe"))
LAB = cases_lab.LAB
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE


def site_of(url):
    host = url.split("://", 1)[-1].split("/", 1)[0].split(":", 1)[0]
    labels = host.split(".")
    if host.endswith((".sslip.io", ".nip.io")) and len(labels) >= 6:
        return ".".join(labels[-6:])
    # a few public suffixes the campaign meets (the plugin's site rule has its own list): one more label
    if host.endswith((".herokuapp.com", ".github.io", ".co.uk", ".com.au", ".vercel.app", ".netlify.app")) and len(labels) >= 3:
        return ".".join(labels[-3:])
    return ".".join(labels[-2:])


class Bot:
    def __init__(self, base, token, user, channel):
        self.base, self.token, self.user, self.channel = base.rstrip("/"), token, user, channel

    def http(self, method, path, body=None, timeout=40):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method,
                                     headers={"Authorization": "Bearer " + self.token, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read()
                return r.status, json.loads(raw or b"{}")
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                return e.code, json.loads(raw or b"{}")
            except Exception:
                return e.code, {"error": raw[:200].decode(errors="replace")}

    def command(self, action, task, args=None, timeout_s=120):
        cid = str(uuid.uuid4())
        body = {"id": cid, "user_id": self.user, "channel_id": self.channel, "action": action, "args": args or {},
                "timeout_ms": int(timeout_s * 1000), "task": task}
        st, view = self.http("POST", PLUGIN + "/v2/commands?wait=20", body)
        end = time.time() + timeout_s + 30
        while st in (202, 0) or (st == 200 and view.get("state") in ("sent", "claimed", "held")):
            if time.time() > end:
                return {"ok": False, "error": "runner_timeout"}
            st, view = self.http("GET", PLUGIN + f"/v2/commands/{cid}?wait=20")
        if view.get("state") == "done":
            return view.get("result") or {}
        return {"ok": False, "error": view.get("error") or view.get("state") or f"http {st}", "detail": view.get("detail", "")}

    def js(self, task, code, args=None, timeout_s=60):
        """The case's JS as the bot's eval in the page's world; args become local names (marker, expect)."""
        names = "".join(f"const {k} = {json.dumps(v)};" for k, v in (args or {}).items())
        r = self.command("eval", task, {"code": names + code, "purpose": "cloud hand-off test step", "world": "page",
                                        "timeout_ms": int(timeout_s * 1000)}, timeout_s + 30)
        value = r.get("value") if isinstance(r.get("value"), dict) else {}
        return r, value


class Phone:
    def __init__(self, udid):
        self.udid = udid

    def sh(self, *a, timeout=60):
        return subprocess.run(list(a), capture_output=True, text=True, timeout=timeout)

    def home(self):
        self.sh(AXE, "button", "home", "--udid", self.udid)

    def foreground(self):
        self.sh("xcrun", "simctl", "launch", self.udid, BID)

    def remote(self, **kw):
        args = [sys.executable, str(REPO / "tools/relay-remote.py"), self.udid, "agent-browser"] + [f"{k}={v}" for k, v in kw.items()]
        r = self.sh(*args, timeout=90)
        out = r.stdout.strip()
        try:
            # relay-remote.py prints the answer as indented JSON (several lines)
            return json.loads(out[out.index("{"):])
        except Exception:
            return {"ok": False, "raw": r.stdout[-300:], "err": r.stderr[-300:]}

    def terminate(self):
        self.sh("xcrun", "simctl", "terminate", self.udid, BID)


ANDROID_PKG = "org.relaychat.android.debug"
ADB = os.path.expanduser("~/Library/Android/sdk/platform-tools/adb")


class AndroidPhone:
    """The same verbs on an Android emulator (always addressed by its serial): HOME and the launcher activity, the
    DEBUG_AGENT broadcast remote (docs/relay/AGENT-BROWSER.md; its answer in files/relay-agent-<rid>.json)."""

    def __init__(self, serial):
        self.udid = self.serial = serial

    def sh(self, *a, timeout=60):
        return subprocess.run(list(a), capture_output=True, text=True, timeout=timeout)

    def adb(self, *a, timeout=60):
        return self.sh(ADB, "-s", self.serial, *a, timeout=timeout)

    def home(self):
        self.adb("shell", "input", "keyevent", "KEYCODE_HOME")

    def foreground(self):
        self.adb("shell", "am", "start", "-n", f"{ANDROID_PKG}/org.telegram.ui.LaunchActivity")

    def terminate(self):
        self.adb("shell", "am", "force-stop", ANDROID_PKG)

    def remote(self, **kw):
        op = kw.pop("do")
        rid = uuid.uuid4().hex[:10]
        cmd = f"am broadcast -a org.relaychat.DEBUG_AGENT -p {ANDROID_PKG} --es op {op} --es rid {rid}"
        for k, v in kw.items():
            cmd += f" --es {k} '" + str(v).replace("'", "'\\''") + "'"
        self.adb("shell", cmd)
        end = time.time() + 60
        while time.time() < end:
            r = self.adb("shell", "run-as", ANDROID_PKG, "cat", f"files/relay-agent-{rid}.json")
            if r.returncode == 0 and r.stdout.strip().startswith("{"):
                try:
                    return json.loads(r.stdout)
                except Exception:
                    pass
            time.sleep(0.5)
        return {"ok": False, "error": "no answer from the DEBUG_AGENT remote"}


LAB_PHASES = os.environ.get("RELAY_CLOUD_LAB_PHASES", "1") != "0"


def lab_phase(name):
    """Marks the lab's ground truth with the run's phase (lab cases only: a docker-bed run alongside a lab run must not
    mark the lab's phases; --set real turns them off)."""
    if not LAB_PHASES:
        return time.time()
    req = urllib.request.Request(LAB + "/__truth/phase", data=json.dumps({"phase": name}).encode(), method="POST",
                                 headers={"Content-Type": "application/json"})
    try:
        urllib.request.urlopen(req, timeout=10, context=CTX).read()
    except Exception:
        pass
    return time.time()


def lab_truth(case, since):
    """The lab's ground truth for this case since `since`. The lab's own revoked_families counts every family revoked
    since it started (any earlier run's too), so the revocations are counted from this window's rows."""
    try:
        with urllib.request.urlopen(f"{LAB}/__truth?case={case}&since={since}", timeout=10, context=CTX) as r:
            d = json.loads(r.read())
    except Exception:
        return {"rows": [], "revoked_families": 0}
    rows = d.get("rows") or []
    d["revoked_families"] = sum(1 for r in rows if "family revoked" in (r.get("reason") or ""))
    return d


def routes(bot):
    """The person's routes (their own token: the bot has none of its own; asked as the bot this was always empty, so
    every wait for `phone` returned at once)."""
    token = getattr(bot, "person_token", None)
    if not token:
        raise SystemExit("RELAY_CLOUD_PERSON_TOKEN_FILE (the person's session token file) is needed to read routes")
    saved, bot.token = bot.token, token
    try:
        st, r = bot.http("GET", PLUGIN + "/v2/cloud/routes?device_id=runner")
    finally:
        bot.token = saved
    return r.get("routes", []) if st == 200 else []


def android_gap(phone):
    """Android commits when the task's keep-awake run ends; the runner shortens its 180 s gap, and every relaunch (a
    cloud-to-phone case kills the app) resets it: applied again at each case."""
    if isinstance(phone, AndroidPhone):
        phone.remote(do="keep-awake-gap", s=os.environ.get("RELAY_ANDROID_KEEP_AWAKE_GAP_S", "4"))


def wait_online(bot, timeout=30):
    """Until the plugin sees the person present (Mattermost status not offline): after a relaunch it still sees them
    away for a while, and a new task's commands would rightly go to the cloud."""
    end = time.time() + timeout
    while time.time() < end:
        st, r = bot.http("GET", f"/api/v4/users/{bot.user}/status")
        if st == 200 and r.get("status") not in (None, "offline"):
            return True
        time.sleep(1)
    return False


def close_leftovers(bot, phone, bot_id):
    """Tasks of this bot left on the phone by an interrupted run fill the page cap (the phone answers busy): closed first."""
    st = phone.remote(do="state")
    extra = st.get("extra") or {}
    keys = extra.get("taskKeys") or [t.get("key", "") for t in extra.get("tasks") or [] if isinstance(t, dict)]
    for key in keys:
        if isinstance(key, str) and key.startswith(bot_id + "/"):
            bot.command("close", key.split("/", 1)[1], {}, 30)


def clean_start(bot, phone, site):
    """A case starts with the site on the phone: a route the cloud still holds from an earlier case (lazy return keeps
    it there until Bring back, the task's end or 180 s idle) is brought back first, and no earlier case's 24-hour
    refusal of the shared lab site is left."""
    phone.remote(do="cloud-forget-refused")
    for r in routes(bot):
        if r.get("site") == site and r.get("state") != "phone":
            phone.remote(do="cloud-bringback", site=site)
            wait_route(bot, site, ("phone",), 60)
            return


def wait_route(bot, site, states, timeout=40):
    end = time.time() + timeout
    while time.time() < end:
        for r in routes(bot):
            if r.get("site") == site and r.get("state") in states:
                return r
        if "phone" in states and not any(r.get("site") == site for r in routes(bot)):
            return {"site": site, "state": "phone"}
        time.sleep(0.5)
    return None


def run_steps(bot, task, steps):
    out = []
    for s in steps or []:
        if s["op"] == "load":
            r = bot.command("open", task, {"url": s["url"]}, 60)
            out.append({"op": "open", "ok": r.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error")})
            if s.get("settle"):
                time.sleep(s["settle"])
        elif s["op"] == "js":
            r, v = bot.js(task, s["code"], s.get("args"))
            out.append({"op": "js", "ok": r.get("ok") and v.get("ok", True) is not False, "runs_on": r.get("runs_on"),
                        "error": r.get("error"), "detail": v.get("detail")})
        elif s["op"] == "wait":
            time.sleep(s.get("s", s.get("ms", 1000) / 1000))
    return out


def real_case(c):
    """A docker bed's case (cases_real) in the lab cases' shape: its site from the first page it loads, its mutation as the
    cloud's step."""
    c = dict(c)
    if not c.get("app_url"):
        c["app_url"] = next((s["url"] for s in c.get("phone_steps") or [] if s.get("op") == "load"), c.get("after_url", ""))
    if not c.get("cloud_steps") and isinstance(c.get("mutate"), str):
        c["cloud_steps"] = [{"op": "js", "code": c["mutate"]}]
    # cloud → phone → cloud: the person signs in on the phone with the case's own sign-in steps
    c.setdefault("cpc", True)
    c.setdefault("login_steps", c.get("phone_steps") or [])
    return c


def run_pcp(bot, phone, case):
    task = f"c-{case['id']}-{int(time.time())}"[:60]
    res = {"case": case["id"], "dir": "pcp", "expected": case.get("expected", "pass"), "task": task}
    if case.get("hold_steps"):
        # a change on the phone while the cloud holds the site: on a device the lease keeps the person's browser off a
        # held site, so the prototype's phone-side hold step has no counterpart here
        res["outcome"], res["detail"] = "n/a", "phone-side change during the hold: the lease blocks it on a device"
        return res
    phone.foreground()                                 # each case starts with Relay in front (the person present)
    time.sleep(3)
    android_gap(phone)
    wait_online(bot, 30)
    clean_start(bot, phone, site_of(case["app_url"]))
    t0 = lab_phase("phone-before")
    res["login"] = run_steps(bot, task, case["phone_steps"])
    r, v = bot.js(task, case["probe"])
    res["phone_signed_in"] = bool(v.get("signedIn"))
    if not res["phone_signed_in"]:
        res["outcome"], res["detail"] = "n/a", "the phone itself is not signed in: " + str(v.get("detail"))
        bot.command("close", task)
        return res
    site = site_of(case["app_url"])
    phone.home()
    t_hide = time.time()
    # The phone commits the site at the hide; the bot's next step is sent once it has (before that the phone may
    # still run it, which is right but tests nothing).
    # Android commits when the task's keep-awake run ends in the background (the service's cap; the runner shortens
    # the 180 s gap with keep-awake-gap), so it gets longer.
    limit = 30 if isinstance(phone, AndroidPhone) else 15
    committed = wait_route(bot, site, ("committed", "moving", "cloud"), limit)
    res["hide_to_commit_s"] = round(time.time() - t_hide, 1) if committed else None
    if not committed and case.get("expected") in ("guarded", "lost"):
        # the phone kept the site (a modal, a question, a page that must stay): nothing moved, nothing was lost
        res["outcome"], res["detail"] = "guarded", "the phone kept the site (it was not committable at the hide)"
        phone.foreground()
        bot.command("close", task)
        return res
    if not committed:
        res["outcome"], res["detail"] = "fail", f"the phone did not commit the site within {limit} s of the hide"
        phone.foreground()
        bot.command("close", task)
        return res
    lab_phase("cloud")
    marker = f"m-{uuid.uuid4().hex[:8]}"
    cloud_out = []
    for s in case.get("cloud_steps") or []:
        if s["op"] == "js":
            # The lab's steps read `marker`; a docker bed's mutation makes its own and returns it as `expect`.
            r, v = bot.js(task, s["code"], ({} if "const marker" in s["code"] else {"marker": marker}))
            cloud_out.append({"ok": r.get("ok") and v.get("ok", True) is not False, "runs_on": r.get("runs_on"), "error": r.get("error"),
                              "detail": v.get("detail") or r.get("outcome")})
            if v.get("expect"):
                marker = v["expect"]
        elif s["op"] == "goto":
            r = bot.command("navigate", task, {"url": s["url"]})
            cloud_out.append({"ok": r.get("ok"), "runs_on": r.get("runs_on")})
    res["cloud"] = cloud_out
    res["hide_to_first_cloud_result_s"] = round(time.time() - t_hide, 1)
    ran_in_cloud = bool(cloud_out) and all(c.get("runs_on") == "cloud" for c in cloud_out)
    phone.foreground()
    time.sleep(1.5)
    phone.remote(do="cloud-bringback", site=site)
    back = wait_route(bot, site, ("phone",), 40)
    t_back = lab_phase("phone-after")
    if case.get("after_url"):
        bot.command("navigate", task, {"url": case["after_url"]})
    r, v = bot.js(task, case["check_after"], {"expect": marker})
    res["after"] = {"ok": v.get("ok"), "detail": v.get("detail"), "runs_on": r.get("runs_on"), "error": r.get("error")}
    truth = lab_truth(case.get("truth_case") or case["id"], t0) if case.get("group", "lab") == "lab" else {"rows": [], "revoked_families": 0}
    res["revoked_families"] = truth.get("revoked_families", 0)
    cloud_ok = ran_in_cloud and all(c.get("ok") for c in cloud_out) if cloud_out else True
    passed = bool(back) and res["after"]["runs_on"] == "phone" and bool(v.get("ok")) and cloud_ok and not res["revoked_families"]
    refused = any(c.get("error") for c in cloud_out) and not ran_in_cloud
    # the cloud handed the page back for the person (a passkey, a challenge): for a case expected to be guarded, that is
    # the guard working
    if case.get("expected") == "guarded" and any(c.get("error") == "needs_person" for c in cloud_out):
        refused = True
    if passed:
        res["outcome"] = "pass"
    elif refused or (cloud_out and not ran_in_cloud):
        res["outcome"] = "guarded"
        res["detail"] = "kept on the phone: " + str(next((c.get("detail") or c.get("error") for c in cloud_out if c.get("error")), "the cloud did not take it"))
    else:
        res["outcome"] = "fail"
        res["detail"] = res["after"].get("detail") or str(cloud_out)
    bot.command("close", task)
    return res


def person_js(phone, key, code, timeout=60):
    """The person's own action on the task's page (the DEBUG remote's js in the page world): their sign-in on the phone."""
    body = "return JSON.stringify(await (async () => {" + code + "})());"
    r = phone.remote(do="js", which="agent", task=key, code=body)
    extra = r.get("extra") or {}
    # iOS answers the value as `js` (a string), Android as extra.result (the JSON value: here the string)
    raw = next((v for v in (r.get("js"), extra.get("js"), extra.get("result")) if v is not None), None)
    if isinstance(raw, dict) and "value" in raw:
        raw = raw.get("value")                         # Android: {ok, value: "<the stringified value>"}
    if isinstance(raw, str):
        try:
            return json.loads(raw)
        except Exception:
            return raw
    return raw


def run_cpc(bot, phone, case, bot_id):
    """cloud → phone → cloud: Relay is closed; the bot starts in the cloud (a new task while the phone is away), finds the
    site signed out and hands over; the page comes back to the phone, where the person signs in and taps Done; Relay
    is hidden; the bot's next command runs in the cloud, signed in."""
    task = f"x-{case['id']}-{int(time.time())}"[:60]
    key = f"{bot_id}/{task}"
    res = {"case": case["id"], "dir": "cpc", "expected": case.get("expected", "pass"), "task": task}
    site = site_of(case["app_url"])
    t0 = lab_phase("cloud-start")
    phone.terminate()
    time.sleep(17)                                    # the plugin's away rule: offline and no presence for 15 s
    # Mattermost may still show the person online for a while after the app is gone; the cloud takes a new task only
    # once they read as offline (before that the plugin rightly tries the phone: client_unavailable)
    end = time.time() + 90
    while time.time() < end:
        st, r = bot.http("GET", f"/api/v4/users/{bot.user}/status")
        if st == 200 and r.get("status") == "offline":
            break
        time.sleep(2)
    time.sleep(2)
    r = bot.command("open", task, {"url": case["app_url"]}, 90)
    res["open"] = {"ok": r.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error")}
    r = bot.command("hand_over", task, {"reason": f"Please sign in to {case['title']}"}, 60)
    res["hand_over"] = {"ok": r.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error")}
    back = wait_route(bot, site, ("phone",), 40)
    lab_phase("phone-login")
    phone.foreground()
    time.sleep(2)
    android_gap(phone)
    # the take-back at launch (mailbox, restore) has to finish before the person can use the page
    end = time.time() + 40
    while time.time() < end and not person_js(phone, key, "return location.href;"):
        time.sleep(2)
    time.sleep(1)
    steps = []
    for s in case.get("login_steps") or case["phone_steps"]:
        if s["op"] == "load":
            person_js(phone, key, f"location.href = {json.dumps(s['url'])}; return true;")
            time.sleep(s.get("settle", 2.5))
        elif s["op"] == "js":
            steps.append(person_js(phone, key, s["code"]))
    probe = person_js(phone, key, case["probe"])
    res["person_steps"] = [str(x)[:160] for x in steps]
    res["probe"] = str(probe)[:200]
    res["phone_signed_in"] = bool((probe or {}).get("signedIn")) if isinstance(probe, dict) else None
    done = phone.remote(do="request-done", task=key)
    res["done"] = not done.get("error")
    phone.home()
    t_hide = time.time()
    limit = 30 if isinstance(phone, AndroidPhone) else 15
    committed = wait_route(bot, site, ("committed", "moving", "cloud"), limit)
    res["hide_to_commit_s"] = round(time.time() - t_hide, 1) if committed else None
    lab_phase("cloud-after")
    marker = f"m-{uuid.uuid4().hex[:8]}"
    cloud_out = []
    for s in case.get("cloud_steps") or []:
        if s["op"] == "js":
            r, v = bot.js(task, s["code"], ({} if "const marker" in s["code"] else {"marker": marker}))
            cloud_out.append({"ok": r.get("ok") and v.get("ok", True) is not False, "runs_on": r.get("runs_on"),
                              "error": r.get("error"), "detail": v.get("detail") or r.get("outcome")})
    res["cloud"] = cloud_out
    res["hide_to_first_cloud_result_s"] = round(time.time() - t_hide, 1)
    ran = bool(cloud_out) and all(c.get("runs_on") == "cloud" and c.get("ok") for c in cloud_out)
    truth = lab_truth(case.get("truth_case") or case["id"], t0)
    res["revoked_families"] = truth.get("revoked_families", 0)
    if res["phone_signed_in"] is False:
        res["outcome"], res["detail"] = "n/a", "the person could not sign in on the phone"
    elif ran and not res["revoked_families"]:
        res["outcome"] = "pass"
    elif case.get("expected") == "guarded" and not ran:
        res["outcome"], res["detail"] = "guarded", str(cloud_out)[:200]
    else:
        res["outcome"], res["detail"] = "fail", str(cloud_out)[:200] or str(res)
    phone.foreground()
    bot.command("close", task)
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid")
    ap.add_argument("--serial", help="an Android emulator's adb serial instead of --udid")
    ap.add_argument("--person-id", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--only")
    ap.add_argument("--set", default="lab", choices=["lab", "real", "extra"], help="the lab's cases, the docker beds' (cases_real), or the rest of the site list (cases_extra: dev Mattermost, saucedemo, the-internet)")
    ap.add_argument("--dir", default="pcp", choices=["pcp", "cpc", "both"])
    ap.add_argument("--out", default=str(Path.home() / "relay-builds/cloudhandoff-cloud/results/integrated.json"))
    a = ap.parse_args()
    token = Path(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read_text().strip()
    bot = Bot(os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"), token, a.person_id, a.channel)
    bot.person_token = Path(os.environ["RELAY_CLOUD_PERSON_TOKEN_FILE"]).read_text().strip() if os.environ.get("RELAY_CLOUD_PERSON_TOKEN_FILE") else None
    phone = AndroidPhone(a.serial) if a.serial else Phone(a.udid)
    if a.serial:
        gap = os.environ.get("RELAY_ANDROID_KEEP_AWAKE_GAP_S", "4")
        print("keep-awake gap", gap, "s:", phone.remote(do="keep-awake-gap", s=gap).get("extra"), flush=True)
    global LAB_PHASES
    if a.set == "real":
        LAB_PHASES = False
    if a.set == "extra":
        LAB_PHASES = False
    source = cases_lab.CASES if a.set == "lab" else [real_case(c) for c in __import__("cases_real" if a.set == "real" else "cases_extra").CASES]
    cases = [c for c in source if not a.only or c["id"] in a.only.split(",")]
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    results = []
    st, me = bot.http("GET", "/api/v4/users/me")
    bot_id = me.get("id", "")
    close_leftovers(bot, phone, bot_id)
    # Every lab case shares one site, and a site that would not continue in the cloud is kept on the phone for a day
    # (the designed memory): the cases expected to be guarded run last, and after a guarded outcome the memory is
    # cleared (iOS keeps it in memory: a relaunch; Android: the DEBUG op cloud-forget-refused when present).
    cases.sort(key=lambda c: c.get("expected") == "guarded")
    for c in cases:
        dirs = (["pcp"] if a.dir in ("pcp", "both") else []) + (["cpc"] if a.dir in ("cpc", "both") and c.get("cpc") else [])
        for d in dirs:
            r = run_pcp(bot, phone, c) if d == "pcp" else run_cpc(bot, phone, c, bot_id)
            results.append(r)
            out.write_text(json.dumps(results, indent=1))
            print(f"{d} {c['id']:22s} {r['outcome']:8s} {str(r.get('detail') or '')[:110]}", flush=True)
            if r["outcome"] == "guarded":
                phone.remote(do="cloud-forget-refused")
                phone.terminate()
                time.sleep(2)
                phone.foreground()
                time.sleep(6)
                if isinstance(phone, AndroidPhone):
                    # a relaunch resets the debug timing: the shortened keep-awake gap again
                    phone.remote(do="keep-awake-gap", s=os.environ.get("RELAY_ANDROID_KEEP_AWAKE_GAP_S", "4"))
    counts = {}
    for r in results:
        counts[r["outcome"]] = counts.get(r["outcome"], 0) + 1
    print(json.dumps(counts))


if __name__ == "__main__":
    main()
