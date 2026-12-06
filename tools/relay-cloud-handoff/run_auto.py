#!/usr/bin/env python3
"""Auto mode on the integrated stack (docs/relay-cloud-handoff.md, "What moves, and when"): the person hides and opens
Relay while a bot works on a task page; the cloud browser takes the page over by need and gives it back.

    run_auto.py --udid … --person-id … --channel … [--only hide,peek,toggles,kill,offline,midstep] [--cycles 3]
                [--video] [--out auto.json]

The page is the lab's refresh-token case (access + refresh token in localStorage, rotation with reuse detection), so
every scenario also checks the one-holder rule (no revoked token family). Timings come from the runner's clock and the
service's events (GET /v1/status with the secret).
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import run_cases as RC  # noqa: E402

CASE = next(c for c in RC.cases_lab.CASES if c["id"] == "rotate")
SITE = RC.site_of(CASE["app_url"])
MEDIA = Path(os.environ.get("RELAY_CLOUD_MEDIA", Path.home() / "relay-builds/cloudhandoff-cloud/media"))
SECRET = (Path.home() / ".config/relay-cloud-browser/secret").read_text().strip()
TIERS = {"standard": "http://127.0.0.1:8975", "reliable": "http://127.0.0.1:8976"}
NOTE_W = "const r = await window.labApi('/api/note/rotate', {method: 'POST', body: m}); return {ok: r.status === 200, detail: 'note ' + r.status};"
ROTATE = ("await fetch('/api/expire/rotate', {method: 'POST'}); const r = await window.labApi('/api/note/rotate');"
          "const j = await r.json().catch(() => ({})); return {ok: r.status === 200, note: j.note, detail: 'note ' + r.status};")
LS_SET = "localStorage.setItem(k, v); return {ok: true};"
LS_GET = "return {ok: true, value: localStorage.getItem(k)};"


def service_events(tier, since):
    req = urllib.request.Request(f"{TIERS[tier]}/v1/status?user_id={ARGS.person_id}&n=200", headers={"X-Relay-Cloud-Secret": SECRET})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            # the status lists every person's events: this person's only
            return [e for e in json.loads(r.read()).get("events", []) if e["t"] >= since and e.get("user") in (None, ARGS.person_id)]
    except Exception:
        return []


class Video:
    """The phone's screen while a scenario runs (simctl recordVideo, or adb screenrecord on an emulator), then a GIF."""

    def __init__(self, phone, name):
        self.phone, self.path = phone, MEDIA / f"{name}.mp4"
        self.android = isinstance(phone, RC.AndroidPhone)

    def __enter__(self):
        MEDIA.mkdir(parents=True, exist_ok=True)
        self.path.unlink(missing_ok=True)
        if self.android:
            self.p = subprocess.Popen([RC.ADB, "-s", self.phone.serial, "shell", "screenrecord", "--bit-rate", "4000000", "/sdcard/relay-cloud.mp4"],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            self.p = subprocess.Popen(["xcrun", "simctl", "io", self.phone.udid, "recordVideo", "--codec=h264", "--force", str(self.path)],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1.0)
        return self

    def __exit__(self, *a):
        time.sleep(0.8)
        if self.android:
            self.phone.adb("shell", "pkill", "-INT", "screenrecord")
            time.sleep(2.0)
        self.p.send_signal(signal.SIGINT)
        try:
            self.p.wait(10)
        except Exception:
            self.p.kill()
        if self.android:
            self.phone.adb("pull", "/sdcard/relay-cloud.mp4", str(self.path), timeout=120)
            self.phone.adb("shell", "rm", "-f", "/sdcard/relay-cloud.mp4")
        gif = self.path.with_suffix(".gif")
        subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", str(self.path), "-vf",
                        "fps=8,scale=300:-1:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=96[p];[s1][p]paletteuse=dither=bayer", str(gif)])


def signed_in_task(bot, task):
    RC.android_gap(PHONE)                              # Android: the shortened keep-awake gap (a relaunch resets it)
    RC.run_steps(bot, task, CASE["phone_steps"])
    r, v = bot.js(task, CASE["probe"])
    return bool(v.get("signedIn")), r


