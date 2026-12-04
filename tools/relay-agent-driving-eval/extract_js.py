#!/usr/bin/env python3
"""Writes the page driver's JavaScript (Gepetto's PageScript + PageScriptExtras, exactly the strings the app
evaluates) to a file, from the working tree or from a git revision.

    extract_js.py OUT.js                 # the working tree
    extract_js.py OUT.js --rev f3ada8a995 # a revision (the "before" of docs/relay-agent-driving.md)
"""
from __future__ import annotations
import argparse
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# In the order AgentPage.ensureScript evaluates them; PageScriptObserve exists from relay/agent-driving on.
SOURCES = ["submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/Vendor/PageScript.swift",
           "submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/PageScriptObserve.swift",
           "submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/PageScriptExtras.swift"]
OPTIONAL = {"submodules/RelayAgentBrowser/Sources/RelayAgentBrowser/PageScriptObserve.swift"}


def read(path: str, rev: str | None) -> str:
    if rev and path in OPTIONAL:
        p = subprocess.run(["git", "-C", str(ROOT), "show", f"{rev}:{path}"], capture_output=True, text=True)
        return p.stdout if p.returncode == 0 else ""
    if not rev and path in OPTIONAL and not (ROOT / path).exists():
        return ""
    if rev:
        return subprocess.run(["git", "-C", str(ROOT), "show", f"{rev}:{path}"], check=True, capture_output=True,
                              text=True).stdout
    return (ROOT / path).read_text()


def raw_strings(swift: str) -> list[str]:
    # static let source: String = #""" ... """#  (raw: no escapes, no interpolation)
    return [m.group(1) for m in re.finditer(r'static let source: String = #"""\n(.*?)\n\s*"""#', swift, re.S)]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--rev")
    a = ap.parse_args()
    parts = []
    for path in SOURCES:
        text = read(path, a.rev)
        if not text and path in OPTIONAL:
            continue
        found = raw_strings(text)
        if len(found) != 1:
            raise SystemExit(f"{path}: expected one source string, found {len(found)}")
        parts.append(found[0])
    Path(a.out).write_text("\n".join(parts) + "\ntrue;\n")


if __name__ == "__main__":
    main()
