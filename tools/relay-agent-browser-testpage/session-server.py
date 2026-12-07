#!/usr/bin/env python3
"""A tiny site with a sign-in, for the bot apps' native helpers (docs/relay-agent-browser.md, "Native helpers";
tools/relay-agent-browser-smoke.py --native-helpers).

    tools/relay-agent-browser-testpage/session-server.py [--port 8894]

Binds 127.0.0.1 only. No CORS headers anywhere: a page at another origin cannot read any of it with fetch().

  GET  /login[?return_to=/x]   a sign-in form (a visible password field: Gepetto's blocker detection says "login")
  POST /login                  password "relay" (any name): sets the session cookie (HttpOnly), 303 to return_to
  GET  /logout                 clears the session cookie (Max-Age=0), 303 to /login
  GET  /api/me                 JSON only with the session cookie (else 401 JSON); every answer also sets a counter
                               cookie (relay_seen), so cookie write-back is visible
  GET  /account                the person's page, built by JavaScript after load; 302 to /login without a session
  GET  /dynamic                content built by JavaScript 700 ms after load (setTimeout + requestAnimationFrame),
                               window.__dynamicData for the page world only
  GET  /throttle               counts timers and animation frames for 2 s after load (window.__ticks)
  GET  /big?mb=N               N MB of bytes (i % 251), with X-Content-SHA256
  GET  /big.json?mb=N          a JSON array about N MB long
  GET  /image.png              a 64x64 PNG
  POST /echo, GET /echo        what arrived: method, headers, body (text and base64), cookies
  GET  /redirect?n=N           N redirects (each hop sets cookie hop<N>=1), then /api/me
  GET  /api/unsafe-delete      405 unless DELETE
  GET  /__last_login           the last sign-in attempt {seq, ok, at, password_length} (the smoke test's check)
  GET  /challenge?clear_after=S[&to=/dynamic]
                               a bot check as sites show one (403, a short "Checking your browser" page): its script
                               sets the cookie relay_check after S seconds and reloads, and with the cookie the address
                               redirects to `to`; clear_after=0 never clears (the hidden tab's `challenge` blocker)
  GET  /leak                   sets a readable cookie relay_note=<32 hex> and a page that prints and console.logs
                               document.cookie (the debug report must show [cookie] instead); /__last_note says the value
"""
import argparse, base64, hashlib, http.cookies, http.server, json, secrets, struct, sys, threading, time, urllib.parse, zlib

SESSIONS = {}
LAST_NOTE = {}
LOCK = threading.Lock()
PASSWORD = "relay"
# The last POST /login: its number, whether it signed in, when, and how many characters the password had (never the
# password itself).
LAST_LOGIN = {"seq": 0, "ok": None, "at": 0.0, "password_length": 0}

