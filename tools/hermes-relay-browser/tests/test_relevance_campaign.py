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
