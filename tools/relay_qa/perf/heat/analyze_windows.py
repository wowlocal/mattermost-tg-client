"""CPU per named window (phases.txt: '<name> <epoch>' lines, consecutive). usage: analyze_windows.py <dir> <udid>"""
import sys, importlib.util, os
d, udid = sys.argv[1], sys.argv[2]
sys.argv = [sys.argv[0], d, udid]
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "analyze.py")).read().split("for label, t0, t1 in")[0]
g = {"__name__": "x"}; exec(src.replace('ph[p[0]] = float(p[1])', 'ph[p[0]] = float(p[1]); order.append(p[0])').replace("ph = {}", "ph = {}; order = []"), g)
ph, order = g["ph"], [k for k in g["order"]]
for a, b in zip(order, order[1:]):
    dur, out, tot = g["window"](ph[a] + 5, ph[b])
    top = ", ".join("%s %.1f%%" % (n[:16], 100 * v / dur) for n, v in out.most_common(4) if v > 0.05)
    print("%-20s %4.0f s  sim total %5.1f %%  | %s" % (a, dur, 100 * tot / dur, top))
