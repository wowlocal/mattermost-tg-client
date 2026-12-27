"""Tests of the relay skill guard (relay_browser/skill_guard.py), replaying the self-improvement drift saved in the
2026-12-06 eval window (fixtures/skill_drift_20261206: the shipped skill then, and `diff -ru` of it against the dev
profile's copy after a few hours of reviews, ~520 lines, which deleted guidance later scenarios needed).

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_skill_guard -v
"""

from __future__ import annotations

import re
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from relay_browser import skill_guard as g  # noqa: E402

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "skill_drift_20261206"
HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")

# Guidance the review deleted or reworded, whose loss later scenarios failed on.
LOAD_BEARING = {
    "references/apps.md": [
        "**An existing app:** `relay_app_update(app, show_icon: false)`.",
        "**Build the set from what the phone shows:**",
    ],
    "references/hub.md": [
        "`expires_in` (e.g. `\"6h\"` for a deploy, `\"1d\"` for today's weather) or `relay_hub_remove` when",
    ],
    "SKILL.md": [
        "A result with `person_in_control`, `taken_over` or `waiting_for_person`: the person has the page (Take over).",
        "hand over again or retry; tell them what is needed and that they tap **Give back**, and end the turn.",
    ],
}


def parse_diff(text: str) -> dict[str, list[dict]]:
    """``{file: [{"start": old 1-based line, "old": [lines], "new": [lines], "added": [lines]}]}``."""
    files: dict[str, list[dict]] = {}
    current = None
    hunk = None
    for line in text.split("\n"):
        if line.startswith("--- "):
            continue
        if line.startswith("+++ "):
            current = files.setdefault(line[4:].strip(), [])
            continue
        m = HUNK.match(line)
        if m:
            hunk = {"start": int(m.group(1)), "old": [], "new": [], "added": []}
            current.append(hunk)
            continue
        if hunk is None or line.startswith("\\"):
            continue
        tag, body = line[:1], line[1:]
        if tag == " ":
            hunk["old"].append(body)
            hunk["new"].append(body)
        elif tag == "-":
            hunk["old"].append(body)
        elif tag == "+":
            hunk["new"].append(body)
            hunk["added"].append(body)
    return files


def apply_diff(base_dir: Path, diff: dict[str, list[dict]], out_dir: Path) -> None:
    shutil.copytree(base_dir, out_dir)
    for rel, hunks in diff.items():
        path = out_dir / rel
        lines = path.read_text(encoding="utf-8").split("\n")
        for h in sorted(hunks, key=lambda h: h["start"], reverse=True):
            i = h["start"] - 1
            assert lines[i:i + len(h["old"])] == h["old"], f"{rel}: hunk at {h['start']} does not apply"
            lines[i:i + len(h["old"])] = h["new"]
        path.write_text("\n".join(lines), encoding="utf-8")


def read_tree(root: Path) -> dict[str, str]:
    return {p.relative_to(root).as_posix(): p.read_text(encoding="utf-8")
            for p in sorted(root.rglob("*")) if p.is_file()}


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.base = read_tree(FIXTURE / "base")
        self.diff = parse_diff((FIXTURE / "drift.diff").read_text(encoding="utf-8"))

    def drifted(self) -> Path:
        out = self.tmp / "skills" / "relay"
        apply_diff(FIXTURE / "base", self.diff, out)
        return out

    def added_lines(self) -> list[tuple[str, str]]:
        return [(rel, line) for rel, hunks in self.diff.items() for h in hunks for line in h["added"]
                if len(g._norm(line)) >= g.MIN_UNIT]


class UnitTests(unittest.TestCase):
    def test_rewrap_and_insertion_keep_units(self):
        base = "- One rule that matters a lot. Another rule\n  wrapped onto two lines.\n"
        rewrapped = "- One rule that matters a lot. A new sentence here. Another rule wrapped onto two lines.\n"
        self.assertEqual(g.missing_units(base, rewrapped), [])

    def test_reworded_sentence_is_missing(self):
        base = "8. **Finish.** `client_browser_close` when the task is done, unless they want the page left open.\n"
        new = "8. **Finish.** Leave the verified destination open when it is the deliverable.\n"
        self.assertEqual(g.missing_units(base, new),
                         ["`client_browser_close` when the task is done, unless they want the page left open."])

    def test_code_lines_are_units(self):
        base = "```json\n{\"show_icon\": false, \"name\": \"x\"}\n```\n"
        self.assertEqual(g.missing_units(base, "```json\n{\"name\": \"x\"}\n```\n"), ['{"show_icon": false, "name": "x"}'])

    def test_duplicates_count(self):
        base = "Read the page again first.\n\nRead the page again first.\n"
        self.assertEqual(g.missing_units(base, "Read the page again first.\n"), ["Read the page again first."])


