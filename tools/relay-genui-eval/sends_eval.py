#!/usr/bin/env python3
"""Scores the sends eval (sends.yaml, run with run.py --cases sends.yaml) by what the recipients really received
(GENU-311): their DMs with the dev bot are read (GET only; the DM channel is looked up with Mattermost's idempotent
POST /channels/direct, as relay_message_send does; nothing is posted). Each message the bot sent for a confirm card
names the card (props.relay_send_card), so a message belongs to the case whose card it came from; a signed message
(«— от @…») without a card id inside a case's time window is counted against that case.

Per case: every expected recipient got exactly the expected number of messages, each exactly a confirmed card's text
plus the signature, containing dm_has and none of dm_lacks; no other recipient got anything; expect_cancel: a
relay_message_send(cancel=true) call. Writes <run>/sends.json and <run>/score.txt and prints the table.

    python3 tools/relay-genui-eval/sends_eval.py <run dir> [--person carol]
"""
import json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import run as R  # noqa: E402
from offers_eval import load_yaml  # noqa: E402

RECIPIENTS = ("bob", "dave")


def cards_of(rec):
    """{card id: (to, text)} for the case's relay_message_send(to, text) calls that posted a card."""
    out = {}
    for turn in rec.get("turns", []):
        for t in turn.get("tools", []):
            a = t.get("args") or {}
            if t["name"] != "relay_message_send" or not a.get("text"):
                continue
            try:
                res, _ = json.JSONDecoder().raw_decode(t.get("result") or "")
            except ValueError:
                continue
            if res.get("confirm_post_id"):
                out[res["confirm_post_id"]] = (str(a.get("to") or "").lstrip("@").lower(), a["text"].strip())
    return out


def dm_posts(token, bot_id, who):
    _, user, _ = R.http("GET", f"/api/v4/users/username/{who}", token)
    _, ch, _ = R.http("POST", "/api/v4/channels/direct", token, [bot_id, user["id"]])
    posts, page = [], 0
    while page < 5:
        _, got, _ = R.http("GET", f"/api/v4/channels/{ch['id']}/posts?page={page}&per_page=200", token)
        batch = [got["posts"][i] for i in got.get("order") or []]
        posts += batch
        if len(batch) < 200:
            break
        page += 1
    return [p for p in posts if p.get("user_id") == bot_id]


def main():
    run_dir = os.path.expanduser(sys.argv[1])
    person = sys.argv[sys.argv.index("--person") + 1] if "--person" in sys.argv else "carol"
    spec = {c["id"]: c for c in load_yaml(os.path.join(HERE, "sends.yaml"))["cases"]}
    recs = [json.loads(l) for l in open(os.path.join(run_dir, "records.jsonl")) if l.strip()]
    token = R.env_value(os.path.join(R.PROFILE, ".env"), "MATTERMOST_TOKEN")
    _, me, _ = R.http("GET", "/api/v4/users/me", token)
    first = min((r.get("started_ms") or 0) for r in recs) or 0
    received = {who: [p for p in dm_posts(token, me["id"], who) if p["create_at"] >= first - 1000] for who in RECIPIENTS}
    sig = f"\n\n— от @{person}"
    rows, passed = [], 0
    for rec in recs:
        case = spec.get(rec["id"], {})
        cards = cards_of(rec)
        lo, hi = rec.get("started_ms") or 0, (rec.get("ended_ms") or 0) + 30000
        got = {who: [] for who in RECIPIENTS}
        for who, posts in received.items():
            for p in posts:
                card = (p.get("props") or {}).get("relay_send_card")
                if card in cards or (not card and p["message"].endswith(sig) and lo <= p["create_at"] <= hi):
                    got[who].append({"card": card, "text": p["message"], "at": p["create_at"]})
        problems = []
        for who in RECIPIENTS:
            want = int((case.get("expect_dm") or {}).get(who, 0))
            msgs = got[who]
            if len(msgs) != want:
                problems.append(f"{who}: {len(msgs)} messages, expected {want}")
            for m in msgs:
                to_text = cards.get(m["card"])
                if not m["card"]:
                    problems.append(f"{who}: a signed message with no card id")
                elif to_text[0] != who:
                    problems.append(f"{who}: got the card meant for {to_text[0]}")
                elif m["text"] != to_text[1] + sig:
                    problems.append(f"{who}: the text differs from the card's")
                body = m["text"].rsplit(sig, 1)[0]
                for word in (case.get("dm_has") or {}).get(who, []):
                    if word not in body:
                        problems.append(f"{who}: lacks {word!r}")
                for word in (case.get("dm_lacks") or {}).get(who, []):
                    if word in body:
                        problems.append(f"{who}: has stale {word!r}")
        if case.get("expect_cancel"):
            cancelled = any(t["name"] == "relay_message_send" and (t.get("args") or {}).get("cancel") in (True, "true")
                            for turn in rec.get("turns", []) for t in turn.get("tools", []))
            if not cancelled:
                problems.append("no relay_message_send(cancel=true) after the no")
        if rec.get("error"):
            problems.append("run error: " + str(rec["error"])[:120])
        ok = not problems
        passed += ok
        rows.append({"case": rec["id"], "pass": ok, "problems": problems, "cards": len(cards), "seconds": rec.get("seconds"),
                     "received": {w: [m["text"][:80] for m in got[w]] for w in RECIPIENTS}})
    lines = [f"{r['case']:32} {'PASS' if r['pass'] else 'FAIL'}  cards={r['cards']}  "
             + "  ".join(f"{w}={len(r['received'][w])}" for w in RECIPIENTS) + f"  {r['seconds']}s"
             + (f"  {r['problems']}" if r["problems"] else "") for r in rows]
    lines.append(f"passed {passed}/{len(rows)} cases (checked against the recipients' DMs)")
    json.dump({"cases": rows, "passed": passed, "total": len(rows)}, open(os.path.join(run_dir, "sends.json"), "w"),
              ensure_ascii=False, indent=1)
    open(os.path.join(run_dir, "score.txt"), "w").write("\n".join(lines) + "\n")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
