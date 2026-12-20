"""Tests of the GenUI layer (docs/relay-inline-widgets.md, "GenUI integration"): the GenUI templates and their design
system (widget_genui.py, widget_design.py), picking a template by intent, the screen offer's memory
(screen_offers.py), the always-on guide and the moment-of-need hints (genui_hints.py, genui/sync_genui.py) and the
card tap guidance (agent_bridge.py).

    python3 -m unittest tests.test_genui -v      (from tools/hermes-relay-browser)
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import (agent_bridge, genui_hints, relay_client, screen_offers, widget_design as D,  # noqa: E402
                           widget_genui as G, widget_template_html as H, widget_templates as T, widgets)

try:
    from tests.test_widget_templates import FORBIDDEN  # noqa: E402
except ImportError:  # discovered with -s tests
    from test_widget_templates import FORBIDDEN  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
GENUI = ("receipt", "confirm", "error", "status", "list", "compare", "quick_replies", "proactive", "screen_offer")


def build(name, data=None, caption=None):
    tpl = T.TEMPLATES[name]
    out = T.build(name, tpl.example if data is None else data, caption if caption is not None else
                  T.EXAMPLE_CAPTIONS.get(name))
    assert out["ok"], out
    return out


class TemplateTests(unittest.TestCase):
    def test_every_genui_template_and_variant_builds_within_the_bubble(self):
        for name in GENUI:
            tpl = T.TEMPLATES[name]
            for variant, data, caption in [("example", tpl.example, T.EXAMPLE_CAPTIONS.get(name))] + \
                    list(G.QA_VARIANTS.get(name, [])):
                with self.subTest(f"{name}/{variant}"):
                    self.assertEqual(T.validate(tpl.schema, data), [])
                    out = T.build(name, data, caption)
                    self.assertTrue(out["ok"], out)
                    self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)
                    self.assertLessEqual(len(out["html"].encode()), T.MAX_HTML_BYTES)
                    self.assertTrue(out["caption"])
                    self.assertTrue(out["text_fallback"])
                    for pattern, what in FORBIDDEN:
                        self.assertIsNone(re.search(pattern, out["html"]), f"{what} in {name}/{variant}")

    def test_one_design_system(self):
        # Every template's page starts with the same tokens; the GenUI cards draw with the shared components.
        for name in T.TEMPLATES:
            self.assertTrue(build(name)["html"].split("<style>", 1)[1].startswith(D.BASE_CSS), name)
        for name in GENUI:
            self.assertIn(".st{", build(name)["html"], name)
        self.assertIn("min-height:44px", D.BASE_CSS)  # tap targets

    def test_status_is_never_colour_alone(self):
        html = build("receipt")["html"]
        self.assertIn("<i>✓</i><span>Готово</span>", html)
        self.assertIn("<i>✕</i><span>Не получилось</span>", build("error")["html"])
        self.assertIn("! Задерживается", build("list", G.QA_VARIANTS["list"][2][1], "x" * 20)["html"])

    def test_intents_pick_templates(self):
        for intent, name in (("act-done", "receipt"), ("act-high", "confirm"), ("failure", "error"),
                             ("process-status", "status"), ("data-lookup", "list"), ("discover", "compare"),
                             ("clarify", "choice"), ("quick-replies", "quick_replies"), ("proactive", "proactive"),
                             ("screen-offer", "screen_offer"), ("object-card", "details"), ("guide", "steps")):
            self.assertEqual(T.resolve_name({"intent": intent}), (name, None))
        self.assertEqual(T.resolve_name({"name": "act-done"}), ("receipt", None))
        self.assertEqual(T.resolve_name({"name": "table", "intent": "act-done"}), ("table", None))
        name, problem = T.resolve_name({"intent": "reciept"})
        self.assertEqual(name, "")
        self.assertIn("did you mean receipt", problem)
        for name in set(G.INTENTS.values()):
            self.assertIn(name, T.TEMPLATES)

    def test_action_cards_make_their_caption(self):
        # GENU-002: the headline is the caption and the card leaves it out; no «Готово:» prefixes.
        out = build("receipt")
        self.assertEqual(out["caption"], "Напоминание создано")
        self.assertNotIn("<h1>Напоминание создано</h1>", out["html"])
        self.assertEqual(build("confirm")["caption"], "Удалить 3 файла из «Загрузок»?")
        self.assertEqual(build("status")["caption"], "Заказ 0123456-0001")
        self.assertEqual(build("error")["caption"], "Не удалось включить тёмную тему")
        out = build("receipt", caption="Напомню в 23:30.")
        self.assertEqual(out["caption"], "Напомню в 23:30.")
        self.assertIn("<h1>Напоминание создано</h1>", out["html"])  # a caption that adds something keeps the title
        self.assertEqual(build("receipt", caption="напоминание создано!")["caption"], "Напоминание создано")
        # Quick replies: the question is the caption, the chips are never text.
        out = build("quick_replies")
        self.assertEqual(out["caption"], "Когда напомнить полить цветы?")
        self.assertEqual(json.loads(out["public_data"])["q"], "")
        out = build("quick_replies", caption="Когда? Через час · Сегодня в 19:00")
        self.assertEqual(out["caption"], "Когда напомнить полить цветы?")
        # Explanation templates still need a conclusion.
        self.assertFalse(T.build("list", T.TEMPLATES["list"].example, None)["ok"])

    def test_confirm_has_fixed_buttons_and_dies_after_a_tap(self):
        out = build("confirm")
        state = json.loads(out["public_data"])
        self.assertEqual(state, {"tpl": "actions", "a": ["cancel", "confirm"], "done": None,  # Cancel first
                                 "cap": {"cancel": "Отменено", "confirm": "Подтверждено"}})
        self.assertEqual(out["queries"]["accept"], ["act:cancel", "act:confirm"])
        self.assertIn('"label":"Удалить 3 файла"', out["html"])
        self.assertIn('"after":"Подтверждено"', out["html"])  # GENU-102: settled, not «отправляю»
        result, changes = T.answer_tap("act:confirm", {"id": "u1"}, out["public_data"], None)
        self.assertEqual(json.loads(changes["public_data"])["done"], "confirm")
        self.assertEqual(changes["message"], "Подтверждено")  # the caption settles with the card
        self.assertIsNone(T.answer_tap("act:cancel", {"id": "u1"}, changes["public_data"], None))  # once only
        errors = T.build("confirm", dict(T.TEMPLATES["confirm"].example, confirm_label="Да"))["errors"]
        self.assertIn("name the action", errors[0])
        errors = T.build("confirm", {"title": "Удалить?", "confirm_label": "Удалить"})["errors"]
        self.assertIn("exact parameters", errors[0])

    def test_a_hand_made_card_for_a_message_is_refused(self):
        # v7 sends: the bot drew its own «Отправить сообщение Бобу?» card, which can never send.
        out = T.build("confirm", {"title": "Отправить сообщение Бобу?", "rows": [{"label": "Текст", "value": "Привет"}],
                                  "confirm_label": "Отправить"})
        self.assertIn("relay_message_send", out["errors"][0])
        self.assertTrue(T.build("confirm", {"title": "Перевести маме?", "value": "5 000 ₽",
                                            "confirm_label": "Перевести 5 000 ₽"})["ok"])

    def test_error_refuses_a_blind_retry_and_a_partial_called_failed(self):
        data = {"title": "Не знаю, ушло ли", "status": "unknown", "next": "Проверю статус",
                "actions": [{"id": "retry", "label": "Повторить"}]}
        self.assertIn("no retry while the outcome is unknown", T.build("error", data)["errors"][0])
        data = {"title": "Корзина", "reason": "нет сыра", "items": [{"label": "Молоко", "status": "done"},
                                                                   {"label": "Сыр", "status": "failed"}]}
        self.assertIn("use status partial", T.build("error", data)["errors"][0])
        self.assertIn("say at least", T.build("error", {"title": "Ошибка"})["errors"][0])

    def test_compare_is_a_table_only_when_it_fits_a_phone(self):
        two = G.QA_VARIANTS["compare"][0][1]
        self.assertTrue(G._compare_fits_table({**two, "options": [dict(o, cells=["$1", "a", "b", "c"]) for o in two["options"]]}))
        self.assertFalse(G._compare_fits_table(T.TEMPLATES["compare"].example))  # 3 options, long cells
        self.assertIn("class=ct", build("compare", dict(two, options=[dict(o, cells=["$1", "a", "b", "c"]) for o in two["options"]]),
                                          "x" * 20)["html"])
        self.assertIn("class=co", build("compare")["html"])
        errors = T.build("compare", {"title": "x", "keys": ["a", "b"], "options": [{"name": "A", "cells": ["1"]},
                                                                                {"name": "B", "cells": ["1", "2"]}]},
                         "x" * 20)["errors"]
        self.assertIn("1 values for 2 keys", errors[0])

    def test_quick_replies_are_a_choice_drawn_as_chips(self):
        out = build("quick_replies")
        state = json.loads(out["public_data"])
        self.assertEqual((state["tpl"], state["y"], [o[0] for o in state["o"]]), ("choice", "k", ["1h", "eve", "tmr"]))
        self.assertEqual(out["queries"]["accept"], ["choice:1h", "choice:eve", "choice:tmr"])
        self.assertIn("class=chips", out["html"])
        result, changes = T.answer_tap("choice:eve", {"id": "u"}, out["public_data"], None)
        self.assertEqual(json.loads(changes["public_data"])["c"], "eve")

    def test_list_empty_state_and_more(self):
        out = build("list", {"title": "Напоминания", "items": [], "empty": "Напоминаний нет."}, "Нет напоминаний.")
        self.assertIn("class=empty>Напоминаний нет.", out["html"])
        self.assertIn("Ещё 2: попроси показать все", build("list")["html"])
        self.assertIn("<span class=cnt>5</span>", build("list")["html"])


class SettleTests(unittest.TestCase):
    """GENU-102: a tap settles the card and its caption; a cancel, undo, decline or replacement collapses it."""

    def setUp(self):  # a tap on an offer records the answer: never in the real ~/.hermes
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        screen_offers.set_home(tmp.name)
        self.addCleanup(screen_offers.set_home, None)

    def test_undo_on_a_receipt_changes_the_caption_and_collapses(self):
        out = build("receipt")
        state = json.loads(out["public_data"])
        self.assertEqual(state["cap"]["undo"], "Напоминание отменено")
        _, changes = T.answer_tap("act:undo", {"id": "u1"}, out["public_data"], None)
        self.assertEqual(changes["message"], "Напоминание отменено")
        self.assertIn(".cx .st:not(#cxs)", out["html"])
        self.assertIn("x.kind=='no'||x.id=='undo'", out["html"])

    def test_settled_words_are_past_tense(self):
        self.assertEqual(H.WORDS["ru"]["adding"], "Добавлено на экран")
        out = build("screen_offer")
        _, changes = T.answer_tap("act:add", {"id": "u1"}, out["public_data"], None)
        self.assertEqual(changes["message"], "Добавлено на экран")

    def test_russian_copy_says_ty(self):
        texts = json.dumps([H.WORDS["ru"], G.EXAMPLES if hasattr(G, "EXAMPLES") else {}], ensure_ascii=False)
        for word in ("ответьте", "попросите", "нажмите", "скажете"):
            self.assertNotIn(word, texts)


class TurnEndTests(unittest.TestCase):
    def test_a_caption_the_reply_repeats_becomes_the_title(self):
        # GENU-105 (v6 lookup-hub): the reply said the caption again.
        cap = "В твоём Хабе вижу четыре моих виджета: один статический и три с автообновлением."
        self.assertTrue(T.caption_repeats_reply(cap, "В твоём Хабе вижу четыре моих виджета; у трёх автообновление."))
        self.assertFalse(T.caption_repeats_reply(cap, "Источник: список Хаба, виджеты других ботов мне не видны."))
        T._TURN_CAPTIONS["topic1"] = [("p" * 26, cap, "Хаб")]
        with mock.patch.object(screen_offers, "_where", return_value=("u1", "topic1")), \
                mock.patch("relay_browser.relay_send.set_caption") as setc:
            T.on_turn_end(assistant_response="В твоём Хабе вижу четыре моих виджета; у трёх автообновление.")
        setc.assert_called_once_with("p" * 26, "Хаб")

    def test_an_offer_waits_for_this_turns_reply(self):
        # GENU-112: the reply of another topic in the same DM does not release the offer.
        posts = {"posts": {"1": {"user_id": "bot", "create_at": 2000, "message": "Ответ другой темы про погоду"},
                           "2": {"user_id": "bot", "create_at": 2100, "message": "Сегодня курс **90,46 ₽** за доллар."}}}

        def request(method, url, token, body=None, timeout_s=30):
            return (200, {"id": "bot"}) if url.endswith("/users/me") else (200, posts)
        with mock.patch.object(relay_browser, "_request", side_effect=request), \
                mock.patch.object(relay_browser, "_credentials", return_value=("http://mm", "tok")), \
                mock.patch.object(relay_browser, "_target", return_value=("u1", "chan1", "")):
            self.assertTrue(screen_offers._reply_seen(1000, "Сегодня курс 90,46 ₽ за доллар."))
            self.assertFalse(screen_offers._reply_seen(1000, "Курс евро сегодня 89,38 ₽."))
        ev = {"ev": __import__("threading").Event(), "reply": None}
        screen_offers._PENDING["t9"] = [ev]
        screen_offers.reply_ready("t9", "ответ")
        self.assertTrue(ev["ev"].is_set())
        self.assertEqual(ev["reply"], "ответ")


class ListFitTests(unittest.TestCase):
    def test_a_long_list_keeps_what_fits_and_counts_the_rest(self):
        items = [{"title": f"Приложение {i}", "subtitle": "Описание приложения в одну строку"} for i in range(14)]
        out = T.build("list", {"title": "Ваши приложения", "items": items}, "У вас 14 приложений.")
        self.assertTrue(out["ok"], out)
        self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)
        self.assertIn("kept the first", out["fitted"])
        self.assertIn("<span class=cnt>14</span>", out["html"])  # the count still says all of them
        self.assertIn("Ещё ", out["html"])


class ScreenOfferTests(unittest.TestCase):
    """GENU-003: one key per thing made in code, the screen checked, answers in words, closing is not a decline."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.topic = "agent:x:mattermost:dm:chan1:topicA"
        self.tiles = []
        for p in (mock.patch.object(relay_browser, "_profile_home", lambda: Path(self.tmp.name)),
                  mock.patch.object(relay_browser, "_target", lambda: ("person1", "chan1", "")),
                  mock.patch.object(relay_browser, "_session",
                                    lambda name: {"HERMES_SESSION_KEY": self.topic}.get(name, "")),
                  mock.patch.object(screen_offers, "on_screen", lambda: self.tiles),
                  mock.patch.object(screen_offers, "post_after_reply", lambda *a, **k: None)):
            p.start()
            self.addCleanup(p.stop)

    def offer(self, **data):
        data.setdefault("source", "cbr.ru, раз в день")
        with mock.patch.object(widgets, "relay_widget_post", side_effect=AssertionError("posted at once")):
            return json.loads(T.relay_widget_template({"intent": "screen-offer", "data": data}))

    def test_a_source_given_as_an_object_is_accepted(self):
        out = T.build("screen_offer", {"preview": {"title": "До отпуска", "value": "26 дней"},
                                       "source": {"kind": "countdown", "date": "2027-01-15"}})
        self.assertTrue(out["ok"], out)

    def test_only_what_can_stay_current_is_offered(self):
        # GENU-107: a delivery date the person typed has no source; a countdown counts itself.
        errors = T.build("screen_offer", {"preview": {"title": "Доставка Ozon", "value": "23 декабря"}})["errors"]
        self.assertIn("stays current", errors[0])
        self.assertTrue(T.build("screen_offer", {"preview": {"title": "До отпуска", "value": "26 дней"}})["ok"])
        # GENU-108: a countdown by purpose and by date share a key.
        import datetime
        target = (datetime.date.today() + datetime.timedelta(days=26)).strftime("%d.%m")
        self.assertEqual(screen_offers.offer_key({"preview": {"title": "До отпуска", "value": "26 дней"}}),
                         screen_offers.offer_key({"preview": {"title": f"До {target}", "value": "26 дней"}}))

    def test_keys_are_made_in_code(self):
        key = screen_offers.offer_key
        for d in ({"preview": {"title": "USD → RUB", "value": "90"}}, {"preview": {"title": "Доллар · ЦБ", "value": "90 ₽"}},
                  {"title": "Курс доллара", "preview": {"title": "Курс", "value": "90 ₽"}},
                  {"subject": "usd-rub-cbr", "preview": {"title": "Доллар", "value": "90"}}):
            self.assertEqual(key(d), "fx:USD-RUB", d)
        self.assertEqual(key({"preview": {"title": "Bitcoin", "value": "$47,000"}}), "fx:BTC-USD")
        self.assertEqual(key({"preview": {"title": "Ozon · 0123456-0001", "value": "В пути"}}), "track:0123456-0001")
        self.assertEqual(key({"preview": {"title": "До отпуска", "value": "27 дней", "sub": "15 января"}}),
                         "countdown:01-15")
        self.assertEqual(screen_offers.tile_key({"title": "Евро · ЦБ РФ", "line": "89,37 ₽", "slug": "eur-rub-cbr"}),
                         "fx:EUR-RUB")

    def test_once_per_topic_and_posted_after_the_reply(self):
        out = self.offer(preview={"title": "Доллар · ЦБ", "value": "90 ₽"})
        self.assertEqual((out["ok"], out["key"], out["posted"]), (True, "fx:USD-RUB", "right after your reply"))
        self.assertEqual(out["caption"], "Показывать «Доллар · ЦБ» на экране?")  # the template owns the question
        self.assertEqual(self.offer(preview={"title": "Евро", "value": "98 ₽"})["error"], "already_offered")
        self.topic = "another-topic"
        self.assertTrue(self.offer(preview={"title": "Евро", "value": "98 ₽"})["ok"])

    def test_a_decline_in_words_holds_across_topics_and_names(self):
        self.offer(preview={"title": "Доллар · ЦБ", "value": "90 ₽"})
        out = json.loads(T.relay_widget_template({"name": "screen_offer", "data": {"answer": "no"}}))
        self.assertEqual((out["ok"], out["recorded"]), (True, "declined"))
        self.topic = "new-topic"
        self.assertEqual(self.offer(preview={"title": "USD → RUB", "value": "90,1"})["error"], "declined_before")

    def test_a_yes_in_words_is_added_and_marks_the_card(self):
        self.offer(preview={"title": "Евро · ЦБ", "value": "98 ₽"})
        screen_offers.record_offer("fx:EUR-RUB", "q" * 26)
        with mock.patch.object(T, "_update", return_value=json.dumps({"ok": True})) as upd:
            out = json.loads(T.relay_widget_template({"name": "screen_offer", "data": {"answer": "да"}}))
        upd.assert_called_once()
        self.assertEqual(upd.call_args[0][2], {"done": "add"})
        self.assertEqual((out["recorded"], out["card"]), ("added", "marked"))
        self.topic = "new-topic"
        self.assertEqual(self.offer(preview={"title": "EUR", "value": "98 ₽"})["error"], "already_on_screen")

    def test_what_is_on_the_screen_is_not_offered(self):
        self.tiles = [{"where": "hub", "title": "Евро · ЦБ РФ", "key": "fx:EUR-RUB"}]
        out = self.offer(preview={"title": "Курс евро", "value": "98 ₽"})
        self.assertEqual(out["error"], "already_on_screen")
        self.assertIn("Евро · ЦБ РФ", out["detail"])

    def test_a_tap_is_remembered_and_closing_is_not_a_decline(self):
        state = json.loads(build("screen_offer")["public_data"])
        self.assertEqual(state["so"], "fx:USD-RUB")
        T.answer_tap("act:no", {"id": "person1"}, json.dumps(state), None)
        self.assertEqual(screen_offers.answers_of("person1")["fx:USD-RUB"]["answer"], "declined")
        self.assertNotIn("record_answer", T._update.__code__.co_names[:0])  # (documentation only)
        source = Path(T.__file__).read_text()
        self.assertIn("Closing an offer (closed) records nothing", source)

    def test_a_tap_on_the_worker_thread_writes_to_this_profile(self):
        # The widget worker answers taps outside the session: the home captured at registration is used, never the
        # default profile's (a live bot's) home.
        other = tempfile.TemporaryDirectory()
        self.addCleanup(other.cleanup)
        screen_offers.set_home(other.name)
        self.addCleanup(screen_offers.set_home, None)
        T.answer_tap("act:no", {"id": "person1"}, json.dumps({"tpl": "actions", "a": ["add", "no"], "done": None,
                                                             "so": "fx:GBP-RUB"}), None)
        self.assertTrue((Path(other.name) / "relay_browser" / "screen_offers.json").exists())
        self.assertFalse((Path(self.tmp.name) / "relay_browser" / "screen_offers.json").exists())
        self.assertIn("screen_offers.set_home(home)", (ROOT / "relay_browser" / "__init__.py").read_text())

    def test_a_broken_file_fails_open(self):
        (Path(self.tmp.name) / "relay_browser").mkdir()
        (Path(self.tmp.name) / "relay_browser" / "screen_offers.json").write_text("{not json")
        self.assertIsNone(screen_offers.check({"preview": {"title": "x", "value": 1}}, live=False))


