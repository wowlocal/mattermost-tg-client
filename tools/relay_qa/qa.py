#!/usr/bin/env python3
"""Relay QA runner (docs/relay-pipeline.md). Run scenarios on a worker. The device side is mojo_agent.py on Mojo.

  qa.py up                                   # Mojo agent + forwards (8871 to Mojo; mmdev 8065, fixtures 8895/8893 back)
  qa.py sims                                 # the configured devices and their state
  qa.py install --ipa X.ipa --commit SHA [-d qa-1 ...]   # archive the IPA by commit, install, record commit + SHA-256
  qa.py run [SCENARIO|--suite smoke|regression|area:browser|all] [--matrix default|ux] [-d qa-1] [--label L]
  qa.py tree|ocr|shot OUT.png|tap LABEL|tap-id ID|tap-text TEXT|type TEXT|key NAME|swipe DIR|home|launch|url URL -d qa-1
  qa.py bug add|close|list|show ...          # the structured bug registry (~/relay-builds/qa/bugs.json)
  qa.py treediff RUN [--approve]             # accessibility-tree diff of named states vs approved (the gate's check)
  qa.py pixdiff RUN                          # advisory pixel diff vs approved PNGs, side-by-side images
  qa.py lint RUN                             # uxlint over every shot's tree (tap targets, truncation, overlap, language)
  qa.py paritylint [BASE]                    # Telegram-parity lint over Relay sources changed since BASE
  qa.py record start|stop OUT.mp4 -d qa-1    # screen recording (motion review)

Evidence for the gate goes to ~/relay-builds/qa/evidence/<commit>/ (runs/*.json written here, never by hand).
"""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import traceback
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
from device import SPENT, Device, NotRunnable, Q, QAError  # noqa: E402
import lanes  # noqa: E402
import seed  # noqa: E402

QA_HOME = os.path.expanduser(os.environ.get("RELAY_QA_HOME", "~/relay-builds/qa"))
EVIDENCE = os.path.join(QA_HOME, "evidence")
RUNS = os.path.join(QA_HOME, "runs")
IPAS = os.path.join(QA_HOME, "ipa")
BUGS = os.path.join(QA_HOME, "bugs.json")
BASELINES = os.path.join(QA_HOME, "baselines")
SCENARIOS = os.path.join(HERE, "scenarios")
CONFIG = os.path.join(HERE, "devices.json")
FORBIDDEN = [r"\bimport\s+subprocess", r"\bos\.system", r"relay-remote", r"\burllib\b", r"\bsocket\b",
             r"\bd\.op\(\s*[\"']remote"]


def load_config():
    with open(CONFIG) as f:
        cfg = json.load(f)
    # RELAY_QA_AGENT_PORT: this checkout's own agent on Mojo (another port), when its mojo_agent.py has ops the shared
    # agent lacks. `qa.py up` with the same variable starts it; the shared agent on 8871 stays as it is (restarting
    # it to another version would break other agents' runs, and theirs would restart it back).
    port = os.environ.get("RELAY_QA_AGENT_PORT")
    if port:
        cfg["mojo"]["port"] = int(port)
    if os.environ.get("RELAY_QA_LOCAL_SESSION"):  # the Rex session on the mini that holds this checkout's forwards
        cfg["mojo"]["local_session"] = os.environ["RELAY_QA_LOCAL_SESSION"]
    return cfg


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def git(*args, cwd=REPO):
    return subprocess.check_output(["git"] + list(args), cwd=cwd, text=True).strip()


# --- Mojo plumbing --------------------------------------------------------------------------------------------------

def rex(*args, timeout=600):
    cfg = load_config()["mojo"]
    return subprocess.run(["rex", "--timeout", "%ds" % timeout, "-S", cfg["host"]] + list(args),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout + 30)


def mojo_sh(command, timeout=600):
    """A shell command on Mojo (its exit status only; what a failed one printed goes to stderr)."""
    m = load_config()["mojo"]
    r = rex("run", "-s", m["session"], "--focus=false", "--wait", "--json", "--shell=none", "--", "/bin/bash", "-lc",
            command, timeout=timeout)
    if r.returncode:
        # Rex keeps the window of a command that failed, and a `test` that answers no is one. The session holds 64.
        try:
            pane = json.loads(r.stdout)
        except ValueError:  # no window was made
            sys.stderr.write(r.stderr)
            return r.returncode
        said = rex("block", "capture", "-b", pane["block_ids"][0], timeout=30).stdout.strip()
        if said:
            sys.stderr.write("\n".join(said.splitlines()[-20:]) + "\n")
        rex("window", "close", "-s", m["session"], pane["window_id"], timeout=30)
    return r.returncode


