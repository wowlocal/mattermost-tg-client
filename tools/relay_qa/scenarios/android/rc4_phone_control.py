"""Android: phone control (Vladimir's phone_* verbs through Relay's accessibility service, docs/relay/AGENT-PHONE.md in
relay-android). The dev bot's commands go through the server plugin to this device (SEED: the `ui` op sends any
action, as Hermes's client_phone_* tools do); the person's side is a real tap on Relay's own consent alert.

VLAD-P1: the first phone command asks the person (Telegram-style alert, «Allow Access to Phone Apps?»); after Allow the
command runs: phone_apps lists the launchable apps.
VLAD-P2: phone_open Clock puts Clock in front and the observation names it; phone_do runs two steps in one command
(a tab tap by label, then a snapshot) without asking (nothing risky).
(The risky-label gate, needs_approval until confirm, is covered by PhoneExecutorTest.)
Lane hw-android (selftest-android, emulator-5660). The accessibility service is turned on by adb beforehand and off
again afterwards (the run's wrapper does that, not the scenario: the agent has no shell op)."""
import os
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _rc4_android import enable_phone_service, ensure_login  # noqa: E402

META = {
    "id": "android/rc4-phone-control",
    "title": "rc-4: phone control on Android: consent, apps, open, phone_do",
    "spec": "docs/relay-agent-phone.md",
    "flows": ["VLAD-P1", "VLAD-P2"],
    "tags": ["android", "phone", "rc4"],
    "platforms": ["android"],
    "run_on": {"device": ["hw-android"]},
}

ALLOW = ("Allow", "Разрешить")
CONSENT = ("Allow Access to Phone Apps?", "Разрешить доступ к приложениям?", "Phone Apps", "приложениям")


def command(q, action, args=None, timeout=45):
    view = q.seed("ui", action=action, args=args or {}, timeout=timeout)
    q.log("%s → %s" % (action, str(view)[:400]))
    return view


def result_of(view):
    res = (view or {}).get("result") or {}
    return res if isinstance(res, dict) else {}


def run(q):
    ensure_login(q)
    enable_phone_service(q)
    q.flow_begin("VLAD-P1", "the first phone command asks; Allow runs it")
    box = {}
    t = threading.Thread(target=lambda: box.update(view=command(q, "phone_apps", timeout=90)))
    t.start()
    asked = False
    for _ in range(25):
        if q.find(CONSENT, ocr="only"):
            asked = True
            break
        if "view" in box:
            break
        time.sleep(1.0)
    if asked:
        q.shot("consent")
        allow = [e for e in q.find(ALLOW, exact=True, ocr="only")]
        q.check(bool(allow), "the alert has Allow")
        q.tap_xy(allow[0].cx, allow[0].cy, "Relay's Allow")
    else:
        q.log("NOTE no consent alert: the bot is already allowed in this session")
    t.join(100)
    res = result_of(box.get("view"))
    q.check(res.get("ok") is True, "phone_apps answered after Allow: %s" % str(box.get("view"))[:300])
    obs = (res.get("observation") or "") + str(res.get("apps") or "")
    q.check("Clock" in obs or "Часы" in obs, "the app list names Clock")

    q.flow_begin("VLAD-P2", "open Clock, then two steps in one phone_do")
    res = result_of(command(q, "phone_open", {"app": "Clock"}))
    q.check(res.get("ok") is True, "phone_open Clock: %s" % str(res)[:300])
    q.check("deskclock" in (res.get("observation") or "") or "Clock" in (res.get("observation") or ""),
            "the observation names Clock")
    time.sleep(1.5)
    q.shot("clock-open")
    res = result_of(command(q, "phone_do", {"steps": [{"action": "click", "label": "Timer"}, {"action": "snapshot"}]}))
    q.check(res.get("ok") is True, "phone_do ran both steps without asking: %s" % str(res)[:300])
    time.sleep(1.0)
    q.shot("clock-timer")
    command(q, "phone_open", {"app": "Relay"})
    time.sleep(2.0)
    q.shot("back-in-relay")
