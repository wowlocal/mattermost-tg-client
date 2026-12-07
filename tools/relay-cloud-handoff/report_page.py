#!/usr/bin/env python3
"""Builds the integrated report page (~/prototypes/relay-cloud-handoff/integrated.html) from the runs' results
(summarize.py) and the media (GIFs, screenshots) in ~/relay-builds/cloudhandoff-cloud/media. The prose is the
report's own text (REPORT below), kept beside the generator so a rerun only refreshes the numbers.

    report_page.py [--out ~/prototypes/relay-cloud-handoff/integrated.html]
"""
import argparse
import html
import json
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
MEDIA = Path.home() / "relay-builds/cloudhandoff-cloud/media"
RESULTS = Path.home() / "relay-builds/cloudhandoff-cloud/results"

CSS = """
:root { --bg: #f7f7f5; --fg: #1d1d1f; --muted: #6b6b70; --card: #ffffff; --line: #e3e3e0; --ok: #1f7a3a; --warn: #9a6400;
        --bad: #b3261e; --na: #6b6b70; --accent: #2457c5; }
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) { --bg: #141416; --fg: #ececef; --muted: #9a9aa2;
        --card: #1d1d21; --line: #2c2c32; --ok: #5cc47a; --warn: #e0b04a; --bad: #ef6b62; --na: #9a9aa2; --accent: #7ea2ff; } }
:root[data-theme="dark"] { --bg: #141416; --fg: #ececef; --muted: #9a9aa2; --card: #1d1d21; --line: #2c2c32; --ok: #5cc47a;
        --warn: #e0b04a; --bad: #ef6b62; --na: #9a9aa2; --accent: #7ea2ff; }
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 15px/1.55 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }
main { max-width: 1040px; margin: 0 auto; padding: 28px 16px 64px; }
h1 { font-size: 28px; margin: 0 0 4px; } h2 { font-size: 20px; margin: 36px 0 10px; } h3 { font-size: 16px; margin: 20px 0 6px; }
p, li { color: var(--fg); } .muted { color: var(--muted); }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 12px; padding: 16px 18px; margin: 12px 0; }
table { border-collapse: collapse; width: 100%; font-size: 14px; } th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid var(--line); vertical-align: top; }
th { color: var(--muted); font-weight: 600; } .num { text-align: right; font-variant-numeric: tabular-nums; }
.pass { color: var(--ok); font-weight: 600; } .guarded { color: var(--warn); font-weight: 600; } .fail { color: var(--bad); font-weight: 600; } .na { color: var(--na); }
.scroll { overflow-x: auto; } code { font: 13px ui-monospace, SFMono-Regular, Menlo, monospace; }
.gifs { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 16px; }
.gifs figure { margin: 0; } .gifs img { width: 100%; border-radius: 12px; border: 1px solid var(--line); background: #000; }
figcaption { font-size: 13px; color: var(--muted); margin-top: 6px; }
details summary { cursor: pointer; color: var(--accent); }
"""


def esc(s):
    return html.escape(str(s))


def outcome_cell(o):
    cls = {"pass": "pass", "guarded": "guarded", "fail": "fail"}.get(o, "na")
    return f'<span class="{cls}">{esc(o)}</span>'


def results_section(groups):
    rows = []
    for g in groups:
        c = g["counts"]
        rows.append(
            f"<tr><td>{esc(g['platform'])}</td><td>{esc(g['set'])}</td><td>{esc(g['dir'])}</td><td><code>{esc(g.get('build', ''))}</code></td><td class=num>{g['total']}</td>"
            f"<td class='num pass'>{c.get('pass', 0)}</td><td class='num guarded'>{c.get('guarded', 0)}</td>"
            f"<td class='num na'>{c.get('n/a', 0)}</td><td class='num fail'>{c.get('fail', 0)}</td>"
            f"<td class=num>{esc(g['median_hide_to_commit_s'] if g['median_hide_to_commit_s'] is not None else '-')}</td>"
            f"<td class=num>{esc(g['median_hide_to_cloud_result_s'] if g['median_hide_to_cloud_result_s'] is not None else '-')}</td></tr>")
    detail = []
    for g in groups:
        lines = "".join(f"<tr><td><code>{esc(r['case'])}</code></td><td>{outcome_cell(r['outcome'])}</td><td class=muted>{esc(r['detail'])}</td></tr>"
                        for r in g["rows"])
        detail.append(f"<details><summary>{esc(g['platform'])} · {esc(g['set'])} · {esc(g['dir'])}: every case</summary>"
                      f"<div class=scroll><table><tr><th>Case</th><th>Outcome</th><th>Detail</th></tr>{lines}</table></div></details>")
    return ("<div class='card scroll'><table><tr><th>Platform</th><th>Set</th><th>Direction</th><th>Build</th><th class=num>Cases</th>"
            "<th class=num>pass</th><th class=num>guarded</th><th class=num>n/a</th><th class=num>fail</th>"
            "<th class=num>hide→commit (median s)</th><th class=num>hide→cloud result (median s)</th></tr>" + "".join(rows) +
            "</table></div>" + "".join(detail))


