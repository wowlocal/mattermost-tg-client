"""The 24 catalog scenarios (design §1, infra/relay-browser/relevance/catalog.json) as tests: each compiles clean and
its timeline meets every expectation in the simulator. One test per scenario.
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from relay_browser.relex import compile_spec  # noqa: E402
from relay_browser.relex.simulator import simulate  # noqa: E402

CATALOG = json.loads((ROOT.parent.parent / "infra" / "relay-browser" / "relevance" / "catalog.json").read_text(encoding="utf-8"))


class Scenarios(unittest.TestCase):
    def test_catalog_has_24(self):
        self.assertEqual(len(CATALOG["scenarios"]), 24)


def _make(s):
    def test(self):
        res = compile_spec(s["spec"], s["known"])
        self.assertTrue(res["ok"], res["diagnostics"])
        sim = simulate(res["compiled"], s["base"], s["run"], s["expect"])
        failed = [e for e in sim["expectations"] if not e["ok"]]
        self.assertEqual(failed, [])
        self.assertLess(sim["evaluations"], 1000, "exact horizons (score() over a moving value uses the half-hour rank tick)")
    return test


for _s in CATALOG["scenarios"]:
    setattr(Scenarios, "test_" + _s["id"].replace("-", "_"), _make(_s))

if __name__ == "__main__":
    unittest.main()
