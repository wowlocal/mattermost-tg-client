"""The conformance suite (infra/relay-browser/relevance/vectors/) against the Python reference evaluator, and the
shared files' integrity: the package's library.json is the shared one, the vectors are current.

Run from tools/hermes-relay-browser: python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from relay_browser.relex import evaluate, evaluate_expr, vectors  # noqa: E402
from relay_browser.relex.evaluator import same  # noqa: E402

SHARED = ROOT.parent.parent / "infra" / "relay-browser" / "relevance"
FIELDS = ("show", "by", "priority", "size", "rule", "reason", "until", "reason_until")


def _load(name):
    return json.loads((SHARED / name).read_text(encoding="utf-8"))


class SharedFiles(unittest.TestCase):
    def test_library_copy_is_the_shared_one(self):
        mine = (ROOT / "relay_browser" / "relex" / "library.json").read_bytes()
        self.assertEqual(mine, (SHARED / "library.json").read_bytes(), "copy infra/relay-browser/relevance/library.json")

    def test_vectors_are_current(self):
        for rel, text in vectors.outputs().items():
            self.assertEqual((SHARED / rel).read_text(encoding="utf-8"), text,
                             "%s is stale: python3 -m relay_browser.relex.vectors --write" % rel)


class ScenarioVectors(unittest.TestCase):
    def test_every_scenario_vector(self):
        data = _load("vectors/scenarios.json")
        self.assertEqual(len(data["vectors"]), 482)
        bad = []
        for i, vec in enumerate(data["vectors"]):
            got = evaluate(data["specs"][vec["scenario"]], vec["ctx"])
            for k in FIELDS:
                if not same(vec["want"][k], got[k]):
                    bad.append((i, vec["scenario"], k, vec["want"][k], got[k]))
        self.assertEqual(bad, [])


class OperatorVectors(unittest.TestCase):
    def test_every_case(self):
        data = _load("vectors/operators.json")
        self.assertGreaterEqual(len(data["cases"]), 180)
        for case in data["cases"]:
            with self.subTest(case["id"]):
                got = evaluate_expr(case["ir"], case["ctx"], case.get("spec"))
                if "error" in case["want"]:
                    self.assertEqual(got.get("code"), case["want"]["error"])
                else:
                    self.assertTrue(same(case["want"]["value"], got["value"]), (case["want"], got))
                    self.assertEqual(case["want"]["until"], got["until"])

    def test_every_spec(self):
        for case in _load("vectors/operators.json")["specs"]:
            with self.subTest(case["id"]):
                got = evaluate(case["compiled"], case["ctx"])
                for k, v in case["want"].items():
                    self.assertTrue(same(v, got[k]), (k, v, got[k]))


if __name__ == "__main__":
    unittest.main()
