"""rc-4 Android lanes: log the lane's person in through Relay's own screens when the app is signed out (files starting
with _ are not scenarios)."""
import time


def ensure_login(q):
    q.launch()
    time.sleep(5)
    if q.find(("Agent Browser", "Chats", "Чаты"), exact=True, ocr="only"):
        return
    server, username, password = q.person_login()
    if q.find(("Подключиться", "Connect"), exact=True, ocr="only"):
        q.tap_text(("Подключиться", "Connect"), exact=True)
        time.sleep(3)
    q.tap(id="relay_login_field", timeout=20)
    q.type(username)
    q.tap(id="relay_password_field")
    q.type(password, secret=True)
    q.tap(id="relay_login_button")
    q.see(("Agent Browser", "Chats", "Чаты"), exact=True, ocr="only", timeout=60)
    time.sleep(3)


SERVICE = "org.relaychat.android.debug/org.telegram.relay.phone.RelayAccessibilityService"


def enable_phone_service(q):
    """Setup (not a person's step): Relay's accessibility service on, through adb on Mojo
    (RELAY_QA_MOJO_ADB, a script that runs `adb -s <serial> ARGS` there). The runner's launch force-stops the app,
    and Android turns a force-stopped app's accessibility service off, so this runs after the last launch."""
    import os
    import subprocess
    helper = os.path.expanduser(os.environ.get("RELAY_QA_MOJO_ADB", "~/relay-builds/pr-review/mojo-adb.sh"))
    for args in (["shell", "settings", "put", "secure", "enabled_accessibility_services", SERVICE],
                 ["shell", "settings", "put", "secure", "accessibility_enabled", "1"]):
        subprocess.run([helper] + args, capture_output=True, text=True, timeout=180)
    out = subprocess.run([helper, "shell", "settings", "get", "secure", "enabled_accessibility_services"],
                         capture_output=True, text=True, timeout=180).stdout
    q.log("SETUP accessibility service: %s" % out.strip().splitlines()[0] if out.strip() else "?")
    q.check(SERVICE in out, "Relay's accessibility service is on")
    time.sleep(3)
