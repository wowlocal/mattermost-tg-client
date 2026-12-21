"""usage: analyze_android.py <dir>: CPU % of one core per window (ticks are 10 ms) and gfxinfo frames per window."""
import os, re, sys
d = sys.argv[1]
ph = [(l.split()[0], float(l.split()[1])) for l in open(os.path.join(d, "phases.txt")) if len(l.split()) == 2]
S = []
for l in open(os.path.join(d, "ps.txt")):
    if l.startswith("@ "):
        p = l.split(); S.append((float(p[1]), {k: int(v) for k, v in (x.split("=") for x in p[2:])}))
for (name, t0), (_, t1) in zip(ph, ph[1:]):
    a = min(S, key=lambda s: abs(s[0] - t0)); b = min(S, key=lambda s: abs(s[0] - t1)); dt = b[0] - a[0]
    cpu = ", ".join("%s %.1f %%" % (k.split(".")[-1], (b[1][k] - a[1].get(k, 0)) / dt) for k in b[1] if b[1][k] >= a[1].get(k, 0))
    g = open(os.path.join(d, "gfx-%s.txt" % name), errors="replace").read() if os.path.exists(os.path.join(d, "gfx-%s.txt" % name)) else ""
    fr = re.search(r"Total frames rendered: (\d+)", g); jk = re.search(r"Janky frames: (\d+)", g)
    frames = int(fr.group(1)) if fr else -1
    print("%-6s %4.0f s | %s | frames %d (%.1f/s)%s" % (name, dt, cpu, frames, frames / dt if frames >= 0 else -1,
                                                    (", janky %s" % jk.group(1)) if jk else ""))
