"""The real-model campaign harness (tools/relay-relevance-campaign.py) in its --dry mode: a fake model writes the
catalog's spec (a wrong one where told), the hidden expectations judge it, feedback and retries happen, and the
report counts attempts and checker rounds. The owner's sentences never carry the expectations."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("relevance_campaign", ROOT / "tools" / "relay-relevance-campaign.py")
campaign = importlib.util.module_from_spec(spec)
sys.modules["relevance_campaign"] = campaign
spec.loader.exec_module(campaign)


class CampaignDry(unittest.TestCase):
    def test_dry_run_with_a_retry_and_a_failure(self):
        with tempfile.TemporaryDirectory() as out:
            code = campaign.main(["--out", out, "--dry", "--only", "commute,filter-uses,parcel", "--dry-fail", "parcel"])
            self.assertEqual(code, 1)
            res = json.loads((Path(out) / "results.json").read_text())
            by = {r["id"]: r for r in res["scenarios"]}
            self.assertTrue(by["commute"]["pass"])
            self.assertEqual(by["commute"]["attempts_used"], 1)
            self.assertTrue(by["filter-uses"]["pass"])          # the fake writes a wrong spec first for every fifth
            self.assertEqual(by["filter-uses"]["attempts_used"], 2)
            self.assertIn("I expected the widget to be hidden", by["filter-uses"]["attempts"][1]["feedback"])
            self.assertFalse(by["parcel"]["pass"])
            self.assertEqual(by["parcel"]["attempts_used"], 3)
            self.assertEqual(by["parcel"]["checker_rounds"], 3)
            report = (Path(out) / "report.md").read_text()
            self.assertIn("| parcel | **no** | 3 |", report)
            prompt = (Path(out) / "commute" / "prompt-1.txt").read_text()
            self.assertIn("Only show the commute widget on weekday mornings", prompt)
            self.assertIn('dir: "', prompt)

    def test_counts_from_the_hermes_session_and_recount(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "state.db"
            con = sqlite3.connect(db)
            con.execute("create table messages (id integer primary key, session_id text, role text, content text, tool_call_id text, tool_calls text, tool_name text)")
            def call(cid, name, arguments):
                return {"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(arguments)}}
            rows = [
                ("s1", "assistant", None, None, json.dumps([call("a", "tool_call", {"calls": [{"name": "relay_relevance", "arguments": {"action": "check"}}]})]), None),
                ("s1", "tool", json.dumps({"ok": False, "diagnostics": ["error x"]}), "a", None, "relay_relevance"),
                ("s1", "assistant", None, None, json.dumps([call("b", "relay_relevance", {"action": "check"}), call("c", "read_file", {"path": "x"})]), None),
                ("s1", "tool", json.dumps({"ok": True}), "b", None, "relay_relevance"),
                ("s1", "assistant", None, None, json.dumps([call("d", "tool_call", {"calls": [{"name": "relay_relevance", "arguments": {"action": "simulate"}}]})]), None),
                ("s1", "tool", json.dumps({"ok": True, "expectations": "3/3"}), "d", None, "relay_relevance"),
                ("s2", "assistant", None, None, json.dumps([call("e", "relay_relevance", {"action": "check"})]), None),
            ]
            con.executemany("insert into messages (session_id, role, content, tool_call_id, tool_calls, tool_name) values (?, ?, ?, ?, ?, ?)", rows)
            con.commit()
            con.close()
            counted = campaign.count_session(db, "s1")
            self.assertEqual((counted["checker_rounds"], counted["checker_errors"], counted["simulate_calls"], counted["calls"]), (2, 1, 1, 3))
            # --recount fills an existing results.json from the transcripts' session ids.
            out = Path(tmp) / "out"
            (out / "commute").mkdir(parents=True)
            (out / "commute" / "transcript-1.txt").write_text("done\n\nsession_id: s1\n")
            results = {"dry": False, "profile": "relaybrowser", "attempts": 3, "scenarios": [
                {"id": "commute", "pass": True, "attempts_used": 1, "checker_rounds": 0, "simulate_calls": 0, "seconds": 60,
                 "attempts": [{"attempt": 1, "checker_rounds": 0, "simulate_calls": 0, "calls": 0, "ok": True}]}]}
            (out / "results.json").write_text(json.dumps(results))
            self.assertEqual(campaign.main(["--out", str(out), "--recount", "--state-db", str(db)]), 0)
            again = json.loads((out / "results.json").read_text())["scenarios"][0]
            self.assertEqual((again["checker_rounds"], again["simulate_calls"], again["attempts"][0]["session"]), (2, 1, "s1"))
            self.assertIn("| commute | yes | 1 | 2 | 1 |", (out / "report.md").read_text())

    def test_sentences_do_not_leak_expectations(self):
        for c, s in campaign.load():
            text = json.dumps(c)
            for e in s["expect"]:
                self.assertNotIn(str(e["at"]), text)
            self.assertNotIn("expect", c["sentence"] + c["facts"])

    def test_judge_compares_show_and_band(self):
        c, s = next(x for x in campaign.load() if x[0]["id"] == "hub-meeting")
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            campaign.prepare_folder(folder, c, s)
            (folder / "relevance.json").write_text(json.dumps({"widgets": {c["widget"]: s["spec"]}}))
            self.assertTrue(campaign.judge(c, s, folder)["ok"])
            weak = json.loads(json.dumps(s["spec"]))
            for r in weak["rules"]:
                r.pop("priority", None)          # shown at the right times but never promoted
            (folder / "relevance.json").write_text(json.dumps({"widgets": {c["widget"]: weak}}))
            verdict = campaign.judge(c, s, folder)
            self.assertFalse(verdict["ok"])
            self.assertEqual(verdict["failed"][0]["want"].get("band"), "promoted")


if __name__ == "__main__":
    unittest.main()
