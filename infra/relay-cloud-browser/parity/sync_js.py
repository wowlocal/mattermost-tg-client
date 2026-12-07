#!/usr/bin/env python3
"""Keeps the Standard tier's page scripts (infra/relay-cloud-browser/js/agent) the phone's.

The phone evaluates three Swift raw strings in its private content world (AgentPage.ensureScript): Gepetto's PageScript,
PageScriptObserve and PageScriptExtras. The Linux tier has no isolated world and runs the same three in the page's main
world under Android's prelude (js/agent/prelude.js). page-script.js is Android's copy of PageScript (identical to the
Swift source but for its indentation); page-observe.js and page-extras.js are written from the Swift sources here,
because Android's extras.js predates PageScriptObserve and the driving work (docs/relay-agent-driving.md).

    sync_js.py           # write page-observe.js and page-extras.js from the Swift sources
    sync_js.py --check   # exit 1 when js/agent differs from the Swift sources (the parity gate runs this first)
"""
import argparse
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
SWIFT = REPO / "submodules/RelayAgentBrowser/Sources/RelayAgentBrowser"
OUT = HERE.parent / "js/agent"
SOURCES = {"page-script.js": "Vendor/PageScript.swift", "page-observe.js": "PageScriptObserve.swift",
           "page-extras.js": "PageScriptExtras.swift"}
WRITTEN = ("page-observe.js", "page-extras.js")   # page-script.js is Android's file, only checked


def swift_source(rel):
    text = (SWIFT / rel).read_text()
    found = re.findall(r'static let source: String = #"""\n(.*?)\n\s*"""#', text, re.S)
    if len(found) != 1:
        raise SystemExit(f"{rel}: expected one source string, found {len(found)}")
    # the raw string's 4-space indentation, as Android removed it from page-script.js
    lines = [ln[4:] if ln.startswith("    ") else ln for ln in found[0].split("\n")]
    return "\n".join(lines) + "\n"


def same(a, b):
    strip = lambda s: [ln.strip() for ln in s.strip().split("\n")]
    return strip(a) == strip(b)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    bad = []
    for name, rel in SOURCES.items():
        want = swift_source(rel)
        path = OUT / name
        have = path.read_text() if path.exists() else ""
        if same(want, have):
            continue
        if a.check or name not in WRITTEN:
            bad.append(name)
        else:
            path.write_text(want)
            print(f"wrote {path.relative_to(REPO)}")
    if bad:
        print("out of sync with the Swift sources: " + ", ".join(bad), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
