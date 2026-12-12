#!/usr/bin/env python3
"""Relay browser v2: one page that puts each simulator shot beside the lab's reference render (docs/relay-browser-v2.md,
"Acceptance per phase"). Copies the shots next to the page and links the lab's PNGs from ../screens/png.

    tools/relay-browser-v2-report.py --shots DIR --out ~/prototypes/relay-browser-lab/v2 --phase 1 [--checks DIR/after-checks.json]
"""
import argparse, html, json, os, shutil

ROWS = [
    ("dns-3-click", "rec-dns-3", "DNS: the agent taps «В корзину»",
     "The step's label beside the ring, the same words in the panel under the page; the page ends above the panel."),
    ("mfa-2-label", "rec-mfa-2", "МИД: the agent points at the code field",
     "Label beside the ring; the panel shows the step and «Виталик · Запись МИД · Минск · на телефоне»."),
    ("mfa-4-your-turn", "rec-mfa-4", "МИД: «Ваш ход»",
     "The hand-over in the panel under the page (no card over it): the request, «Готово» / «Не могу»; the field spotlit "
     "and scrolled above the panel; Confirm visible."),
    ("mfa-6-calendar", "rec-mfa-7", "МИД: the agent confirmed the code",
     "The calendar; the panel keeps the last step. (The done summary of rec-mfa-7 is Phase 2.)"),
    ("mfa-5-paused", "rec-mfa-5", "МИД: a tap on the page paused the agent",
     "«Страница у вас», «Виталик ждёт, пока вы не продолжите», «Продолжить»."),
    ("start", "start-relay-dark", "The Browser tile: the start page",
     "«Сейчас идёт», «Избранное», «Недавние»; no keyboard. (Chat links, ask chips, Apps and the bottom field are Phase 3.)"),
]

# Phase 2: the bottom bar, the full dock, the pointer and glow, the confirm question, the done panel.
ROWS2 = [
    ("dns-3-click", "rec-dns-3", "DNS: the agent taps «В корзину»",
     "The bottom bar ‹ · host · ⧉ · ⋯; the dock above it with the step list; the pointer and label at the button; the purple glow."),
    ("dns-6-confirm", "rec-dns-6", "DNS: «Перейти к оформлению?»",
     "The bot asks to allow one step: the site, the rows, «Что произойдёт», «Отклонить» / «Разрешить один раз»; the button ringed in purple."),
    ("mfa-4-your-turn", "rec-mfa-4", "МИД: «Ваш ход»", "Orange dock and glow, the field spotlit above the dock."),
    ("mfa-5-paused", "rec-mfa-5", "МИД: a tap paused the agent", "«Страница у вас · Продолжить»."),
    ("mfa-7-done", "rec-mfa-7", "МИД: the turn ended",
     "The done panel from the chat's progress post: «✓ 9 шагов · 4 мин», the bot's answer, «Закрыть» / «В чат»."),
    ("long-agent-collapsed", "rec-dns-2-collapsed", "Scrolled: the bar collapses",
     "The host capsule with the agent's dot; the dock stays above it."),
    ("menu", "rec-menu", "⋯ menu", "In the lab's order; «В избранное» is Relay's list."),
    ("start", "start-relay-dark", "The Browser tile: the start page", "With the bottom bar. (The full hub is Phase 3.)"),
]

