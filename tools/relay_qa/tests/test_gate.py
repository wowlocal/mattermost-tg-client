"""Exercise the gate against temporary evidence, including rechecks after carrying a result."""
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import gate
import qa


class Carry(unittest.TestCase):
    def setUp(self):
        self.meta = {"id": "widgets/sample", "tags": ["regression"], "platforms": ["ios"], "sha256": "current"}
        self.scenarios = {self.meta["id"]: self.meta}
        self.inherited = {self.meta["id"]: {"sha256": "current"}}
        self.ok = dict(self.meta, status="pass", _run="1", assertions=1, real_inputs=1,
                       variant={"device": "a"}, device={"name": "a"})

    def test_a_recheck_replaces_the_inherited_pass(self):
        self.assertEqual(set(self.scenarios), gate.carryable(self.scenarios, [], self.inherited))
        for update in (dict(status="fail"), dict(status="not-run"), dict(real_inputs=0),
                       dict(not_covered={"offline": "no network conditioner"})):
            self.assertFalse(gate.carryable(self.scenarios, [dict(self.ok, **update)], self.inherited))
        self.inherited[self.meta["id"]]["sha256"] = "stale"
        self.assertFalse(gate.carryable(self.scenarios, [], self.inherited))

    def test_direct_pass_requires_every_part_and_no_crash(self):
        partial = dict(self.ok, not_covered={"offline": "no network conditioner"})
        full = dict(self.ok, variant={"device": "b"}, covered=["offline"])
        self.assertEqual(set(self.scenarios), gate.carryable(self.scenarios, [partial, full], {}))
        crashed = dict(full, _run="0", crashes=[{"name": "crash"}])
        self.assertFalse(gate.carryable(self.scenarios, [crashed, partial, full], self.inherited))

    def run_gate(self, path, result, *args):
        here, parent = "c" * 40, "a" * 40
        local, base = path / here, path / parent
        local.mkdir()
        base.mkdir()
        (path / "areas.json").write_text(json.dumps({"widgets": []}))
        unit = {"commit": here, "suites": [{"name": n, "status": "pass"} for n in gate.REQUIRED_SUITES["ios"]]}
        (local / "unit.json").write_text(json.dumps(unit))
        stamp = dict(commit=parent, platform="ios", status="pass", tier="T0", carried=self.inherited)
        (base / "gate-ios.json").write_text(json.dumps(stamp))
        setup = dict(self.meta, id="widgets/lane-login", tags=["lane-setup"])
        output = io.StringIO()
        argv = ["gate", here, "--tier", "T0", "--carry-from", parent, "--allow-pending", "ios", *args]
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.dict(gate.SPEC_COMMIT, {}, clear=True))
            stack.enter_context(patch.multiple(gate, HERE=str(path), EVIDENCE=str(path), BUGS=str(path / "bugs"),
                                git=lambda _, ref: ref.split("^")[0], is_ancestor=lambda *_: True,
                                runs_for=lambda sha: [result] if sha == here else [],
                                changed_areas=lambda *_: (set(), [])))
            stack.enter_context(patch.multiple(qa, scenario_files=lambda: [self.meta, setup], load_scenario=lambda m: (None, m)))
            stack.enter_context(patch.object(sys, "argv", argv))
            stack.enter_context(contextlib.redirect_stdout(output))
            code = gate.main()
            return code, output.getvalue(), json.loads((local / "gate.json").read_text())

    def test_ancestor_does_not_cover_current_partial(self):
        with tempfile.TemporaryDirectory() as path:
            code, out, record = self.run_gate(Path(path), dict(self.ok, not_covered={"offline": "device"}))
        self.assertEqual(1, code)
        self.assertIn("not covered on this build: offline", out)
        self.assertFalse(record["carried"])

    def test_area_gate_never_requests_account_setup(self):
        with tempfile.TemporaryDirectory() as path:
            code, out, _ = self.run_gate(Path(path), self.ok, "--area", "widgets")
        self.assertEqual(0, code, out)
        self.assertNotIn("lane-login", out)


if __name__ == "__main__":
    unittest.main()
