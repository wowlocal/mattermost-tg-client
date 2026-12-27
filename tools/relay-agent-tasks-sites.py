#!/usr/bin/env python3
"""Two test sites for parallel agent tasks (docs/relay-agent-tasks.md, "Testing"): site A and site B serve the agent
browser's test pages (tools/relay-agent-browser-testpage: the test shop, the probe pages) on two origins, plus a nonce
page each, generated per run so a model's answer cannot come from memory:

  A  http://127.0.0.1:8893/nonce-a.html   a random code word ("The code word is: <word>")
  B  http://127.0.0.1:8919/nonce-b.html   a table with a random number (row "Number")

The nonces go to a JSON file (printed at start) with the two URLs:

    tools/relay-agent-tasks-sites.py [--port-a 8893] [--port-b 8919] [--out FILE] [--once]

A port another server already holds (the shop is often served by another checkout's `python -m http.server 8893`) is
left alone and the next free one is used; the JSON names the ports actually served. Ctrl-C stops. The smoke's
`--tasks` imports `TaskSites` from this file.
"""
import argparse, functools, http.server, json, os, random, socket, sys, threading, time

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "relay-agent-browser-testpage")
WORDS = ["amber", "basalt", "cobalt", "dune", "ember", "fjord", "garnet", "harbor", "indigo", "juniper", "kestrel",
         "lagoon", "meadow", "nimbus", "obsidian", "pebble", "quartz", "russet", "saffron", "tundra", "umber", "velvet",
         "willow", "xenon", "yarrow", "zephyr"]


def free(port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        try:
            s.bind(("127.0.0.1", port))
            return True
        except OSError:
            return False


def pick(port, avoid=()):
    for candidate in [port] + list(range(port + 3, port + 40)):
        if candidate not in avoid and free(candidate):
            return candidate
    raise SystemExit(f"no free port near {port}")


class TaskSites:
    """Serves site A and site B (the test pages and their nonce page) on 127.0.0.1, each on its own thread."""

    def __init__(self, port_a=8893, port_b=8919, seed=None):
        rng = random.Random(seed)
        self.word = rng.choice(WORDS) + "-" + rng.choice(WORDS) + "-" + str(rng.randint(10, 99))
        self.number = rng.randint(100000, 999999)
        self.hits = []
        self.port_a = pick(port_a)
        self.port_b = pick(port_b, avoid=(self.port_a,))
        pages = {
            "a": ("/nonce-a.html", "<!doctype html><html><head><meta name=viewport content='width=device-width'><title>Site A: the code word</title></head>"
                  f"<body style='font:18px -apple-system'><h1>Site A</h1><p id=code>The code word is: <b>{self.word}</b></p>"
                  "<p>This page was made for one test run.</p><script>window.__loadId = Math.random();</script></body></html>"),
            "b": ("/nonce-b.html", "<!doctype html><html><head><meta name=viewport content='width=device-width'><title>Site B: the table</title></head>"
                  "<body style='font:18px -apple-system'><h1>Site B</h1><table border=1 cellpadding=6>"
                  "<tr><th>Name</th><th>Value</th></tr><tr><td>Colour</td><td>teal</td></tr>"
                  f"<tr><td>Number</td><td id=number>{self.number}</td></tr><tr><td>Unit</td><td>pieces</td></tr></table>"
                  "<script>window.__loadId = Math.random();</script></body></html>"),
        }
        self.servers = []
        for site, port in (("a", self.port_a), ("b", self.port_b)):
            path, body = pages[site]
            self.servers.append(self._serve(port, site, path, body.encode()))
        self.url_a = f"http://127.0.0.1:{self.port_a}/nonce-a.html"
        self.url_b = f"http://127.0.0.1:{self.port_b}/nonce-b.html"
        self.shop_a = f"http://127.0.0.1:{self.port_a}/index.html"
        self.page_b = f"http://127.0.0.1:{self.port_b}/article.html"

    def _serve(self, port, site, nonce_path, nonce_body):
        hits = self.hits

        class Handler(http.server.SimpleHTTPRequestHandler):
            def do_GET(self):
                hits.append((time.time(), site, self.path))
                if self.path.split("?")[0] == nonce_path:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", str(len(nonce_body)))
                    self.end_headers()
                    self.wfile.write(nonce_body)
                    return
                super().do_GET()

            def log_message(self, *args):
                pass
        server = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Handler, directory=ROOT))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return server

    def describe(self):
        return {"site_a": {"port": self.port_a, "nonce_url": self.url_a, "shop": self.shop_a, "code_word": self.word},
                "site_b": {"port": self.port_b, "nonce_url": self.url_b, "page": self.page_b, "number": self.number},
                "started": time.strftime("%Y-%m-%dT%H:%M:%S")}

    def stop(self):
        for server in self.servers:
            server.shutdown()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port-a", type=int, default=8893)
    ap.add_argument("--port-b", type=int, default=8919)
    ap.add_argument("--out", default=os.path.join(os.environ.get("TMPDIR", "/tmp"), "relay-agent-tasks-nonces.json"))
    ap.add_argument("--once", action="store_true", help="start, fetch both nonce pages, print and stop (a self-check)")
    a = ap.parse_args()
    sites = TaskSites(a.port_a, a.port_b)
    info = sites.describe()
    with open(a.out, "w") as f:
        json.dump(info, f, indent=1)
    print(json.dumps(info, indent=1))
    print("nonces:", a.out, flush=True)
    if a.once:
        import urllib.request
        for url, needle in ((sites.url_a, sites.word), (sites.url_b, str(sites.number))):
            body = urllib.request.urlopen(url, timeout=5).read().decode()
            print(("PASS " if needle in body else "FAIL ") + url)
        sites.stop()
        return
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        sites.stop()


if __name__ == "__main__":
    main()