LOGIN_PAGE = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Sign in · Test Site</title>
<style>body{font:17px -apple-system,system-ui;margin:0;padding:24px;background:#f4f5f7}form{background:#fff;border-radius:14px;padding:20px;max-width:420px;margin:40px auto;box-shadow:0 1px 4px #0002}
input{display:block;width:100%;box-sizing:border-box;font-size:17px;padding:12px;margin:8px 0 16px;border:1px solid #ccd;border-radius:10px}
button{width:100%;font-size:17px;padding:13px;border:0;border-radius:10px;background:#2a7cf4;color:#fff;font-weight:600}.err{color:#c22}</style></head>
<body><form method="post" action="/login"><h2>Test Site</h2><p>Sign in to see your account.</p>ERROR
<label>Name<input name="username" id="username" autocomplete="username" value="carol"></label>
<label>Password<input type="password" name="password" id="password" autocomplete="current-password" placeholder="relay"></label>
<input type="hidden" name="return_to" value="RETURN_TO"><button type="submit" id="signin">Sign in</button></form></body></html>"""

ACCOUNT_PAGE = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Account · Test Site</title><style>body{font:17px -apple-system,system-ui;padding:24px}</style></head>
<body><h1 id="hello">Loading…</h1><div id="balance"></div><script>
window.addEventListener('load', () => setTimeout(async () => {
  const me = await (await fetch('/api/me')).json();
  document.getElementById('hello').textContent = 'Signed in as ' + me.user;
  document.getElementById('balance').textContent = 'Balance: ' + me.balance;
  window.__account = me;
}, 400));
</script></body></html>"""

DYNAMIC_PAGE = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Dynamic · Test Site</title></head><body><h1>Prices</h1><ul id="list"></ul><script>
window.addEventListener('load', () => setTimeout(() => requestAnimationFrame(() => {
  const items = [['Teapot', 24], ['Mug', 9], ['Kettle', 41], ['Saucer', 4], ['Spoon', 2]];
  const list = document.getElementById('list');
  for (const [name, price] of items) { const li = document.createElement('li'); li.className = 'item'; li.dataset.price = price; li.textContent = name + ' $' + price; list.appendChild(li); }
  window.__dynamicData = {items: items.length, total: items.reduce((a, b) => a + b[1], 0), builtAt: Date.now()};
  document.body.dataset.ready = '1';
}), 700));
</script></body></html>"""

THROTTLE_PAGE = """<!doctype html><html><head><meta charset="utf-8"><title>Throttle · Test Site</title></head><body><p id="out">…</p><script>
window.__ticks = {timers: 0, frames: 0, done: false};
window.addEventListener('load', () => {
  const start = performance.now();
  const timer = setInterval(() => { window.__ticks.timers++; }, 10);
  const frame = () => { window.__ticks.frames++; if (performance.now() - start < 2000) requestAnimationFrame(frame); };
  requestAnimationFrame(frame);
  setTimeout(() => { clearInterval(timer); window.__ticks.done = true; window.__ticks.ms = Math.round(performance.now() - start);
    document.getElementById('out').textContent = JSON.stringify(window.__ticks); }, 2000);
});
</script></body></html>"""


def png(size=64):
    raw = b"".join(b"\x00" + b"".join(struct.pack("BBB", (x * 4) % 256, (y * 4) % 256, 160) for x in range(size)) for y in range(size))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stdout.write("%s %s\n" % (self.log_date_time_string(), fmt % args))
        sys.stdout.flush()

    def cookies(self):
        jar = http.cookies.SimpleCookie()
        try:
            jar.load(self.headers.get("Cookie", ""))
        except http.cookies.CookieError:
            pass
        return {k: v.value for k, v in jar.items()}

    def user(self):
        token = self.cookies().get("relay_session")
        with LOCK:
            return SESSIONS.get(token) if token else None

    def send(self, status, body, ctype="text/html; charset=utf-8", headers=()):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def json(self, status, obj, headers=()):
        self.send(status, json.dumps(obj), "application/json", headers)

    def redirect(self, status, to, headers=()):
        self.send(status, "", headers=[("Location", to)] + list(headers))

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        path = u.path
        if path == "/__last_note":
            with LOCK:
                return self.json(200, {"value": LAST_NOTE.get("value", "")})
        if path == "/leak":
            note = secrets.token_hex(16)
            with LOCK:
                LAST_NOTE["value"] = note
            page = ('<!doctype html><html><head><meta charset="utf-8"><title>Leak test</title></head><body><p id="c"></p>'
                    '<script>document.getElementById("c").textContent = "cookies: " + document.cookie; console.log("cookies", document.cookie);</script></body></html>')
            return self.send(200, page, headers=[("Set-Cookie", "relay_note=%s; Path=/; Max-Age=600" % note)])
        if path == "/challenge":
            to = q.get("to", ["/dynamic"])[0]
            if not to.startswith("/"):
                to = "/dynamic"
            if self.cookies().get("relay_check") == "ok":
                return self.redirect(302, to)
            after = max(0.0, float(q.get("clear_after", ["3"])[0] or 0))
            clear = ("" if after <= 0 else
                     "setTimeout(() => { document.cookie = 'relay_check=ok; Path=/; Max-Age=600'; location.reload(); }, %d);" % int(after * 1000))
            page = ('<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
                    '<title>Just a moment...</title></head><body><p>Checking your browser before accessing the site.</p>'
                    '<script>' + clear + '</script></body></html>')
            return self.send(403, page)
        if path == "/__last_login":
            # The smoke test's check that a sign-in typed with AXe landed (the page is not in the accessibility tree).
            with LOCK:
                return self.json(200, dict(LAST_LOGIN))
        if path == "/login":
            ret = q.get("return_to", ["/account"])[0]
            return self.send(200, LOGIN_PAGE.replace("ERROR", "").replace("RETURN_TO", ret.replace('"', "")))
        if path == "/logout":
            return self.redirect(303, "/login", [("Set-Cookie", "relay_session=; Path=/; Max-Age=0; HttpOnly")])
        if path == "/api/me":
            seen = int(self.cookies().get("relay_seen", "0") or 0) + 1
            counter = ("Set-Cookie", "relay_seen=%d; Path=/; Max-Age=3600" % seen)
            user = self.user()
            if not user:
                return self.json(401, {"error": "not signed in"}, [counter])
            return self.json(200, {"user": user, "balance": 42, "items": ["teapot", "mug"], "seen": seen}, [counter])
        if path == "/account":
            if not self.user():
                return self.redirect(302, "/login?return_to=/account")
            return self.send(200, ACCOUNT_PAGE)
        if path == "/dynamic":
            return self.send(200, DYNAMIC_PAGE)
        if path == "/throttle":
            return self.send(200, THROTTLE_PAGE)
        if path in ("/big", "/big.json"):
            mb = float(q.get("mb", ["5"])[0])
            n = int(mb * 1024 * 1024)
            if path == "/big":
                data = bytes(i % 251 for i in range(n))
                return self.send(200, data, "application/octet-stream", [("X-Content-SHA256", hashlib.sha256(data).hexdigest())])
            rows, size = [], 2
            i = 0
            while size < n:
                row = {"i": i, "text": "row %06d " % i + "x" * 80}
                rows.append(row)
                size += len(json.dumps(row)) + 2
                i += 1
            return self.json(200, rows)
        if path == "/image.png":
            data = png()
            return self.send(200, data, "image/png", [("X-Content-SHA256", hashlib.sha256(data).hexdigest())])
        if path == "/echo":
            return self.echo(b"")
        if path == "/redirect":
            n = int(q.get("n", ["3"])[0])
            hop = ("Set-Cookie", "hop%d=1; Path=/; Max-Age=600" % n)
            return self.redirect(302, "/redirect?n=%d" % (n - 1) if n > 1 else "/api/me", [hop])
        if path == "/api/unsafe-delete":
            return self.json(405, {"error": "use DELETE"})
        return self.send(404, "not found", "text/plain")

    def echo(self, raw):
        self.json(200, {"method": self.command, "headers": dict(self.headers.items()), "body": raw.decode(errors="replace"),
                        "body_base64": base64.b64encode(raw).decode(), "body_bytes": len(raw), "cookies": self.cookies()})

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        raw = self.body()
        if u.path == "/login":
            form = urllib.parse.parse_qs(raw.decode(errors="replace"))
            ret = form.get("return_to", ["/account"])[0] or "/account"
            ok = form.get("password", [""])[0] == PASSWORD
            with LOCK:
                LAST_LOGIN.update(seq=LAST_LOGIN["seq"] + 1, ok=ok, at=time.time(), password_length=len(form.get("password", [""])[0]))
            if not ok:
                return self.send(401, LOGIN_PAGE.replace("ERROR", '<p class="err">Wrong password.</p>').replace("RETURN_TO", ret.replace('"', "")))
            token = secrets.token_hex(16)
            with LOCK:
                SESSIONS[token] = form.get("username", ["carol"])[0] or "carol"
            return self.redirect(303, ret if ret.startswith("/") else "/account",
                                 [("Set-Cookie", "relay_session=%s; Path=/; Max-Age=86400; HttpOnly; SameSite=Lax" % token)])
        if u.path == "/echo":
            return self.echo(raw)
        return self.send(404, "not found", "text/plain")

    def do_PUT(self):
        self.echo(self.body())

    def do_DELETE(self):
        if urllib.parse.urlparse(self.path).path == "/api/unsafe-delete":
            return self.json(200, {"deleted": True})
        self.echo(self.body())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8894)
    a = ap.parse_args()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    print("session test site on http://127.0.0.1:%d" % a.port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