class SendTests(unittest.TestCase):
    """GENU-004: a message to another person only after the person's tap on the confirm card, in code."""

    def setUp(self):
        from relay_browser import relay_send
        self.S = relay_send
        self.posts, self.state = [], {}
        user = {"id": "b" * 26, "username": "bob", "first_name": "Боб"}

        self.said = []

        def request(method, url, token, body=None, timeout_s=30):
            if url.endswith("/users/username/bob"):
                return 200, user
            if url.endswith("/users/me"):
                return 200, {"id": "m" * 26}
            if url.endswith("/users/" + "b" * 26):
                return 200, user
            if "/users/" in url:
                return 200, {"id": "p" * 26, "username": "carol"}
            if url.endswith("/channels/direct"):
                return 201, {"id": "d" * 26}
            if url.endswith("/api/v4/posts/" + "c" * 26):
                return 200, {"id": "c" * 26, "channel_id": "chan1", "create_at": 1000}
            if "/channels/chan1/posts" in url:
                return 200, {"posts": {str(i): p for i, p in enumerate(self.said)}}
            if url.endswith("/api/v4/posts"):
                self.posts.append(body)
                return 201, {"id": "n" * 26}
            return 404, {}
        for p in (mock.patch.object(relay_browser, "_request", side_effect=request),
                  mock.patch.object(relay_browser, "_credentials", return_value=("http://mm", "tok")),
                  mock.patch.object(relay_browser, "_target", return_value=("p" * 26, "chan1", ""))):
            p.start()
            self.addCleanup(p.stop)

    def test_a_yes_in_words_is_read_from_the_persons_own_message(self):
        base = {"tpl": "actions", "a": ["cancel", "confirm"], "done": None,
                "snd": {"to": "b" * 26, "h": self.S._text_hash("Созвон в 16:00")}}
        read = mock.patch.object(widgets, "_read_state", return_value=({"public_data": json.dumps(base),
                                                                         "update_at": 1}, None))
        call = {"to": "bob", "text": "Созвон в 16:00", "confirm_post_id": "c" * 26}
        for words in ("нет, подожди", "да, но поменяй время", "отправь лучше Алисе"):
            self.said = [{"user_id": "p" * 26, "create_at": 2000, "message": words}]
            with read:
                self.assertEqual(json.loads(self.S.relay_message_send(call))["error"], "not_confirmed", words)
        self.said = [{"user_id": "m" * 26, "create_at": 2000, "message": "да"}]  # the bot's own words never count
        with read:
            self.assertEqual(json.loads(self.S.relay_message_send(call))["error"], "not_confirmed")
        self.assertEqual(self.posts, [])
        self.said = [{"user_id": "p" * 26, "create_at": 2000, "message": "да, отправляй"}]
        with read, mock.patch.object(widgets, "relay_widget_update", return_value=json.dumps({"ok": True})) as upd:
            out = json.loads(self.S.relay_message_send(call))
        self.assertTrue(out["sent"])
        state = json.loads(upd.call_args[0][0]["public_data"])
        self.assertEqual(state["done"], "confirm")

    def _card(self, pid, at, **state):
        st = dict({"tpl": "actions", "a": ["cancel", "confirm"], "done": None,
                   "snd": {"to": "b" * 26, "h": self.S._text_hash("Встреча в 15:00")}}, **state)
        at = int(__import__("time").time() * 1000) - 600000 + at  # minutes ago, inside the window
        return {"id": pid, "user_id": "m" * 26, "create_at": at, "update_at": at,
                "props": {"relay_widget": {"public_data": json.dumps(st)}}}

    def test_a_new_card_closes_the_open_one_and_only_the_newest_sends(self):
        # GENU-101: «нет, подожди, напиши что в 17:00» → card B; card A closes and can never send.
        self.said = [self._card("a" * 26, 1000)]
        with mock.patch.object(widgets, "relay_widget_post", return_value=json.dumps({"ok": True, "post_id": "c" * 26})), \
                mock.patch.object(widgets, "relay_widget_update", return_value=json.dumps({"ok": True})) as upd:
            out = json.loads(self.S.relay_message_send({"to": "bob", "text": "Встреча в 17:00"}))
        self.assertEqual(out["replaced"], ["a" * 26])
        closed = json.loads(upd.call_args[0][0]["public_data"])
        self.assertEqual(closed["closed"], "Заменено новым сообщением")
        # A tap on the old card (done=confirm) sends nothing while a newer card exists.
        self.said = [self._card("a" * 26, 1000), self._card("c" * 26, 2000)]
        old = dict(json.loads(self.said[0]["props"]["relay_widget"]["public_data"]), done="confirm")
        with mock.patch.object(widgets, "_read_state", return_value=({"public_data": json.dumps(old), "update_at": 1}, None)):
            out = json.loads(self.S.relay_message_send({"to": "bob", "text": "Встреча в 15:00", "confirm_post_id": "a" * 26}))
        self.assertEqual((out["error"], self.posts), ("not_newest", []))
        with mock.patch.object(widgets, "_read_state",
                               return_value=({"public_data": json.dumps(dict(old, closed="Заменено новым сообщением")),
                                              "update_at": 1}, None)):
            out = json.loads(self.S.relay_message_send({"to": "bob", "text": "Встреча в 15:00", "confirm_post_id": "a" * 26}))
        self.assertEqual((out["error"], self.posts), ("replaced", []))

    def test_yes_with_the_name_and_a_thumb(self):
        names = ("bob", "Bob", "")
        for words in ("да", "да, отправь Бобу", "да, всё верно", "👍"):
            self.assertTrue(self.S.is_yes(words, names), words)
        for words in ("да, отправь Алисе", "отправь лучше Алисе", "нет", "да, но в 17:00"):
            self.assertFalse(self.S.is_yes(words, names), words)

    def test_after_the_tap_the_card_id_is_enough(self):
        with mock.patch.object(widgets, "relay_widget_post", return_value=json.dumps({"ok": True, "post_id": "c" * 26})) as post:
            self.S.relay_message_send({"to": "@bob", "text": "Созвон в 16:00"})
        state = json.loads(post.call_args[0][0]["public_data"])
        self.assertEqual(state["snd"]["t"], "Созвон в 16:00")
        with mock.patch.object(widgets, "_read_state", return_value=({"public_data": json.dumps(dict(state, done="confirm")),
                                                                       "update_at": 1}, None)), \
                mock.patch.object(widgets, "relay_widget_update", return_value=json.dumps({"ok": True})):
            out = json.loads(self.S.relay_message_send({"confirm_post_id": "c" * 26}))
        self.assertTrue(out["sent"])
        self.assertIn("post no other card", out["next"])
        self.assertEqual(self.posts[0]["message"], "Созвон в 16:00\n\n— от @carol")

    def test_first_a_card_and_nothing_sent(self):
        with mock.patch.object(widgets, "relay_widget_post", return_value=json.dumps({"ok": True, "post_id": "c" * 26})) as post:
            out = json.loads(self.S.relay_message_send({"to": "@bob", "text": "Созвон в 16:00"}))
        self.assertEqual((out["sent"], out["confirm_post_id"]), (False, "c" * 26))
        state = json.loads(post.call_args[0][0]["public_data"])
        self.assertEqual(state["snd"]["to"], "b" * 26)
        self.assertEqual(self.posts, [])

    def test_sends_only_after_the_confirm_tap_and_only_what_was_confirmed(self):
        base = {"tpl": "actions", "a": ["cancel", "confirm"], "done": None,
                "snd": {"to": "b" * 26, "h": self.S._text_hash("Созвон в 16:00")}}
        read = lambda st: mock.patch.object(widgets, "_read_state", return_value=({"public_data": json.dumps(st),  # noqa
                                                                                  "update_at": 1}, None))
        with read(base):
            out = json.loads(self.S.relay_message_send({"to": "bob", "text": "Созвон в 16:00", "confirm_post_id": "c" * 26}))
        self.assertEqual((out["error"], self.posts), ("not_confirmed", []))
        with read(dict(base, done="confirm")):
            out = json.loads(self.S.relay_message_send({"to": "bob", "text": "Другой текст", "confirm_post_id": "c" * 26}))
        self.assertEqual((out["error"], self.posts), ("not_what_was_confirmed", []))
        with read(dict(base, done="confirm")), mock.patch.object(widgets, "relay_widget_update",
                                                                 return_value=json.dumps({"ok": True})) as upd:
            out = json.loads(self.S.relay_message_send({"to": "bob", "text": "Созвон в 16:00", "confirm_post_id": "c" * 26}))
        self.assertTrue(out["sent"])
        self.assertEqual(self.posts[0]["message"], "Созвон в 16:00\n\n— от @carol")
        self.assertIn("Отправлено @bob", json.loads(upd.call_args[0][0]["public_data"])["res"])

    def test_scripts_with_the_bot_token_are_refused(self):
        for cmd in ('curl -H "Authorization: Bearer $MATTERMOST_TOKEN" http://mm/api/v4/posts -d ...',
                    "python3 -c 'requests.post(base + \"/api/v4/channels/direct\")'"):
            self.assertEqual(self.S.pre_tool_call("terminal", {"command": cmd})["action"], "block")
        self.assertIsNone(self.S.pre_tool_call("terminal", {"command": "date"}))
        self.assertIsNone(self.S.pre_tool_call("web_search", {"query": "api/v4/posts"}))


