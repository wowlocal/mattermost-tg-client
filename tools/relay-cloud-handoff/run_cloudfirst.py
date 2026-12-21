#!/usr/bin/env python3
"""Cloud-first on the integrated stack (docs/relay-cloud-first.md, "Tests"): every case is a round trip the owner asked
for, driven through the real path, with the app on a Mojo simulator (through the shared QA agent) or an Android
emulator there:

    cloud start → the bot finds it signed out and hands over → the page comes to the phone (the request card) → the
    person signs in there (the case's own sign-in steps, as the person, through the DEBUG remote) → «Готово» → the
    page returns to the cloud at once → the bot's next steps run in the cloud as the signed-in person

and, with --rounds 2, a second hand-over and «Готово» on the same task (a refresh token rotated in the cloud, then on
the phone, then in the cloud again: Keycloak's no-reuse rotation must survive phone → cloud → phone → cloud).

    run_cloudfirst.py --udid DB22EFF6-… --person-id <dave's id> --channel <the bot's DM with dave> \
        [--set lab|real|extra] [--only gitea-cookie,wp-cookie] [--rounds 2] [--out results.json]

Env: RELAY_BROWSER_MM_URL (default http://127.0.0.1:8065), RELAY_BROWSER_MM_TOKEN_FILE (the dev bot's token file),
RELAY_CLOUD_PERSON_TOKEN_FILE (the person's session token file: their routes). Never prints tokens, cookies or storage
values.
"""
import argparse
import json
import os
import sys
import subprocess
import time
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO / "tools" / "relay_qa"))
import run_cases as RC  # noqa: E402  (Bot, lab_phase, lab_truth, site_of, real_case, the prototype's cases)

# The Gitea bed runs on 8991 beside the original 8981 (another agent's server holds 8981 on this mini).
GITEA_PORT = int(os.environ.get("RELAY_CLOUD_GITEA_PORT", "8991"))


def load_cases(kind):
    if kind == "lab":
        return RC.cases_lab.CASES
    sys.path.insert(0, str(RC.PROTO / "beds"))
    import beds_config
    beds_config.APPS["gitea"]["port"] = GITEA_PORT
    mod = __import__("cases_real" if kind == "real" else "cases_extra")
    return [RC.real_case(c) for c in mod.CASES]


BUNDLE_ID = "org.relaychat.Relay"


class MojoPhone:
    """The iOS simulator on Mojo, through the shared QA agent (tools/relay_qa/mojo_agent.py on port 8871)."""

    def __init__(self, udid):
        from device import Device
        self.udid = udid
        self.d = Device(udid, "ios")

    def home(self):
        self.d.op("button", name="home")

    def foreground(self):
        # `simctl launch` of a running app brings it to the front without restarting it (the agent's launch op
        # terminates first; openurl relay:// leaves iOS's «Открыть в приложении?» prompt over the app)
        import qa
        qa.mojo_sh("export DEVELOPER_DIR=$HOME/Applications/Xcode.app/Contents/Developer; xcrun simctl launch %s %s >/dev/null"
                   % (self.udid, BUNDLE_ID), timeout=60)

    def launch(self):
        self.d.op("launch")

    def terminate(self):
        self.d.op("terminate")

    def remote(self, **kw):
        command = {"action": "agent-browser"}
        command.update({k: str(v) for k, v in kw.items()})
        try:
            return self.d.op("remote", command=command, timeout=60).get("result") or {}
        except Exception as e:  # noqa: BLE001
            return {"ok": False, "error": str(e)[:200]}


def person_js(phone, key, code):
    body = "return JSON.stringify(await (async () => {" + code + "})());"
    r = phone.remote(do="js", which="agent", task=key, code=body)
    extra = r.get("extra") or {}
    raw = next((v for v in (r.get("js"), extra.get("js"), extra.get("result")) if v is not None), None)
    if isinstance(raw, dict) and "value" in raw:
        raw = raw.get("value")
    if isinstance(raw, str):
        try:
            return json.loads(raw)
        except Exception:
            return raw
    return raw