def tier_of(bot):
    """The person's resolved tier (asked with their token)."""
    saved, bot.token = bot.token, bot.person_token
    try:
        st, s = bot.http("GET", RC.PLUGIN + "/v2/cloud/settings")
    finally:
        bot.token = saved
    return s.get("resolved_tier") or "standard"


def one_cycle(bot, phone, task, i, tier, video=None):
    rec = {"cycle": i}
    m = f"phone-{i}-{int(time.time())}"
    r, v = bot.js(task, NOTE_W, {"m": m})
    rec["phone_write"] = {"ok": v.get("ok"), "runs_on": r.get("runs_on")}
    time.sleep(1.0)                                    # the streamed delta lands
    RC.android_gap(phone)
    t_hide = time.time()
    phone.home()
    # the commit lands (iOS: at the hide; Android: at the keep-awake run's end); a step sent before it still runs on the
    # phone in its background time, which is right but shows nothing
    committed = RC.wait_route(bot, SITE, ("committed", "moving", "cloud"), 30 if isinstance(phone, RC.AndroidPhone) else 15)
    rec["hide_to_commit_s"] = round(time.time() - t_hide, 2) if committed else None
    r, v = bot.js(task, ROTATE)                        # the bot's next step: held until the cloud takes the site
    rec["cloud_step"] = {"ok": v.get("ok"), "runs_on": r.get("runs_on"), "error": r.get("error"), "saw_phone_write": v.get("note") == m}
    rec["hide_to_cloud_result_s"] = round(time.time() - t_hide, 2)
    ev = service_events(tier, t_hide - 1)
    tk = next((e for e in ev if e["kind"] == "takeover"), None)
    rec["takeover"] = {k: tk.get(k) for k in ("reason", "ms", "since_hide_ms")} if tk else None
    mc = f"cloud-{i}-{int(time.time())}"
    r, v = bot.js(task, NOTE_W, {"m": mc})
    rec["cloud_write"] = {"ok": v.get("ok"), "runs_on": r.get("runs_on")}
    t_open = time.time()
    phone.foreground()
    time.sleep(1.5)
    t_bb = time.time()
    phone.remote(do="cloud-bringback", site=SITE)
    back = RC.wait_route(bot, SITE, ("phone",), 40)
    rec["bring_back_s"] = round(time.time() - t_bb, 2) if back else None
    r, v = bot.js(task, ROTATE)
    rec["phone_after"] = {"ok": v.get("ok"), "runs_on": r.get("runs_on"), "saw_cloud_write": v.get("note") == mc}
    rec["ok"] = bool(rec["cloud_step"]["runs_on"] == "cloud" and rec["cloud_step"]["ok"] and rec["cloud_step"]["saw_phone_write"]
                     and rec["phone_after"]["runs_on"] == "phone" and rec["phone_after"]["ok"] and rec["phone_after"]["saw_cloud_write"])
    return rec


def sc_hide(bot, phone, cycles, video):
    task = f"auto-hide-{int(time.time())}"
    t0 = RC.lab_phase("phone-before")
    ok, _ = signed_in_task(bot, task)
    if not ok:
        return {"error": "the phone could not sign in"}
    tier = tier_of(bot)
    recs = []
    for i in range(cycles):
        if video and i == 0:
            with Video(phone, PLAT + "-hide-cloud-back"):
                recs.append(one_cycle(bot, phone, task, i, tier))
        else:
            recs.append(one_cycle(bot, phone, task, i, tier))
        print("  cycle", i, json.dumps(recs[-1])[:300], flush=True)
    truth = RC.lab_truth("rotate", t0)
    bot.command("close", task)
    return {"tier": tier, "cycles": recs, "ok": sum(1 for r in recs if r["ok"]), "revoked_families": truth.get("revoked_families", 0)}


