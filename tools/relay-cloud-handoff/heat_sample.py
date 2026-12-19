#!/usr/bin/env python3
"""Heat proxy (docs/relay-cloud-first.md, "Tests"): the CPU time so far of one simulator's Relay app and its WebKit
processes (WebContent, Networking, GPU), found by their SIMULATOR_UDID. Runs on the Mac that hosts the simulator.

    heat_sample.py <udid>          → JSON {"t": …, "procs": {"Telegram": s, "WebContent": s, …}, "total": s, "wakeups": n}

The difference of two samples is the run's CPU seconds. Wakeups come from `top` (idle wakeups since launch, summed).
"""
import json
import re
import subprocess
import sys
import time

NAMES = {"Telegram": "Relay", "com.apple.WebKit.WebContent": "WebContent", "com.apple.WebKit.Networking": "Networking",
         "com.apple.WebKit.GPU": "GPU"}


def cpu_seconds(text):
    text = text.strip()
    parts = [float(p) for p in re.split(r"[:]", text)]
    s = 0.0
    for p in parts:
        s = s * 60 + p
    return s


def main():
    udid = sys.argv[1]
    out = subprocess.run(["ps", "-E", "-ax", "-o", "pid=,time=,command="], capture_output=True, text=True).stdout
    procs, pids = {}, []
    for line in out.splitlines():
        if "SIMULATOR_UDID=" + udid not in line:
            continue
        m = re.match(r"\s*(\d+)\s+(\S+)\s+(.*)", line)
        if not m:
            continue
        pid, t, cmd = m.group(1), m.group(2), m.group(3)
        # the runtime's path has spaces ("iOS 26.0.simruntime"): the executable is found by name, not by splitting
        name = None
        for exe, label in NAMES.items():
            if re.search(r"/%s(\s|$)" % re.escape(exe), cmd):
                name = label
                break
        if not name:
            continue
        procs[name] = round(procs.get(name, 0.0) + cpu_seconds(t), 2)
        pids.append(pid)
    wake = 0
    if pids:
        top = subprocess.run(["top", "-l", "1", "-stats", "pid,idlew", "-pid", pids[0]] + sum([["-pid", p] for p in pids[1:]], []),
                             capture_output=True, text=True).stdout
        for line in top.splitlines():
            m = re.match(r"\s*(\d+)\s+(\d+)", line)
            if m and m.group(1) in pids:
                wake += int(m.group(2))
    print(json.dumps({"t": round(time.time(), 1), "procs": procs, "total": round(sum(procs.values()), 2), "wakeups": wake, "pids": len(pids)}))


if __name__ == "__main__":
    main()
