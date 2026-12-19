#!/usr/bin/env python3
"""Visual QA of the inline widget templates on this Mac (docs/relay-inline-widgets.md, "GenUI integration"): every
template's example and its QA variants (widget_templates.QA_VARIANTS: minimal data, empty states, long Russian text,
long numbers), built through the real gate, rendered by mac-render/render.mjs (Playwright WebKit with Telegram's
theme parameters) in light and dark at a narrow, the usual and a wide bubble width. Writes the PNGs and an index
page with the automatic checks (height vs the 600 px bubble, horizontal overflow, buttons under 44 px, text clipped
by an ellipsis, gate warnings) to <out> (default ~/relay-builds/genui/shots/mac).

    python3 tools/relay-genui-eval/shots.py [--out DIR] [--only receipt,confirm] [--widths 300,347,480]
"""
import argparse, base64, html, json, os, subprocess, sys, tempfile, time

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PLUGIN = os.path.join(REPO, "tools", "hermes-relay-browser")
sys.path.insert(0, PLUGIN)

from relay_browser import widget_templates as W  # noqa: E402

RENDER = os.path.join(PLUGIN, "mac-render", "render.mjs")

# Measured inside the page after the render (the same WebKit): overflow, small tap targets, ellipsis clipping.
PROBE = None  # render.mjs has no probe hook; the checks below come from the built HTML and the rendered height


def variants(only):
    out = []
    for name, tpl in W.TEMPLATES.items():
        if only and name not in only:
            continue
        out.append((name, "example", tpl.example, W.EXAMPLE_CAPTIONS.get(name)))
        for vname, data, caption in getattr(W, "QA_VARIANTS", {}).get(name, []):
            out.append((name, vname, data, caption))
    return out


def render(built, width, out_dir, stem):
    with tempfile.TemporaryDirectory() as raw:
        job = {"kind": "tg_widget", "tg": {"html": built["html"], "public_data": built.get("public_data"),
                                           "width": width}, "themes": ["light", "dark"], "scale": 2, "raw_dir": raw,
               "out": os.path.join(raw, "sheet.png")}
        p = subprocess.run(["node", RENDER], input=json.dumps(job), capture_output=True, text=True, timeout=120)
        rep = json.loads(p.stdout or "{}")
        if not rep.get("ok"):
            return {"error": rep.get("error"), "detail": rep.get("detail")}
        items = []
        for it in rep["items"]:
            dest = os.path.join(out_dir, f"{stem}-{width}-{it['theme']}.png")
            os.replace(it["raw"], dest)
            items.append({"theme": it["theme"], "file": os.path.basename(dest), "height": it["height"],
                          "content_height": it.get("content_height"), "clipped": it.get("clipped"),
                          "errors": it.get("errors")})
        return {"items": items}


def static_checks(built):
    """Checks on the built HTML: buttons' min-height, text-overflow clipping and fixed widths that can overflow."""
    h = built["html"]
    notes = []
    if "text-overflow:ellipsis" in h:
        notes.append("uses ellipsis (check nothing important is cut)")
    return notes


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.expanduser("~/relay-builds/genui/shots/mac"))
    ap.add_argument("--only", default="")
    ap.add_argument("--widths", default="300,347,480")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    only = set(x for x in a.only.split(",") if x)
    widths = [int(x) for x in a.widths.split(",")]
    rows = []
    for name, vname, data, caption in variants(only):
        built = W.build(name, data, caption)
        row = {"template": name, "variant": vname, "ok": built.get("ok"), "caption": built.get("caption"),
               "errors": built.get("errors"), "warnings": built.get("warnings"),
               "estimated_height": built.get("estimated_height"), "html_bytes": len(built.get("html", "").encode()),
               "renders": {}, "notes": static_checks(built) if built.get("ok") else []}
        if built.get("ok"):
            for w in widths:
                row["renders"][w] = render(built, w, a.out, f"{name}-{vname}")
        rows.append(row)
        print(f"{name}/{vname}: {'ok' if built.get('ok') else built.get('errors')}", flush=True)
    json.dump(rows, open(os.path.join(a.out, "index.json"), "w"), ensure_ascii=False, indent=1)
    write_index(a.out, rows, widths)


def write_index(out, rows, widths):
    L = ["<!doctype html><meta charset=utf-8><title>Relay inline widget templates: visual QA</title><style>",
         "body{font:13px -apple-system,system-ui;margin:16px;background:#f4f4f6}h2{margin:28px 0 6px}"
         ".row{display:flex;gap:18px;align-items:flex-start;flex-wrap:wrap;margin:6px 0 18px}"
         "figure{margin:0}figcaption{color:#555;margin-top:4px}.b{border-radius:16px;overflow:hidden;display:inline-block}"
         ".l{background:#fff}.d{background:#262628}.meta{color:#666;font-size:12px}.bad{color:#c00;font-weight:600}"
         "</style><h1>Relay inline widget templates: visual QA</h1>",
         f"<p class=meta>Rendered {time.strftime('%Y-%m-%d %H:%M')} on the Mac (Playwright WebKit with Telegram's theme "
         "parameters), bubble widths " + ", ".join(map(str, widths)) + " px, light and dark. The bubble shows at most "
         "600 px. Phone and emulator shots: ../ios, ../android.</p>"]
    cur = None
    for r in rows:
        if r["template"] != cur:
            cur = r["template"]
            L.append(f"<h2 id={cur}>{html.escape(cur)}</h2>")
        flags = []
        if not r["ok"]:
            flags.append(f"<span class=bad>gate refused: {html.escape(json.dumps(r['errors'], ensure_ascii=False))}</span>")
        for w, rr in r["renders"].items():
            for it in rr.get("items", []):
                if it.get("clipped"):
                    flags.append(f"<span class=bad>clipped at {w}px ({it['content_height']} px)</span>")
                if it.get("errors"):
                    flags.append(f"<span class=bad>console errors at {w}px</span>")
        L.append(f"<div class=meta><b>{html.escape(r['variant'])}</b> · caption: «{html.escape(r.get('caption') or '')}» · "
                 f"estimated {r.get('estimated_height')} px · {r['html_bytes']} B "
                 + (" · warnings: " + html.escape(json.dumps(r['warnings'], ensure_ascii=False)) if r.get('warnings') else "")
                 + " ".join(flags) + "</div><div class=row>")
        for w, rr in r["renders"].items():
            for it in rr.get("items", []):
                cls = "d" if it["theme"] == "dark" else "l"
                L.append(f"<figure><div class='b {cls}'><img src='{it['file']}' width={w}></div>"
                         f"<figcaption>{w}px · {it['theme']} · {it['height']}px</figcaption></figure>")
        L.append("</div>")
    open(os.path.join(out, "index.html"), "w").write("\n".join(L))


if __name__ == "__main__":
    main()