def sc_peek(bot, phone):
    """Hidden for 4 s (Notification Center, a quick switch) with a bot command waiting: it runs on the phone, nothing moves."""
    task = f"auto-peek-{int(time.time())}"
    ok, _ = signed_in_task(bot, task)
    tier = tier_of(bot)
    t0 = time.time()
    phone.home()
    time.sleep(1.0)
    import threading
    out = {}
    th = threading.Thread(target=lambda: out.update(zip(("r", "v"), bot.js(task, ROTATE))))
    th.start()
    time.sleep(3.0)
    phone.foreground()
    th.join(120)
    ev = service_events(tier, t0)
    bot.command("close", task)
    return {"runs_on": (out.get("r") or {}).get("runs_on"), "ok": (out.get("v") or {}).get("ok"),
            "took_s": round(time.time() - t0, 1), "takeovers": sum(1 for e in ev if e["kind"] == "takeover"),
            "events": [e["kind"] for e in ev]}


def sc_toggles(bot, phone, video):
    task = f"auto-tog-{int(time.time())}"
    signed_in_task(bot, task)
    tier = tier_of(bot)
    t0 = time.time()

    def go():
        for _ in range(5):
            phone.home()
            time.sleep(1.0)
            phone.foreground()
            time.sleep(1.0)
        time.sleep(12)
    if video:
        with Video(phone, PLAT + "-toggles"):
            go()
    else:
        go()
    r, v = bot.js(task, ROTATE)
    ev = service_events(tier, t0)
    bot.command("close", task)
    return {"takeovers": sum(1 for e in ev if e["kind"] == "takeover"), "events": [e["kind"] for e in ev],
            "after": {"runs_on": r.get("runs_on"), "ok": v.get("ok")}}


def sc_kill(bot, phone, video):
    """Relay is killed while the bot works: the plugin confirms the person is away (15 s), the cloud takes over from the
    last sync, the bot continues; the relaunch reads the routes before loading the site; Bring back."""
    task = f"auto-kill-{int(time.time())}"
    t0 = RC.lab_phase("phone-before")
    signed_in_task(bot, task)
    tier = tier_of(bot)
    m = f"phone-k-{int(time.time())}"
    bot.js(task, NOTE_W, {"m": m})
    time.sleep(1.0)
    t_kill = time.time()
    phone.terminate()
    r, v = bot.js(task, ROTATE)
    rec = {"cloud_step": {"runs_on": r.get("runs_on"), "ok": v.get("ok"), "saw_phone_write": v.get("note") == m, "error": r.get("error")},
           "kill_to_cloud_result_s": round(time.time() - t_kill, 1)}
    phone.foreground()
    time.sleep(6)
    rec["route_after_relaunch"] = next((x.get("state") for x in RC.routes(bot) if x.get("site") == SITE), "phone")
    phone.remote(do="cloud-bringback", site=SITE)
    RC.wait_route(bot, SITE, ("phone",), 40)
    r, v = bot.js(task, ROTATE)
    rec["phone_after"] = {"runs_on": r.get("runs_on"), "ok": v.get("ok")}
    rec["revoked_families"] = RC.lab_truth("rotate", t0).get("revoked_families", 0)
    bot.command("close", task)
    return rec


def sc_midstep(bot, phone):
    """Bring back while the bot's step runs in the cloud: the take-back waits for the step."""
    task = f"auto-mid-{int(time.time())}"
    signed_in_task(bot, task)
    phone.home()
    RC.wait_route(bot, SITE, ("committed", "moving", "cloud"), 30 if isinstance(phone, RC.AndroidPhone) else 15)
    r, v = bot.js(task, ROTATE)
    if r.get("runs_on") != "cloud":
        return {"error": "not in the cloud", "r": r.get("error")}
    import threading
    out = {}
    th = threading.Thread(target=lambda: out.update(bot.command("wait", task, {"seconds": 6}, 60)))
    th.start()
    time.sleep(1.0)
    phone.foreground()
    time.sleep(1.0)
    t = time.time()
    phone.remote(do="cloud-bringback", site=SITE)
    back = RC.wait_route(bot, SITE, ("phone",), 60)
    th.join(60)
    rec = {"wait_runs_on": out.get("runs_on"), "wait_ok": out.get("ok"), "bring_back_s": round(time.time() - t, 1) if back else None}
    r, v = bot.js(task, ROTATE)
    rec["phone_after"] = {"runs_on": r.get("runs_on"), "ok": v.get("ok")}
    bot.command("close", task)
    return rec