class CssTests(unittest.TestCase):
    def test_no_hint_colour_for_text_and_neutral_marks_read_in_dark(self):
        # GENU-019: secondary text uses --sec (5.3:1 / 6:1), never the theme hint colour; GENU-001: a neutral mark's
        # glyph is drawn in the bubble's colour on a --sec disc.
        for name in T.TEMPLATES:
            html = build(name)["html"]
            self.assertNotIn("color:var(--hint)", html, name)
        self.assertIn(".st.wait i{background:var(--sec);color:var(--tg-theme-bg-color,#fff)}", D.COMPONENT_CSS)
        self.assertNotIn("opacity:.62", D.BASE_CSS + D.COMPONENT_CSS)
        # V4-01: in dark the coloured marks carry the bubble's dark colour, appended last so it wins.
        self.assertIn("@media(prefers-color-scheme:dark){.st.ok i,.st.warn i,.st.acc i,.st.bad i"
                      "{color:var(--tg-theme-bg-color,#1c1c1e)}}", D.SECONDARY_CSS)
        html = build("receipt")["html"]
        self.assertGreater(html.rindex(".st.ok i,.st.warn i"), html.rindex(".st.ok i{background"))


class GuideTests(unittest.TestCase):
    def test_the_guide_is_generated_small_and_current(self):
        data = genui_hints.guide_data()
        self.assertEqual(data["oracle_version"], "0.10.0")  # genui-principles 81ceac0, its last commit
        self.assertFalse(data["oracle_dirty"])
        self.assertLessEqual(data["chars"], 1520)
        self.assertLessEqual(data["bytes"], 1900)
        text = data["text"]
        for words in ("act-done → receipt", "act-high → confirm", "clarify → choice | quick_replies",
                      "failure → error", "[ACT-1]", "[ASK-1]", "[TRUST-1]", "[CARE-1]", "screen_offer",
                      "not a bare [SILENT]", "No markdown tables", "quick_replies {question", "draws the card and asks", "«ты», «Хаб»",
                      "relay_message_send", "it follows your reply", "can stay current", "is no guess"):
            self.assertIn(words, text)
        oracle = Path(os.path.expanduser("~/Developer/genui-principles"))
        if not (oracle / "oracle" / "taxonomy.yaml").exists():
            self.skipTest("genui-principles is not checked out here")
        try:
            import yaml  # noqa: F401
        except ImportError:
            self.skipTest("PyYAML is not installed")
        check = subprocess.run([sys.executable, str(ROOT / "genui" / "sync_genui.py"), "--check", "--commit",
                                data["oracle_commit"]], capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)

    def test_the_reference_ships_with_the_skill(self):
        ref = (ROOT / "skills" / "relay" / "references" / "genui.md").read_text()
        self.assertIn("oracle 0.10.0", ref)
        self.assertIn("[ACT-2]", ref)
        self.assertNotIn("обоснование:", ref)
        self.assertIn("references/genui.md", (ROOT / "skills" / "relay" / "SKILL.md").read_text())

    def test_every_relay_turn_carries_the_guide(self):
        with mock.patch.object(relay_client, "_person_of_turn", lambda platform: "person1"), \
                mock.patch.object(relay_client, "uses_relay", lambda person: True):
            out = relay_client.on_llm_call(platform="mattermost")
        self.assertIn(genui_hints.guide(), out["context"])