def route_of(bot, site):
    for r in RC.routes(bot):
        if r.get("site") == site:
            return r
    return {"site": site, "state": "phone"}


def wait_for(pred, timeout, every=0.5):
    end = time.time() + timeout
    while time.time() < end:
        v = pred()
        if v:
            return v
        time.sleep(every)
    return None


def hand_over_round(bot, phone, case, task, key, site, n, res):
    """One hand-over: the bot asks, the page comes to the phone, the person signs in (first round) or just looks,
    «Готово», the page returns to the cloud. Fills res["rounds"][n]."""
    rnd = {}
    res["rounds"].append(rnd)
    t0 = time.time()
    r = bot.command("hand_over", task, {"reason": "sign-in", "message": f"Войдите в {case.get('title') or site}, пожалуйста; я продолжу после."}, 60)
    rnd["hand_over"] = {"ok": r.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error")}
    # The service gives the site back for the hand-over; Relay (in front) takes it back with the card.
    back = wait_for(lambda: route_of(bot, site).get("state") == "phone" or None, 40)
    rnd["give_back_s"] = round(time.time() - t0, 1) if back else None
    def page_ready():
        # the restore writes storage from a blank document of each origin, then loads the page: the person acts once
        # the page itself is there and loaded
        href = person_js(phone, key, "return document.readyState === 'complete' ? location.href : '';")
        return href if isinstance(href, str) and href.startswith("http") and "__relay_restore__" not in href else None
    on_phone = wait_for(page_ready, 60, every=1.5)
    time.sleep(1.0)
    rnd["on_phone_s"] = round(time.time() - t0, 1) if on_phone else None
    rnd["phone_url"] = str(on_phone)[:120] if on_phone else None
    if not on_phone:
        rnd["error"] = "the page did not come to the phone"
        return False
    if n == 0:
        for s in case.get("login_steps") or case.get("phone_steps") or []:
            if s["op"] == "load":
                person_js(phone, key, f"location.href = {json.dumps(s['url'])}; return true;")
                time.sleep(s.get("settle", 2.5))
            elif s["op"] == "js":
                person_js(phone, key, s["code"])
            elif s["op"] == "wait":
                time.sleep(s.get("s", 1))
        probe = person_js(phone, key, case["probe"])
        rnd["phone_signed_in"] = bool(probe.get("signedIn")) if isinstance(probe, dict) else None
    else:
        time.sleep(2)
    # «Готово»: the page returns to the cloud at once (no hide).
    t_done = time.time()
    done = phone.remote(do="request-done", task=key)
    rnd["done"] = not done.get("error")
    moved = wait_for(lambda: route_of(bot, site).get("state") in ("committed", "moving", "cloud") or None, 30)
    rnd["done_to_commit_s"] = round(time.time() - t_done, 1) if moved else None
    incloud = wait_for(lambda: route_of(bot, site).get("state") == "cloud" or None, 40)
    rnd["done_to_cloud_s"] = round(time.time() - t_done, 1) if incloud else None
    # The phone closes its page once the cloud has it (no page work left there).
    closed = wait_for(lambda: not person_js(phone, key, "return location.href;") or None, 30, every=2)
    rnd["phone_page_closed"] = bool(closed)
    return bool(incloud)


def clean_phone(phone, bot_id):
    """Pages an interrupted run left on the phone (a hand-over the person never ended keeps its site the phone's: the
    one-holder rule): stopped as the person would."""
    st = phone.remote(do="state")
    if "taskKeys" not in (st.get("extra") or {}):
        phone.remote(do="stop-all")          # Android: its state has no task keys; Stop all, as the person would
    for key in (st.get("extra") or {}).get("taskKeys") or []:
        if isinstance(key, str) and key.startswith(bot_id + "/"):
            phone.remote(do="stop", task=key)
    # a stopped page stays on screen as the person's own browser, which keeps its site on the phone (one holder): the
    # person closes it, as they would
    for _ in range(3):
        if phone.remote(do="close-browser").get("error"):
            break


def run_case(bot, phone, case, bot_id, rounds):
    task = f"cf-{case['id']}-{int(time.time())}"[:60]
    key = f"{bot_id}/{task}"
    site = RC.site_of(case["app_url"])
    res = {"case": case["id"], "dir": "cfc" if rounds == 1 else "cfcfc", "expected": case.get("expected", "pass"), "task": task, "rounds": []}
    phone.foreground()
    time.sleep(2)
    clean_phone(phone, bot_id)
    forget = os.environ.get("RELAY_CLOUD_FORGET_REFUSED_CMD")
    if forget:
        # dev only: every lab and bed host shares one site (127.0.0.1.sslip.io), so a case the cloud refuses would
        # keep every later case on the phone for 24 hours; each case starts without that memory
        subprocess.run(forget, shell=True, capture_output=True, timeout=60)
        phone.remote(do="cloud-forget-refused")
    RC.wait_online(bot, 30)
    t0 = RC.lab_phase("cloud-start")
    t_open = time.time()
    # A bot the person stopped asks again (the consent alert): the person allows it (Always Allow) when it shows.
    import threading
    box = {}
    th = threading.Thread(target=lambda: box.update(r=bot.command("open", task, {"url": case["app_url"]}, 120)))
    th.start()
    while th.is_alive():
        th.join(2.0)
        if th.is_alive() and not phone.remote(do="allow-always").get("error"):
            res["consent_asked"] = True
    r = box.get("r") or {}
    res["open"] = {"ok": r.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error"), "s": round(time.time() - t_open, 1)}
    if r.get("runs_on") == "phone" and res.get("consent_asked"):
        # consent first: that command ran on the phone; the page goes to the cloud right after it
        res["consent_return_s"] = (lambda t: round(time.time() - t, 1) if wait_for(lambda: route_of(bot, site).get("state") == "cloud" or None, 30) else None)(time.time())
        r = bot.command("snapshot", task, {}, 90)
    if r.get("runs_on") != "cloud":
        res["outcome"], res["detail"] = ("guarded" if case.get("expected") == "guarded" else "fail"), f"the task did not start in the cloud: {res['open']}"
        bot.command("close", task)
        return res
    _, v = bot.js(task, case["probe"])
    res["cloud_signed_in_at_start"] = bool(v.get("signedIn"))
    for n in range(rounds):
        if not hand_over_round(bot, phone, case, task, key, site, n, res):
            rt = route_of(bot, site)
            refused_here = site in (((phone.remote(do="cloud-state").get("extra") or {}).get("cloud") or {}).get("refused") or {})
            if refused_here or (rt.get("failed") == "refused" and rt.get("state") == "phone"):
                # the takeover found the site would not continue in the cloud: it stays on the phone (remembered per
                # site), as designed for sites that refuse the cloud
                res["outcome"], res["detail"] = "refused", f"round {n + 1}: the cloud refused the site; the page stays on the phone"
            else:
                res["outcome"], res["detail"] = "fail", f"round {n + 1}: " + str(res["rounds"][-1])[:300]
            bot.command("close", task)
            return res
        RC.lab_phase(f"cloud-after-{n + 1}")
        marker = f"m-{uuid.uuid4().hex[:8]}"
        cloud_out = []
        if case.get("after_url"):
            r = bot.command("navigate", task, {"url": case["after_url"]}, 60)
            cloud_out.append({"op": "navigate", "ok": r.get("ok"), "runs_on": r.get("runs_on"), "note": (r.get("note") or "")[:160]})
        for s in case.get("cloud_steps") or []:
            if s["op"] == "js":
                r, v = bot.js(task, s["code"], ({} if "const marker" in s["code"] else {"marker": marker}))
                cloud_out.append({"op": "js", "ok": r.get("ok") and v.get("ok", True) is not False, "runs_on": r.get("runs_on"),
                                  "error": r.get("error"), "detail": v.get("detail") or r.get("outcome"), "note": (r.get("note") or "")[:160]})
                if v.get("expect"):
                    marker = v["expect"]
            elif s["op"] == "goto":
                # the case's own navigation (a silent re-auth, a fresh load after a sign-in): skipping it read the old
                # page's state (CLOU-001, CLOU-002 were this)
                # a load even when the page is at that address already (navigate to the same URL keeps the document,
                # and its scripts' state with it)
                r, _ = bot.js(task, "setTimeout(() => location.assign(%s), 50); return {ok: true};" % json.dumps(s["url"]))
                time.sleep(2.5)
                cloud_out.append({"op": "goto", "ok": r.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error")})
            elif s["op"] == "wait":
                time.sleep(s.get("ms", 1000) / 1000.0)
        r, v = bot.js(task, case["probe"])
        cloud_out.append({"op": "probe", "ok": bool(v.get("signedIn")), "runs_on": r.get("runs_on"), "error": r.get("error"),
                          "detail": v.get("detail")})
        res["rounds"][-1]["cloud"] = cloud_out
    truth = RC.lab_truth(case.get("truth_case") or case["id"], t0) if case.get("group", "lab") == "lab" else {"revoked_families": 0}
    res["revoked_families"] = truth.get("revoked_families", 0)
    all_cloud = all(c.get("runs_on") == "cloud" and c.get("ok") for rnd in res["rounds"] for c in rnd.get("cloud", []))
    signed = res["rounds"][0].get("phone_signed_in") is not False
    if not signed:
        res["outcome"], res["detail"] = "n/a", "the person could not sign in on the phone"
    elif all_cloud and not res["revoked_families"]:
        res["outcome"] = "pass"
    elif case.get("expected") == "guarded":
        res["outcome"], res["detail"] = "guarded", str([rnd.get("cloud") for rnd in res["rounds"]])[:300]
    else:
        res["outcome"], res["detail"] = "fail", str([rnd.get("cloud") for rnd in res["rounds"]])[:400]
    bot.command("close", task)
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid")
    ap.add_argument("--person-id", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--set", default="real", choices=["lab", "real", "extra"])
    ap.add_argument("--only")
    ap.add_argument("--serial", help="an Android emulator's adb serial (its DEBUG_AGENT remote) instead of --udid")
    ap.add_argument("--rounds", type=int, default=1)
    ap.add_argument("--out", default=str(Path.home() / "relay-builds/cloudfirst-cloud/results/cloudfirst.json"))
    a = ap.parse_args()
    token = Path(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read_text().strip()
    bot = RC.Bot(os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"), token, a.person_id, a.channel)
    bot.person_token = Path(os.environ["RELAY_CLOUD_PERSON_TOKEN_FILE"]).read_text().strip()
    phone = RC.AndroidPhone(a.serial) if a.serial else MojoPhone(a.udid)
    if a.set != "lab":
        RC.LAB_PHASES = False
    cases = load_cases(a.set)
    if a.only:
        # in the order given (a case that refuses the cloud last: every lab host shares one site)
        by_id = {c["id"]: c for c in cases}
        cases = [by_id[i] for i in a.only.split(",") if i in by_id]
    st, me = bot.http("GET", "/api/v4/users/me")
    bot_id = me.get("id", "")
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    results = []
    for c in cases:
        r = run_case(bot, phone, c, bot_id, a.rounds)
        results.append(r)
        out.write_text(json.dumps(results, indent=1, ensure_ascii=False))
        print(f"{r['dir']} {c['id']:22s} {r['outcome']:8s} {str(r.get('detail') or '')[:120]}", flush=True)
    counts = {}
    for r in results:
        counts[r["outcome"]] = counts.get(r["outcome"], 0) + 1
    print(json.dumps(counts))


if __name__ == "__main__":
    main()