class BaselineTests(unittest.TestCase):
    def test_packaged_baseline_matches_repo_skill(self):
        self.assertEqual(g.load_baseline(), g.build_baseline()["files"],
                         "skill_baseline.json is stale: python3 -m relay_browser.skill_guard baseline")

    def test_shipped_skill_tells_the_bot_how_to_add(self):
        skill = (g.REPO_SKILL / "SKILL.md").read_text(encoding="utf-8")
        self.assertIn("Add, don't rewrite", skill)
        self.assertIn("`Correction:`", skill)
        self.assertIn("references/local-notes.md", skill)


class ReplayRestoreTests(Fixture):
    """The drift happened (no guard): restore puts the shipped text back and keeps every line the bot wrote."""

    def test_drift_lost_load_bearing_guidance(self):
        drifted = read_tree(self.drifted())
        for rel, needles in LOAD_BEARING.items():
            lost = " ".join(g.missing_units(self.base[rel], drifted[rel]))
            for needle in needles:
                self.assertIn(needle, lost, rel)

    def test_restore_brings_shipped_text_back_and_keeps_bot_text(self):
        skill = self.drifted()
        report = g.restore(skill, self.base)
        # Every file whose shipped text the drift dropped; relevance.md only gained lines, so it is left as is.
        self.assertEqual(sorted(report["restored"]), sorted(LOAD_BEARING) + ["references/inline-widgets.md"])
        after = read_tree(skill)
        for rel, base in self.base.items():
            self.assertEqual(g.missing_units(base, after[rel]), [], rel)
            for needle in LOAD_BEARING.get(rel, []):
                self.assertIn(needle, g._norm(after[rel]))
        # Every line the bot added is still somewhere: in place, or in local-notes.md with its section.
        everything = g._norm(" ".join(after.values()))
        for rel, line in self.added_lines():
            self.assertIn(g._norm(line), everything, f"{rel}: lost the bot's line {line[:80]!r}")
        # Pure insertions stay where the bot put them.
        self.assertIn("Verify the source belongs to the current Relay person", after["SKILL.md"])
        # A rewrite of a shipped rule goes to the notes, under its section.
        notes = after[g.NOTES_FILE]
        self.assertIn("Leave the verified destination open", notes)
        self.assertNotIn("Leave the verified destination open", after["SKILL.md"])
        self.assertIn("## SKILL.md: 2. Driving their browser", notes)
        self.assertGreater(report["notes"], 0)

    def test_restore_is_idempotent(self):
        skill = self.drifted()
        g.restore(skill, self.base)
        once = read_tree(skill)
        report = g.restore(skill, self.base)
        self.assertEqual(report["restored"], [])
        self.assertEqual(read_tree(skill), once)

    def test_dry_run_writes_nothing(self):
        skill = self.drifted()
        before = read_tree(skill)
        report = g.restore(skill, self.base, dry_run=True)
        self.assertTrue(report["restored"])
        self.assertEqual(read_tree(skill), before)

    def test_restore_recreates_removed_files(self):
        skill = self.drifted()
        (skill / "references" / "hub.md").unlink()
        g.restore(skill, self.base)
        self.assertEqual((skill / "references" / "hub.md").read_text(encoding="utf-8"), self.base["references/hub.md"])

    def test_untouched_copy_is_left_alone(self):
        skill = self.tmp / "clean"
        shutil.copytree(FIXTURE / "base", skill)
        self.assertEqual(g.restore(skill, self.base)["restored"], [])
        self.assertFalse((skill / g.NOTES_FILE).exists())


