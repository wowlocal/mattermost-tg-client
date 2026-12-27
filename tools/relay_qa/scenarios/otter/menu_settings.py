"""OTTER-F6: long-press the otter → Telegram's context menu «Спросить про этот экран», «Скрыть выдру», «Настройки» → tap
outside → nothing changed → long-press → «Настройки» → Settings ▸ … ▸ Агент with «Плавающая выдра» on."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, expect, menu_open, otter, reset, to_root  # noqa: E402

META = {"id": "otter/menu-settings", "title": "The otter's long-press menu; Settings opens the otter's row",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F6"], "tags": ["otter"], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F6", "the menu, dismissed, then Settings")
    menu_open(q)
    # The rows' first words: at AX-XL Telegram's menu wraps «Спросить про / этот экран» onto two lines.
    for en, ru in (("Ask About", "Спросить про"), ("Hide", "Скрыть"), ("Settings", "Настройки")):
        q.see(q.L(en, ru), ocr="only", timeout=3)
    q.shot("menu")
    q.tap_xy(q.screen_w * 0.25, q.screen_h * 0.5, "outside the menu (its dimmed background)")
    time.sleep(1.0)
    q.not_see(q.L("Hide Otter", "Скрыть выдру"), ocr="only", timeout=2)
    otter(q)
    menu_open(q)
    q.tap_text(q.L("Settings", "Настройки"), above=q.screen_h - 140)
    time.sleep(1.6)
    q.see(q.L("Floating Otter", "Плавающая выдра"), timeout=5)
    switch = q.find(q.L("Floating Otter", "Плавающая выдра"), type="Switch") or q.find(q.L("Floating Otter", "Плавающая выдра"))
    expect(q, bool(switch) and (switch[0].value or "") in ("1", "on", "On", "true", "Включено", "Вкл"), "«Плавающая выдра» is not on (%r)" % (switch[0].value if switch else None))
    q.shot("agent-settings")
    q.back()
    time.sleep(1.0)
    to_root(q, "chats")