def sc_offline(bot, phone):
    """The phone's sync is cut (its socket to the cloud blackholed) and the person writes on the page; Relay is hidden; the
    cloud takes over from the stale shadow and writes too; Bring back merges per key: both writes survive (the gap fix).
    Needs the plugin's public URL for the person's tier pointed at netem (127.0.0.1:8974)."""
    task = f"auto-off-{int(time.time())}"
    signed_in_task(bot, task)
    key = f"{BOT_ID}/{task}"
    netem = lambda **m: urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:8973/mode", data=json.dumps(m).encode(), method="POST"), timeout=5).read()
    netem(blackhole=True)
    RC.person_js(phone, key, "localStorage.setItem('offline.phone', 'kept'); return true;")
    time.sleep(1.0)
    RC.android_gap(phone)
    phone.home()
    committed = RC.wait_route(bot, SITE, ("committed", "moving", "cloud"), 30 if isinstance(phone, RC.AndroidPhone) else 15)
    r, v = bot.js(task, "localStorage.setItem('offline.cloud', 'kept'); return {ok: true};")
    rec = {"committed": bool(committed), "cloud_write": {"runs_on": r.get("runs_on"), "ok": v.get("ok")}}
    netem()
    phone.foreground()
    time.sleep(2)
    phone.remote(do="cloud-bringback", site=SITE)
    rec["back"] = bool(RC.wait_route(bot, SITE, ("phone",), 60))
    time.sleep(3)
    r, v = bot.js(task, "return {ok: true, phone: localStorage.getItem('offline.phone'), cloud: localStorage.getItem('offline.cloud')};")
    rec["after"] = {"runs_on": r.get("runs_on"), "phone_kept": v.get("phone") == "kept", "cloud_kept": v.get("cloud") == "kept"}
    bot.command("close", task)
    return rec


def main():
    global ARGS, BOT_ID
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid")
    ap.add_argument("--serial")
    ap.add_argument("--person-id", required=True)
    ap.add_argument("--channel", required=True)
    ap.add_argument("--only", default="hide,peek,toggles,kill,midstep")
    ap.add_argument("--cycles", type=int, default=3)
    ap.add_argument("--video", action="store_true")
    ap.add_argument("--out", default=str(Path.home() / "relay-builds/cloudhandoff-cloud/results/auto-ios.json"))
    ARGS = a = ap.parse_args()
    bot = RC.Bot(os.environ.get("RELAY_BROWSER_MM_URL", "http://127.0.0.1:8065"),
                 Path(os.environ["RELAY_BROWSER_MM_TOKEN_FILE"]).read_text().strip(), a.person_id, a.channel)
    bot.person_token = Path(os.environ["RELAY_CLOUD_PERSON_TOKEN_FILE"]).read_text().strip()
    BOT_ID = bot.http("GET", "/api/v4/users/me")[1].get("id", "")
    global PLAT, PHONE
    phone = RC.AndroidPhone(a.serial) if a.serial else RC.Phone(a.udid)
    PHONE = phone
    PLAT = "android" if a.serial else "ios"
    RC.close_leftovers(bot, phone, BOT_ID)
    out = Path(a.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    res = json.loads(out.read_text()) if out.exists() else {}
    for name in a.only.split(","):
        t = time.time()
        try:
            fn = globals()["sc_" + name]
            args = [bot, phone] + ([a.cycles] if name == "hide" else []) + ([a.video] if name in ("hide", "toggles", "kill") else [])
            r = fn(*args)
        except Exception as e:
            import traceback
            r = {"error": f"{type(e).__name__}: {e}", "trace": traceback.format_exc()[-600:]}
        r["_s"] = round(time.time() - t, 1)
        res[name] = r
        out.write_text(json.dumps(res, indent=1))
        print(name, json.dumps(r)[:500], flush=True)


if __name__ == "__main__":
    main()
