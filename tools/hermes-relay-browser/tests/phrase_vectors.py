"""Shared wording vectors (docs/relay-browser-v2.md, D2): what the chat's progress line says for a browser command, as
``progress.phrase`` computes it. Relay's dock, cursor label and chip say the same through a copy of the browser
templates (iOS ``RelayBrowserKit/AgentStepPhrase.swift``; later Android). The JSON is generated from this module and
checked by ``test_phrase_vectors.py`` here and by the Swift suite there, so the copies cannot drift.

    python3 tests/phrase_vectors.py --write    # regenerate after changing progress.py's browser wording
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from relay_browser import progress  # noqa: E402

VECTORS = Path(__file__).resolve().parents[3] / "submodules/RelayBrowserKit/Tests/RelayBrowserKitTests/Resources/phrase_vectors.json"

# (tool, args, the label of index 5 in the latest observation, the page title). The device gets the same facts as
# (action, label, value, title).
CASES = [
    ("client_browser_open", {"url": "https://www.dns-shop.ru/search/?q=rtx"}, "", ""),
    ("client_browser_open", {"url": "zapis.mfa.gov.by"}, "", ""),
    ("client_browser_open", {"url": "https://www.m.example.com/x"}, "", ""),
    ("client_browser_open", {}, "", ""),
    ("client_browser_snapshot", {}, "", ""),
    ("client_browser_snapshot", {}, "", "Корзина — DNS"),
    ("client_browser_click", {"index": 5}, "В корзину", ""),
    ("client_browser_click", {"index": 5}, "«Купить» за 2 985 ₽", ""),
    ("client_browser_click", {"index": 5}, "", ""),
    ("client_browser_click", {"index": 5}, "Очень длинная надпись на кнопке, которая не помещается в одну строку дока", ""),
    ("client_browser_tap_at", {"x": 10, "y": 20}, "", ""),
    ("client_browser_hover", {"index": 5}, "Каталог", ""),
    ("client_browser_hover", {"index": 5}, "", ""),
    ("client_browser_type", {"index": 5, "text": "RTX 5070"}, "Поиск по сайту", ""),
    ("client_browser_type", {"index": 5, "text": "hunter2"}, "Password", ""),
    ("client_browser_type", {"index": 5, "text": "355469"}, "Enter the code from the image", ""),
    ("client_browser_type", {"index": 5, "text": "x"}, "", ""),
    ("client_browser_type", {"index": 5, "text": "a" * 61}, "Comment", ""),
    ("client_browser_select", {"index": 5, "value": "1500 TL"}, "Номинал", ""),
    ("client_browser_select", {"index": 5}, "Номинал", ""),
    ("client_browser_scroll", {"direction": "down"}, "", ""),
    ("client_browser_press", {"key": "Escape"}, "", ""),
    ("client_browser_press", {}, "", ""),
    ("client_browser_back", {}, "", ""),
    ("client_browser_extract", {}, "", "Отклики · заказ № 96766999"),
    ("client_browser_page_text", {}, "", ""),
    ("client_browser_screenshot", {}, "", ""),
    ("client_browser_hand_over", {"message": "Введи код с картинки и нажми Confirm"}, "", ""),
    ("client_browser_hand_over", {}, "", ""),
    ("client_browser_close", {}, "", ""),
    ("client_browser_eval", {"purpose": "нужен ли код с картинки", "code": "1"}, "", ""),
    ("client_browser_eval", {"code": "1"}, "", ""),
    ("client_browser_console", {}, "", ""),
]


def device_value(tool: str, args: dict) -> str:
    for key in ("url", "text", "value", "key", "message", "purpose"):
        if key in args:
            return str(args[key])
    return ""


def vectors() -> list[dict]:
    out = []
    for tool, args, label, title in CASES:
        for lang in ("ru", "en"):
            icon, text, quiet = progress.phrase(tool, args, lang, {5: label} if label else {}, title)
            out.append({
                "tool": tool, "args": args, "lang": lang,
                "device": {"action": tool[len("client_browser_"):], "label": label, "value": device_value(tool, args),
                           "title": title},
                "expect": {"icon": icon, "text": text, "quiet": quiet},
            })
    return out


def render() -> str:
    return json.dumps(vectors(), ensure_ascii=False, indent=1, sort_keys=True) + "\n"


if __name__ == "__main__":
    if "--write" in sys.argv:
        VECTORS.parent.mkdir(parents=True, exist_ok=True)
        VECTORS.write_text(render(), encoding="utf-8")
        print(f"wrote {len(vectors())} vectors to {VECTORS}")
    else:
        sys.stdout.write(render())
