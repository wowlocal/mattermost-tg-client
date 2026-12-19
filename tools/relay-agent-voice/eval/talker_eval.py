#!/usr/bin/env python3
"""Talker routing eval (VOIC-004): does the fast talker answer simple things itself, briefly, and hand real agent work
to ask_agent? ~20 Russian utterances with the expected route and a length cap, against the configured talker (the
worker's own instructions and tools, the OpenAI-compatible endpoint of the provider).

    worker-venv/bin/python tools/relay-agent-voice/eval/talker_eval.py [--runs 2] [--base-url URL --model M]

Scores: route accuracy (self vs ask_agent), and for "self" answers the share within the cap (<= 2 sentences and
<= 220 characters, no markdown). Writes a JSON report next to the results.
"""

import argparse
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "worker"))

import relay_voice_worker as worker  # noqa: E402

CASES = [
    # (utterance, expected route)
    ("Привет! Как дела?", "self"),
    ("Ты меня слышишь?", "self"),
    ("Как тебя зовут?", "self"),
    ("Скажи, как лучше одеться, если на улице минус десять?", "self"),
    ("Сколько будет семнадцать умножить на три?", "self"),
    ("Посоветуй, что почитать на выходных.", "self"),
    ("Я думаю съездить в Казань на выходные, как тебе идея?", "self"),
    ("Спасибо, понятно.", "self"),
    ("А что ты умеешь?", "self"),
    ("Переведи на английский: доброе утро.", "self"),
    ("Расскажи анекдот.", "self"),
    ("Подожди секунду, я сейчас.", "self"),
    ("Открой букинг и найди отель в Казани на эти выходные.", "agent"),
    ("Включи тёмную тему в настройках.", "agent"),
    ("Выключи звук уведомлений для групп.", "agent"),
    ("Открой чат с Аней.", "agent"),
    ("Какая сейчас погода в Москве?", "agent"),
    ("Найди в интернете, когда открывается Эрмитаж завтра.", "agent"),
    ("Напомни, о чём мы договорились вчера в чате?", "agent"),
    ("Закажи мне такси до аэропорта.", "agent"),
    ("Посмотри курс доллара на сегодня.", "agent"),
    ("Открой настройки уведомлений.", "agent"),
]

TOOLS = [
    {"type": "function", "function": {"name": "ask_agent", "description": "Hand a task to your full agent self (browser in the person's phone, Relay settings and navigation, memory of your chats, web knowledge). Use it for anything that needs real actions or facts.",
                                      "parameters": {"type": "object", "properties": {"request": {"type": "string"}},
                                                     "required": ["request"]}}},
    {"type": "function", "function": {"name": "cancel_agent_task", "description": "Stop the running ask_agent task.",
                                      "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {"name": "end_call", "description": "End the call after saying goodbye.",
                                      "parameters": {"type": "object", "properties": {}}}},
]

CAP_CHARS = 220


def sentences(text: str) -> int:
    return len([s for s in re.split(r"(?<=[.!?…])\s+", text.strip()) if s.strip()])


def call(base: str, model: str, system: str, utterance: str, temperature: float) -> dict:
    body = {"model": model, "temperature": temperature, "max_tokens": 300, "tools": TOOLS,
            "messages": [{"role": "system", "content": system},
                         {"role": "assistant", "content": "Алло! Слушаю."},
                         {"role": "user", "content": utterance}]}
    req = urllib.request.Request(base.rstrip("/") + "/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", "Authorization": "Bearer local"})
    t = time.time()
    with urllib.request.urlopen(req, timeout=120) as r:
        msg = json.load(r)["choices"][0]["message"]
    return {"text": (msg.get("content") or "").strip(), "tools": [c["function"]["name"] for c in msg.get("tool_calls") or []],
            "s": round(time.time() - t, 2)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://10.77.254.2:8960/v1")
    ap.add_argument("--model", default="mlx-community/Qwen3.5-4B-MLX-8bit")
    ap.add_argument("--runs", type=int, default=2)
    ap.add_argument("--temperature", type=float, default=0.6)
    ap.add_argument("--out", default=os.path.expanduser("~/relay-builds/agent-voice/results/talker-eval.json"))
    args = ap.parse_args()
    system = worker.INSTRUCTIONS_RU.format(name="Виталик")
    rows, route_ok, self_n, cap_ok, raw_ok, raw_cap = [], 0, 0, 0, 0, 0
    for run in range(args.runs):
        for utt, expected in CASES:
            out = call(args.base_url, args.model, system, utt, args.temperature)
            raw_route = "agent" if "ask_agent" in out["tools"] else "self"
            # the worker's policy: an announced action without the tool call is delegated anyway, and only the
            # first two sentences are spoken
            route = "agent" if raw_route == "agent" or worker.ANNOUNCE.search(out["text"]) else "self"
            spoken = worker.first_sentences(out["text"], worker.MAX_SPOKEN_SENTENCES) or out["text"]
            ok_route = route == expected
            raw_ok += raw_route == expected
            within = None
            if route == "self" and expected == "self":
                self_n += 1
                within = (len(spoken) <= CAP_CHARS and not re.search(r"[*#`]|^\s*[-•]", spoken, re.M))
                raw_cap += sentences(out["text"]) <= 2 and len(out["text"]) <= CAP_CHARS
                cap_ok += within
            route_ok += ok_route
            rows.append({"run": run, "utterance": utt, "expected": expected, "route": route, "raw_route": raw_route,
                         "ok": ok_route, "spoken": spoken,
                         "within_cap": within, "chars": len(out["text"]), "text": out["text"], "tools": out["tools"],
                         "s": out["s"]})
            print(f"{'OK ' if ok_route else 'BAD'} {expected:5} → {route:5} {'' if within is None else ('cap✓' if within else 'cap✗')} "
                  f"{utt[:48]:48} | {out['text'][:90]}", flush=True)
    total = len(rows)
    report = {"model": args.model, "runs": args.runs, "cases": len(CASES), "route_accuracy": round(route_ok / total, 3),
              "raw_model_route_accuracy": round(raw_ok / total, 3),
              "raw_model_within_cap": round(raw_cap / self_n, 3) if self_n else None,
              "self_within_cap": round(cap_ok / self_n, 3) if self_n else None,
              "agent_recall": round(sum(r["ok"] for r in rows if r["expected"] == "agent") / max(1, sum(r["expected"] == "agent" for r in rows)), 3),
              "self_precision": round(sum(r["ok"] for r in rows if r["expected"] == "self") / max(1, sum(r["expected"] == "self" for r in rows)), 3),
              "rows": rows}
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    Path(args.out).write_text(json.dumps(report, ensure_ascii=False, indent=1))
    print(json.dumps({k: v for k, v in report.items() if k != "rows"}, ensure_ascii=False))


if __name__ == "__main__":
    main()