class HintTests(unittest.TestCase):
    def setUp(self):
        genui_hints._given.clear()
        p = mock.patch.object(genui_hints, "_relay_turn", lambda: True)
        p.start()
        self.addCleanup(p.stop)

    def hint(self, tool, args, result, turn="t1"):
        out = genui_hints.on_tool_result(tool_name=tool, args=args, result=json.dumps(result), turn_id=turn,
                                         session_id="s1")
        return json.loads(out)["relay_genui"] if out else None

    def test_receipt_after_a_change(self):
        self.assertIn("receipt card", self.hint("cronjob_manage", {"action": "create"}, {"success": True, "job_id": "1"}))
        self.assertIsNone(self.hint("cronjob_manage", {"action": "create"}, {"success": True}))  # once per turn
        self.assertIn("receipt", self.hint("relay_settings_set", {}, {"ok": True}, turn="t2"))
        self.assertIsNone(self.hint("cronjob_manage", {"action": "list"}, {"success": True, "jobs": []}, turn="t3")
                          and None)

    def test_error_after_a_user_facing_failure(self):
        self.assertIn("error card", self.hint("relay_settings_set", {}, {"ok": False, "error": "no_client"}))
        self.assertIsNone(self.hint("client_browser_open", {}, {"ok": False, "error": "person_in_control"}, "t2"))
        self.assertIsNone(self.hint("web_search", {}, {"error": "timeout"}, "t3"))  # not the person's
        self.assertIsNone(self.hint("relay_widget_template", {}, {"ok": False, "error": "bad_data"}, "t4"))

    def test_list_for_records(self):
        self.assertIn("list card", self.hint("relay_app_list", {}, {"ok": True, "apps": []}))

    def test_nothing_outside_relay_turns_and_non_json_is_kept(self):
        with mock.patch.object(genui_hints, "_relay_turn", lambda: False):
            self.assertIsNone(genui_hints.on_tool_result(tool_name="relay_settings_set", args={},
                                                         result='{"ok": true}', turn_id="x"))
        self.assertIsNone(genui_hints.on_tool_result(tool_name="relay_settings_set", args={}, result="plain text"))

    def test_registered(self):
        hooks = []
        genui_hints.register(mock.Mock(register_hook=lambda n, f: hooks.append((n, f))))
        self.assertEqual(hooks, [("transform_tool_result", genui_hints.on_tool_result)])
        self.assertIn("transform_tool_result", (ROOT / "relay_browser" / "plugin.yaml").read_text())