# Phase 3: the tab overview, the island, the full Relay hub (lab | Phase 3).
ROWS3 = [
    ("rec-tabs", "rec-tabs", "⧉: the tab overview",
     "«Задачи агента» (needs-you first, orange; the page it was opened from, blue), «Фоновые», «Ваши»; «Стоп», «+», «Готово»; the expanded island over it."),
    ("rec-mfa-3", "rec-mfa-3", "The island: needs you",
     "Expanded under the status bar: «Нужны вы · Запись МИД · Минск», the message, «Открыть»; clear of the back button."),
    ("rec-dns-4", "rec-dns-4", "The island: the agent works", "Compact over the chat: the avatar with a spinner and the step's icon."),
    ("st-bg-island", "st-bg-island", "The island: background tabs only", "«🌐 ▶2»."),
    ("start-relay-dark", "start-relay-dark", "The Relay hub (dark)",
     "«Сейчас идёт» (needs-you first), «Избранное» + «Изменить», «Из ваших чатов», «Попросить …», «Приложения»."),
    ("start-relay-light", "start-relay-light", "The Relay hub (light)", ""),
    ("start-relay-typing", "start-relay-typing", "Typing in the bottom field",
     "«Сайты», «Попросить … · dns-shop.ru», «Из ваших чатов», «Поиск»."),
    ("start-relay-ask", "start-relay-dark", "A chip: the bot's chat with the request typed in (not sent)", ""),
]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--shots", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--phase", default="1")
    p.add_argument("--checks", default="")
    a = p.parse_args()
    os.makedirs(os.path.join(a.out, "shots"), exist_ok=True)
    for name in os.listdir(a.shots):
        if name.endswith(".png"):
            shutil.copy2(os.path.join(a.shots, name), os.path.join(a.out, "shots", name))
    checks = []
    if a.checks and os.path.exists(a.checks):
        checks = json.load(open(a.checks))
    rows = []
    for shot, ref, title, note in ({"2": ROWS2, "3": ROWS3}.get(a.phase, ROWS)):
        cells = [f'<figure><img src="../screens/png/{ref}.png" loading="lazy"><figcaption>Lab · {ref}</figcaption></figure>']
        for label in {"2": ("after", "p2"), "3": ("p3",)}.get(a.phase, ("before", "after")):
            path = f"shots/{label}-{shot}.png"
            if os.path.exists(os.path.join(a.out, path)):
                cells.append(f'<figure><img src="{path}" loading="lazy"><figcaption>{ {"p2": "Phase 2", "p3": "Phase 3", "after": "Phase 1 (released)"}.get(label, label.capitalize()) if a.phase in ("2", "3") else label.capitalize()} (simulator)</figcaption></figure>')
            else:
                cells.append(f'<figure class="missing"><div>no {label} shot</div><figcaption>{label.capitalize()}</figcaption></figure>')
        rows.append(f'<section><h2>{html.escape(title)}</h2><p>{html.escape(note)}</p><div class="row">{"".join(cells)}</div></section>')
    check_html = "".join(f'<li class="{"ok" if c["ok"] else "fail"}">{"✓" if c["ok"] else "✗"} {html.escape(c["name"])}</li>' for c in checks)
    page = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Relay Browser v2 Phase {a.phase}</title>
<style>
:root{{--bg:#fff;--fg:#1b1b1f;--muted:#666;--card:#f3f3f6;--ok:#1a7f37;--fail:#c62828}}
@media (prefers-color-scheme:dark){{:root{{--bg:#111114;--fg:#ececf1;--muted:#9a9aa5;--card:#1c1c22;--ok:#4cc26a;--fail:#ff6b6b}}}}
body{{margin:0;background:var(--bg);color:var(--fg);font:15px/1.45 -apple-system,system-ui,sans-serif}}
main{{max-width:1180px;margin:0 auto;padding:24px 16px}}
h1{{font-size:24px;margin:0 0 6px}} h2{{font-size:18px;margin:28px 0 4px}} p{{color:var(--muted);margin:0 0 12px}}
.row{{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:12px}}
figure{{margin:0;background:var(--card);border-radius:14px;padding:8px}} img{{width:100%;border-radius:10px;display:block}}
figcaption{{font-size:12px;color:var(--muted);margin-top:6px;text-align:center}}
.missing div{{aspect-ratio:402/874;display:flex;align-items:center;justify-content:center;color:var(--muted)}}
ul{{padding-left:18px}} li.ok{{color:var(--ok)}} li.fail{{color:var(--fail)}}
@media (max-width:640px){{.row{{grid-template-columns:1fr}}}}
</style></head><body><main>
<h1>Relay browser v2 · Phase {a.phase} on iOS</h1>
<p>The lab's recommended screens beside the released build before this phase and this phase, on the iOS simulator
against local stand-ins of the sites.</p>
{''.join(rows)}
<h2>Scripted checks</h2><ul>{check_html or '<li>none recorded</li>'}</ul>
</main></body></html>"""
    with open(os.path.join(a.out, f"phase{a.phase}.html"), "w") as f:
        f.write(page)
    print(os.path.join(a.out, f"phase{a.phase}.html"))


if __name__ == "__main__":
    main()
