#!/usr/bin/env python3
"""Compare the fixture site's evidence across a hand-off, independently of
the agent's reported success. Exit 0 only for a single authenticated document
with an actual peer-address change and no other measured change.
"""
import argparse
import json
from pathlib import Path
import sys


REQUIRED = set("""
    documentInstance href referrer historyDepth historyState visibility focused
    secureContext online characterSet jsUA platform vendor locale languages
    timezone offset screenWidth screenHeight availWidth availHeight orientation
    deviceScale viewportWidth viewportHeight visualWidth visualHeight zoom
    colorDepth touchPoints pointer hover cookiesEnabled webdriver dark
    originStorage tabStorage form cart
""".split())
# Report state before and after each transition. The middle two observations
# in a four-check run straddle an intentional edit, not a browser transfer.
CASES = {
    "continuous": ("2332", ((0, 1), (2, 3))),
    "manual": ("3223", ((0, 1), (2, 3))),
    "phone": ("2332", ((0, 1), (2, 3))),
    "phone-brief": ("22332", ((0, 1), (1, 2), (3, 4))),
    "choice": ("232", ((0, 1), (1, 2))),
    "choice-allowed": ("2322", ((0, 1), (1, 2))),
    "first-open": ("32", ((0, 1),)),
}


def different(a, b):
    return sorted(k for k in a.keys() | b.keys() if k not in a or k not in b or a[k] != b[k])


def inspect(events, name, scenario):
    """Report changed names only. Do not copy cookie or form contents into the result."""
    peers, pairs = CASES[scenario]
    start = [e for e in events if e["route"] == "/start/" + name]
    loads = [e for e in events if e["route"] == "/app/" + name]
    view = [e for e in events if e["route"] == f"/observe/{name}/check"]
    created = [e for e in events if e["route"] == f"/observe/{name}/load"]
    observed = [e.get("peer") for e in view]
    documents = {e.get("data", {}).get("documentInstance") for e in view + created}
    cookies = {e.get("same_cookie_key") for e in view + created + loads}
    failures = []
    if len(start) != 1 or len(loads) != 1 or len(created) != 1:
        failures.append("unexpected navigation count")
    if len(documents) != 1 or not all(documents):
        failures.append("document replaced or missing")
    if len(cookies) != 1 or not all(cookies) or not all(e.get("auth") is True for e in view + created + loads):
        failures.append("session changed or not authenticated")
    if observed != ["127.0.0." + digit for digit in peers]:
        failures.append("unexpected peer addresses or missing observations")
    if any(not REQUIRED.issubset(e.get("data", {})) or not e.get("request") or not e.get("http")
           or not e.get("wire") or not e.get("order") for e in view):
        failures.append("incomplete observations")

    comparisons = []
    # Changes made by the test between the two transfers are allowed only
    # in the four edited values and the resulting POST body length.
    edits = {"form", "cart", "originStorage", "tabStorage"}
    for i, current in enumerate(view[1:], 1):
        baseline = view[0]
        fields = set(different(baseline.get("data", {}), current.get("data", {}))) - edits
        headers = {key for key in different(baseline.get("request", {}), current.get("request", {}))
                   if key.lower() != "content-length"}
        if fields or headers or any(baseline.get(k) != current.get(k) for k in ("order", "http")):
            failures.append(f"browser or request changed at observation {i+1}")
    for i, j in pairs:
        if j >= len(view):
            continue
        a, b = view[i], view[j]
        fields = different(a.get("data", {}), b.get("data", {}))
        headers = different(a.get("request", {}), b.get("request", {}))
        transport = [k for k in ("http", "order", "wire") if a.get(k) != b.get(k)]
        comparisons.append({"from": i + 1, "to": j + 1, "page_fields": fields,
                            "request_headers": headers, "http_changes": transport})
        if fields or headers or transport:
            failures.append(f"observations {i+1} and {j+1} differ")
    return {"case": name, "scenario": scenario, "only_ip": not failures, "failures": failures,
            "entries": len(start), "loads": len(loads), "documents": len(documents), "peers": observed,
            "cookie_stable": len(cookies) == 1 and all(cookies), "comparisons": comparisons}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("events", type=Path)
    parser.add_argument("scenario", choices=CASES)
    parser.add_argument("cases", nargs="+")
    args = parser.parse_args()
    with args.events.open(encoding="utf-8") as source:
        events = [json.loads(line) for line in source if line.strip()]
    results = [inspect(events, case, args.scenario) for case in args.cases]
    print(json.dumps(results, indent=2))
    return 0 if all(r["only_ip"] for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
