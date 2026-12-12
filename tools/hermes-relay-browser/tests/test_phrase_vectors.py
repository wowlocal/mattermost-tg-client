"""The shared wording vectors are current (tests/phrase_vectors.py; docs/relay-browser-v2.md, D2)."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import phrase_vectors  # noqa: E402


class PhraseVectorsTest(unittest.TestCase):
    def test_vectors_match_progress(self) -> None:
        self.assertTrue(phrase_vectors.VECTORS.exists(), "run python3 tests/phrase_vectors.py --write")
        self.assertEqual(phrase_vectors.VECTORS.read_text(encoding="utf-8"), phrase_vectors.render(),
                         "progress.py's browser wording changed: run python3 tests/phrase_vectors.py --write, then "
                         "update RelayBrowserKit/AgentStepPhrase.swift until its suite passes")


if __name__ == "__main__":
    unittest.main()
