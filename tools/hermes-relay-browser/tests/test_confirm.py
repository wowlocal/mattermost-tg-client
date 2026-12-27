"""client_browser_confirm (docs/relay-browser-v2.md, 2.4): a hand-over that carries the summary; its answer's note."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import relay_browser  # noqa: E402
from relay_browser import progress  # noqa: E402


class ConfirmTest(unittest.TestCase):
    def setUp(self) -> None:
        self.sent = []
        self._command = relay_browser._command_result

        def fake(action, args, timeout_s, task_id=None):
            self.sent.append((action, args))
            with relay_browser._watch_lock:
                relay_browser._watches["h1"] = {"id": "h1", "session_key": "s"}
            return {"ok": True, "handover_id": "h1", "waiting_for_person": True}

        # The handler reads the raw result (_command formats it into text, which has no handover_id).
        relay_browser._command_result = fake
        self._save = relay_browser._save_watches
        relay_browser._save_watches = lambda: None

    def tearDown(self) -> None:
        relay_browser._command_result = self._command
        relay_browser._save_watches = self._save
        relay_browser._watches.pop("h1", None)

    def test_sent_as_a_hand_over_with_the_summary(self) -> None:
        result = relay_browser._confirm_handler({
            "title": "Перейти к оформлению?", "effect": "Нажму «Перейти к оформлению» и остановлюсь перед оплатой.",
            "rows": [{"label": "Итого", "value": "89 998 ₽"}, "junk"], "kind": "checkout", "index": 7, "say": "x"})
        self.assertIsInstance(result, str, "the model gets the formatted result")
        action, args = self.sent[0]
        self.assertEqual(action, "hand_over")
        self.assertEqual(args["index"], 7)
        self.assertEqual(args["confirm"]["rows"], [{"label": "Итого", "value": "89 998 ₽"}])
        self.assertTrue(args["message"].startswith("Перейти к оформлению?"), "old phones show title + effect")
        self.assertNotIn("say", args)
        self.assertEqual(relay_browser._watches["h1"]["confirm_title"], "Перейти к оформлению?")

    def test_the_answer_note(self) -> None:
        self.assertIn("allowed it once: Перейти",
                      relay_browser._CONFIRM_ENDED["done"].format(title="Перейти к оформлению?", rows=""))
        self.assertIn("declined", relay_browser._CONFIRM_ENDED["declined"].format(title="x"))

    def test_allowed_note_names_the_confirmed_rows(self) -> None:
        # Vitalik review 2026-12-21: a yes to «пункт Ozon, 13 922 ₽ с банками» was used for a courier order of
        # 14 794 ₽ after the person asked for another delivery in the chat.
        relay_browser._confirm_handler({
            "title": "Оформить GW340?", "effect": "Нажму «Оплатить».", "kind": "checkout",
            "rows": [{"label": "Итого", "value": "14 794 ₽"}, {"label": "Доставка", "value": "пункт Ozon"}]})
        told = []

        class Ctx:
            def inject_message(self, text, session_key=None):
                told.append(text)
                return True

        saved = relay_browser._ctx
        relay_browser._ctx = Ctx()
        try:
            relay_browser._finish_watch(dict(relay_browser._watches["h1"]), "done")
        finally:
            relay_browser._ctx = saved
        self.assertEqual(len(told), 1)
        self.assertIn("allowed it once: Оформить GW340? (Итого: 14 794 ₽; Доставка: пункт Ozon)", told[0])
        self.assertIn("ask again with client_browser_confirm", told[0])
        self.assertIn("another total to pay, delivery", told[0])

    def test_rows_text(self) -> None:
        self.assertEqual(relay_browser._confirm_rows_text(None), "")
        self.assertEqual(relay_browser._confirm_rows_text([{"label": "", "value": "x"}, {"label": "a"}]), " (x)")

    def test_progress_wording(self) -> None:
        icon, text, quiet = progress.phrase("client_browser_confirm", {"title": "Перейти к оформлению?"}, "ru")
        self.assertEqual(text, "Спрашиваю разрешения: Перейти к оформлению?")
        self.assertFalse(quiet)

    def test_session_lang_unknown_is_none(self) -> None:
        self.assertIsNone(progress.session_lang(""))
        self.assertIsNone(progress.session_lang("no-such-session"))


if __name__ == "__main__":
    unittest.main()
