"""Regressions for expandable answers and mixed Markdown."""
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import relay_browser as rb  # noqa: E402
from relay_browser import widget_accordion as accordion, widgets, widget_templates as T  # noqa: E402


def sections():
    lengths = [194, 169, 139, 104, 228, 198, 109]
    labels = ["Overview", "What you need to bring", "The location", "Accessibility",
              "Travel time", "Where to stay", "Once you arrive"]
    return [{"title": title, "detail": ("An example sentence. " * 12)[:n], "status": "done"}
            for title, n in zip(labels, lengths)]


class InteractiveCards(unittest.TestCase):
    def post(self, **args):
        with mock.patch.object(T, "_remember_post"), mock.patch.object(T, "_remember_caption"), \
                mock.patch.object(T, "_recent_same", return_value=None), \
                mock.patch.object(widgets, "relay_widget_post", return_value='{"ok":true}') as post:
            out = json.loads(T.relay_widget_template(args))
        self.assertTrue(out.get("ok"), str(out)[:180])
        self.assertEqual(post.call_count, 1)
        return out, post.call_args.args[0]

    def test_long_explanation_first_try(self):
        intro = "**Route**\nA short answer."
        result, card = self.post(name="accordion", data={"title": "Travel notes", "steps": sections()},
                                 markdown=intro)
        self.assertEqual(result["template"], "accordion")
        self.assertEqual(card["markdown"], intro)
        self.assertNotIn("caption", card)
        self.assertFalse(card.get("allow_queries"))
        self.assertNotIn("public_data", card)
        self.assertIn("aria-expanded", card["html"])
        self.assertIn("localStorage", card["html"])
        self.assertNotIn("TelegramWidget.request", card["html"])
        for section in sections():
            self.assertIn(section["title"], result["text_fallback"])
            self.assertIn(section["detail"].strip(), result["text_fallback"])

    def test_structured_data_with_a_plain_text_turn_type(self):
        intro = "**Plan**\nFind your topic below."
        result, card = self.post(intent="qa-explain", data={"steps": sections()}, markdown=intro)
        self.assertEqual(result["template"], "accordion")
        self.assertEqual(card["markdown"], intro)

    def test_no_loss_of_long_text_or_script_injection(self):
        dangerous = 'A </script><script>window.injected=true</script> and "quotes".'
        long = ("Подробности очень длинной главы. " * 90) + dangerous
        out = T.build("accordion", {"title": "Семинар", "sections": [{"title": dangerous, "detail": long}]})
        self.assertTrue(out["ok"], str(out)[:90])
        self.assertNotIn("</script><script>", out["html"])
        self.assertEqual(out["html"].count("</script>"), 1)
        self.assertIn(long, out["text_fallback"])
        self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)
        self.assertFalse(out.get("queries"))

    def test_plain_steps_use_accordion_when_too_tall_without_losing_status(self):
        result, _ = self.post(name="steps", data={"title": "Travel notes", "steps": sections()})
        self.assertEqual(result["template"], "accordion")
        self.assertTrue(T.build("steps", T.TEMPLATES["steps"].example, "Everything is ready.")["ok"])
        self.assertFalse(T.build("steps", {"steps": sections()})["ok"])

    def test_narrow_bubble_with_wide_letters_keeps_both_pagers_reachable(self):
        for char in ("Ш", "W", "界", "🦦"):
            with self.subTest(char=char):
                data = {"title": "Семинар", "sections": [
                    {"title": char * 20, "detail": char * 400} for _ in range(8)]}
                out = T.build("accordion", data)
                self.assertTrue(out["ok"], str(out)[:100])
                groups, height = accordion.layout(data)
                self.assertGreater(len(groups), 1)
                self.assertLessEqual(height, T.MAX_HEIGHT_PX)
                self.assertEqual(len([s for group in groups for s in group]), 8)
                for group in groups:
                    for _, pages, _, _ in group:
                        self.assertGreater(len(pages), 1)
                        self.assertEqual("".join(pages), char * 400)
                        self.assertLessEqual(max(map(len, pages)), 7 * 12)

    def test_line_wrap_preserves_source_and_combining_marks(self):
        text = ("  Wide ЩЩЩ \r\n\n  A\u0300\t" + "👨‍👩‍👧‍👦" * 7 + "   \n") * 8
        lines = accordion._lines(text, 196)
        self.assertEqual("".join(lines), text)
        self.assertFalse(any(row.startswith("\u0300") or row.endswith("\u200d") for row in lines))

    def test_markdown_is_a_valid_caption_source(self):
        intro = "**Notes**\n" + "Details. " * 70
        result, card = self.post(name="steps", data=T.TEMPLATES["steps"].example, markdown=intro)
        self.assertEqual(result["template"], "steps")
        self.assertEqual(card["markdown"], intro)
        self.assertNotIn("caption", card)
        self.assertFalse(T.build("steps", T.TEMPLATES["steps"].example)["ok"])