def auto_section():
    """The auto-mode scenarios per platform (run_auto.py results)."""
    rows = []
    for plat, name in (("iOS", "auto-ios.json"), ("Android", "auto-android.json")):
        try:
            d = json.loads((RESULTS / name).read_text())
        except Exception:
            continue
        h = d.get("hide") or {}
        cyc = h.get("cycles") or []
        if cyc:
            commit = "/".join(str(c.get("hide_to_commit_s")) for c in cyc)
            cloud = "/".join(str(c.get("hide_to_cloud_result_s")) for c in cyc)
            back = "/".join(str(c.get("bring_back_s")) for c in cyc)
            rows.append((plat, "hide → cloud → back, 3 cycles", h.get("ok") == len(cyc) and not h.get("revoked_families"),
                         f"{h.get('ok')}/{len(cyc)} cycles; hide→commit {commit} s; hide→cloud result {cloud} s; Bring back {back} s; revoked families {h.get('revoked_families', 0)}"))
        p = d.get("peek") or {}
        if p:
            rows.append((plat, "hidden under 10 s (Notification Center, a quick switch)", p.get("runs_on") == "phone" and p.get("takeovers") == 0,
                         f"the step ran on the {p.get('runs_on')}; takeovers {p.get('takeovers')}"))
        t = d.get("toggles") or {}
        if t:
            rows.append((plat, "5 rapid hide/open toggles", t.get("takeovers") == 0, f"takeovers {t.get('takeovers')}; events {', '.join(t.get('events') or [])}"))
        k = d.get("kill") or {}
        if k:
            cs, pa = k.get("cloud_step") or {}, k.get("phone_after") or {}
            rows.append((plat, "Relay killed mid-task", cs.get("runs_on") == "cloud" and cs.get("ok") and pa.get("runs_on") == "phone" and pa.get("ok"),
                         f"next step in the {cs.get('runs_on')} (saw the phone's last write: {cs.get('saw_phone_write')}), {k.get('kill_to_cloud_result_s')} s after the kill; after the relaunch and Bring back: {pa.get('runs_on')}"))
        m = d.get("midstep") or {}
        if m:
            pa = m.get("phone_after") or {}
            rows.append((plat, "Bring back while a step runs in the cloud", m.get("wait_runs_on") == "cloud" and m.get("wait_ok") and pa.get("runs_on") == "phone",
                         f"the step finished in the cloud; Bring back {m.get('bring_back_s')} s; next step on the {pa.get('runs_on')}"))
        o = d.get("offline") or {}
        if o:
            af = o.get("after") or {}
            rows.append((plat, "offline at the hide (sync cut), edits on both sides", bool(af.get("phone_kept") and af.get("cloud_kept")),
                         f"committed {o.get('committed')}; the cloud wrote on the {(o.get('cloud_write') or {}).get('runs_on')}; after Bring back: the phone's offline edit kept {af.get('phone_kept')}, the cloud's kept {af.get('cloud_kept')}"))
    body = "".join(f"<tr><td>{esc(p)}</td><td>{esc(n)}</td><td>{outcome_cell('pass' if ok else 'fail')}</td><td class=muted>{esc(det)}</td></tr>" for p, n, ok, det in rows)
    return "<div class='card scroll'><table><tr><th>Platform</th><th>Scenario</th><th>Outcome</th><th>Detail</th></tr>" + body + "</table></div>"


