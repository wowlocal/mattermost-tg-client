#!/usr/bin/env python3
"""Sign-in popups and redirects in Relay's browser, on a simulator (docs/relay-agent-browser.md, "Sign-in popups").

    AXE=<AXe binary> tools/relay-browser-popups-check.py <udid> --out <dir>

Needs a DEBUG build (the debug remote, tools/relay-remote.py), the test pages served on 127.0.0.1:8893
(`python3 -m http.server 8893 --bind 127.0.0.1` in tools/relay-agent-browser-testpage) and the session server on
:8894 (tools/relay-agent-browser-testpage/session-server.py), and AXe for real taps (found by their text on screen).
The client page is oauth-opener.html on 127.0.0.1, the provider oauth-provider.html on localhost: another site, as
accounts.google.com is to x.com. Cases:

  popup        window.open(provider): the popup has window.opener, the opener does not see popup.closed while it is
               up, Continue posts the code to the opener and closes the popup, the opener comes back on top.
  blank-first  window.open('') then popup.location set: the same.
  written      window.open('') and document.write: the window shows what was written, Done posts back and closes.
  post         a form POST with target=_blank: the new window got the POST and its body (/echo).
  closed       the person closes the popup: the opener sees popup.closed and comes back on top.
  redirect     the tab goes to the provider and comes back with ?code=: signed in.

Writes a screenshot per step and index.json (every check, pass or fail) to --out. Exit status 1 if a check fails.
"""
import argparse
import json
import os
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OPENER = "http://127.0.0.1:8893/oauth-opener.html"


