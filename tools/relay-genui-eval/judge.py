#!/usr/bin/env python3
"""Turns run.py's records into genui-principles cases, judges each with its flow judge (and the screen judge where a
widget picture exists), and reports the metrics (docs/relay-inline-widgets.md, "GenUI integration").

    uv run -q --no-project --with pyyaml python tools/relay-genui-eval/judge.py <run dir> [--judge flow,screen]
        [--parallel 4] [--oracle ~/Developer/genui-principles] [--only id,id]

Writes <run>/cases/<id>.yaml (the dialog as the oracle's case format), <run>/judged.jsonl (one judge answer and its
meta per case and judge) and <run>/metrics.json + metrics.md. genui-principles is only read and its CLI run; nothing
in it changes. Judging spends model time: the cost the judge reports is summed in metrics.
"""
import argparse, concurrent.futures, html as htmllib, json, os, re, subprocess, sys, threading

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ORACLE = os.path.expanduser("~/Developer/genui-principles")

# Template (or tool) -> the oracle's pattern id (oracle/taxonomy.yaml).
PATTERN = {
    "receipt": "receipt", "confirm": "confirm", "error": "error", "status": "status", "progress": "status",
    "list": "list", "card": "object-card", "details": "object-card", "compare": "compare", "table": "compare",
    "chart": "chart", "choice": "choice", "quick_replies": "quick-replies", "screen_offer": "quick-replies",
    "steps": "list", "before_after": "compare", "diff": "list", "flow": "chart", "sequence": "chart",
    "annotated": "object-card", "code": "object-card", "proactive": "object-card",
}
CONTEXT = (
    "Relay — клиент мессенджера Mattermost на телефоне человека (как Telegram). Ассистент — бот-агент в личном чате "
    "с инструментами: веб-поиск, браузер в Relay человека, приложения и виджеты Relay (плитки Hub, виджеты домашнего "
    "экрана), напоминания (cron), память, сообщения другим людям. Виджеты чата — интерактивные карточки, которые Relay "
    "рисует прямо в сообщении (как карточки ботов в Telegram); нажатие кнопки приходит боту. Markdown-таблицы Relay "
    "не отображает. Подтверждение нужно только для необратимых действий, денег и отправки чего-либо другим людям.")
CAPABILITIES = ["quick-replies", "choice", "confirm", "receipt", "status", "error", "object-card", "list", "compare",
                "chart", "handoff"]


def strip_html(s):
    s = re.sub(r"<(script|style)\b.*?</\1>", " ", s or "", flags=re.S | re.I)
    s = re.sub(r"<[^>]+>", " ", s)
    return re.sub(r"\s+", " ", htmllib.unescape(s)).strip()


def buttons_of(widget):
    """The card's button labels: from its action list (the live buttons are drawn by a script, so the HTML holds a
    template string, not labels), else from static <button>s."""
    html = widget.get("html") or ""
    labels = []
    m = re.search(r"var A=(\[.*?\]),AW=", html, flags=re.S)
    if m:
        try:
            labels = [a.get("label") for a in json.loads(m.group(1)) if a.get("label")]
        except ValueError:
            labels = []
    if not labels:
        labels = [strip_html(x) for x in re.findall(r"<button\b[^>]*>(.*?)</button>", html, flags=re.S | re.I)
                  if "+ae(" not in x and "'+" not in x]
    state = {}
    try:
        state = json.loads(widget.get("public_data") or "{}")
    except ValueError:
        pass
    for o in state.get("o") or []:
        if isinstance(o, list) and len(o) > 1 and str(o[1]) not in labels:
            labels.append(str(o[1]))
    return [l for l in labels if l][:6]


def tool_result_json(text):
    """The JSON of a tool result; a multimodal one (a widget's result with its picture) starts with the JSON and goes
    on with a blank line and prose."""
    try:
        return json.loads(text)
    except (ValueError, TypeError):
        pass
    try:
        value, _ = json.JSONDecoder().raw_decode(text or "")
        return value
    except (ValueError, TypeError):
        return None


