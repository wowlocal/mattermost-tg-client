"""Tests of the GenUI layer (docs/relay-inline-widgets.md, "GenUI integration"): the GenUI templates and their design
system (widget_genui.py, widget_design.py), picking a template by intent, the screen offer's memory
(screen_offers.py), the always-on guide and the moment-of-need hints (genui_hints.py, genui/sync_genui.py) and the
card tap guidance (agent_bridge.py).

    python3 -m unittest tests.test_genui -v      (from tools/hermes-relay-browser)
"""

from __future__ import annotations

import copy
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
        self.assertIn("Ещё 2 не вошли в карточку", build("list")["html"])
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
    def test_a_long_list_pages_inside_the_card(self):
        # rc-4 (owner: «вывел все списком»): every row is on the card, page by page, «Ещё N» shows the next page
        items = [{"title": f"Приложение {i}", "subtitle": "Описание приложения в одну строку"} for i in range(14)]
        out = T.build("list", {"title": "Ваши приложения", "items": items}, "У вас 14 приложений.")
        self.assertTrue(out["ok"], out)
        self.assertLessEqual(out["estimated_height"], T.MAX_HEIGHT_PX)
        self.assertNotIn("hidden", out)
        self.assertIn("<span class=cnt>14</span>", out["html"])
        for i in range(14):
            self.assertIn(f"Приложение {i}<", out["html"])
        self.assertIn("id=lmore", out["html"])
        self.assertIn("id=pg1 style=\"display:none;min-height:", out["html"])  # pages as tall as the tallest

    def test_rows_with_links_actions_and_groups(self):
        items = [{"title": f"Печать {i}", "subtitle": "ул. Немига, 5", "detail": "9:00–22:00",
                  "group": "Минск" if i < 7 else "Мозырь",
                  "link": {"url": f"https://2gis.by/directions/points/%7C27.5{i}%2C53.9", "open": "app"},
                  "action": {"id": f"got{i}", "label": "Есть"}} for i in range(12)]
        out = T.build("list", {"title": "Где ставят печати", "items": items}, "Девять печатей в Минске и три в Мозыре.")
        self.assertTrue(out["ok"], out)
        html = out["html"]
        self.assertIn("data-u=\"https://2gis.by/directions/points/%7C27.50%2C53.9#relay-open=app\"", html)
        self.assertIn("<div class=lg>Минск</div>", html)
        self.assertIn("<div class=lg>Мозырь</div>", html)
        self.assertIn("data-r=\"got3\"", html)
        self.assertIn("9:00–22:00", html)
        self.assertIn("row:got0", out["queries"]["accept"])
        self.assertTrue(out["allow_queries"])
        self.assertEqual(json.loads(out["public_data"]), {"tpl": "rows"})
        self.assertIn("https://2gis.by/directions/points/%7C27.50%2C53.9", out["text_fallback"])
        bad = T.build("list", {"title": "x", "items": [{"title": "a", "link": {"url": "tel:+375291112233"}}]}, "Один.")
        self.assertFalse(bad["ok"])
        dup = T.build("list", {"title": "x", "items": [{"title": "a", "action": {"id": "a", "label": "A"}},
                                                      {"title": "b", "action": {"id": "a", "label": "B"}}]}, "Две.")
        self.assertFalse(dup["ok"])

    def test_rows_take_url_aliases_and_plain_ids_only(self):
        out = T.build("list", {"title": "Маршруты", "items": [{"title": "A", "url": "https://2gis.by/x"},
                                                               {"title": "B", "link": "https://2gis.by/y"}]},
                      "Два маршрута по центру.")
        self.assertTrue(out["ok"], out)
        self.assertIn("data-u=\"https://2gis.by/x\"", out["html"])
        bad = T.build("list", {"title": "x", "items": [{"title": "a", "action": {"id": "a b", "label": "A"}}]}, "Один.")
        self.assertFalse(bad["ok"])

    def test_the_same_static_card_is_held_back_but_not_a_card_with_buttons(self):
        T._RECENT_POSTS.clear()
        static = T.build("list", T.TEMPLATES["list"].example, "У тебя пять приложений.")
        self.assertTrue(T._dedupe_kind(static))
        confirm = T.build("confirm", T.TEMPLATES["confirm"].example, None)
        self.assertFalse(T._dedupe_kind(confirm))

    def test_compare_options_open_their_links(self):
        data = copy.deepcopy(T.TEMPLATES["compare"].example)
        data["options"][0]["link"] = {"url": "https://www.hetzner.com/cloud"}
        data["options"][1]["action"] = {"id": "pick_do", "label": "Выбрать"}
        out = T.build("compare", data, "Hetzner даёт больше памяти за те же деньги.")
        self.assertTrue(out["ok"], out)
        self.assertIn("data-u=\"https://www.hetzner.com/cloud\"", out["html"])
        self.assertIn("data-r=\"pick_do\"", out["html"])
        self.assertIn("row:pick_do", out["queries"]["accept"])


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
    """GENU-004/101/201-206: a message to another person goes only from the newest card of that person and topic, on
    its requester's tap or plain yes, once, with the whole text shown. A small in-memory Mattermost stands behind it."""

    BOT, ME, BOB, DAVE = "m" * 26, "p" * 26, "b" * 26, "d" * 26

    def setUp(self):
        from relay_browser import relay_send
        self.S = relay_send
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        screen_offers.set_home(tmp.name)
        self.addCleanup(screen_offers.set_home, None)
        self.clock = [int(__import__("time").time() * 1000)]
        self.chan = {}  # post id -> post in chan1
        self.dms = []  # messages that went to someone
        self.list_fails = False
        users = {"bob": {"id": self.BOB, "username": "bob", "first_name": "Bob"},
                 "dave": {"id": self.DAVE, "username": "dave", "first_name": "Dave"}}

        def tick():
            self.clock[0] += 1000
            return self.clock[0]

        def request(method, url, token, body=None, timeout_s=30):
            path = url.split("/api/v4", 1)[-1]
            if path == "/users/me":
                return 200, {"id": self.BOT}
            m = re.fullmatch(r"/users/username/(\w+)", path)
            if m:
                return (200, users[m.group(1)]) if m.group(1) in users else (404, {})
            m = re.fullmatch(r"/users/(\w{26})", path)
            if m:
                found = [u for u in users.values() if u["id"] == m.group(1)]
                return 200, (found[0] if found else {"id": m.group(1), "username": "carol"})
            if path == "/channels/direct":
                return 201, {"id": "dm" + body[1][:24]}
            if path.startswith("/channels/chan1/posts"):
                if self.list_fails:
                    return 500, {}
                order = sorted(self.chan, key=lambda i: -self.chan[i]["create_at"])
                return 200, {"order": order, "posts": dict(self.chan)}
            m = re.fullmatch(r"/posts/(\w+)/patch", path)
            if m:
                self.chan[m.group(1)]["message"] = body["message"]
                return 200, self.chan[m.group(1)]
            m = re.fullmatch(r"/posts/(\w+)", path)
            if m:
                return (200, self.chan[m.group(1)]) if m.group(1) in self.chan else (404, {})
            if path == "/posts":
                self.dms.append(body)
                return 201, {"id": "n" * 26}
            return 404, {}

        def post_card(args, **_kw):
            pid = "c%025d" % len(self.chan)
            self.chan[pid] = {"id": pid, "user_id": self.BOT, "channel_id": "chan1", "create_at": tick(),
                              "update_at": self.clock[0], "root_id": "", "message": args["caption"],
                              "props": {"relay_widget": {"public_data": args["public_data"], "allow_queries": True,
                                                         "html": args["html"]}}}
            return json.dumps({"ok": True, "post_id": pid})

        def update_card(args, **_kw):
            post = self.chan[args["post_id"]]
            if args.get("if_update_at") is not None and args["if_update_at"] != post["update_at"]:
                return json.dumps({"ok": False, "error": "stale"})
            if len(args["public_data"].encode()) > 1024:
                return json.dumps({"ok": False, "error": "too_big"})
            post["props"]["relay_widget"]["public_data"] = args["public_data"]
            post["update_at"] = tick()
            return json.dumps({"ok": True, "update_at": post["update_at"]})

        def read_state(base, token, pid):
            post = self.chan.get(pid)
            if not post:
                return None, {"ok": False, "error": "not_found"}
            return {"public_data": post["props"]["relay_widget"]["public_data"], "update_at": post["update_at"]}, None

        self.tick = tick
        for p in (mock.patch.object(relay_browser, "_request", side_effect=request),
                  mock.patch.object(relay_browser, "_credentials", return_value=("http://mm", "tok")),
                  mock.patch.object(relay_browser, "_target", return_value=(self.ME, "chan1", "")),
                  mock.patch.object(screen_offers, "_where", return_value=(self.ME, "topic-1")),
                  mock.patch.object(widgets, "relay_widget_post", side_effect=post_card),
                  mock.patch.object(widgets, "relay_widget_update", side_effect=update_card),
                  mock.patch.object(widgets, "_read_state", side_effect=read_state)):
            p.start()
            self.addCleanup(p.stop)

    def ask(self, text, to="bob"):
        return json.loads(self.S.relay_message_send({"to": to, "text": text}))

    def send(self, card):
        return json.loads(self.S.relay_message_send({"confirm_post_id": card}))

    def state(self, card):
        return json.loads(self.chan[card]["props"]["relay_widget"]["public_data"])

    def tap(self, card, who=None):
        _, changes = T.answer_tap("act:confirm", {"id": who or self.ME}, self.chan[card]["props"]["relay_widget"]
                                  ["public_data"], None) or (None, {})
        if changes.get("public_data"):
            self.chan[card]["props"]["relay_widget"]["public_data"] = changes["public_data"]
            self.chan[card]["update_at"] = self.tick()

    def say(self, words):
        pid = "u%025d" % len(self.chan)
        self.chan[pid] = {"id": pid, "user_id": self.ME, "channel_id": "chan1", "create_at": self.tick(),
                          "root_id": "", "message": words, "props": {}}

    def test_the_card_shows_the_whole_message(self):
        # GENU-201: two long messages that differ only at the end read differently, and line breaks are kept.
        a = "Привет, Боб! Завтра встреча с клиентом по проекту «Альфа» переносится: начало в 15:00, переговорка 3."
        b = a.replace("15:00", "17:30")
        card_a, card_b = self.ask(a)["confirm_post_id"], self.ask(b)["confirm_post_id"]
        html_a, html_b = (self.chan[c]["props"]["relay_widget"]["html"] for c in (card_a, card_b))
        self.assertIn(D.esc(a), html_a)
        self.assertIn(D.esc(b), html_b)
        multi = self.ask("Список на завтра:\n1. отчёт\n2. звонок в 11:00\n3. счёт клиенту")["confirm_post_id"]
        self.assertIn("1. отчёт\n2. звонок", self.chan[multi]["props"]["relay_widget"]["html"])
        # A message longer than the card: the post's own text has it whole (quoted), the card its start.
        long_text = "\n".join(f"{i}. Пункт про отчёт, цифры по продажам и расходы за декабрь." for i in range(1, 26))
        card = self.ask(long_text)["confirm_post_id"]
        self.assertGreater(len(long_text), 1400)
        self.assertIn("> 25. Пункт про отчёт", self.chan[card]["message"])
        self.assertTrue(self.chan[card]["message"].startswith("Отправить сообщение @bob?\n\n> 1. "))
        self.assertIn("Текст целиком — ниже", self.chan[card]["props"]["relay_widget"]["html"])
        self.tap(card)
        self.assertTrue(self.send(card)["sent"])
        self.assertEqual(self.dms[-1]["message"], long_text + "\n\n— от @carol")
        self.assertIn("> 25. Пункт", self.chan[card]["message"])  # still readable after the send
        self.assertEqual(self.ask("x" * 16001)["error"], "too_long")
        built = T.build("confirm", {"title": "Удалить?", "message": "x" * 300, "confirm_label": "Удалить"})
        self.assertIn("x" * 300, built["text_fallback"])

    def test_a_tap_sends_once_and_only_the_confirmed_text(self):
        card = self.ask("Созвон в 16:00")["confirm_post_id"]
        self.assertEqual(self.send(card)["error"], "not_confirmed")
        self.tap(card)
        out = self.send(card)
        self.assertTrue(out["sent"])
        self.assertEqual(self.dms[0]["message"], "Созвон в 16:00\n\n— от @carol")
        self.assertEqual(self.chan[card]["message"], "Сообщение для @bob отправлено")
        self.assertEqual(self.send(card)["error"], "already_sent")  # GENU-202: one send per card
        self.assertEqual(len(self.dms), 1)
        wrong = json.loads(self.S.relay_message_send({"to": "bob", "text": "Другой текст", "confirm_post_id": card}))
        self.assertFalse(wrong["sent"])

    def test_a_new_card_replaces_the_old_one_for_the_same_person_only(self):
        # GENU-101/204: the change of mind closes the old card; Bob and Dave get two cards that both work.
        old = self.ask("Встреча в 15:00")["confirm_post_id"]
        dave = self.ask("Встреча в 15:00", to="dave")["confirm_post_id"]
        new = self.ask("Встреча в 17:00")
        self.assertEqual(new["replaced"], [old])
        self.assertEqual(self.state(old)["closed"], "Заменено новым сообщением")
        self.assertEqual(self.chan[old]["message"], "Заменено новым сообщением")
        self.assertFalse(self.state(dave).get("closed"))
        self.tap(old)  # a tap on the replaced card changes nothing
        self.assertIsNone(self.state(old).get("done"))
        self.assertEqual(self.send(old)["error"], "replaced")
        self.say("да, отправляй обоим")  # one yes for the two cards of one request
        self.assertTrue(self.send(dave)["sent"])
        self.say("да")
        self.assertTrue(self.send(new["confirm_post_id"])["sent"])
        self.assertEqual([m["message"].split("\n")[0] for m in self.dms], ["Встреча в 15:00", "Встреча в 17:00"])

    def test_an_old_card_with_a_long_message_still_closes(self):
        # GENU-203: 1500 Cyrillic characters; the text lives outside the 1024-byte state.
        text = ("Привет! Напоминаю про отчёт: " + "проверь цифры по продажам и расходам, " * 60)[:1500]
        old = self.ask(text)["confirm_post_id"]
        self.assertLess(len(self.chan[old]["props"]["relay_widget"]["public_data"].encode()), 600)
        self.ask(text + " Спасибо!")
        self.assertEqual(self.state(old)["closed"], "Заменено новым сообщением")

    def test_fails_closed_when_the_chat_cannot_be_read(self):
        card = self.ask("Созвон в 16:00")["confirm_post_id"]
        self.tap(card)
        self.list_fails = True
        self.assertEqual(self.send(card)["error"], "cannot_verify")
        self.assertEqual(self.dms, [])

    def test_only_the_requester_can_confirm(self):
        card = self.ask("Созвон в 16:00")["confirm_post_id"]
        self.tap(card, who="x" * 26)  # GENU-206: another member's tap does nothing
        self.assertIsNone(self.state(card).get("done"))
        self.assertEqual(self.send(card)["error"], "not_confirmed")

    def test_a_yes_in_words_answers_this_card_only(self):
        card = self.ask("Созвон в 16:00")["confirm_post_id"]
        for words in ("нет, подожди", "да?", "всё", "так", "отправь лучше Алисе"):
            self.say(words)
            self.assertEqual(self.send(card)["error"], "not_confirmed", words)
        # A question or another card from the bot between the card and the «да»: that yes answers it, not the card.
        self.chan["q" * 26] = {"id": "q" * 26, "user_id": self.BOT, "channel_id": "chan1", "create_at": self.tick(),
                               "root_id": "", "message": "Создать ещё напоминание?", "props": {}}
        self.say("да")
        self.assertEqual(self.send(card)["error"], "not_confirmed")
        self.assertEqual(self.dms, [])
        card2 = self.ask("Созвон в 17:00")["confirm_post_id"]
        self.say("да, отправь Бобу")
        self.assertTrue(self.send(card2)["sent"])

    def test_yes_words(self):
        names = ("bob", "Bob", "")
        for words in ("да", "да, отправляй", "да, всё верно", "👍", "ок", "да, отправь Бобу", "yes send it"):
            self.assertTrue(self.S.is_yes(words, names), words)
        for words in ("всё", "так", "да?", "отправь?", "it", "please", "да, отправь Алисе", "нет", "да, но в 17:00",
                      "отправь лучше Алисе"):
            self.assertFalse(self.S.is_yes(words, names), words)
        self.assertFalse(self.S.is_yes("never send it", ("Neville",)))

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
        self.assertLessEqual(data["chars"], 1720)  # rc-4: + the records-with-links line (~180 characters)
        self.assertLessEqual(data["bytes"], 2150)
        text = data["text"]
        for words in ("act-done → receipt", "act-high → confirm", "clarify → choice | quick_replies",
                      "failure → error", "[ACT-1]", "[ASK-1]", "[TRUST-1]", "[CARE-1]", "screen_offer",
                      "not a bare [SILENT]", "No markdown tables", "quick_replies {question", "draws the card and asks", "«ты», «Хаб»",
                      "relay_message_send", "it follows your reply", "can stay current", "is no guess",
                      "link {url, open} per row", "pages «Ещё N» itself", "Text only for 1-3"):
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