def heads_section():
    """The branch heads, read from git when the page is built."""
    repos = [("iOS, plugin, service, Hermes", Path.home() / "Developer/relay-calls-integration/ios-cloudhandoff", "relay/cloud-handoff"),
             ("Android", Path.home() / "Developer/relay-android-wt/cloud-handoff", "relay-cloud-handoff"),
             ("Prototype and lab", Path.home() / "Developer/relay-cloud-handoff", None)]
    rows = []
    for name, path, branch in repos:
        try:
            line = subprocess.run(["git", "-C", str(path), "log", "-1", "--format=%h %s"], capture_output=True, text=True, check=True).stdout.strip()
            br = branch or subprocess.run(["git", "-C", str(path), "branch", "--show-current"], capture_output=True, text=True).stdout.strip()
        except Exception:
            continue
        h, _, subj = line.partition(" ")
        rows.append(f"<tr><td>{esc(name)}</td><td><code>{esc(br)}</code></td><td><code>{esc(h)}</code></td><td class=muted>{esc(subj[:110])}</td></tr>")
    return ("<div class='card scroll'><table><tr><th>Repo</th><th>Branch</th><th>Head</th><th>Last commit</th></tr>" + "".join(rows) +
            "</table><p class=muted>Local commits only; versions: plugin 0.16.0, Hermes plugin 0.24.0, skill 0.8.0.</p></div>")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(Path.home() / "prototypes/relay-cloud-handoff/integrated.html"))
    a = ap.parse_args()
    out = Path(a.out)
    (out.parent / "media/integrated").mkdir(parents=True, exist_ok=True)
    summary = RESULTS / "summary.json"
    subprocess.run([sys.executable, str(HERE / "summarize.py"), "--json", str(summary)], check=True, capture_output=True)
    groups = json.loads(summary.read_text())
    media = []
    for name, caption in [
        ("ios-hide-cloud-back.gif", "iOS (iPhone 17 simulator): a bot task runs, Relay is hidden, the phone commits, the cloud continues the task (the notification says so), Relay is opened, Bring back, the page is back with the cloud's change."),
        ("android-hide-cloud-back.gif", "Android (API 35 large-screen emulator, the final APK): the same, with the foreground service first and the commit at the end of its keep-awake run."),
        ("ios-settings-cloud.png", "iOS: Settings › Cloud browser (off by default; on here)."),
        ("and-settings-cloud.png", "Android: Settings › Cloud browser."),
    ]:
        src = MEDIA / name
        if src.exists():
            shutil.copy2(src, out.parent / "media/integrated" / name)
            media.append(f'<figure><img src="media/integrated/{esc(name)}" alt="{esc(caption)}" loading="lazy"><figcaption>{esc(caption)}</figcaption></figure>')
    report = (HERE / "report_body.html").read_text() if (HERE / "report_body.html").exists() else "<p>(report text missing)</p>"
    page = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Cloud hand-off: integrated</title><style>{CSS}</style></head><body><main>
<h1>Cloud browser hand-off: integrated into Relay</h1>
<p class="muted">Branches relay/cloud-handoff (iOS, plugin, service, Hermes) and relay-cloud-handoff (Android). The prototype's pages: <a href="index.html">results</a> · <a href="analysis.html">analysis</a>.</p>
<h2>Hide → cloud → back</h2><div class="gifs">{"".join(media)}</div>
{report}
<h2>Results (integrated stack, mmdev)</h2>
<p class="muted">pass: the cloud continued the bot's step and the phone saw the change after the take-back, with no refresh-token family revoked. guarded: the site stayed on the phone (refused by the signed-in check, a hand-back for the person, or not committable), as expected for that case. n/a: the phone itself cannot do it (no third-party cookies, no service worker in WKWebView), or the case's phone-side step during the hold has no device counterpart (the lease blocks it).</p>
<p class="muted">The lab's phone → cloud → phone set (41 cases, about 70 minutes a platform) ran on the builds named in its row; the fixes after them change the take-back, the give-back and closing paths, which every other set, run on the final builds, goes through. The service ran at <code>e9260fc62d</code> for the final sets. Cases rerun after a bed reset, an overloaded Mac or a test-case fix say so in their detail.</p>
{results_section(groups)}
<h2>Auto mode on the devices</h2>
<p class="muted">iOS: the iPhone 17 simulator, app build 3322130072 (the kill scenario after the plugin's stored code grant, 58a2415e6f, was deployed). Android: the API 35 emulator on 7533665f3 (the GIF is from that run), the offline scenario on 9e0cd84d7. The offline scenario cuts the phone's sync with a network proxy at the hide.</p>
{auto_section()}
<h2>Branch heads</h2>
{heads_section()}
</main></body></html>"""
    out.write_text(page)
    print(out)


if __name__ == "__main__":
    main()