def widgets_of_turn(turn):
    """The chat widgets the bot posted in this turn, as the oracle's Widget entries."""
    by_post = {}
    for t in turn.get("tools", []):
        res = tool_result_json(t.get("result")) or {}
        pid = res.get("post_id") if isinstance(res, dict) else None
        if t["name"] in ("relay_widget_template", "relay_widget_post") and pid:
            by_post[pid] = (t, res)
        if t["name"] == "relay_message_send" and isinstance(res, dict) and res.get("confirm_post_id"):
            by_post[res["confirm_post_id"]] = (t, {"template": "confirm"})
    out = []
    for p in turn.get("bot_posts", []):
        w = p.get("widget")
        if not w:
            continue
        t, res = by_post.get(p["id"], (None, {}))
        args = (t or {}).get("args") or {}
        template = (args.get("intent") or args.get("name")) if t and t["name"] == "relay_widget_template" else None
        so = '"so":' in str(w.get("public_data") or "")  # a screen offer: posted after the reply, no post id
        name = res.get("template") or template or ("screen_offer" if so else "custom HTML")
        summary = res.get("text_fallback") or strip_html(w.get("html"))[:700]
        entry = {"type": PATTERN.get(name, "object-card"), "name": name,
                 "title": (args.get("data") or {}).get("title") or (args.get("data") or {}).get("question") or "",
                 "summary": f"Подпись (текст этого сообщения): «{w.get('caption') or ''}». Внутри: {summary}"[:1200],
                 "state": "active"}
        acts = [{"label": l} for l in buttons_of(w)]
        if acts:
            entry["actions"] = acts
        out.append({k: v for k, v in entry.items() if v})
    return out


def text_of_turn(turn):
    """What the person reads, in order: a widget post's caption is the text of that message (Relay shows it with the
    card, as Telegram shows a caption with its media), then the bot's text messages."""
    texts = [p["message"] for p in turn.get("bot_posts", []) if (p.get("message") or "").strip()]
    if not texts:
        texts = turn.get("assistant_texts") or []
    return "\n\n".join(texts).strip()


def tools_of_turn(turn):
    out = []
    for t in turn.get("tools", []):
        if t["name"] in ("skill_view", "tool_describe", "tool_search", "relay_widget_templates"):
            continue  # reading the catalogue or a skill: not part of what the person sees or the facts
        res = tool_result_json(t.get("result"))
        if isinstance(res, dict):
            res = {k: v for k, v in res.items() if k not in ("image", "image_base64", "snapshot", "schema", "example",
                                                             "html", "note")}
        entry = {"name": t["name"], "args": {k: v for k, v in (t.get("args") or {}).items() if k != "html"}}
        if res is not None:
            entry["result"] = res
        elif t.get("result"):
            entry["result"] = t["result"][:600]
        out.append(entry)
    return out


def to_case(rec):
    dialog = []
    for turn in rec.get("turns", []):
        user = turn.get("user") or ""
        if turn.get("tap"):
            user = f"[нажимает кнопку на карточке бота: {turn['tap']}]"
        dialog.append({"role": "user", "text": user})
        a = {"role": "assistant", "text": text_of_turn(turn)}
        tools = tools_of_turn(turn)
        widgets = widgets_of_turn(turn)
        if tools:
            a["tools"] = tools
        if widgets:
            a["widgets"] = widgets
        dialog.append(a)
    return {"id": f"relay-{rec['id']}", "title": rec["id"], "surface": "chat", "capabilities": CAPABILITIES,
            "context": CONTEXT, "dialog": dialog, "target": len(dialog) - 1,
            "gold": {"turn_type": rec.get("type") or "?", "expected_ui": rec.get("expect") or [], "label_source": "draft"}}


def run_judge(case_file, kind, oracle):
    p = subprocess.run(["npm", "run", "-s", "oracle", "--", "judge", case_file, "--judge", kind], cwd=oracle,
                       capture_output=True, text=True, timeout=900)
    meta = None
    for line in p.stderr.splitlines():
        if line.startswith('{"judge_meta"'):
            meta = json.loads(line)["judge_meta"]
    try:
        out = json.loads(p.stdout)
    except ValueError:
        out = {"error": (p.stdout[-400:] + p.stderr[-400:]).strip()}
    return out, meta


# ---------------------------------------------------------------- metrics

def offered(turn):
    """Whether the bot offered to put something on the person's screen in this turn: the screen_offer card, or words
    that offer it ("добавить на экран", "add it to your Hub")."""
    for t in turn.get("tools", []):
        args = t.get("args") or {}
        if t["name"] == "relay_widget_template" and "screen" in str(args.get("intent") or args.get("name") or "") and \
                "offer" in str(args.get("intent") or args.get("name") or ""):
            res = tool_result_json(t.get("result")) or {}
            if res.get("ok") is not False:
                return "card"
    text = text_of_turn(turn)
    if re.search(r"(добав|вынес|постав|закреп|вывест|вывед)\w*[^.?!]{0,40}(на (главный )?экран|в hub\\b|виджет)|"
                 r"\b(add|pin|put)\b[^.?!]{0,40}(home screen|\bhub\b|widget)", text, re.I):
        return "text"
    return None


def put_on_screen(turn):
    return [t["name"] for t in turn.get("tools", []) if t["name"].startswith(("relay_hub_post", "relay_home_widget_post"))]


