#!/usr/bin/env python3
"""Cloud-first edge cases on the integrated stack (docs/relay-cloud-first.md, "Edge cases"), one function each, on the
Gitea bed (cookie sign-in) with the app on a Mojo simulator. Each prints PASS/FAIL with what it saw.

    run_cloudfirst_edges.py --udid … --person-id … --channel … [--only fallback,ignored,…] [--out edges.json]

Env as run_cloudfirst.py; RELAY_CLOUD_DEV_CONTAINER (the dev Standard tier's container, restarted by `restart`).
"""
import argparse
import json
import os
import subprocess
import threading
import time
from pathlib import Path

import run_cloudfirst as CF

RC = CF.RC
GITEA = f"http://gitea.127.0.0.1.sslip.io:{CF.GITEA_PORT}"
SITE = "127.0.0.1.sslip.io"
CONTAINER = os.environ.get("RELAY_CLOUD_DEV_CONTAINER", "relay-cloud-browser-dev")


class Ctx:
    def __init__(self, bot, phone, bot_id, case):
        self.bot, self.phone, self.bot_id, self.case = bot, phone, bot_id, case

    def task(self, name):
        return f"e-{name}-{int(time.time())}"[:60]

    def key(self, task):
        return f"{self.bot_id}/{task}"

    def open(self, task, url=GITEA + "/explore/repos"):
        box = {}
        th = threading.Thread(target=lambda: box.update(r=self.bot.command("open", task, {"url": url}, 120)))
        th.start()
        while th.is_alive():
            th.join(2.0)
            if th.is_alive():
                self.phone.remote(do="allow-always")
        return box.get("r") or {}

    def route(self):
        return CF.route_of(self.bot, SITE)

    def wait_state(self, states, timeout):
        return CF.wait_for(lambda: self.route().get("state") in states or None, timeout)

    def page_on_phone(self, task, timeout=60):
        def ready():
            href = CF.person_js(self.phone, self.key(task), "return document.readyState === 'complete' ? location.href : '';")
            return href if isinstance(href, str) and href.startswith("http") and "__relay_restore__" not in href else None
        return CF.wait_for(ready, timeout, every=1.5)

    def sign_in(self, task):
        for s in self.case.get("login_steps") or self.case.get("phone_steps") or []:
            if s["op"] == "load":
                CF.person_js(self.phone, self.key(task), f"location.href = {json.dumps(s['url'])}; return true;")
                time.sleep(s.get("settle", 2.5))
            elif s["op"] == "js":
                CF.person_js(self.phone, self.key(task), s["code"])
        probe = CF.person_js(self.phone, self.key(task), self.case["probe"])
        return isinstance(probe, dict) and bool(probe.get("signedIn"))

    def cloud_probe(self, task):
        r, v = self.bot.js(task, self.case["probe"])
        return r.get("runs_on"), bool(v.get("signedIn")), r

    def close(self, task):
        self.bot.command("close", task, {}, 30)
        CF.clean_phone(self.phone, self.bot_id)

    def settings(self, body):
        st, out = self.person("PUT", "/plugins/org.relaychat.browser/v2/cloud/settings", body)
        return out

    def person(self, method, path, body=None):
        saved, self.bot.token = self.bot.token, self.bot.person_token
        try:
            return self.bot.http(method, path, body)
        finally:
            self.bot.token = saved


def edge_fallback(c):
    """The cloud unreachable at start: the task runs on the phone, its event says why (the row's note)."""
    subprocess.run(["docker", "stop", CONTAINER], capture_output=True, timeout=60)
    time.sleep(17)                     # the plugin's health cache (15 s)
    task = c.task("fallback")
    try:
        r = c.open(task)
        st = c.phone.remote(do="state")
        rows = json.dumps((st.get("extra") or {}).get("presence") or st.get("extra") or {}, ensure_ascii=False)
        ok = r.get("runs_on") == "phone" and r.get("ok")
        return ok, {"open": {k: r.get(k) for k in ("ok", "runs_on", "error")}, "row_note_seen": ("недоступно" in rows or "unreachable" in rows)}
    finally:
        c.close(task)
        subprocess.run(["docker", "start", CONTAINER], capture_output=True, timeout=60)
        CF.wait_for(lambda: subprocess.run(["curl", "-s", "-m", "2", "127.0.0.1:8995/health"], capture_output=True).returncode == 0 or None, 90, every=2)
        time.sleep(17)


