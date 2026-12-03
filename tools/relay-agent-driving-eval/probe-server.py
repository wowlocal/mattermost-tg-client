#!/usr/bin/env python3
"""The Relay Lab side of the driving eval (RelayLab/Sources/LabDrivingProbe.swift): serves /corpus (the entries, the
reference scripts, and the fixture's actions script) and stores each /result/<id> (JSON, the harness's record
format) and /shot/<id> (JPEG) into OUT, then exits after /result/_done.

    probe-server.py OUT [--port 8918] [--only id,category] [--corpus corpus.json]
"""
import argparse
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--port", type=int, default=8918)
    ap.add_argument("--only")
    ap.add_argument("--corpus", default=str(HERE / "corpus.json"))
    a = ap.parse_args()
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    only = set(a.only.split(",")) if a.only else None
    entries = [e for e in json.loads(Path(a.corpus).read_text()) if not only or e["id"] in only or e["category"] in only]
    actions = (HERE / "fixtures" / "asc-people-actions.js").read_text()
    for e in entries:
        if e["id"] == "fx-asc-people":
            e["actions"] = actions
    setup = json.dumps({"entries": entries, "hook": (HERE / "gt-hook.js").read_text(),
                        "collect": (HERE / "gt-collect.js").read_text(), "annotate": (HERE / "annotate.js").read_text()}).encode()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path.rstrip("/") == "/corpus":
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(setup)
            else:
                self.send_response(404)
                self.end_headers()

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            kind, _, name = self.path.strip("/").partition("/")
            self.send_response(200)
            self.end_headers()
            if kind == "result":
                if name == "_done":
                    print("done", flush=True)
                    raise SystemExit(0)
                (out / f"{name}.json").write_bytes(body)
                print("result", name, flush=True)
            elif kind == "shot":
                (out / f"{name}.jpg").write_bytes(body)

    server = HTTPServer(("127.0.0.1", a.port), Handler)
    try:
        server.serve_forever()
    except SystemExit:
        pass


if __name__ == "__main__":
    main()