class Run:
    def __init__(self, udid, out):
        self.udid = udid
        self.out = out
        self.checks = []
        self.shots = []
        os.makedirs(out, exist_ok=True)

    def remote(self, what, *pairs):
        p = subprocess.run([sys.executable, os.path.join(ROOT, "tools", "relay-remote.py"), self.udid, "agent-browser", "do=" + what] + list(pairs),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
        try:
            return json.loads(p.stdout)
        except ValueError:
            return {"ok": False, "error": (p.stdout + p.stderr)[-400:], "extra": {}}

    def axe(self, *args):
        p = subprocess.run([sys.executable, os.path.join(ROOT, "tools", "relay-axe.py"), self.udid] + list(args),
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=120)
        return p.returncode == 0, (p.stdout + p.stderr).strip()

    def tap(self, text):
        ok, out = self.axe("tap-text", text, "--exact")
        self.check("tap " + json.dumps(text), ok, out)
        return ok

    def js(self, code, which="top"):
        extra = self.remote("js", "which=" + which, "code=" + code).get("extra", {})
        value = extra.get("js")
        try:
            return json.loads(value) if isinstance(value, str) else value
        except ValueError:
            return value

    def stack(self):
        extra = self.remote("state").get("extra", {})
        return {"onStack": extra.get("browsersOnStack"), "minimized": extra.get("browsersMinimized")}

    def shot(self, name, note):
        path = os.path.join(self.out, name + ".png")
        self.axe("shot", path, "--width", "600")
        self.shots.append({"file": name + ".png", "note": note})

    def check(self, name, ok, detail=""):
        self.checks.append({"check": name, "ok": bool(ok), "detail": detail if isinstance(detail, str) else json.dumps(detail)})
        print(("PASS " if ok else "FAIL ") + name + ("" if ok else "  " + (detail if isinstance(detail, str) else json.dumps(detail))[:300]))

    def wait(self, what, fn, timeout=10.0):
        end = time.time() + timeout
        value = None
        while time.time() < end:
            value = fn()
            if value:
                return value
            time.sleep(0.5)
        return value

    def reset(self):
        # Close every browser (minimized ones are brought back first), then open the client page.
        for _ in range(6):
            stack = self.stack()
            if stack["onStack"]:
                self.remote("close-browser")
            elif stack["minimized"]:
                self.remote("maximize")
            else:
                break
            time.sleep(1.2)
        self.remote("browse", "url=" + OPENER)
        self.wait("opener", lambda: self.js("return window.__oauth ? location.href : ''"), 15)
        time.sleep(0.5)

    def opener_state(self, which):
        return self.js("return JSON.stringify({status: window.__oauth.status, closed: window.__oauth.popupClosedSeen, events: window.__oauth.events})", which) or {}

    def popup_case(self, name, button):
        self.reset()
        self.tap(button)
        popup = self.wait("popup", lambda: (lambda v: v if isinstance(v, dict) and v.get("mode") else None)(
            self.js("return window.__provider ? JSON.stringify({url: location.href, opener: !!window.opener, name: window.name, mode: window.__provider.mode}) : ''")), 12)
        self.shot(name + "-1-popup", "the provider in the popup sheet")
        self.check(name + ": the popup is the provider page", isinstance(popup, dict), popup)
        self.check(name + ": the popup has window.opener", isinstance(popup, dict) and popup.get("opener") is True, popup)
        self.check(name + ": the opener is minimized under the popup", self.stack() == {"onStack": 1, "minimized": 1}, self.stack())
        time.sleep(1.5)
        opener = self.opener_state("minimized")
        self.check(name + ": the opener does not see popup.closed while the popup is up", opener.get("closed") is False, opener)
        self.tap("Continue as Test User")
        back = self.wait("signed in", lambda: (lambda v: v if v.get("status") == "signed-in-popup" else None)(self.opener_state("top")), 10) or self.opener_state("top")
        time.sleep(1.0)
        self.shot(name + "-2-signed-in", "the opener after Continue: the popup closed itself")
        self.check(name + ": the opener got the code (postMessage) and is on top", back.get("status") == "signed-in-popup", back)
        self.check(name + ": the popup closed and the opener is not minimized", self.stack() == {"onStack": 1, "minimized": 0}, self.stack())

    def written_case(self):
        self.reset()
        self.tap("Open a window the page writes")
        title = self.wait("written", lambda: self.js("return document.title === 'Written Window' ? document.title : ''"), 8)
        time.sleep(1.0)
        self.shot("written-1-window", "a window the opener wrote with document.write")
        self.check("written: the window holds what the opener wrote", title == "Written Window", title)
        ok, text = self.axe("ocr")
        self.check("written: what was written is on screen", "Written by the opener" in text, text[:300])
        self.tap("Done")
        back = self.wait("done", lambda: (lambda v: v if v.get("status") == "written-done" else None)(self.opener_state("top")), 10) or self.opener_state("top")
        self.check("written: Done reached the opener, which is on top", back.get("status") == "written-done", back)
        self.check("written: the window closed and the opener is not minimized", self.stack() == {"onStack": 1, "minimized": 0}, self.stack())

    def post_case(self):
        self.reset()
        self.tap("POST to a new window")
        echo = self.wait("echo", lambda: (lambda v: v if isinstance(v, dict) and v.get("method") else None)(
            self.js("try { return document.body.innerText.trim().startsWith('{') ? document.body.innerText : '' } catch (e) { return '' }")), 10)
        self.shot("post-1-window", "the new window of a form POST with target=_blank (the server's echo)")
        self.check("post: the new window was loaded with POST", isinstance(echo, dict) and echo.get("method") == "POST", echo)
        self.check("post: the POST body arrived", isinstance(echo, dict) and "relay_post_field=kept-in-popup" in (echo.get("body") or ""), echo)
        self.remote("close-browser")
        time.sleep(2.0)
        self.check("post: closing the window brings the opener back", self.stack() == {"onStack": 1, "minimized": 0} and bool(self.js("return window.__oauth ? 'yes' : ''")), self.stack())

    def closed_case(self):
        self.reset()
        self.tap("Sign in with Provider (popup)")
        self.wait("popup", lambda: self.js("return window.__provider ? 'yes' : ''"), 12)
        time.sleep(1.0)
        self.remote("close-browser")
        back = self.wait("closed", lambda: (lambda v: v if v.get("closed") else None)(self.opener_state("top")), 8) or self.opener_state("top")
        self.shot("closed-1-opener", "the opener after the person closed the popup")
        self.check("closed: the opener sees popup.closed after the person closes it", back.get("closed") is True, back)
        self.check("closed: the opener is back on top, not minimized", self.stack() == {"onStack": 1, "minimized": 0}, self.stack())

    def redirect_case(self):
        self.reset()
        self.tap("Sign in with Provider (redirect)")
        provider = self.wait("provider", lambda: self.js("return window.__provider ? window.__provider.mode : ''"), 10)
        self.shot("redirect-1-provider", "the provider in the same tab (redirect mode)")
        self.check("redirect: the tab went to the provider", provider == "redirect", provider)
        self.tap("Continue as Test User")
        back = self.wait("back", lambda: (lambda v: v if v.get("status") == "signed-in-redirect" else None)(self.opener_state("top")), 10) or self.opener_state("top")
        self.shot("redirect-2-signed-in", "back on the client with ?code=")
        self.check("redirect: back on the client, signed in", back.get("status") == "signed-in-redirect", back)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("udid")
    ap.add_argument("--out", required=True)
    ap.add_argument("--only", help="comma list: popup,blank-first,written,post,closed,redirect")
    a = ap.parse_args()
    run = Run(a.udid, a.out)
    run.remote("frames", "on=1")
    cases = {
        "popup": lambda: run.popup_case("popup", "Sign in with Provider (popup)"),
        "blank-first": lambda: run.popup_case("blank-first", "Sign in with Provider (popup, blank first)"),
        "written": run.written_case,
        "post": run.post_case,
        "closed": run.closed_case,
        "redirect": run.redirect_case,
    }
    for name in (a.only.split(",") if a.only else cases.keys()):
        print("== " + name)
        cases[name]()
    run.remote("close-browser")
    failed = [c for c in run.checks if not c["ok"]]
    with open(os.path.join(a.out, "index.json"), "w") as f:
        json.dump({"udid": a.udid, "at": time.strftime("%Y-%m-%d %H:%M:%S"), "passed": len(run.checks) - len(failed),
                   "failed": len(failed), "checks": run.checks, "shots": run.shots}, f, indent=2)
    print("%d passed, %d failed" % (len(run.checks) - len(failed), len(failed)))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