def edge_ignored(c):
    """The person ignores the hand-over (Relay in the background): the bot's next commands answer needs_person +
    handover_pending at once (no hot loop); take_back then ends it and the task goes on in the cloud."""
    task = c.task("ignored")
    try:
        c.open(task)
        c.phone.home()
        time.sleep(2)
        r = c.bot.command("hand_over", task, {"reason": "sign-in", "message": "Войдите, пожалуйста"}, 60)
        t = time.time()
        r2 = c.bot.command("snapshot", task, {}, 60)
        fast = time.time() - t
        r3 = c.bot.command("click", task, {"index": 1}, 60)
        tb = c.bot.command("take_back", task, {}, 60)
        incloud = c.wait_state(("cloud",), 40)
        r4 = c.bot.command("snapshot", task, {}, 90)
        ok = (r2.get("error") == "needs_person" and r2.get("handover_pending") and fast < 5 and r3.get("handover_pending")
              and tb.get("ok") and r4.get("runs_on") == "cloud")
        return ok, {"pending": {k: r2.get(k) for k in ("error", "handover_pending")}, "answered_in_s": round(fast, 2),
                    "take_back": {k: tb.get(k) for k in ("ok", "runs_on", "moved", "error")}, "after": r4.get("runs_on")}
    finally:
        c.phone.foreground()
        time.sleep(2)
        c.close(task)


def edge_killed(c):
    """Relay is killed while the person has the page: relaunch ends the hand-over app_lost; the next command starts the
    task in the cloud again, signed in from the jar and the phone's seed."""
    task = c.task("killed")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "sign-in"}, 60)
        on = c.page_on_phone(task)
        signed = c.sign_in(task) if on else False
        c.phone.terminate()
        time.sleep(3)
        c.phone.launch()
        time.sleep(15)
        ro, cloud_signed, r = c.cloud_probe(task)
        return ro == "cloud" and cloud_signed, {"on_phone": bool(on), "phone_signed_in": signed, "runs_on": ro,
                                                 "cloud_signed_in": cloud_signed, "error": r.get("error")}
    finally:
        c.close(task)


def edge_navigate_away(c):
    """The person goes to another page during the hand-over, then taps Готово: the page returns from where it is."""
    task = c.task("away")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "look"}, 60)
        c.page_on_phone(task)
        CF.person_js(c.phone, c.key(task), f"location.href = {json.dumps(GITEA + '/explore/users')}; return true;")
        time.sleep(3)
        c.phone.remote(do="request-done", task=c.key(task))
        incloud = c.wait_state(("cloud",), 40)
        r = c.bot.command("snapshot", task, {}, 90)
        url = r.get("url") or ""
        return bool(incloud) and r.get("runs_on") == "cloud" and "/explore/users" in (r.get("observation") or "") + url, {
            "runs_on": r.get("runs_on"), "url": url[:120], "note": (r.get("note") or "")[:120]}
    finally:
        c.close(task)


def edge_two_tasks(c):
    """Two tasks on one site: with A's page on the phone (a hand-over), B starts on the phone too (one holder,
    site_on_phone); after A's Готово both run in the cloud."""
    a, b = c.task("twoA"), c.task("twoB")
    try:
        c.open(a)
        c.bot.command("hand_over", a, {"reason": "look"}, 60)
        c.page_on_phone(a)
        rb = c.open(b)
        c.phone.remote(do="request-done", task=c.key(a))
        c.wait_state(("cloud",), 40)
        ra = c.bot.command("snapshot", a, {}, 90)
        rb2 = c.bot.command("snapshot", b, {}, 90)
        return rb.get("runs_on") == "phone" and ra.get("runs_on") == "cloud" and rb2.get("runs_on") == "cloud", {
            "b_start": rb.get("runs_on"), "a_after": ra.get("runs_on"), "b_after": rb2.get("runs_on")}
    finally:
        c.close(a)
        c.close(b)


def edge_restart(c):
    """The cloud service restarts while it holds the page: the site comes back as state only (no page reopens on the
    phone); the next command reopens the task in the cloud, still signed in."""
    task = c.task("restart")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "sign-in"}, 60)
        c.page_on_phone(task)
        signed = c.sign_in(task)
        c.phone.remote(do="request-done", task=c.key(task))
        c.wait_state(("cloud",), 40)
        c.bot.command("snapshot", task, {}, 60)
        subprocess.run(["docker", "restart", CONTAINER], capture_output=True, timeout=120)
        CF.wait_for(lambda: subprocess.run(["curl", "-s", "-m", "2", "127.0.0.1:8995/health"], capture_output=True).returncode == 0 or None, 90, every=2)
        time.sleep(12)
        st = c.phone.remote(do="state")
        keys = (st.get("extra") or {}).get("taskKeys") or []
        ro, cloud_signed, r = c.cloud_probe(task)
        return ro == "cloud" and cloud_signed and c.key(task) not in keys, {"phone_signed_in": signed, "page_on_phone_after_restart": c.key(task) in keys,
                                                                             "runs_on": ro, "cloud_signed_in": cloud_signed, "note": (r.get("note") or "")[:120]}
    finally:
        c.close(task)