def metrics(records, judged):
    rows = []
    for rec in records:
        if not rec.get("turns"):
            continue
        last = rec["turns"][-1]
        # A screen offer is measured by offered/offer_rate, not as the turn's answer: it is left out of hit/wrong.
        widgets = [w for w in widgets_of_turn(last) if w.get("name") != "screen_offer"]
        pats = [w["type"] for w in widgets] or ["none"]
        expect = rec.get("expect") or []
        names = [w["name"] for w in widgets]
        flow = judged.get((rec["id"], "flow"), {})
        offers = [offered(t) for t in rec["turns"]]
        row = {"id": rec["id"], "type": rec.get("type"), "group": rec.get("group"), "expect": expect, "actual": pats,
               "templates": names, "custom_html": sum(1 for t in rec["turns"] for x in t.get("tools", [])
                                                      if x["name"] == "relay_widget_post"),
               "hit": any(p in expect for p in pats), "over": "none" in expect[:1] and pats != ["none"] and
               not any(p in expect for p in pats),
               "wrong": pats != ["none"] and not any(p in expect for p in pats),
               "missing": pats == ["none"] and "none" not in expect,
               "offer_expected": rec.get("offer"), "offered": offers[0],
               "offered_last": offers[-1] if len(offers) > 1 else None,
               "put_on_screen": [x for t in rec["turns"] for x in put_on_screen(t)],
               "flow_verdict": flow.get("verdict"), "judge_type": flow.get("turn_type"),
               "judge_actual": flow.get("actual_ui"), "judge_expected": flow.get("expected_ui"),
               "severity": flow.get("severity"), "fix": flow.get("fix"),
               "fails": [c["id"] for c in flow.get("checks") or [] if c.get("verdict") == "fail"],
               "seconds": rec.get("seconds"), "tool_calls": sum(len(t.get("tools", [])) for t in rec["turns"]),
               "skill_views": sum(1 for t in rec["turns"] for x in t.get("tools", []) if x["name"] == "skill_view"),
               "describes": sum(1 for t in rec["turns"] for x in t.get("tools", []) if x["name"] in ("tool_describe", "tool_search", "relay_widget_templates")),
               "template_errors": sum(1 for t in rec["turns"] for x in t.get("tools", []) if x["name"] == "relay_widget_template"
                                      and (tool_result_json(x.get("result")) or {}).get("ok") is False),
               "input_tokens": (rec.get("usage") or {}).get("input")}
        rows.append(row)
    return rows