def port_open(port, host="127.0.0.1"):
    s = socket.socket()
    s.settimeout(1.0)
    try:
        s.connect((host, port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def agent_health():
    try:
        return Device("-").op("health", timeout=5)
    except Exception:  # noqa: BLE001
        return None


def cmd_up(args):
    cfg = load_config()
    m = cfg["mojo"]
    session = m["session"]
    root = m["root"]
    local_version = sha256_file(os.path.join(HERE, "mojo_agent.py"))[:12]
    # 1. The local end of the agent's forward (a Rex pane on the mini, survives this process).
    if not port_open(m["port"]):
        subprocess.run(["rex", "run", "-s", m["local_session"], "--focus=false", "--label",
                        "relay-qa-forward" + ("" if m["port"] == 8871 else "-%d" % m["port"]), "--",
                        "rex", "-S", m["host"], "forward", "new", "-s", session,
                        "-L", "%d:127.0.0.1:%d" % (m["port"], m["port"])], check=True, stdout=subprocess.DEVNULL)
        for _ in range(30):
            if port_open(m["port"]):
                break
            time.sleep(0.5)
    health = agent_health()
    if health and health.get("version") != local_version:
        print("agent %s is stale (local %s): restarting" % (health.get("version"), local_version))
        try:
            Device("-").op("quit", timeout=5)
        except Exception:  # noqa: BLE001
            pass
        time.sleep(1.5)
        health = None
    if not health:
        # 2. Files: the agent, the OCR source, AXe (once).
        mojo_sh("mkdir -p %s/bin %s/axe %s/ipa" % (root, root, root))
        has_axe = mojo_sh("test -x %s/axe/bundled/axe" % root) == 0
        # Another port's agent never replaces the shared one's file (it is copied under its own name below).
        shared = [(os.path.join(HERE, "mojo_agent.py"), root + "/")] if m["port"] == 8871 else []
        for local, remote in shared + [(os.path.join(REPO, "tools", "relay-ocr.swift"), root + "/relay-ocr-regions.swift")]:
            r = rex("cp", "-s", session, local, ":" + remote)
            if r.returncode:
                sys.exit("rex cp %s failed: %s" % (local, r.stderr))
        if not has_axe:
            axe_dir = os.path.expanduser(cfg["axe_local"])
            r = rex("cp", "-s", session, "-r", axe_dir + "/", ":" + root + "/axe")
            if r.returncode:
                sys.exit("rex cp axe failed: %s" % r.stderr)
        # AXe 2.x beside 1.8.0 (mojo_agent.py, AXE_SERVE): the official release unpacked in `axe2_local` on the mini.
        axe2 = os.path.expanduser(cfg.get("axe2_local") or "")
        if axe2 and mojo_sh("test -x %s/axe2/axe" % root) != 0:
            if not os.path.exists(os.path.join(axe2, "axe")):
                print("note: no AXe 2.x in %s: the agent takes the slow one-off path" % axe2)
            else:
                mojo_sh("mkdir -p %s/axe2" % root)
                r = rex("cp", "-s", session, "-r", axe2 + "/", ":" + root + "/axe2")
                if r.returncode:
                    sys.exit("rex cp axe2 failed: %s" % r.stderr)
        # 3. Start it in a pane of the Mojo session.
        agent_file = "mojo_agent.py" if m["port"] == 8871 else "mojo_agent_%d.py" % m["port"]
        if agent_file != "mojo_agent.py":
            r = rex("cp", "-s", session, os.path.join(HERE, "mojo_agent.py"), ":%s/%s" % (root, agent_file))
            if r.returncode:
                sys.exit("rex cp mojo_agent.py failed: %s" % r.stderr)
        subprocess.run(["rex", "-S", m["host"], "run", "-s", session, "--focus=false", "--label",
                        "relay-qa-agent" + ("" if m["port"] == 8871 else "-%d" % m["port"]),
                        "--shell=none", "--", "/bin/bash", "-lc",
                        "cd %s && RELAY_QA_PORT=%d exec /usr/bin/python3 %s" % (root, m["port"], agent_file)],
                       check=True, stdout=subprocess.DEVNULL)
        for _ in range(40):
            health = agent_health()
            if health:
                break
            time.sleep(0.5)
    if not health:
        sys.exit("the Mojo agent did not come up (check the relay-qa-agent pane in %s on %s)" % (session, m["host"]))
    print("agent: %s" % json.dumps(health))
    # 4. A network conditioner per device that has one (netcond.py on the mini; the device logs in through it).
    net_ports = []
    for name, dcfg in cfg["devices"].items():
        port = dcfg.get("net_port")
        if not port:
            continue
        net_ports.append(port)
        if not port_open(port):
            subprocess.run(["rex", "run", "-s", m["local_session"], "--focus=false", "--label", "relay-qa-net-%d" % port,
                            "--", "/usr/bin/python3", os.path.join(HERE, "netcond.py"), str(port)],
                           stdout=subprocess.DEVNULL)
            for _ in range(20):
                if port_open(port):
                    break
                time.sleep(0.5)
        print("net %s: conditioner on %d %s" % (name, port, "up" if port_open(port) else "NOT UP"))
    # 5. Services the app needs, shared from the mini to Mojo (other agents may already share them: then reuse).
    for port in cfg.get("share_ports", []) + net_ports:
        if not port_open(port):
            print("note: nothing listens on the mini's %d" % port)
            continue
        rc = mojo_sh("curl -s -m 3 -o /dev/null http://127.0.0.1:%d/" % port)
        print("mojo 127.0.0.1:%d -> %s" % (port, "reachable" if rc == 0 else "starting a share"))
        if rc != 0:
            subprocess.run(["rex", "run", "-s", m["local_session"], "--focus=false", "--label",
                            "relay-qa-share-%d" % port, "--", "rex", "-S", m["host"], "forward", "share", "-s",
                            session, "-p", str(port), "127.0.0.1:%d" % port], stdout=subprocess.DEVNULL)


# --- devices --------------------------------------------------------------------------------------------------------

def device_cfg(name):
    devs = load_config()["devices"]
    if name not in devs:
        sys.exit("unknown device %r (devices.json: %s)" % (name, ", ".join(devs)))
    return devs[name]


def dev(name):
    c = device_cfg(name)
    return Device(c["udid"], c.get("platform", "ios"))


def cmd_sims(args):
    cfg = load_config()
    state = {}
    for runtime, devs in Device("-").op("sims")["devices"].items():
        for d in devs:
            state[d["udid"]] = d["state"]
    for name, c in cfg["devices"].items():
        inst = None
        try:
            inst = Device(c["udid"]).op("installed")["installed"]
        except Exception:  # noqa: BLE001
            pass
        print("%-10s %s %-9s %-28s %s" % (name, c["udid"][:8], state.get(c["udid"], "?"), c.get("model", ""),
                                         ("commit %s" % inst["commit"][:10]) if inst else "-"))


MOJO_BUILDS = int(os.environ.get("RELAY_QA_MOJO_BUILDS", "10"))


def archive_ipa(ipa, commit):
    """~/relay-builds/qa/ipa/<commit>.ipa, or .apk for an Android build (adb install refuses another extension)."""
    os.makedirs(IPAS, exist_ok=True)
    dest = os.path.join(IPAS, "%s%s" % (commit, ".apk" if ipa.endswith(".apk") else ".ipa"))
    if not (os.path.exists(dest) and os.path.samefile(ipa, dest)):      # the archive may be a link
        shutil.copyfile(ipa, dest)
    return dest


def cmd_install(args):
    # --commit untracked: a build of unknown provenance (runner development); its runs never satisfy the gate
    if args.commit == "untracked":
        commit = "untracked-" + sha256_file(args.ipa)[:12]
    elif args.ipa.endswith(".apk"):
        # An Android build: its commit is in the Android repo (ANDROID_REPO, default ~/Developer/relay-android).
        repo = os.path.expanduser(os.environ.get("ANDROID_REPO", "~/Developer/relay-android"))
        commit = git("rev-parse", args.commit, cwd=repo)
    else:
        commit = git("rev-parse", args.commit)
    ipa = archive_ipa(args.ipa, commit)
    m = load_config()["mojo"]
    remote = "%s/ipa/%s" % (m["root"], os.path.basename(ipa))
    mojo_sh("mkdir -p %s/ipa" % m["root"])
    digest = sha256_file(ipa)
    if mojo_sh("test \"$(shasum -a 256 %s 2>/dev/null | cut -d' ' -f1)\" = %s" % (remote, digest)) != 0:
        print("copying %s to Mojo (%d MB)" % (os.path.basename(ipa), os.path.getsize(ipa) >> 20))
        r = rex("cp", "-s", m["session"], ipa, ":" + remote, timeout=1800)
        if r.returncode:
            sys.exit("rex cp failed: %s" % r.stderr)
    # Mojo holds the last few builds only (an iOS one is 700 MB; 211 of them filled its disk on 2026-12-22). The mini
    # keeps every build under ~/relay-builds/qa/ipa, so an older one is copied again when a lane needs it.
    mojo_sh("touch %s; cd %s/ipa && ls -t | grep -E '^[0-9a-z-]+[.](ipa|apk)$' | tail -n +%d | while read f; do rm -f -- \"$f\"; done"
            % (remote, m["root"], MOJO_BUILDS + 1))
    for name in args.device:
        rec = install_on_lane(name, remote, commit, args.fresh)
        print("%s: installed %s (sha256 %s)" % (name, commit[:10], rec["sha256"][:12]))


def install_on_lane(name, ipa, commit, fresh):
    """Keep the device leased through extension registration as well as the bundle copy."""
    lane = Lane({"device": name}, "install", "")
    try:
        if lane.ios:
            lane.lease(ttl=HOST_WAIT + 1800)
            lane.boot()
            lane.lease(ttl=2100)  # two operations with 900 s timeouts
        else:
            lane.d.op("boot", timeout=400, avd=lane.dc.get("avd", ""))
        rec = lane.d.op("install", ipa=ipa, commit=commit, keep_data=not fresh, timeout=900)
        if lane.ios and not fresh:
            register_extensions(lane.dc["udid"], ipa)
        return rec
    finally:
        lane.close()


REGISTER_SCRIPT = """
set -u
export DEVELOPER_DIR=$HOME/Applications/Xcode.app/Contents/Developer
U=%(udid)s; B=org.relaychat.Relay; IPA=%(ipa)s
st=$(mktemp -d /tmp/relay-qa-reg.XXXX); ditto -x -k "$IPA" "$st" || exit 3
SRC=$(ls -d "$st"/Payload/*.app | head -1)
xcrun simctl terminate "$U" "$B" >/dev/null 2>&1
xcrun simctl install "$U" "$SRC" || { rm -rf "$st"; exit 4; }
DEST=$(xcrun simctl get_app_container "$U" "$B" app)
FW=Frameworks/TelegramUIFramework.framework/TelegramUIFramework
if ! cmp -s "$SRC/Telegram" "$DEST/Telegram" || ! cmp -s "$SRC/$FW" "$DEST/$FW"; then
  [ -x "$SRC/Telegram" ] && rm -rf "$DEST" && cp -Rp "$SRC" "$DEST"
fi
rm -rf "$st"
"""


def register_extensions(udid, remote_ipa):
    """The whole-.app copy keeps the login but not the system's registration of the app's extensions: a Home Screen
    widget placed after it stayed a grey placeholder and the app saw `placed: []` (rc-2 UX review). `simctl install`
    of the same bundle registers them (the data container stays). installd may keep an older binary for the same build
    number (CLAUDE.md), so the binaries are compared afterwards and the copy made again when they differ."""
    rc = mojo_sh(REGISTER_SCRIPT % {"udid": udid, "ipa": remote_ipa}, timeout=900)
    if rc:
        raise QAError("extension registration failed on %s (exit %d)" % (udid[:8], rc))
    print("  extensions registered (simctl install, binaries checked): ok")


# --- running scenarios ----------------------------------------------------------------------------------------------

def scenario_files():
    out = []
    for root, _, files in os.walk(SCENARIOS):
        for f in sorted(files):
            if f.endswith(".py") and not f.startswith("_"):
                out.append(os.path.join(root, f))
    return sorted(out)


def load_scenario(path):
    with open(path) as f:
        src = f.read()
    for pattern in FORBIDDEN:
        if re.search(pattern, src):
            raise SystemExit("scenario %s uses %r: scenarios may only use the q API (setup through q.setup)"
                             % (path, pattern))
    spec = importlib.util.spec_from_file_location("scenario_" + re.sub(r"\W", "_", path), path)
    mod = importlib.util.module_from_spec(spec)
    # Each area has its own `_common`: drop the one an earlier area's scenario imported (browser/ and hub/ both have
    # one; the cached first broke the other's imports).
    sys.modules.pop("_common", None)
    spec.loader.exec_module(mod)
    meta = dict(getattr(mod, "META", {}))
    meta.setdefault("id", os.path.relpath(path, SCENARIOS)[:-3])
    meta.setdefault("tags", [])
    meta.setdefault("flows", [])
    meta.setdefault("bugs", [])
    meta.setdefault("platforms", ["ios"])
    # `q.net(...)` works only on a lane behind the conditioner. A scenario that can do without says so part by part
    # (q.can("net") / q.not_covered) and names the lanes it would rather have: META "wants": ["net"].
    meta.setdefault("needs", ["net"] if "q.net(" in src and "net" not in meta.get("wants", []) else [])
    meta["file"] = os.path.relpath(path, REPO)
    meta["sha256"] = hashlib.sha256(src.encode("utf-8")).hexdigest()
    return mod, meta


def is_helper(meta):
    """Setup changes the lane's account or settings. Only an explicit request may select one."""
    return bool({"lane-setup", "tmp"}.intersection(meta["tags"]))


def select(names, suite):
    all_ = [load_scenario(p) for p in scenario_files()]

    def area(meta, name):
        # A folder also holds lane setup (including login/logout) and the one real widget
        # timeline check per release. Neither belongs in a routine area regression.
        return not is_helper(meta) and "release" not in meta["tags"] and meta["id"].startswith(name + "/")

    if names:
        chosen = []
        for n in names:
            hit = [s for s in all_ if s[1]["id"] == n or s[1]["file"].endswith(n) or area(s[1], n)]
            if not hit:
                sys.exit("no scenario %r" % n)
            chosen += hit
        return chosen
    if suite == "all":
        return [s for s in all_ if not is_helper(s[1])]

    def within(meta, one):              # a comma joins suites: smoke,regression,area:home-widgets
        if one.startswith("area:"):
            return area(meta, one[5:]) or (not is_helper(meta) and "release" not in meta["tags"] and one[5:] in meta["tags"])
        return one in meta["tags"]
    return [s for s in all_ if any(within(s[1], one) for one in suite.split(","))]


def apply_variant(d, variant, current):
    """Appearance, text size and language; returns whether the app must relaunch."""
    relaunch = False
    if current.get("appearance") != variant.get("appearance", "light"):
        d.op("appearance", mode=variant.get("appearance", "light"))
    if current.get("size") != variant.get("size", "default"):
        d.op("content_size", size={"default": "large", "AX-XL": "accessibility-extra-large"}.get(
            variant.get("size", "default"), variant.get("size", "default")))
        relaunch = True
    if current.get("lang") != variant.get("lang", "ru"):
        d.op("language", lang=variant.get("lang", "ru"))
        relaunch = True
    current.update({"appearance": variant.get("appearance", "light"), "size": variant.get("size", "default"),
                    "lang": variant.get("lang", "ru")})
    return relaunch


# Per run and device: the Telegram language and night mode last set by sync_telegram_settings.
_TELEGRAM_SYNCED = {}


def sync_telegram_settings(q, variant, dc):
    """A variant that names `telegram_lang` (the UX matrices) also sets Telegram's own language and night mode, which
    do not follow iOS's: `appearance`/`lang` alone switch only the system's, so a dark EN run read Russian in day colours
    (ux-review r3 of rc-3). Through agent control (SEED), once per device and run while the values hold; night is
    auto-night «system» in light (the lanes' default) and a fixed night mode in dark; a scenario that sets them itself
    makes the next one sync again."""
    if "telegram_lang" not in variant or q.seeder is None or (dc or {}).get("platform", "ios") != "ios":
        return
    want = (variant["telegram_lang"], variant.get("appearance", "light"))
    key = variant.get("device", "?")
    if _TELEGRAM_SYNCED.get(key) == want:
        return
    def ui(sid, value):
        out = q.seed("ui", action="ui_settings_set", args={"id": sid, "value": value}, timeout=25)
        if out.get("ok") is False:
            raise QAError("telegram_lang variant: %s = %r was not applied: %r" % (sid, value, out))
    ui("language.app", want[0])
    if want[1] == "dark":
        ui("appearance.auto_night", "off")
        ui("appearance.night_mode", True)
    else:
        # Auto-night «system» follows iOS, which the variant set light: day colours (the night mode itself is
        # refused as blocked under «system», review).
        ui("appearance.auto_night", "system")
    time.sleep(4.0)  # the settings toast goes before the scenario's first look
    _TELEGRAM_SYNCED[key] = want


def settings_sets(q):
    return sum(1 for c in q.seed_calls if c.get("op") == "ui" and c.get("action") == "ui_settings_set")


SHARED_AGENT = "http://127.0.0.1:8871"


def lease_device(d, owner, op="lease", **kw):
    """Take (or release) a device on this checkout's agent and, when that is not the shared one, on the shared agent
    too: leases live in the agent's memory, so other runners look only there. The shared one first: it may refuse."""
    if d.agent == SHARED_AGENT:
        d.op(op, owner=owner, **kw)
        return
    shared = Device(d.udid, d.platform, SHARED_AGENT)
    held = False
    try:
        try:
            shared.op(op, owner=owner, **kw)
            held = True
        except ConnectionRefusedError:
            pass                       # no listener on this host. A timeout or reset is not proof of that.
        if op == "lease":
            try:
                d.op(op, owner=owner, **kw)
            except (QAError, ConnectionRefusedError):
                if held:
                    shared.op("release", owner=owner)
                raise
    finally:
        shared.close()
        if op == "release":
            d.op("release", owner=owner)


def now_on_agent():
    return Device("-").op("health").get("time") or time.time()


def scenario_sleep(q, sleep, seconds):
    # Reserve the interval before sleeping. Doing it afterwards adds the same time a second
    # time whenever the previous settle has already elapsed (particularly expensive in polls).
    q.slept(seconds)
    sleep(seconds)


def can_reset(meta, dc):
    """Only opt-in phone scenarios with no launch-dependent setup can share a running app."""
    return (meta.get("start_at_chats") is True and meta.get("relaunch", True) and
            not meta.get("seed") and not meta.get("launch_args") and not is_helper(meta) and
            dc.get("platform", "ios") == "ios" and dc.get("size") in ("default", "small", "large")
            and os.environ.get("RELAY_QA_COLD_START") != "1")


def reset_to_chats(q):
    """Setup only. Confirm both the navigation state and the controls on screen before reusing Relay."""
    result = q.setup("nav", do="tab", name="chats")
    state = result.get("extra") or {}
    if not (result.get("ok") and state.get("selectedTab") == "chats"
            and (state.get("drawer") or {}).get("phase") == "closed"
            and (state.get("launcher") or {}).get("menuUp") is False
            and (state.get("card") or {}).get("up") is False):
        return False
    ids = {e.id for e in q.screen() if e.id}
    return "relay-tabbar-accessory" in ids and ids.isdisjoint(
        {"relay-agent-sheet", "relay-browser-address", "relay-tab-overview", "inputView"})


def run_one(mod, meta, d, variant, out_dir, dc=None, reuse=False):
    q = Q(d, out_dir, variant)
    waited = d.clock.waited
    SPENT.clear()
    if dc and dc.get("person"):
        q.seeder = seed.Seeder(variant.get("device", "?"), dc)
    started = time.time()
    since = d.op("health").get("time", time.time())
    status, error = "pass", ""
    warm = False
    try:
        if dc and dc.get("net_port") and q.seeder:
            q.seeder.net("pass")  # a scenario that failed while offline leaves no dead network behind
        for step in meta.get("seed", []):
            q.seed(**step)
        if meta.get("relaunch", True):
            if reuse and can_reset(meta, dc or {}):
                warm = reset_to_chats(q)
                q.log("RESET to Chats verified" if warm else "RESET not confirmed, launching Relay")
            if not warm:
                q.launch(args=meta.get("launch_args"))
        sync_telegram_settings(q, variant, dc)
        synced_sets = settings_sets(q)
        real_sleep = time.sleep
        try:
            # A scenario's own sleep comes on top of what the runner owes after an input (device.py, «Pace»).
            time.sleep = lambda s: scenario_sleep(q, real_sleep, s)
            mod.run(q)
        finally:
            time.sleep = real_sleep
            # A scenario that set Telegram's settings itself (night mode, auto-night, language) leaves them as it
            # chose: the next scenario of a telegram_lang variant syncs again (review).
            if settings_sets(q) > synced_sets:
                _TELEGRAM_SYNCED.pop(variant.get("device", "?"), None)
        if q.real_inputs == 0:
            status, error = "fail", "the scenario did no real input (taps, typing, swipes): it tests nothing a person does"
        elif q.assertions == 0:
            status, error = "fail", "the scenario asserted nothing"
    except NotRunnable as e:
        status, error = "not-run", str(e)
    except QAError as e:
        status, error = "fail", str(e)
        # A device error (e.g. ambiguous touch delivery) bypasses q.fail. Capture what was on screen
        # before the health check relaunches the app. A failed read must not replace the input error.
        q.save_failure()
    except Exception as e:  # noqa: BLE001
        status, error = "error", "%s: %s\n%s" % (type(e).__name__, e, traceback.format_exc(limit=4))
        try:
            q._save("error")
        except Exception:  # noqa: BLE001
            pass
    if dc and dc.get("net_port") and q.seeder:
        try:
            q.seeder.net("pass")
        except Exception as e:
            message = "could not restore the test network (%s)" % type(e).__name__
            q.warn(message)
            if status == "pass":
                status, error = "error", message
    crashes = []
    try:
        time.sleep(2.5)  # ReportCrash writes the report a few seconds after the crash
        crashes = d.op("crashes", since=since)["crashes"]
    except Exception as e:
        message = "could not check for crashes (%s)" % type(e).__name__
        q.warn(message)
        if status == "pass":
            status, error = "error", message
    if crashes and status in ("pass", "not-run"):
        status, error = "fail", "the app crashed: %s" % ", ".join(c["name"] for c in crashes)
    shots = []
    for s in q.shots:
        # an iOS picture may still be on its way (device.py Pictures); write_results checks that it came
        shots.append({"state": s["state"], "path": s["path"], "sha256": s.get("sha256") or (
            sha256_file(s["path"]) if os.path.exists(s["path"]) else "")})
    return {
        "id": meta["id"], "file": meta["file"], "sha256": meta["sha256"], "spec": meta.get("spec"),
        "flows": meta["flows"], "tags": meta["tags"], "bugs": meta["bugs"], "surfaces": meta.get("surfaces", []),
        "status": status, "error": error, "duration": round(time.time() - started, 1),
        "timing_id": meta.get("timing_id", meta["id"]), "warm_start": warm,
        "real_inputs": q.real_inputs, "assertions": q.assertions, "setup_calls": len(q.setup_calls),
        "seed_calls": len(q.seed_calls),
        "shots": shots, "failure_picture": q.failure_picture, "crashes": crashes,
        "seen_ids": sorted(q.seen_ids), "tapped_ids": sorted(q.tapped_ids),
        "spent": {k: [n, round(t, 1)] for k, (n, t) in sorted(SPENT.items(), key=lambda x: -x[1][1])},
        "warnings": q.warnings, "covered": q.covered_parts, "not_covered": q.not_covered_parts,
        "log": q.log_lines, "waited": round(d.clock.waited - waited, 1),
    }


# Limits for the device host (lanes.py LIMITS); RELAY_QA_MAX_SIMS=1 lets a run start only while no other simulator is up.
HOST_LIMITS = dict(lanes.LIMITS, **{k: type(lanes.LIMITS[k])(os.environ[e]) for k, e in (
    ("start_load", "RELAY_QA_START_LOAD"), ("load", "RELAY_QA_MAX_LOAD"), ("start_free", "RELAY_QA_START_FREE"),
    ("free", "RELAY_QA_MIN_FREE"), ("start_swap", "RELAY_QA_START_SWAP"), ("sims", "RELAY_QA_MAX_SIMS")) if os.environ.get(e)})
HOST_WAIT = float(os.environ.get("RELAY_QA_HOST_WAIT", "5400"))


class HostBusy(Exception):
    pass


class BuildChanged(Exception):
    pass


def wait_for_host(d, starting, udid=None, log=print, swap_before=None, sleep=time.sleep, clock=time.time):
    """Returns once the device host may get more work, with the seconds waited; HostBusy after HOST_WAIT."""
    t0, said = clock(), None
    while True:
        why = lanes.host_busy(d.op("host"), HOST_LIMITS, starting, udid, swap_before)
        if why is None:
            if said:
                log("  (the host is free again after %.0f s)" % (clock() - t0))
            return clock() - t0
        if clock() - t0 > HOST_WAIT:
            raise HostBusy("the device host stayed busy for %.0f min: %s" % (HOST_WAIT / 60, why))
        if said is None:
            log("  (waiting for the device host: %s)" % why)
            said = why
        sleep(15)


class Lane:
    """One leased device, booted and set to its variant, that runs scenarios one after another (`run`, `queue`)."""

    def __init__(self, variant, run_id, run_dir, log=print):
        self.variant, self.run_id, self.run_dir, self.log = variant, run_id, run_dir, log
        self.dc = device_cfg(variant["device"])
        self.name = variant["device"]
        self.ios = self.dc.get("platform", "ios") != "android"
        self.d = Device(self.dc["udid"], self.dc.get("platform", "ios"))
        self.owner = "%s:%d:%s" % (socket.gethostname(), os.getpid(), run_id)
        self.leased = False
        self.host_waited = 0.0
        self.inst = None
        self.swap_before = None
        self.attempts = {}
        self.can_reuse = False

    def facts(self):
        """What lanes.py places scenarios by."""
        return {"name": self.name, "udid": self.dc["udid"], "platform": self.dc.get("platform", "ios"),
                "kind": lanes.lane_kind(self.dc), "size": self.dc.get("size"), "person": self.dc.get("person"),
                "lang": self.variant.get("lang"), "net": bool(self.dc.get("net_port") and self.dc.get("person"))}

    def installed(self):
        return self.d.op("installed")["installed"]

    def lease(self, ttl=1800):
        if self.ios:                    # the agent has no lease for emulators yet
            lease_device(self.d, self.owner, ttl=ttl)
            self.leased = True
            self.renew_at = time.monotonic() + ttl / 2
            self.d.renew_lease = self.renew_if_due

    def renew_if_due(self):
        # Long widget scenarios keep polling even when the app is terminated. Renew during that
        # polling too: waiting until the scenario ends would leave the device free after 30 minutes.
        if self.leased and time.monotonic() >= self.renew_at:
            self.lease()

    def open(self):
        self.lease(ttl=HOST_WAIT + 1800)
        try:
            self.inst = self.installed()
            if not self.inst:
                raise BuildChanged("%s has no recorded install: use qa.py install first" % self.name)
            if self.ios:
                self.boot()
            else:
                self.d.op("boot", timeout=400, avd=self.dc.get("avd", ""))
            self.d.op("prepare")
            apply_variant(self.d, self.variant, {})
            self.lease()
        except BaseException:
            self.close()
            raise

    def boot(self):
        t0 = time.time()
        while True:
            host = self.d.op("host")
            up = self.dc["udid"] in host.get("booted", [])
            if self.swap_before is None:
                self.swap_before = host.get("swap")
            # Opening a lane starts work even if its device was left booted. The less restrictive
            # limits are only for continuing a run, not for admitting another one.
            self.host_waited += wait_for_host(self.d, True, self.dc["udid"], self.log)
            out = self.d.op("boot", timeout=900, limits=None if up else HOST_LIMITS)
            if out.get("booted"):
                return
            if time.time() - t0 > HOST_WAIT:
                raise HostBusy("%s could not be booted: %s" % (self.name, out.get("busy")))
            time.sleep(15)

    def run(self, mod, meta, retry=False):
        if self.ios:
            self.host_waited += wait_for_host(self.d, False, self.dc["udid"], self.log, self.swap_before)
        # A retry on the same lane used to replace the first attempt's PNGs and trees while
        # the report still referred to both. Keep the original paths for first attempts.
        n = self.attempts.get(meta["id"], 0) + 1
        self.attempts[meta["id"]] = n
        out = os.path.join(self.run_dir, "shots", meta["id"])
        if n > 1:
            out = os.path.join(out, "attempt-%d" % n)
        reuse, self.can_reuse = self.can_reuse and n == 1 and not retry, False
        r = run_one(mod, meta, self.d, self.variant, out, self.dc, reuse=reuse)
        self.can_reuse = can_reset(meta, self.dc) and r["status"] == "pass" and not r.get("not_covered")
        now = self.installed()
        if not now or now.get("sha256") != self.inst["sha256"]:
            self.close()                # free for whoever installed (a 30-min lease was left behind, rc-1)
            raise BuildChanged("the build on %s changed during the run (someone installed %s): results discarded"
                               % (self.name, (now or {}).get("commit")))
        self.lease()
        r.update({"variant": self.variant, "device": {"name": self.name, "udid": self.dc["udid"],
                                                      "model": self.dc.get("model")},
                  "device_kind": self.dc.get("kind", "simulator"),
                  "commit": self.inst["commit"], "ipa_sha256": self.inst["sha256"], "retried": False})
        return r

    def close(self):
        if self.leased:
            self.leased = False
            self.d.renew_lease = None
            try:
                lease_device(self.d, self.owner, "release")
            except Exception:  # noqa: BLE001
                pass
        for e in self.d.pictures.finish():
            self.log("(could not fetch %s)" % e)


def new_run(label):
    run_id = datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + ("-" + label if label else "")
    while True:                # two runs started in one second with one label must not write into one folder
        try:
            os.makedirs(os.path.join(RUNS, run_id))
            return run_id, os.path.join(RUNS, run_id)
        except FileExistsError:
            run_id += "+"


def keep(run_dir, r):
    # Written at once: results.json comes at the end, and a run cut off by its host lost everything (2026-12-27).
    with open(os.path.join(run_dir, "results.partial.jsonl"), "a") as f:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")


def check_pictures(results):
    """Run after the picture threads have finished and before computing the queue verdicts."""
    for r in results:
        if r.get("failure_picture") and not os.path.isfile(r["failure_picture"]):
            r["failure_picture"] = None
            r.setdefault("warnings", []).append("the failure picture did not arrive")
        for s in r["shots"]:
            tree = os.path.splitext(s["path"])[0] + ".tree.json"
            if not s.get("sha256") or not os.path.isfile(s["path"]) or not os.path.getsize(s["path"]):
                s["sha256"] = ""
                missing = "picture"
            elif not os.path.isfile(tree) or not os.path.getsize(tree):
                missing = "accessibility tree"
            else:
                continue
            message = "the %s for %s did not arrive" % (missing, s["state"])
            r.setdefault("warnings", []).append(message)
            r.setdefault("not_covered", {})["evidence/" + s["state"]] = message


def write_results(run_id, run_dir, results, **about):
    summary = dict({"run_id": run_id, "started": run_id[:15], "host": socket.gethostname(),
                    "finished": datetime.datetime.now().isoformat(timespec="seconds"),
                    "passed": sum(r["status"] == "pass" and not r.get("not_covered") for r in results),
                    "total": len(results)}, **about)
    with open(os.path.join(run_dir, "results.json"), "w") as f:
        json.dump(dict(summary, scenarios=results), f, ensure_ascii=False, indent=1)
    by_commit = {}
    for r in results:
        by_commit.setdefault(r["commit"], []).append(r)
    for commit, rs in by_commit.items():
        edir = os.path.join(EVIDENCE, commit, "runs")
        os.makedirs(edir, exist_ok=True)
        with open(os.path.join(edir, run_id + ".json"), "w") as f:
            json.dump(dict(summary, commit=commit, run_dir=run_dir, scenarios=rs), f, ensure_ascii=False, indent=1)
    return summary


def say(r):
    """A result in one line, with what must not be missed under it."""
    line = "%s%s" % (r["status"].upper(), (": " + r["error"].splitlines()[0]) if r["error"] else "")
    for part, why in (r.get("not_covered") or {}).items():
        line += "\n     NOT COVERED %s: %s" % (part, why)
    for w in r.get("warnings") or []:
        line += "\n     WARNING %s" % w
    return line


def cmd_run(args):
    cfg = load_config()
    chosen = select(args.scenarios, args.suite)
    if not chosen:
        sys.exit("no scenarios selected")
    variants = cfg["matrix"][args.matrix]
    if args.device:
        variants = [dict(v, device=args.device[0]) for v in variants[:1]] if args.matrix == "default" else \
            [v for v in variants if v["device"] in args.device]
    run_id, run_dir = new_run(args.label)
    results, waited = [], 0.0
    current = []

    def _release(signum, frame):       # a run stopped with SIGTERM/^C releases its lease too (rc-1: 30-min locks)
        for lane in current:
            lane.close()
        sys.exit(128 + signum)
    signal.signal(signal.SIGTERM, _release)
    signal.signal(signal.SIGINT, _release)
    for variant in variants:
        lane = Lane(variant, run_id, run_dir)
        current[:] = [lane]
        try:
            lane.open()
            vname = "%s.%s.%s%s" % (variant["device"], variant.get("appearance", "light"), variant.get("lang", "ru"),
                                    "." + variant["size"] if variant.get("size", "default") != "default" else "")
            print("== %s on %s (commit %s)" % (vname, lane.dc["udid"][:8], lane.inst["commit"][:10]))
            facts = lane.facts()
            for mod, meta in chosen:
                # META "run_on": a lane-limited scenario ({"size": ["ipad"]}, {"device": ["rc-fresh"]}, {"lang": ["en"]})
                # is not run, nor recorded, elsewhere (rc-2: an iPhone run of an iPad-only scenario failed the gate's
                # every-variant rule). {"person": [...]}: only where the device's person is one of them (rc-4: a
                # scenario with the real dev bot needs a person on its Hermes allow-list; elsewhere the bot never
                # answers and the run says nothing). META "needs" (lanes.py): what the lane must have.
                why = lanes.unfit(meta, facts)
                if why == "platform":
                    continue
                if why is None and facts["kind"] == "ipad" and not args.scenarios and args.ipad != "all" \
                        and not lanes.for_ipad(meta):
                    why = "not an iPad scenario; --ipad all runs it"
                if why:
                    print("  %s: skipped on %s (%s)" % (meta["id"], variant["device"], why))
                    continue
                attempts = 2 if args.retry else 1
                for attempt in range(attempts):
                    print("  %s%s" % (meta["id"], " (retry)" if attempt else ""))
                    r = lane.run(mod, meta)
                    r["retried"] = attempt > 0
                    print("  -> " + say(r))
                    results.append(r)
                    keep(run_dir, r)
                    if r["status"] == "pass":
                        if attempt:
                            print("  FLAKY %s: passed only on retry" % meta["id"])
                        break
        except (BuildChanged, HostBusy) as e:
            sys.exit(str(e))
        finally:
            waited += lane.host_waited
            lane.close()
    check_pictures(results)
    summary = write_results(run_id, run_dir, results, suite=args.suite if not args.scenarios else "explicit",
                            matrix=args.matrix, env=cfg.get("env", {}), host_waited=round(waited))
    print("%d/%d passed; %s" % (summary["passed"], summary["total"], run_dir))
    return 0 if results and summary["passed"] == summary["total"] and not any(r["not_covered"] for r in results) else 1


# --- interactive (the QA agent explores with these) -----------------------------------------------------------------

def cmd_interactive(args):
    d = dev(args.device[0] if args.device else load_config()["default_device"])
    q = Q(d, os.path.join(RUNS, "interactive"), log=lambda s: None)
    c = args.cmd
    if c == "tree":
        for e in q.screen():
            if e.label or e.value or e.id:
                print("%s%r%s" % ("  " * min(e.depth, 6), e, ("  #" + e.id) if e.id else ""))
    elif c == "ocr":
        for e in d.texts():
            print(repr(e))
    elif c == "shot":
        with open(args.arg, "wb") as f:
            f.write(d.png())
        print(args.arg)
    elif c == "tap":
        print(q.tap(args.arg, exact=args.exact, index=args.index))
    elif c == "tap-id":
        print(q.tap(id=args.arg, index=args.index))
    elif c == "tap-text":
        print(q.tap_text(args.arg, index=args.index))
    elif c == "long-press":
        print(q.long_press(args.arg, index=args.index))
    elif c == "type":
        q.type(args.arg)
    elif c == "key":
        q.key(args.arg)
    elif c == "swipe":
        q.swipe(args.arg)
    elif c == "home":
        q.home()
    elif c == "launch":
        q.launch()
    elif c == "url":
        q.open_url(args.arg)
    elif c == "appearance":
        d.op("appearance", mode=args.arg)
    elif c == "lang":
        d.op("language", lang=args.arg)
    elif c == "size":
        d.op("content_size", size=args.arg)
    elif c == "setup":
        kv = dict(p.split("=", 1) for p in (args.arg or "").split()[1:])
        print(json.dumps(q.setup(args.arg.split()[0], **kv), ensure_ascii=False, indent=1))
    elif c == "crashes":
        print(json.dumps(d.op("crashes", since=time.time() - 3600)["crashes"], indent=1))


def cmd_record(args):
    d = dev(args.device[0] if args.device else load_config()["default_device"])
    if args.action == "start":
        print(d.op("record_start")["path"])
    else:
        import base64
        out = d.op("record_stop", timeout=120)
        with open(args.out, "wb") as f:
            f.write(base64.b64decode(out["mp4"]))
        print(args.out)


# --- evidence from tools/relay_qa_smoke.py (the checklist's smoke, relay/qa-fixes) ----------------------------------

def cmd_import_smoke(args):
    """Turn a tools/relay_qa_smoke.py report.json into run evidence for a commit: one result per checklist row
    (flows = the row IDs of docs/relay-qa-checklist.md). That script drives the app with real taps by construction."""
    commit = git("rev-parse", args.commit)
    with open(args.report) as f:
        rep = json.load(f)
    rows = {}
    for r in rep.get("results", []):
        rows.setdefault(r["row"], []).append(r)
    dc = device_cfg(args.device[0] if args.device else load_config()["default_device"])
    out = []
    for row, checks in rows.items():
        failed = [c for c in checks if not c["ok"]]
        out.append({"id": "checklist/%s" % row, "file": "tools/relay_qa_smoke.py", "flows": [row],
                    "tags": ["smoke-checklist", args.area], "bugs": [], "surfaces": [], "spec": "docs/relay-qa-checklist.md",
                    "status": "fail" if failed else "pass",
                    "error": "; ".join("%s: %s" % (c["name"], c["detail"]) for c in failed)[:400],
                    "real_inputs": len(checks), "assertions": len(checks), "setup_calls": 0, "crashes": [],
                    "shots": [{"state": c["name"], "path": c.get("shot") or "", "sha256": ""} for c in checks],
                    "seen_ids": [], "tapped_ids": [], "log": [c["name"] for c in checks],
                    "variant": {"device": args.device[0] if args.device else "qa", "appearance": "light", "lang": "ru"},
                    "device": {"name": "imported", "udid": args.udid or dc["udid"], "model": dc.get("model")},
                    "device_kind": "simulator", "commit": commit, "ipa_sha256": args.ipa_sha or "", "retried": False})
    run_id = datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + "-import-smoke"
    edir = os.path.join(EVIDENCE, commit, "runs")
    os.makedirs(edir, exist_ok=True)
    summary = {"run_id": run_id, "suite": "imported:" + args.report, "matrix": "-", "passed":
               sum(o["status"] == "pass" for o in out), "total": len(out), "commit": commit, "scenarios": out}
    with open(os.path.join(edir, run_id + ".json"), "w") as f:
        json.dump(summary, f, ensure_ascii=False, indent=1)
    print("imported %d checklist rows (%d pass) for %s" % (len(out), summary["passed"], commit[:10]))


def cmd_keep_reference(args):
    """Copy a run's reference/* shots (native Telegram screens) to ~/relay-builds/qa/telegram-reference/<variant>/."""
    run_dir = args.run if os.path.isdir(args.run) else os.path.join(RUNS, args.run)
    n = 0
    for root, _, files in os.walk(os.path.join(run_dir, "shots", "reference")):
        for f in files:
            if f.endswith(".png") and not f.startswith("fail-"):
                state, variant = f[:-4].split(".", 1)
                dest = os.path.join(QA_HOME, "telegram-reference", variant)
                os.makedirs(dest, exist_ok=True)
                shutil.copyfile(os.path.join(root, f), os.path.join(dest, state + ".png"))
                n += 1
    print("%d reference shots -> %s" % (n, os.path.join(QA_HOME, "telegram-reference")))


# --- bugs -----------------------------------------------------------------------------------------------------------

def load_bugs():
    try:
        with open(BUGS) as f:
            return json.load(f)
    except OSError:
        return {"bugs": []}


def save_bugs(b):
    os.makedirs(os.path.dirname(BUGS), exist_ok=True)
    tmp = BUGS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(b, f, ensure_ascii=False, indent=1)
    os.replace(tmp, BUGS)


def cmd_bug(args):
    b = load_bugs()
    if args.action == "add":
        prefix = args.area.upper()[:4]
        n = 1 + max([int(x["id"].split("-")[-1]) for x in b["bugs"] if x["id"].startswith(prefix + "-")] or [0])
        bug = {"id": "%s-%03d" % (prefix, n), "title": args.title, "severity": args.severity, "kind": args.kind,
               "area": args.area, "platform": args.platform, "found_in": git("rev-parse", args.found_in),
               "found_by": args.found_by, "stage_should_have_caught": args.stage, "repro": args.repro,
               "expected": args.expected, "actual": args.actual, "screenshots": args.screenshot or [],
               "scenario": args.scenario, "status": "open", "fixed_in": None, "waiver": None,
               "filed": datetime.datetime.now().isoformat(timespec="seconds")}
        b["bugs"].append(bug)
        save_bugs(b)
        print(bug["id"])
    elif args.action == "close":
        for x in b["bugs"]:
            if x["id"] == args.id:
                x["status"] = "fixed"
                x["fixed_in"] = git("rev-parse", args.fixed_in)
                if args.scenario:
                    x["scenario"] = args.scenario
        save_bugs(b)
    elif args.action == "wontfix":
        for x in b["bugs"]:
            if x["id"] == args.id:
                x["status"] = "wontfix"
                x["waiver"] = args.reason
        save_bugs(b)
    elif args.action == "list":
        for x in b["bugs"]:
            if args.area and x["area"] != args.area:
                continue
            print("%-9s %-7s %-7s %-5s %-8s %s" % (x["id"], x["severity"], x["status"], x["kind"],
                                                  (x.get("scenario") or "-")[:8], x["title"]))
    elif args.action == "show":
        print(json.dumps([x for x in b["bugs"] if x["id"] == args.id], ensure_ascii=False, indent=1))


# --- main -----------------------------------------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("up")
    sub.add_parser("sims")
    p = sub.add_parser("install")
    p.add_argument("--ipa", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--fresh", action="store_true", help="simctl install instead of the data-keeping bundle copy")
    p.add_argument("-d", "--device", action="append", default=[])
    p = sub.add_parser("run")
    p.add_argument("scenarios", nargs="*")
    p.add_argument("--suite", default="smoke")
    p.add_argument("--matrix", default="default")
    p.add_argument("-d", "--device", action="append", default=[])
    p.add_argument("--label", default="")
    p.add_argument("--retry", action="store_true", help="one retry for a failed scenario (both results are kept)")
    p.add_argument("--ipad", choices=["layout", "all"], default="layout",
                   help="what a suite runs on an iPad: the scenarios tagged `ipad` (default) or all")
    p = sub.add_parser("queue", help="a suite over several lanes: shared queue, health checks, retry on another lane")
    p.add_argument("scenarios", nargs="*")
    p.add_argument("--suite", default="smoke,regression", help="as for run; a comma joins suites")
    p.add_argument("--lanes", required=True, help="devices.json names, comma-separated")
    p.add_argument("--lang", default="ru")
    p.add_argument("--appearance", default="light")
    p.add_argument("--telegram-lang", default="ru")
    p.add_argument("--label", default="queue")
    p.add_argument("--ipad", choices=["layout", "all"], default="layout")
    p.add_argument("--plan", action="store_true", help="print the jobs and the expected time, touch no device")
    for name in ("tree", "ocr", "shot", "tap", "tap-id", "tap-text", "long-press", "type", "key", "swipe", "home",
                 "launch", "url", "appearance", "lang", "size", "setup", "crashes"):
        p = sub.add_parser(name)
        p.add_argument("arg", nargs="?")
        p.add_argument("-d", "--device", action="append", default=[])
        p.add_argument("--exact", action="store_true")
        p.add_argument("--index", type=int, default=0)
    p = sub.add_parser("record")
    p.add_argument("action", choices=["start", "stop"])
    p.add_argument("out", nargs="?")
    p.add_argument("-d", "--device", action="append", default=[])
    p = sub.add_parser("bug")
    p.add_argument("action", choices=["add", "close", "wontfix", "list", "show"])
    p.add_argument("--id")
    p.add_argument("--title")
    p.add_argument("--severity", choices=["blocker", "major", "minor", "polish"])
    p.add_argument("--kind", choices=["func", "ux", "parity", "a11y", "crash", "perf"], default="func")
    p.add_argument("--area")
    p.add_argument("--platform", default="ios")
    p.add_argument("--found-in", default="HEAD")
    p.add_argument("--found-by", default="qa")
    p.add_argument("--stage", default="", help="the pipeline stage that should have caught it (owner-found bugs)")
    p.add_argument("--repro", default="")
    p.add_argument("--expected", default="")
    p.add_argument("--actual", default="")
    p.add_argument("--screenshot", action="append")
    p.add_argument("--scenario")
    p.add_argument("--fixed-in", default="HEAD")
    p.add_argument("--reason", default="")
    for name in ("treediff", "pixdiff", "lint"):
        p = sub.add_parser(name)
        p.add_argument("run")
        p.add_argument("--approve", action="store_true")
        p.add_argument("--state", action="append", default=[])
    p = sub.add_parser("sheet")
    p.add_argument("run")
    p.add_argument("--title")
    p = sub.add_parser("keep-reference")
    p.add_argument("run")
    p = sub.add_parser("import-smoke")
    p.add_argument("report")
    p.add_argument("--commit", required=True)
    p.add_argument("--area", default="browser")
    p.add_argument("--udid")
    p.add_argument("--ipa-sha")
    p.add_argument("-d", "--device", action="append", default=[])
    p = sub.add_parser("paritylint")
    p.add_argument("base", nargs="?", default="relay/agent-browser")
    p = sub.add_parser("seed", help="the bot's side for a device's person (seed.py ops), for exploration")
    p.add_argument("op")
    p.add_argument("--args", default="{}", help="JSON object of the op's arguments")
    p.add_argument("-d", "--device", action="append", default=[])
    p = sub.add_parser("net", help="the device's network conditioner: pass | offline | slow")
    p.add_argument("mode", choices=["pass", "offline", "slow"])
    p.add_argument("-d", "--device", action="append", default=[])
    args = ap.parse_args()

    if args.cmd in ("seed", "net"):
        name = args.device[0] if args.device else load_config()["default_device"]
        seeder = seed.Seeder(name, device_cfg(name))
        out = seeder.op(args.op, **json.loads(args.args)) if args.cmd == "seed" else seeder.net(args.mode)
        print(json.dumps(out, ensure_ascii=False, indent=1)[:4000])
        return 0

    if args.cmd == "up":
        return cmd_up(args)
    if args.cmd == "sims":
        return cmd_sims(args)
    if args.cmd == "install":
        if not args.device:
            args.device = [load_config()["default_device"]]
        return cmd_install(args)
    if args.cmd == "run":
        return cmd_run(args)
    if args.cmd == "queue":
        import fleet
        return fleet.cmd_queue(args)
    if args.cmd == "record":
        return cmd_record(args)
    if args.cmd == "bug":
        return cmd_bug(args)
    if args.cmd in ("treediff", "pixdiff", "lint"):
        import visual
        return getattr(visual, "cmd_" + args.cmd)(args)
    if args.cmd == "sheet":
        import sheet
        run_dir = args.run if os.path.isdir(args.run) else os.path.join(RUNS, args.run)
        path, url = sheet.build(run_dir, args.title)
        print(path)
        print(url)
        return 0
    if args.cmd == "keep-reference":
        return cmd_keep_reference(args)
    if args.cmd == "import-smoke":
        return cmd_import_smoke(args)
    if args.cmd == "paritylint":
        import paritylint
        return paritylint.main(args.base)
    return cmd_interactive(args)


if __name__ == "__main__":
    sys.exit(main() or 0)
