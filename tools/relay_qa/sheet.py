"""A run as one page: every scenario, its result, its log and every named state, side by side per variant.

  qa.py sheet <run> [--title T]   ->  ~/prototypes/relay-qa-pipeline/<run>/index.html (served on the tailnet at
                                      https://michaels-mac-mini.tail32baae.ts.net/relay-qa-pipeline/<run>/)
"""
import html
import json
import os

OUT = os.path.expanduser("~/prototypes/relay-qa-pipeline")


def build(run_dir, title=None):
    from PIL import Image
    with open(os.path.join(run_dir, "results.json")) as f:
        r = json.load(f)
    out = os.path.join(OUT, r["run_id"])
    os.makedirs(os.path.join(out, "img"), exist_ok=True)
    lint = []
    if os.path.exists(os.path.join(run_dir, "uxlint.json")):
        lint = json.load(open(os.path.join(run_dir, "uxlint.json")))
    by_id = {}
    for s in r["scenarios"]:
        by_id.setdefault(s["id"], []).append(s)
    parts = []
    for sid, results in by_id.items():
        rows = []
        for s in results:
            v = s["variant"]
            vname = "%s · %s · %s%s" % (s["device"].get("model") or v.get("device"), v.get("appearance"), v.get("lang"),
                                         " · " + v["size"] if v.get("size", "default") != "default" else "")
            imgs = []
            shots = list(s.get("shots", []))
            fails = sorted(p for p in os.listdir(os.path.dirname(shots[0]["path"])) if p.startswith("fail-")) \
                if shots and os.path.isdir(os.path.dirname(shots[0]["path"])) else []
            for shot in shots:
                if not os.path.exists(shot["path"]):
                    continue
                name = "%s__%s" % (sid.replace("/", "__"), os.path.basename(shot["path"]))
                im = Image.open(shot["path"])
                im.thumbnail((402, 874 * 2))
                im.save(os.path.join(out, "img", name))
                imgs.append('<figure><img src="img/%s" loading="lazy"><figcaption>%s</figcaption></figure>'
                            % (html.escape(name), html.escape(shot["state"])))
            status = s["status"]
            rows.append('<div class="variant"><h3>%s <span class="%s">%s</span></h3>%s<div class="shots">%s</div>'
                        '<details><summary>log (%d real inputs, %d assertions, %d setup)</summary><pre>%s</pre></details>'
                        '</div>' % (html.escape(vname), status, status.upper(),
                                    ('<p class="err">%s</p>' % html.escape(s["error"].splitlines()[0])) if s["error"] else "",
                                    "".join(imgs), s.get("real_inputs", 0), s.get("assertions", 0),
                                    s.get("setup_calls", 0), html.escape("\n".join(s.get("log", [])))))
        parts.append('<section><h2>%s</h2><p class="meta">%s · flows %s</p>%s</section>' % (
            html.escape(sid), html.escape(results[0]["file"]), html.escape(", ".join(results[0].get("flows", [])) or "—"),
            "".join(rows)))
    lint_html = ""
    if lint:
        lint_html = "<section><h2>UX lint candidates (%d)</h2><ul>%s</ul></section>" % (len(lint), "".join(
            "<li><b>%s</b> %s</li>" % (html.escape(x["kind"]), html.escape(x["issue"])) for x in lint))
    commit = r["scenarios"][0]["commit"] if r["scenarios"] else "?"
    page = """<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>%(title)s</title><style>
body{font:14px -apple-system,system-ui,sans-serif;margin:24px;color:#111;background:#f4f4f6}
h1{font-size:22px;margin:0 0 4px}h2{font-size:17px;margin:28px 0 4px}h3{font-size:14px;margin:12px 0 6px}
.meta{color:#666;margin:0 0 8px}section{background:#fff;border-radius:12px;padding:12px 16px;margin:12px 0}
.shots{display:flex;gap:12px;overflow-x:auto;padding-bottom:6px}figure{margin:0;flex:none}
img{width:201px;border-radius:10px;border:1px solid #ddd}figcaption{font-size:12px;color:#555;text-align:center}
.pass{color:#1a7f37}.fail,.error{color:#c62828}.err{color:#c62828;margin:4px 0}pre{white-space:pre-wrap;font-size:12px}
@media (prefers-color-scheme: dark){body{background:#000;color:#eee}section{background:#1c1c1e}img{border-color:#333}}
</style></head><body><h1>%(title)s</h1><p class="meta">run %(run)s · commit %(commit)s · %(passed)d/%(total)d passed</p>
%(lint)s%(parts)s</body></html>""" % {"title": html.escape(title or "Relay QA run " + r["run_id"]), "run": r["run_id"],
                                       "commit": commit[:10], "passed": r["passed"], "total": r["total"],
                                       "lint": lint_html, "parts": "".join(parts)}
    with open(os.path.join(out, "index.html"), "w") as f:
        f.write(page)
    return os.path.join(out, "index.html"), "https://michaels-mac-mini.tail32baae.ts.net/relay-qa-pipeline/%s/" % r["run_id"]