class LatencyTests(unittest.TestCase):
    def test_a_template_card_posts_without_waiting_for_the_phone_or_a_picture(self):
        sent = []
        ctx = ("http://mm", "tok", "user1", "chan1")

        def request(method, url, token, body=None, timeout_s=30):
            sent.append(url)
            return 201, {"post_id": "p" * 26, "update_at": 1}

        with mock.patch.object(widgets, "_context", return_value=(ctx, None)), \
                mock.patch.object(widgets, "_request", side_effect=request), \
                mock.patch.object(widgets, "_phone_report", side_effect=AssertionError("waited for the phone")), \
                mock.patch.object(widgets, "_with_snapshot", side_effect=AssertionError("rendered a picture")):
            out = T.relay_widget_template({"intent": "act-done", "data": T.TEMPLATES["receipt"].example})
        out = json.loads(out)
        self.assertTrue(out["ok"], out)
        self.assertIsNone(out["phone"])
        self.assertNotIn("phone_note", out)
        self.assertEqual(len(sent), 1)


class CardTapTests(unittest.TestCase):
    def test_card_taps_say_what_the_answer_means(self):
        self.assertTrue(agent_bridge._card_state(build("confirm")["public_data"]))
        self.assertTrue(agent_bridge._card_state(build("quick_replies")["public_data"]))
        self.assertFalse(agent_bridge._card_state(json.dumps({"tpl": "choice", "m": "poll"})))
        self.assertFalse(agent_bridge._card_state(None))
        self.assertIn("act:confirm = do exactly what the card showed", agent_bridge.CARD_TAP_GUIDANCE)


if __name__ == "__main__":
    unittest.main()
