#!/usr/bin/env python3
"""Serves fixtures/ for the real-model driving campaign (tools/relay-lab-driving-campaign.py) and records what the
pages report: POST /tap?c=<case> appends to the list GET /taps returns; DELETE /taps clears it.

    tasks-server.py [--port 8919]
"""
import argparse
import json
import urllib.parse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TAPS = []


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _json(self, value):
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/taps"):
            return self._json(TAPS)
        return super().do_GET()

    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        if url.path == "/tap":
            TAPS.append(urllib.parse.parse_qs(url.query).get("c", ["?"])[0])
        return self._json({"ok": True})

    def do_DELETE(self):
        TAPS.clear()
        return self._json({"ok": True})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8919)
    a = ap.parse_args()
    handler = partial(Handler, directory=str(Path(__file__).resolve().parent / "fixtures"))
    ThreadingHTTPServer(("127.0.0.1", a.port), handler).serve_forever()


if __name__ == "__main__":
    main()