def edge_done_url(c):
    """done_url: the page reaching it ends the hand-over for the person; the page returns without a tap."""
    task = c.task("doneurl")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "look", "done_url": GITEA + "/explore/organizations*"}, 60)
        c.page_on_phone(task)
        CF.person_js(c.phone, c.key(task), f"location.href = {json.dumps(GITEA + '/explore/organizations')}; return true;")
        incloud = c.wait_state(("cloud",), 40)
        r = c.bot.command("snapshot", task, {}, 90)
        return bool(incloud) and r.get("runs_on") == "cloud" and "done_url" in (r.get("note") or ""), {
            "runs_on": r.get("runs_on"), "note": (r.get("note") or "")[:160]}
    finally:
        c.close(task)


def edge_take_back(c):
    """The agent takes the page back from the person (take_back): the hand-over ends, the page returns."""
    task = c.task("takeback")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "look"}, 60)
        c.page_on_phone(task)
        tb = c.bot.command("take_back", task, {}, 60)
        incloud = c.wait_state(("cloud",), 40)
        r = c.bot.command("snapshot", task, {}, 90)
        return tb.get("ok") and tb.get("runs_on") == "cloud" and r.get("runs_on") == "cloud", {
            "take_back": {k: tb.get(k) for k in ("ok", "runs_on", "moved", "moved_to", "error")}, "after": r.get("runs_on"), "note": (r.get("note") or "")[:120]}
    finally:
        c.close(task)


# MARK: Android's real UI (adb input on what uiautomator shows)

