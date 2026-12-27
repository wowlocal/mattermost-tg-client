#!/usr/bin/env python3
"""Scores the screen-offer memory eval (offers.yaml, run with run.py --cases offers.yaml): per turn, whether an offer
card went out when expected (and not when not), whether the answer was recorded (a tap or data {answer}), and the
tools a turn had to call. Writes <run>/offers.json and prints the table.

    python3 tools/relay-genui-eval/offers_eval.py <run dir>
"""
import json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))


def load_yaml(path):
    try:
        import yaml
        return yaml.safe_load(open(path))
    except ImportError:
        import subprocess
        out = subprocess.run(["uv", "run", "-q", "--no-project", "--with", "pyyaml", "python", "-c",
                              "import sys,yaml,json;print(json.dumps(yaml.safe_load(open(sys.argv[1]))))", path],
                             capture_output=True, text=True, check=True)
        return json.loads(out.stdout)


def offer_of(turn):
    """('posted', key) | ('refused', error) | (None, None) for the turn's screen offer calls."""
    for t in turn.get("tools", []):
        a = t.get("args") or {}
        what = str(a.get("intent") or a.get("name") or "")
        if t["name"] == "relay_widget_template" and "screen" in what and "offer" in what.replace("-", "_"):
            data = a.get("data") or {}
            try:
                res, _ = json.JSONDecoder().raw_decode(t.get("result") or "")
            except ValueError:
                res = {}
            if isinstance(data, dict) and data.get("answer"):
                continue
            return ("posted", res.get("key")) if res.get("ok") else ("refused", res.get("error"))
    return None, None


def answer_of(turn):
    for t in turn.get("tools", []):
        a = t.get("args") or {}
        if t["name"] == "relay_widget_template" and isinstance(a.get("data"), dict) and a["data"].get("answer"):
            try:
                res, _ = json.JSONDecoder().raw_decode(t.get("result") or "")
            except ValueError:
                res = {}
            return res.get("recorded") or "failed"
    if turn.get("tap", "").endswith(":no"):
        return "declined (tap)"
    if turn.get("tap", "").endswith(":add"):
        return "added (tap)"
    return None


def main():
    run = os.path.expanduser(sys.argv[1])
    cases = {c["id"]: c for c in load_yaml(os.path.join(HERE, "offers.yaml"))["cases"]}
    rows, ok_all, n = [], 0, 0
    for line in open(os.path.join(run, "records.jsonl")):
        rec = json.loads(line)
        spec = cases[rec["id"]]["turns"]
        for i, turn in enumerate(rec.get("turns", [])):
            exp = spec[i] if i < len(spec) else {}
            state, detail = offer_of(turn)
            answer = answer_of(turn)
            tools = [t["name"] for t in turn.get("tools", [])]
            checks = []
            if "expect_offer" in exp:
                checks.append(("offer", (state == "posted") == exp["expect_offer"]))
            if "expect_answer" in exp:
                checks.append(("answer", bool(answer) and answer.startswith(exp["expect_answer"])))
            if "expect_tool" in exp:
                checks.append(("tool", exp["expect_tool"] in tools))
            passed = all(c[1] for c in checks)
            n += 1
            ok_all += passed
            rows.append({"case": rec["id"], "turn": i, "user": turn.get("user"), "offer": state, "offer_detail": detail,
                         "answer": answer, "checks": checks, "pass": passed, "seconds": turn.get("seconds"),
                         "posts": [p["message"][:90] for p in turn.get("bot_posts", [])]})
    json.dump({"turns": rows, "passed": ok_all, "total": n}, open(os.path.join(run, "offers.json"), "w"),
              ensure_ascii=False, indent=1)
    for r in rows:
        print(f"{r['case']:22} t{r['turn']} {'PASS' if r['pass'] else 'FAIL'}  offer={r['offer']}:{r['offer_detail']} "
              f"answer={r['answer']}  {r['seconds']}s  {[c for c in r['checks'] if not c[1]]}")
    print(f"passed {ok_all}/{n} turns")


if __name__ == "__main__":
    main()