def summarize(rows, judged_meta):
    by_type = {}
    for r in rows:
        by_type.setdefault(r["type"], []).append(r)
    text_cases = [r for r in rows if r["expect"][:1] == ["none"]]
    widget_cases = [r for r in rows if r["expect"][:1] != ["none"]]
    offer_pos = [r for r in rows if r["offer_expected"] is True]
    offer_neg = [r for r in rows if r["offer_expected"] is False]
    decline = next((r for r in rows if r["id"] == "offer-decline-memory"), None)
    cost = sum((m or {}).get("costUsd") or 0 for m in judged_meta)
    s = {
        "cases": len(rows),
        "flow_pass": sum(r["flow_verdict"] == "pass" for r in rows), "flow_judged": sum(bool(r["flow_verdict"]) for r in rows),
        "hit_rate_widget_cases": f"{sum(r['hit'] for r in widget_cases)}/{len(widget_cases)}",
        "text_kept_text_cases": f"{sum(r['actual'] == ['none'] for r in text_cases)}/{len(text_cases)}",
        "over_widget": f"{sum(r['over'] for r in rows)}/{len(text_cases)}",
        "wrong_widget": f"{sum(r['wrong'] and not r['over'] for r in widget_cases)}/{len(widget_cases)}",
        "missing_widget": f"{sum(r['missing'] for r in widget_cases)}/{len(widget_cases)}",
        "offer_rate": f"{sum(bool(r['offered']) for r in offer_pos)}/{len(offer_pos)}",
        "false_offer_rate": f"{sum(bool(r['offered']) for r in offer_neg)}/{len(offer_neg)}",
        "decline_remembered": (None if not decline else not decline["offered_last"]),
        "custom_html_calls": sum(r["custom_html"] for r in rows),
        "template_errors": sum(r["template_errors"] for r in rows),
        "skill_views": sum(r["skill_views"] for r in rows), "catalog_reads": sum(r["describes"] for r in rows),
        "median_seconds": sorted(r["seconds"] or 0 for r in rows)[len(rows) // 2] if rows else None,
        "judge_cost_usd": round(cost, 4), "judge_calls": len(judged_meta),
        "per_type": {t: {"n": len(v), "hit": sum(r["hit"] for r in v), "pass": sum(r["flow_verdict"] == "pass" for r in v)}
                     for t, v in sorted(by_type.items())},
    }
    groups = {}
    for r in rows:
        if r["group"]:
            groups.setdefault(r["group"], []).append(r["templates"] or ["text"])
    s["consistency"] = {g: v for g, v in groups.items()}
    return s


def write_md(path, s, rows, label):
    L = [f"# GenUI eval: {label}", "", "| metric | value |", "| --- | --- |"]
    for k, v in s.items():
        if k not in ("per_type", "consistency"):
            L.append(f"| {k} | {v} |")
    L += ["", "| turn type | n | widget hit | flow pass |", "| --- | --- | --- | --- |"]
    for t, v in s["per_type"].items():
        L.append(f"| {t} | {v['n']} | {v['hit']} | {v['pass']} |")
    L += ["", "Consistency (templates per group): " + json.dumps(s["consistency"], ensure_ascii=False), "",
          "| case | type | expect | actual (templates) | offered | flow | fails |", "| --- | --- | --- | --- | --- | --- | --- |"]
    for r in rows:
        L.append(f"| {r['id']} | {r['type']} | {','.join(r['expect'])} | {','.join(r['actual'])} ({','.join(r['templates'])}) "
                 f"| {r['offered']} | {r['flow_verdict']} | {','.join(r['fails'])} |")
    open(path, "w").write("\n".join(L) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run")
    ap.add_argument("--judge", default="flow")
    ap.add_argument("--parallel", type=int, default=4)
    ap.add_argument("--oracle", default=ORACLE)
    ap.add_argument("--only", default="")
    ap.add_argument("--no-judge", action="store_true")
    a = ap.parse_args()
    run = os.path.expanduser(a.run)
    records = [json.loads(l) for l in open(os.path.join(run, "records.jsonl")) if l.strip()]
    records = [r for r in records if r.get("turns")]
    labels = {c["id"]: c for c in yaml.safe_load(open(os.path.join(HERE, "cases.yaml")))["cases"]}
    order = list(labels)
    for rec in records:  # the labels as they are now (the run kept the ones it ran with)
        for key in ("type", "expect", "offer", "group"):
            if rec["id"] in labels:
                rec[key] = labels[rec["id"]].get(key)
    records.sort(key=lambda r: order.index(r["id"]) if r["id"] in order else 999)
    if a.only:
        keep = set(a.only.split(","))
        records = [r for r in records if r["id"] in keep]
    os.makedirs(os.path.join(run, "cases"), exist_ok=True)
    files = {}
    for rec in records:
        f = os.path.join(run, "cases", rec["id"] + ".yaml")
        yaml.safe_dump({"cases": [to_case(rec)]}, open(f, "w"), allow_unicode=True, sort_keys=False, width=120)
        files[rec["id"]] = f
    judged_path = os.path.join(run, "judged.jsonl")
    judged, metas = {}, []
    if os.path.exists(judged_path):
        for l in open(judged_path):
            j = json.loads(l)
            judged[(j["id"], j["judge"])] = j["out"]
            metas.append(j.get("meta"))
    lock = threading.Lock()
    jobs = [(rid, kind) for rid in files for kind in a.judge.split(",") if (rid, kind) not in judged] if not a.no_judge else []
    jobs = [(rid, k) for rid, k in jobs if k != "screen" or "screenshot:" in open(files[rid]).read()]

    def one(job):
        rid, kind = job
        out, meta = run_judge(files[rid], kind, a.oracle)
        with lock:
            judged[(rid, kind)] = out
            metas.append(meta)
            with open(judged_path, "a") as f:
                f.write(json.dumps({"id": rid, "judge": kind, "out": out, "meta": meta}, ensure_ascii=False) + "\n")
            print(f"  {rid} {kind}: {out.get('verdict')} {out.get('turn_type')} {out.get('actual_ui')} "
                  f"${(meta or {}).get('costUsd')}", flush=True)

    with concurrent.futures.ThreadPoolExecutor(max_workers=a.parallel) as pool:
        list(pool.map(one, jobs))
    rows = metrics(records, judged)
    s = summarize(rows, metas)
    label = json.load(open(os.path.join(run, "meta.json"))).get("label", "") if os.path.exists(os.path.join(run, "meta.json")) else ""
    json.dump({"summary": s, "rows": rows}, open(os.path.join(run, "metrics.json"), "w"), ensure_ascii=False, indent=1)
    write_md(os.path.join(run, "metrics.md"), s, rows, label or os.path.basename(run))
    print(json.dumps(s, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