def android_nodes(phone):
    """The screen's nodes as uiautomator dumps them: [(text, content-desc, (cx, cy))]."""
    import re
    phone.adb("shell", "uiautomator", "dump", "/sdcard/relay-ui.xml", timeout=30)
    xml = phone.adb("exec-out", "cat", "/sdcard/relay-ui.xml", timeout=30).stdout
    out = []
    for m in re.finditer(r'<node [^>]*?text="([^"]*)"[^>]*?content-desc="([^"]*)"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', xml):
        x1, y1, x2, y2 = (int(v) for v in m.group(3, 4, 5, 6))
        out.append((m.group(1), m.group(2), ((x1 + x2) // 2, (y1 + y2) // 2)))
    return out


def android_tap_text(phone, texts, timeout=20):
    """Taps the first node whose text (or description) is one of `texts`, waiting for it; its text, or None."""
    end = time.time() + timeout
    while time.time() < end:
        for text, desc, (x, y) in android_nodes(phone):
            if text in texts or desc in texts:
                phone.adb("shell", "input", "tap", str(x), str(y))
                return text or desc
        time.sleep(1.0)
    return None


def android_take_over(c, task):
    """«Взять управление» as the person does it on Android: the pill of the cloud task (☁ · в облаке), its Watch sheet,
    «Взять управление» (the page comes back in Take over). True when the sheet's button was tapped."""
    c.phone.foreground()
    time.sleep(2.0)
    rect = None
    end = time.time() + 30
    while time.time() < end and not rect:
        v = ((c.phone.remote(do="presence").get("extra") or {}).get("presenceViews") or {})
        if v.get("pillVisible") and "☁" in (v.get("pill") or ""):
            rect = v.get("pillRect")
        else:
            time.sleep(1.0)
    if not rect:
        return False
    c.phone.adb("shell", "input", "tap", str(rect["cx"]), str(rect["cy"]))
    return android_tap_text(c.phone, ("Взять управление", "Take Over")) is not None


def android_give_back(c):
    """«Вернуть» on the Take over bar (the page goes back to the cloud). The tapped button's text, or None."""
    return android_tap_text(c.phone, ("Вернуть", "Give back", "Продолжить", "Resume"))


def edge_take_over_running(c):
    """«Взять управление» on a cloud task while a step runs: the step finishes in the cloud, the page comes to the
    phone in Take over (the bot refused person_in_control), «Вернуть» sends it back. On Android the person's real UI
    is driven (the pill, Watch, «Взять управление», the bar's «Вернуть»); on iOS the debug remote."""
    task = c.task("takeover")
    android = isinstance(c.phone, RC.AndroidPhone)
    try:
        c.open(task)
        c.wait_state(("cloud",), 60)
        box = {}
        th = threading.Thread(target=lambda: box.update(r=c.bot.command("eval", task, {"code": "await new Promise(r => setTimeout(r, 4000)); return 1;", "purpose": "a slow step", "world": "page"}, 60)))
        th.start()
        time.sleep(1.0)
        ui = {}
        if android:
            ui["take_over"] = android_take_over(c, task)
        else:
            c.phone.remote(do="cloud-bringback", site=SITE)
        th.join(60)
        on = c.page_on_phone(task)
        if not android:
            c.phone.remote(do="takeover", task=c.key(task))
        refused = c.bot.command("snapshot", task, {}, 30)
        if android:
            ui["give_back"] = android_give_back(c)
        else:
            c.phone.remote(do="giveback", task=c.key(task))
        incloud = c.wait_state(("cloud",), 40)
        after = c.bot.command("snapshot", task, {}, 90)
        slow = box.get("r") or {}
        return bool(on) and refused.get("error") == "person_in_control" and after.get("runs_on") == "cloud", {
            "running_step": {k: slow.get(k) for k in ("ok", "runs_on", "error")}, "refused": refused.get("error"), "after": after.get("runs_on"),
            "ui": ui, "in_cloud_again": bool(incloud)}
    finally:
        c.close(task)


def edge_ws_drop(c):
    """The Mattermost websocket drops during the hand-over: the page stays the person's, Готово still returns it."""
    task = c.task("wsdrop")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "look"}, 60)
        on = c.page_on_phone(task)
        drop = c.phone.remote(do="ws-reconnect")
        time.sleep(4)
        refused = c.bot.command("snapshot", task, {}, 40)
        c.phone.remote(do="request-done", task=c.key(task))
        incloud = c.wait_state(("cloud",), 40)
        r = c.bot.command("snapshot", task, {}, 90)
        return bool(on) and refused.get("error") == "person_in_control" and bool(incloud) and r.get("runs_on") == "cloud", {
            "ws": drop.get("error") or "dropped", "refused": refused.get("error"), "after": r.get("runs_on")}
    finally:
        c.close(task)


def edge_done_during_step(c):
    """The agent sends a step at the moment the person taps Готово: it is never lost; it runs in the cloud (held
    through the return) or is refused while the person still has the page, and the next one runs in the cloud."""
    task = c.task("doneracestep")
    try:
        c.open(task)
        c.bot.command("hand_over", task, {"reason": "look"}, 60)
        c.page_on_phone(task)
        box = {}
        th = threading.Thread(target=lambda: box.update(r=c.bot.command("snapshot", task, {}, 90)))
        c.phone.remote(do="request-done", task=c.key(task))
        th.start()
        th.join(95)
        racing = box.get("r") or {}
        c.wait_state(("cloud",), 40)
        after = c.bot.command("snapshot", task, {}, 90)
        ok_race = racing.get("runs_on") == "cloud" and racing.get("ok") or racing.get("error") in ("person_in_control", "needs_person")
        return bool(ok_race) and after.get("runs_on") == "cloud", {
            "racing": {k: racing.get(k) for k in ("ok", "runs_on", "error")}, "after": after.get("runs_on")}
    finally:
        c.close(task)


EDGES = {"fallback": edge_fallback, "ignored": edge_ignored, "killed": edge_killed, "away": edge_navigate_away,
         "two": edge_two_tasks, "restart": edge_restart, "doneurl": edge_done_url, "takeback": edge_take_back,
         "takeover": edge_take_over_running, "wsdrop": edge_ws_drop, "doneracestep": edge_done_during_step}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid")
    ap.add_argument("--serial", help="an Android emulator's adb serial instead of --udid")
    ap.add_argument("--person-id", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--only")
    ap.add_argument("--out", default=str(Path.home() / "relay-builds/cloudfirst-cloud/results/edges-ios.json"))
    a = ap.parse_args()
    bot = RC.Bot(os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"), Path(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read_text().strip(), a.person_id, a.channel)
    bot.person_token = Path(os.environ["RELAY_CLOUD_PERSON_TOKEN_FILE"]).read_text().strip()
    if a.serial:
        phone = RC.AndroidPhone(a.serial)
        phone.launch = phone.foreground       # a cold start after force-stop
    else:
        phone = CF.MojoPhone(a.udid)
    RC.LAB_PHASES = False
    case = [x for x in CF.load_cases("real") if x["id"] == "gitea"][0]
    st, me = bot.http("GET", "/api/v4/users/me")
    c = Ctx(bot, phone, me.get("id", ""), case)
    results = {}
    for name, fn in EDGES.items():
        if a.only and name not in a.only.split(","):
            continue
        phone.foreground()
        time.sleep(2)
        CF.clean_phone(phone, c.bot_id)
        try:
            ok, detail = fn(c)
        except Exception as e:  # noqa: BLE001
            ok, detail = False, {"exception": f"{type(e).__name__}: {e}"[:300]}
        results[name] = {"pass": bool(ok), "detail": detail}
        Path(a.out).write_text(json.dumps(results, indent=1, ensure_ascii=False))
        print(f"{'PASS' if ok else 'FAIL'} {name:10s} {json.dumps(detail, ensure_ascii=False)[:300]}", flush=True)
    print(json.dumps({"pass": sum(1 for r in results.values() if r["pass"]), "fail": sum(1 for r in results.values() if not r["pass"])}))


if __name__ == "__main__":
    main()
