"""Summarise a `sample` report: busy (non-waiting) samples per thread, top-of-stack busy frames, and the app's own
frames with the most busy samples under them. usage: python3 hotframes.py <file.sample.txt> [N]"""
import re, sys, collections
IDLE = ("__psynch_cvwait", "__workq_kernreturn", "mach_msg2_trap", "poll", "semaphore_wait_trap", "kevent", "__select",
        "start_wqthread", "__semwait_signal", "__ulock_wait", "kevent_id", "__psynch_mutexwait", "read", "__recvfrom")
SYS = re.compile(r"\(in (libsystem|libdispatch|libobjc|CoreFoundation|UIKitCore|QuartzCore|Foundation|dyld|GraphicsServices|libswift|WebKit|JavaScriptCore|WebCore|Metal|IOSurface|CoreGraphics|libdyld|libc\+\+|AGX|IOKit|CoreText|BackBoard|FrontBoard|RunningBoard|BaseBoard|libxpc|SwiftUI|AttributeGraph|libsystem_|CoreSimulator|ImageIO|CoreImage|AppleJPEG|Accelerate|libRosetta|CFNetwork|Network|libnetwork|Security|libobjcMsgSend|MetalSerializer|SkyLight|CoreAnimation|UIKit|libMobileGestalt|AXCore|Accessibility|libAccessibility|AccessibilityUtilities|libGPUSupport|OpenGL|MTLSimDriver|libMTLSim)")
path, N = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 15
lines = open(path, errors="replace").read().split("\n")
start = next(i for i, l in enumerate(lines) if l.startswith("Call graph:"))
end = next(i for i, l in enumerate(lines) if l.startswith("Total number in stack") or l.startswith("Sort by top of stack"))
node = re.compile(r"^(?P<ind>[ +!:|]*)(?P<n>\d+) (?P<sym>.*)$")
stack, threads, cur = [], collections.Counter(), None
busy_under = collections.Counter()
items = []
for l in lines[start + 1:end]:
    m = node.match(l)
    if not m: continue
    depth = len(m.group("ind")); n = int(m.group("n")); sym = m.group("sym").strip()
    items.append((depth, n, sym))
# leaves: an item whose next item is not deeper
busy_leaf = collections.Counter(); per_thread = collections.Counter()
anc = []
for i, (depth, n, sym) in enumerate(items):
    while anc and anc[-1][0] >= depth: anc.pop()
    anc.append((depth, n, sym))
    nxt = items[i + 1][0] if i + 1 < len(items) else -1
    # self samples = n minus children
    child = 0; j = i + 1
    while j < len(items) and items[j][0] > depth:
        if all(items[k][0] > depth for k in range(i + 1, j + 1)) and items[j][0] == min(it[0] for it in items[i + 1:j + 1]):
            child += items[j][1]
        j += 1
    selfn = n - child
    if selfn <= 0: continue
    leafname = re.sub(r"\s+\(in .*$", "", sym)
    if any(leafname.startswith(x) for x in IDLE): continue
    thread = anc[0][2].split("  ")[0] if anc else "?"
    tname = anc[0][2]
    per_thread[tname[:90]] += selfn
    busy_leaf[sym[:140]] += selfn
    seen = set()
    for d, nn, s in anc:
        if not SYS.search(s) and "(in " in s:
            key = re.sub(r"\s+\[0x[0-9a-f]+\]$", "", s)[:160]
            if key not in seen:
                busy_under[key] += selfn; seen.add(key)
print("busy samples (1 ms each) per thread:")
for t, v in per_thread.most_common(8): print("  %6d  %s" % (v, t))
print("busy top-of-stack:")
for s, v in busy_leaf.most_common(N): print("  %6d  %s" % (v, s))
print("app frames with most busy samples under them:")
for s, v in busy_under.most_common(N): print("  %6d  %s" % (v, s))