class ReplayGuardTests(Fixture):
    """The same drift as skill_manage patches through the guard: the ones that drop shipped text are refused, the
    model retries additively as the refusal says, and the skill ends with all shipped text and all the bot's lines."""

    def replay(self):
        skill = self.tmp / "skills" / "relay"
        shutil.copytree(FIXTURE / "base", skill)
        refused, passed = [], []
        for rel, hunks in self.diff.items():
            for h in sorted(hunks, key=lambda h: h["start"], reverse=True):  # bottom-up, like a person would
                old, new = "\n".join(h["old"]), "\n".join(h["new"])
                op = {"action": "patch", "name": "relay", "old_string": old, "new_string": new,
                      **({"file_path": rel} if rel != "SKILL.md" else {})}
                message = g.guard("skill_manage", {"operations": [op]}, baseline=self.base, skill_dir=skill)
                path = skill / rel
                text = path.read_text(encoding="utf-8")
                self.assertIn(old, text)
                if message:
                    refused.append((rel, h, message))
                    # The retry the refusal asks for: the matched text kept, the bot's lines added as a new
                    # paragraph at the end of the paragraph the hunk ends in (never inside a sentence).
                    start = text.index(old)
                    end = text.find("\n\n", start + len(old))
                    end = len(text.rstrip("\n")) if end < 0 else end
                    old = text[start:end]
                    new = old + "\n\n" + "\n".join(h["added"])
                    retry = {**op, "old_string": old, "new_string": new}
                    self.assertIsNone(g.guard("skill_manage", {"operations": [retry]}, baseline=self.base,
                                              skill_dir=skill), f"{rel}: the additive retry was refused")
                else:
                    passed.append((rel, h))
                path.write_text(text.replace(old, new, 1), encoding="utf-8")
        return skill, refused, passed

    def test_guard_refuses_the_harmful_hunks_and_keeps_the_rest(self):
        skill, refused, passed = self.replay()
        self.assertTrue(refused and passed)
        refused_text = "\n".join(m for _, _, m in refused)
        self.assertIn("relay_browser skill guard: nothing was written", refused_text)
        self.assertIn("Correction:", refused_text)
        for rel, needles in LOAD_BEARING.items():
            for needle in needles:
                self.assertTrue(any(rel == r and needle[:40] in g._norm("\n".join(h["old"])) for r, h, _ in refused),
                                f"{rel}: the hunk removing {needle!r} was not refused")
        after = read_tree(skill)
        for rel, base in self.base.items():
            self.assertEqual(g.missing_units(base, after[rel]), [], rel)
        everything = g._norm(" ".join(after.values()))
        for rel, line in self.added_lines():
            self.assertIn(g._norm(line), everything, rel)

    def test_refusal_quotes_the_lost_sentence(self):
        skill = self.tmp / "s"
        shutil.copytree(FIXTURE / "base", skill)
        old = "8. **Finish.** `client_browser_close` when the task is done, unless they want the page left open."
        op = {"action": "patch", "name": "relay", "old_string": old,
              "new_string": "8. **Finish.** Leave the verified destination open."}
        message = g.guard("skill_manage", op, baseline=self.base, skill_dir=skill)
        self.assertIn("SKILL.md: \"`client_browser_close` when the task is done", message)


