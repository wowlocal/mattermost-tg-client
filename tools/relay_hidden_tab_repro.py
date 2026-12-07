#!/usr/bin/env python3
"""Reproduces a bot app's hidden-tab refresh on a simulator (the Ozon "Ёлка" widget, 2026-12-07) through the debug
remote, and records what happened: the page's own status lines once a second, then Relay's native log and stats.

  tools/relay_hidden_tab_repro.py <udid> <app id> [--path /tree.html#details] [--seconds 45] [--direct URL]

--direct URL also runs relay.browse(URL) itself from the open app with {detail: true} (the error object's fields
when it fails), interactive false, and prints the outcome and its timing.
"""
import argparse, json, os, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))


def apps(udid, *args):
    out = subprocess.run([sys.executable, os.path.join(HERE, "relay-remote.py"), udid, "apps", *args], capture_output=True,
                         text=True, env=dict(os.environ, RELAY_REMOTE_TIMEOUT="60"))
    try:
        result = json.loads(out.stdout)
    except ValueError:
        return {"error": out.stderr.strip() or out.stdout.strip()}
    extra = result.get("extra", {})
    if not result.get("ok"):
        extra["error"] = result.get("error")
    return extra


READ = ("const q = (s) => { const e = document.querySelector(s); return e ? e.textContent.trim() : null; };"
        "return {href: location.href, vis: document.visibilityState, price: q('#price'), status: q('#status'),"
        " diag: q('#diagnostics'), retry: q('#retry')};")

DIRECT = """
const t0 = performance.now();
try {
  const out = await relay.browse(%(url)s, async () => {
      await new Promise((r) => setTimeout(r, %(settle)d));
      const widgets = [...new Set([...document.querySelectorAll('[data-widget]')].map((e) => e.getAttribute('data-widget')))];
      const priceLike = [...document.querySelectorAll('[data-widget]')].filter((e) => /price/i.test(e.getAttribute('data-widget')))
        .map((e) => [e.getAttribute('data-widget'), (e.innerText || e.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 160)]);
      const body = (document.body ? document.body.innerText : '').replace(/\s+/g, ' ').trim();
      return {title: document.title, href: location.href, h1: (document.querySelector('h1') || {}).textContent || null, widgets: widgets.slice(0, 80),
        priceLike, bankIdx: body.indexOf('С банками'), lead: body.slice(0, 900), ua: navigator.userAgent, w: innerWidth};
    }, {interactive: false, detail: true, timeout: %(timeout)d, session: %(session)s%(wait)s});
  return {ok: true, ms: Math.round(performance.now() - t0), out};
} catch (e) {
  return {ok: false, ms: Math.round(performance.now() - t0), name: e.name, code: e.code, message: e.message, blockers: e.blockers, url: e.url,
    status: e.status, title: e.title, phase: e.phase, session: e.session, waited_ms: e.waited_ms};
}
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("udid")
    ap.add_argument("app")
    ap.add_argument("--path", default="/tree.html#details")
    ap.add_argument("--seconds", type=int, default=45)
    ap.add_argument("--direct")
    ap.add_argument("--timeout", type=int, default=20000)
    ap.add_argument("--settle", type=int, default=6000, help="--direct: ms the dump waits in the page before reading it")
    ap.add_argument("--wait-selector", help="--direct: a waitFor selector")
    ap.add_argument("--session", default="shared", help="--direct: shared (the person's browser session) or isolated")
    a = ap.parse_args()
    print(json.dumps({"pull": apps(a.udid, "do=pull").get("error")}))
    apps(a.udid, "do=tab")
    opened = apps(a.udid, "do=open", "app=" + a.app)
    print("open:", json.dumps(opened.get("load") or opened.get("error"))[:400])
    if a.path:
        apps(a.udid, "do=js", "app=" + a.app, "code=setTimeout(() => { location.href = 'relayapp://%s%s'; }, 50); return 1" % (a.app, a.path))
        time.sleep(1.5)
    t0 = time.time()
    last = None
    if a.direct:
        r = apps(a.udid, "do=js", "app=" + a.app, "code=" + DIRECT % {"url": json.dumps(a.direct), "timeout": a.timeout, "settle": a.settle, "session": json.dumps(a.session),
                 "wait": ", waitFor: %s" % json.dumps(a.wait_selector) if a.wait_selector else ""})
        print("direct:", json.dumps(r.get("value") or r.get("error"), ensure_ascii=False, indent=1)[:4000])
    while time.time() - t0 < a.seconds:
        v = apps(a.udid, "do=js", "app=" + a.app, "code=" + READ).get("value")
        if v != last:
            print("%5.1fs %s" % (time.time() - t0, json.dumps(v, ensure_ascii=False)))
            last = v
        time.sleep(1.0)
    st = apps(a.udid, "do=state")
    native = st.get("native") or {}
    print("native.stats:", json.dumps(native.get("stats")))
    print("native.pages:", json.dumps(native.get("pages")))
    print("native.log:")
    for line in (native.get("log") or [])[-30:]:
        print("  ", line)
    print("console:", json.dumps((st.get("open") or {}).get("console") or st.get("console"), ensure_ascii=False)[:3000])


if __name__ == "__main__":
    main()