class GuardShapeTests(Fixture):
    def setUp(self):
        super().setUp()
        self.skill = self.tmp / "skills" / "relay"
        shutil.copytree(FIXTURE / "base", self.skill)

    def check(self, tool, args):
        return g.guard(tool, args, baseline=self.base, skill_dir=self.skill)

    def test_whole_skill_and_shipped_file_removal_refused(self):
        self.assertIsNotNone(self.check("skill_manage", {"action": "delete", "name": "relay"}))
        self.assertIsNotNone(self.check("skill_manage", {"action": "remove_file", "name": "relay",
                                                         "file_path": "references/hub.md"}))

    def test_own_files_and_other_skills_pass(self):
        self.assertIsNone(self.check("skill_manage", {"action": "write_file", "name": "relay",
                                                      "file_path": "references/layouts.md", "file_content": "x"}))
        self.assertIsNone(self.check("skill_manage", {"action": "remove_file", "name": "relay",
                                                      "file_path": "references/layouts.md"}))
        self.assertIsNone(self.check("skill_manage", {"action": "delete", "name": "hermes-agent"}))
        self.assertIsNone(self.check("skill_manage", {"operations": [
            {"action": "patch", "name": "computer-use", "old_string": "a", "new_string": ""}]}))

    def test_full_rewrites(self):
        base = self.base["SKILL.md"]
        self.assertIsNone(self.check("skill_manage", {"action": "patch", "name": "relay", "content": base + "\nMore.\n"}))
        self.assertIsNotNone(self.check("skill_manage", {"action": "patch", "name": "relay",
                                                         "content": base.split("## 2.")[0]}))
        hub = self.base["references/hub.md"]
        self.assertIsNotNone(self.check("skill_manage", {"action": "write_file", "name": "relay",
                                                         "file_path": "references/hub.md",
                                                         "file_content": hub.replace("**Give it an end.**", "")}))

    def test_batch_default_name_and_category_path(self):
        op = {"action": "remove_file", "file_path": "references/apps.md"}
        self.assertIsNotNone(self.check("skill_manage", {"name": "relay", "operations": [op]}))
        self.assertIsNotNone(self.check("skill_manage", {"operations": [{**op, "name": "apps/relay"}]}))

    def test_editing_the_bots_own_lines_passes(self):
        path = self.skill / "SKILL.md"
        path.write_text(path.read_text(encoding="utf-8") + "\n- A lesson the bot wrote earlier, now wrong.\n",
                        encoding="utf-8")
        op = {"action": "patch", "name": "relay", "old_string": "- A lesson the bot wrote earlier, now wrong.\n",
              "new_string": ""}
        self.assertIsNone(self.check("skill_manage", op))

    def test_fuzzy_patch_judged_from_strings(self):
        # Not found verbatim (Hermes would match it fuzzily): the strings alone decide.
        old = "8. **Finish.**  `client_browser_close` when the task is done,\nunless they want the page left open."
        self.assertIsNotNone(self.check("skill_manage", {"action": "patch", "name": "relay", "old_string": old,
                                                         "new_string": "8. **Finish.** Leave it open."}))
        self.assertIsNone(self.check("skill_manage", {"action": "patch", "name": "relay", "old_string": old,
                                                      "new_string": old + " Correction: leave it open if asked."}))

    def test_file_tools_on_the_skill(self):
        target = str(self.skill / "references" / "hub.md")
        self.assertIsNotNone(self.check("write_file", {"path": target, "content": "gone"}))
        self.assertIsNone(self.check("write_file", {"path": str(self.tmp / "elsewhere.md"), "content": "x"}))
        self.assertIsNone(self.check("write_file", {"path": str(self.skill / "references" / "new.md"), "content": "x"}))


class HookTests(Fixture):
    def setUp(self):
        super().setUp()
        self.skill = self.tmp / "skills" / "relay"
        shutil.copytree(FIXTURE / "base", self.skill)
        patches = [mock.patch.object(g, "load_baseline", return_value=self.base),
                   mock.patch.object(g, "find_skill_dir", return_value=self.skill)]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.delete = {"action": "delete", "name": "relay"}

    def test_blocks_by_default(self):
        with mock.patch.object(g, "_mode", return_value="all"):
            result = g.pre_tool_call(tool_name="skill_manage", args=self.delete, task_id="t")
        self.assertEqual(result["action"], "block")
        self.assertIsNone(g.pre_tool_call(tool_name="terminal", args={"command": "ls"}))

    def test_modes(self):
        with mock.patch.object(g, "_mode", return_value="off"):
            self.assertIsNone(g.pre_tool_call(tool_name="skill_manage", args=self.delete))
        with mock.patch.object(g, "_mode", return_value="review"), mock.patch.object(g, "_background", return_value=False):
            self.assertIsNone(g.pre_tool_call(tool_name="skill_manage", args=self.delete))
        with mock.patch.object(g, "_mode", return_value="review"), mock.patch.object(g, "_background", return_value=True):
            self.assertIsNotNone(g.pre_tool_call(tool_name="skill_manage", args=self.delete))

    def test_fails_open_on_a_bug(self):
        with mock.patch.object(g, "_mode", return_value="all"), mock.patch.object(g, "guard", side_effect=RuntimeError):
            self.assertIsNone(g.pre_tool_call(tool_name="skill_manage", args=self.delete))

    def test_register_adds_the_hook_and_restores_only_when_asked(self):
        hooks = []
        ctx = SimpleNamespace(register_hook=lambda name, fn: hooks.append((name, fn)))
        with mock.patch.object(g, "restore") as restore:
            g.register(ctx)  # no Hermes config here: restore_on_load stays off
            restore.assert_not_called()
        self.assertEqual(hooks, [("pre_tool_call", g.pre_tool_call)])


if __name__ == "__main__":
    unittest.main()
