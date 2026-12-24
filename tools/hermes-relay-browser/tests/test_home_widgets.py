"""Tests of the Home Screen widget tools (docs/relay-home-widgets.md; server plugin 0.18.0, Hermes 0.27.0):
relay_home_widget_post / update / remove / list against a fake plugin, the one-line value against the shared vectors
(infra/relay-browser/hub/home-vectors.json), the note and scoreboard fields, the fields merge, not_supported on an
older server, the errors, the registration and the skill.

Run from tools/hermes-relay-browser:
    python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import copy
import json
import sys
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import relay_browser  # noqa: E402
from relay_browser import home_widgets as home, hub, progress  # noqa: E402

USER, CHANNEL, BOT = "u" * 26, "c" * 26, "b" * 26
VECTORS = ROOT.parent.parent / "infra" / "relay-browser" / "hub" / "home-vectors.json"


class FakePlugin:
    """/v1/home as plugin 0.18.0 answers it, in memory (the fields merge included); home=False: an older plugin."""

    def __init__(self):
        self.home = True
        self.cards: dict[str, dict] = {}
        self.removed: dict[str, int] = {}
        self.calls: list[tuple[str, str, dict | None]] = []
        self.rate_limit_next = 0
        self.full = False
        self.not_allowed = False
        self.posts = 0
        self.tap_before_next_patch = 0  # the person scores (side 0) between the tool's read and its PATCH

    def __call__(self, method, url, token, body=None, timeout_s=60):
        self.calls.append((method, url, copy.deepcopy(body)))
        path = url.split("/plugins/org.relaychat.browser", 1)[-1]
        if method == "GET" and path == "/v2/config":
            return 200, {"features": ["hub", "hub_live"] + (["home_widgets"] if self.home else [])}
        if not self.home:
            return 404, {"ok": False, "error": "not_found", "detail": "unknown route"}
        if self.not_allowed:
            return 403, {"ok": False, "error": "bot_not_allowed", "detail": "x"}
        if method == "GET" and path.startswith("/v1/home?"):
            q = urllib.parse.parse_qs(path.split("?", 1)[1])
            assert q["user_id"] == [USER] and q["channel_id"] == [CHANNEL], q
            return 200, {"widgets": [dict(c) for c in self.cards.values()], "removed": sorted(self.removed),
                         "removed_until": dict(self.removed), "limits": {"per_bot": 8, "per_person": 24, "used_by_you": len(self.cards)}}
        if method == "POST" and path == "/v1/home/widgets":
            slug = body["slug"]
            if slug in self.removed and not body.get("after_removal"):
                return 409, {"ok": False, "error": "removed_by_person", "removed_until": self.removed[slug], "detail": "x"}
            if self.full and slug not in self.cards:
                return 409, {"ok": False, "error": "home_full", "detail": "you already have 8 Home Screen widgets", "slugs": sorted(self.cards)}
            if self.rate_limit_next:
                self.rate_limit_next -= 1
                return 429, {"ok": False, "error": "rate_limited", "retry_after": 0.01}
            old = self.cards.get(slug)
            card = {"id": BOT + "." + slug, "bot": BOT, "slug": slug, "title": body["title"], "template": body["template"],
                    "fields": body["fields"], "data_rev": (old or {}).get("data_rev", 0) + 1, "created_at": 1,
                    "updated_at": 1765790000000, "link": body.get("link") or {"chat": True}}
            for key in ("visual", "live", "stale_after"):
                if key in body:
                    card[key] = body[key]
            same = old is not None and all(old.get(k) == card.get(k) for k in ("title", "template", "fields", "visual", "live"))
            self.cards[slug] = card if not same else old
            out = {"ok": True, "widget": self.cards[slug], "created": old is None}
            if same:
                out["not_modified"] = True
            elif body.get("announce") is True or (body.get("announce") is None and old is None):
                self.posts += 1
                out["post_id"] = f"post{self.posts}"
            return 200, out
        if method == "PATCH" and path.startswith("/v1/home/widgets/"):
            slug = path.rsplit("/", 1)[1]
            card = self.cards.get(slug)
            if card is None:
                return 404, {"ok": False, "error": "home_widget_not_found", "detail": "no such"}
            if self.rate_limit_next and "fields" in body:
                self.rate_limit_next -= 1
                return 429, {"ok": False, "error": "rate_limited", "retry_after": 0.01}
            if self.tap_before_next_patch:
                self.tap_before_next_patch -= 1
                card["fields"]["sides"][0]["score"] += 1
                card["data_rev"] += 1
            if body.get("if_data_rev") is not None and body["if_data_rev"] != card["data_rev"]:
                return 409, {"ok": False, "error": "stale", "data_rev": card["data_rev"]}
            if "fields" in body:
                if "template" in body:
                    card["fields"] = {k: v for k, v in body["fields"].items() if v is not None}
                else:
                    merged = dict(card["fields"])
                    for k, v in body["fields"].items():
                        if v is None:
                            merged.pop(k, None)
                        else:
                            merged[k] = v
                    card["fields"] = merged
                card["data_rev"] += 1
            for key in ("title", "template", "visual", "link", "stale_after"):
                if key in body:
                    card[key] = body[key]
            if "live" in body:
                if body["live"]:
                    card["live"] = body["live"]
                else:
                    card.pop("live", None)
            return 200, {"ok": True, "widget": card}
        if method == "DELETE" and path.startswith("/v1/home/widgets/"):
            slug = path.split("/v1/home/widgets/", 1)[1].split("?", 1)[0]
            return 200, {"ok": True, "removed": self.cards.pop(slug, None) is not None}
        return 404, {"ok": False, "error": "not_found", "detail": "unknown route"}


class Base(unittest.TestCase):
    def setUp(self):
        self.plugin = FakePlugin()
        patches = [mock.patch.object(home, "_target", return_value=(USER, CHANNEL, None)),
                   mock.patch.object(home, "_credentials", return_value=("http://mm", "tok")),
                   mock.patch.object(home, "_request", side_effect=lambda *a, **k: self.plugin(*a, **k)),
                   mock.patch.object(hub, "_request", side_effect=lambda *a, **k: self.plugin(*a, **k)),
                   mock.patch.object(hub.time, "sleep", lambda s: None)]
        hub._FEATURES.clear()
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def call(self, fn, args=None):
        return json.loads(fn(args or {}))

    def sent(self, method, path=None):
        return [c for c in self.plugin.calls if c[0] == method and (path is None or path in c[1])]

    def scoreboard(self):
        return self.call(home.relay_home_widget_post, {"slug": "pickleball", "title": "Пиклбол", "template": "scoreboard",
                                                       "fields": {"sides": [{"name": "Мы", "score": 0}, {"name": "Они", "score": 0}]}})


# MARK: the shared vectors and the fields


class VectorTests(unittest.TestCase):
    def setUp(self):
        self.cases = json.loads(VECTORS.read_text(encoding="utf-8"))

    def test_lines(self):
        accepted = [c for c in self.cases if c["accepted"]]
        self.assertGreater(len(accepted), 40)
        for c in accepted:
            self.assertEqual(home.home_line(c["template"], c["fields"]), c["line"], c["name"])

    def test_hermes_accepts_what_the_server_accepts_and_keeps_the_line(self):
        lenient = {"stat empty value"}  # Hermes asks for a value; the server stores an empty one
        for c in self.cases:
            if not c["accepted"] or c["name"] in lenient:
                continue
            fields, problem = home.normalize_fields(c["template"], c["fields"])
            self.assertIsNone(problem, c["name"])
            self.assertEqual(home.home_line(c["template"], fields), c["line"], c["name"])

    def test_hermes_refuses_what_the_server_refuses(self):
        # Hermes is lenient where it can repair (a "3" score is 3, a bool value is text): these it cannot.
        strict = {"stat spark of 13", "stat bad tone", "stat bad trend", "progress current past the steps",
                  "progress percent over 100", "progress percent below 0", "progress seven steps", "list nine rows",
                  "list no rows key", "list row without label", "note 601 characters", "note nothing", "note blank text",
                  "note when without offset", "note when in words", "note when zero", "note bad tone",
                  "scoreboard 21-character name", "scoreboard score below 0", "scoreboard score over 9999",
                  "scoreboard score fraction", "scoreboard one side", "scoreboard three sides", "scoreboard no sides",
                  "scoreboard serving 2", "scoreboard step 0", "scoreboard step 101", "fields of 2049 bytes",
                  "chart is not a home template yet", "snapshot is not a home template yet", "unknown template",
                  "fields not an object"}
        names = {c["name"] for c in self.cases}
        self.assertEqual(strict - names, set())
        for c in self.cases:
            if c["name"] in strict:
                self.assertFalse(c["accepted"], c["name"])
                fields, problem = home.normalize_fields(c["template"], c["fields"])
                self.assertIsNotNone(problem, c["name"])

    def test_parse_when(self):
        P = home.parse_when
        self.assertEqual(P("2026-12-15T14:30:00+03:00"), ("2026-12-15T14:30:00+03:00", None))
        self.assertEqual(P("2026-12-15 14:30+0300"), ("2026-12-15T14:30:00+03:00", None))
        self.assertEqual(P("2026-12-15T11:30:00Z"), ("2026-12-15T11:30:00+00:00", None))
        self.assertEqual(P("2026-12-15T11:30:00.25-05:00"), ("2026-12-15T11:30:00.25-05:00", None))
        self.assertEqual(P(1765798200000), (1765798200000, None))
        self.assertEqual(P(1765798200), (1765798200000, None))
        for bad in ("2026-12-15T14:30:00", "tomorrow", "2026-13-15T14:30:00+03:00", True, 0, ""):
            self.assertIsNotNone(P(bad)[1], bad)

    def test_lenient_fields(self):
        f, problem = home.normalize_fields("scoreboard", {"sides": {"Мы": "3", "Они": 1}, "step": "2"})
        self.assertIsNone(problem)
        self.assertEqual(f["sides"], [{"name": "Мы", "score": 3}, {"name": "Они", "score": 1}])
        self.assertEqual(f["step"], 2)
        f, _ = home.normalize_fields("scoreboard", {"sides": ["Мы", "Они"]})
        self.assertEqual(home.home_line("scoreboard", f), "Мы 0 : 0 Они")
        f, _ = home.normalize_fields("note", {"text": ["бюджет", "риски"]})
        self.assertEqual(f["text"], "• бюджет\n• риски")
        f, _ = home.normalize_fields("list", {"rows": ["Молоко", "Хлеб: 2"]})
        self.assertEqual(f["rows"], [{"label": "Молоко"}, {"label": "Хлеб", "value": "2"}])
        self.assertNotIn("title", home.normalize_fields("stat", {"value": 1})[0])  # the card's title is the default
        self.assertEqual(home.infer_template({"sides": []}), "scoreboard")
        self.assertEqual(home.infer_template({"when": 1}), "note")
        # The Hub keeps its own rules.
        self.assertIn("at most 4", hub.normalize_fields("list", {"rows": [{"label": str(i)} for i in range(5)]})[1])
        self.assertEqual(hub.normalize_fields("note", {"text": "x"})[1], "template is stat, progress or list")
        self.assertEqual(hub.normalize_fields("stat", {"value": 1}, "T")[0]["title"], "T")


# MARK: the tools


class PostTests(Base):
    def test_post(self):
        out = self.call(home.relay_home_widget_post, {
            "slug": "Parcel", "title": "Посылка DHL", "template": "progress", "visual": "📦", "stale_after": "6h",
            "fields": '{"steps": ["Отправлена", "Сортировка", "В пути", "Доставлена"], "current": "2", "eta": "завтра"}'})
        self.assertTrue(out["ok"], out)
        self.assertEqual((out["slug"], out["created"], out["line"], out["post_id"]), ("parcel", True, "В пути · 67%", "post1"))
        self.assertIn("«На экран «Домой»»", out["how_to_add"])
        self.assertIn("Add Widget", out["how_to_add"])
        self.assertIn("never say it was added", out["how_to_add"])
        self.assertIn("relay_home_widget_update", out["keep_current"])
        _, url, body = self.sent("POST")[0]
        self.assertTrue(url.endswith("/plugins/org.relaychat.browser/v1/home/widgets"))
        self.assertEqual((body["user_id"], body["channel_id"], body["template"], body["visual"], body["stale_after"]),
                         (USER, CHANNEL, "progress", {"icon": "📦"}, 21600))
        self.assertEqual(body["fields"]["current"], 2)
        self.assertNotIn("html", body)
        self.assertNotIn("title", body["fields"])
        self.assertNotIn("expires_in", body)  # no default end
        self.assertNotIn("announce", body)  # the server's default: announce

    def test_post_names_the_conversation_thread(self):
        # Vitalik review 2026-12-21: the «На экран «Домой»» message landed outside the topic the reply pointed from.
        from relay_browser import widgets
        with mock.patch.object(widgets, "_thread_root", return_value=("r" * 26, None)):
            out = self.call(home.relay_home_widget_post, {"slug": "rain", "title": "Дождь", "template": "note",
                                                         "fields": {"text": "Дождь через 20 минут"}})
        self.assertTrue(out["ok"], out)
        self.assertEqual(self.sent("POST")[0][2]["root_id"], "r" * 26)
        with mock.patch.object(widgets, "_thread_root", return_value=(None, None)):
            self.call(home.relay_home_widget_post, {"slug": "rain2", "title": "Дождь", "template": "note",
                                                   "fields": {"text": "Дождь"}})
        self.assertNotIn("root_id", self.sent("POST")[-1][2])

    def test_post_without_announce_and_unchanged(self):
        args = {"slug": "weather", "title": "Погода", "template": "stat", "fields": {"value": -3, "unit": "°C"}, "announce": False}
        out = self.call(home.relay_home_widget_post, args)
        self.assertIs(self.sent("POST")[0][2]["announce"], False)
        self.assertNotIn("post_id", out)
        self.assertIn("long-press", out["how_to_add"])
        out = self.call(home.relay_home_widget_post, dict(args, announce=True))
        self.assertEqual((out["replaced"], out["line"]), (True, "-3°C"))
        self.assertIn("nothing changed", out["note"])
        # A replace that changes values posts no second message unless announce is true.
        out = self.call(home.relay_home_widget_post, dict(args, fields={"value": -4, "unit": "°C"}, announce=None))
        self.assertNotIn("announce", self.sent("POST")[-1][2])
        self.assertNotIn("post_id", out)
        self.assertIn("long-press", out["how_to_add"])
        out = self.call(home.relay_home_widget_post, dict(args, fields={"value": -5, "unit": "°C"}, announce=True))
        self.assertIs(self.sent("POST")[-1][2]["announce"], True)
        self.assertEqual(out["post_id"], "post1")

    def test_scoreboard_post_says_scores_are_the_persons(self):
        out = self.scoreboard()
        self.assertEqual(out["line"], "Мы 0 : 0 Они")
        self.assertIn("never send scores", out["scores"])

    def test_bad_args(self):
        for args, words in (
            ({"title": "x", "template": "stat", "fields": {"value": 1}}, "slug"),
            ({"slug": "a", "template": "stat", "fields": {"value": 1}}, "title is required"),
            ({"slug": "a", "title": "x", "template": "chart", "fields": {"points": [1]}}, "not available for Home Screen widgets yet"),
            ({"slug": "a", "title": "x", "template": "stat"}, "needs fields"),
            ({"slug": "a", "title": "x", "template": "stat", "fields": {"value": 1}, "html": "<b>"}, "no html"),
            ({"slug": "a", "title": "x", "template": "note", "fields": {"text": "x", "when": "15:00"}}, "offset"),
            ({"slug": "a", "title": "x", "template": "note", "fields": {"text": "x"}, "visual": {"chart": "spark"}}, "this card is note"),
            ({"slug": "a", "title": "x", "template": "list", "fields": {"rows": [str(i) for i in range(9)]}}, "at most 8"),
        ):
            out = self.call(home.relay_home_widget_post, args)
            self.assertEqual(out["error"], "bad_args", args)
            self.assertIn(words, out["detail"], args)
        self.assertEqual(self.sent("POST"), [])

    def test_not_supported_on_an_older_server(self):
        self.plugin.home = False
        for fn, args in ((home.relay_home_widget_post, {"slug": "a", "title": "x", "template": "stat", "fields": {"value": 1}}),
                         (home.relay_home_widget_update, {"slug": "a", "fields": {"value": 2}}),
                         (home.relay_home_widget_remove, {"slug": "a"}),
                         (home.relay_home_widget_list, {})):
            out = self.call(fn, args)
            self.assertEqual(out["error"], "not_supported", fn)
            self.assertIn("update the server plugin", out["detail"])
        self.assertEqual([c[1].split("browser", 1)[1] for c in self.plugin.calls], ["/v2/config"] * 4)

    def test_errors(self):
        self.plugin.removed["parcel"] = 123
        out = self.call(home.relay_home_widget_post, {"slug": "parcel", "title": "x", "template": "stat", "fields": {"value": 1}})
        self.assertEqual((out["error"], out["removed_until"]), ("removed_by_person", 123))
        self.assertIn("after_removal: true", out["detail"])
        out = self.call(home.relay_home_widget_post, {"slug": "parcel", "title": "x", "template": "stat", "fields": {"value": 1}, "after_removal": True})
        self.assertTrue(out["ok"], out)
        self.plugin.full = True
        out = self.call(home.relay_home_widget_post, {"slug": "new", "title": "x", "template": "stat", "fields": {"value": 1}})
        self.assertEqual((out["error"], out["your_slugs"]), ("home_full", ["parcel"]))
        self.assertIn("relay_home_widget_update", out["detail"])
        self.plugin.full = False
        self.plugin.rate_limit_next = 1
        out = self.call(home.relay_home_widget_post, {"slug": "new", "title": "x", "template": "stat", "fields": {"value": 1}})
        self.assertTrue(out["ok"], out)  # waited once
        self.plugin.not_allowed = True
        out = self.call(home.relay_home_widget_list)
        self.assertEqual(out["error"], "bot_not_allowed")
        self.assertIn("WidgetBots", out["detail"])

    def test_no_client(self):
        with mock.patch.object(home, "_target", return_value=(None, None, "not in a Mattermost chat")):
            self.assertEqual(self.call(home.relay_home_widget_list)["error"], "no_client")


class UpdateTests(Base):
    def test_fields_are_sent_as_a_patch(self):
        self.call(home.relay_home_widget_post, {"slug": "parcel", "title": "Посылка", "template": "progress",
                                                "fields": {"steps": ["a", "b", "c", "d"], "current": 1, "eta": "Thu"}})
        out = self.call(home.relay_home_widget_update, {"slug": "parcel", "fields": {"current": "3", "eta": None}})
        self.assertTrue(out["ok"], out)
        _, url, body = self.sent("PATCH")[0]
        self.assertTrue(url.endswith("/v1/home/widgets/parcel"))
        self.assertEqual(body["fields"], {"current": 3, "eta": None})  # only the keys that change; null drops
        self.assertEqual((out["line"], out["fields"].get("eta")), ("d · 100%", None))

    def test_scoreboard_names_keep_the_scores(self):
        self.scoreboard()
        self.plugin.cards["pickleball"]["fields"]["sides"] = [{"name": "Мы", "score": 7}, {"name": "Они", "score": 5}]  # the person's taps
        out = self.call(home.relay_home_widget_update, {"slug": "pickleball", "fields": {"caption": "Сет 2"}})
        self.assertEqual(self.sent("PATCH")[0][2]["fields"], {"caption": "Сет 2"})
        self.assertEqual(out["line"], "Мы 7 : 5 Они")
        self.assertNotIn("if_data_rev", self.sent("PATCH")[0][2])  # a merge of other keys needs no guard
        out = self.call(home.relay_home_widget_update, {"slug": "pickleball", "fields": {"sides": ["Анна", "Борис"]}})
        body = self.sent("PATCH")[1][2]
        self.assertEqual(body["fields"]["sides"], [{"name": "Анна", "score": 7}, {"name": "Борис", "score": 5}])
        self.assertEqual(body["if_data_rev"], self.plugin.cards["pickleball"]["data_rev"] - 1)
        self.assertEqual(out["line"], "Анна 7 : 5 Борис")

    def test_a_tap_between_read_and_rename_is_kept(self):
        self.scoreboard()
        self.plugin.tap_before_next_patch = 1
        out = self.call(home.relay_home_widget_update, {"slug": "pickleball", "fields": {"sides": ["Анна", "Борис"]}})
        self.assertTrue(out["ok"], out)
        patches = self.sent("PATCH")
        self.assertEqual(len(patches), 2)  # stale, then again from a fresh read
        self.assertEqual(patches[1][2]["fields"]["sides"][0], {"name": "Анна", "score": 1})
        self.assertEqual(out["line"], "Анна 1 : 0 Борис")

    def test_the_merged_fields_are_checked(self):
        self.call(home.relay_home_widget_post, {"slug": "todo", "title": "Купить", "template": "list",
                                                "fields": {"rows": [{"label": str(i)} for i in range(8)]}})
        out = self.call(home.relay_home_widget_update, {"slug": "todo", "fields": {"rows": [{"label": str(i)} for i in range(9)]}})
        self.assertEqual(out["error"], "bad_args")
        self.assertEqual(self.sent("PATCH"), [])

    def test_template_change_sends_all_fields(self):
        self.call(home.relay_home_widget_post, {"slug": "game", "title": "Игра", "template": "stat", "fields": {"value": 1}})
        out = self.call(home.relay_home_widget_update, {"slug": "game", "template": "scoreboard"})
        self.assertIn("needs its fields", out["detail"])
        out = self.call(home.relay_home_widget_update, {"slug": "game", "template": "scoreboard", "fields": {"sides": ["A", "B"]}})
        body = self.sent("PATCH")[0][2]
        self.assertEqual((body["template"], body["fields"]["sides"][0]), ("scoreboard", {"name": "A", "score": 0}))
        self.assertEqual(out["line"], "A 0 : 0 B")

    def test_meta_and_live(self):
        # HOME-010 (rc-2): binding a home card live is refused before anything is sent; unbinding still works.
        refused = self.call(home.relay_home_widget_post, {"slug": "weather", "title": "Погода", "template": "stat",
                                                         "fields": {"value": 1}, "live": "weather/today"})
        self.assertEqual((refused["ok"], refused["error"]), (False, "bad_args"))
        self.assertIn("live is not supported", refused["detail"])
        self.assertFalse(self.sent("POST"))
        self.call(home.relay_home_widget_post, {"slug": "weather", "title": "Погода", "template": "stat", "fields": {"value": 1}})
        refused = self.call(home.relay_home_widget_update, {"slug": "weather", "title": "Москва", "live": "weather/today"})
        self.assertIn("live is not supported", refused["detail"])
        self.assertFalse(self.sent("PATCH"))
        out = self.call(home.relay_home_widget_update, {"slug": "weather", "title": "Москва"})
        self.assertEqual(self.sent("PATCH")[0][2]["title"], "Москва")
        out = self.call(home.relay_home_widget_update, {"slug": "weather", "live": "none"})
        self.assertIsNone(self.sent("PATCH")[1][2]["live"])
        self.assertIn("unbound", out["live"])
        self.assertIn("nothing to change", self.call(home.relay_home_widget_update, {"slug": "weather"})["detail"])

    def test_unknown_and_removed(self):
        self.assertEqual(self.call(home.relay_home_widget_update, {"slug": "nope", "fields": {"value": 1}})["error"], "home_widget_not_found")
        self.plugin.removed["gone"] = 1
        self.assertEqual(self.call(home.relay_home_widget_update, {"slug": "gone", "fields": {"value": 1}})["error"], "removed_by_person")


class ListRemoveTests(Base):
    def test_list(self):
        self.call(home.relay_home_widget_post, {"slug": "meeting", "title": "Встреча", "template": "note",
                                                "fields": {"text": "\nПовестка\n• риски", "when": "2026-12-15T14:30:00+03:00"}})
        self.scoreboard()
        self.plugin.cards["weather"] = {"slug": "weather", "title": "Погода", "template": "stat", "fields": {"value": 3, "unit": "°"},
                                        "live": {"app": "w", "widget": "t", "every": 900}, "updated_at": 1}
        self.plugin.removed["parcel"] = 1
        out = self.call(home.relay_home_widget_list)
        cards = {c["slug"]: c for c in out["cards"]}
        self.assertEqual(cards["meeting"]["line"], "Повестка")
        self.assertEqual(cards["pickleball"]["line"], "Мы 0 : 0 Они")
        self.assertEqual(cards["weather"]["line"], "3°")
        self.assertEqual(cards["weather"]["checked"], "not checked by a phone yet")
        self.assertIn("ago", cards["weather"]["updated"])
        self.assertEqual(out["removed_by_person"], ["parcel"])
        self.assertEqual(out["limits"]["per_bot"], 8)

    def test_remove(self):
        self.scoreboard()
        out = self.call(home.relay_home_widget_remove, {"slug": "pickleball"})
        self.assertEqual((out["ok"], out["removed"]), (True, True))
        self.assertIn("channel_id=" + CHANNEL, self.sent("DELETE")[0][1])
        self.assertFalse(self.call(home.relay_home_widget_remove, {"slug": "pickleball"})["removed"])


# MARK: registration, descriptions, the skill


class GuidanceTests(unittest.TestCase):
    def test_registered_in_relay_apps(self):
        class Ctx:
            def __init__(self):
                self.tools = []

            def register_tool(self, **kw):
                self.tools.append(kw)
        ctx = Ctx()
        home.register(ctx)
        names = ["relay_home_widget_post", "relay_home_widget_update", "relay_home_widget_remove", "relay_home_widget_list"]
        self.assertEqual([t["name"] for t in ctx.tools], names)
        self.assertEqual({t["toolset"] for t in ctx.tools}, {"relay_apps"})
        self.assertIn("home_widgets.register(ctx)", Path(relay_browser.__file__).read_text())
        manifest = (Path(home.__file__).parent / "plugin.yaml").read_text()
        self.assertIn("version: 0.38.2", manifest)
        for name in names:
            self.assertIn(f"  - {name}\n", manifest)
            for lang in ("ru", "en"):
                icon, text, _ = progress.phrase(name, {}, lang)
                self.assertNotIn("_", text)
        self.assertEqual(progress.phrase("relay_home_widget_post", {}, "ru")[1], "Делаю виджет для экрана «Домой»")
        self.assertEqual(progress.phrase("relay_home_widget_update", {}, "ru")[1], "Обновляю виджет на экране «Домой»")
        self.assertEqual(progress.phrase("relay_home_widget_remove", {}, "en")[1], "Removing a Home Screen widget")
        self.assertEqual(progress.phrase("relay_home_widget_list", {}, "en")[1], "Looking at your Home Screen widgets")

    def test_descriptions_pick_the_right_surface(self):
        post = home.SCHEMAS["relay_home_widget_post"]["description"]
        for words in ("виджет на домашний экран", "на экран «Домой»", "home screen widget", "relay_hub_post",
                      "never say it was added", "Never put a secret"):
            self.assertIn(words, post)
        self.assertIn("relay_home_widget_post", hub.SCHEMAS["relay_hub_post"]["description"])
        self.assertIn("виджет на домашний экран", hub.SCHEMAS["relay_hub_post"]["description"])
        self.assertIn("keeps the rest", home.SCHEMAS["relay_home_widget_update"]["description"])
        self.assertEqual(home.SCHEMAS["relay_home_widget_post"]["parameters"]["required"], ["slug", "title", "template", "fields"])

    def test_skill(self):
        skill = ROOT / "skills" / "relay"
        ref = (skill / "references" / "home-widgets.md").read_text()
        for words in ("Home Screen widget, Hub card or Apps widget?", "Never say it was added", "only the person",
                      "No secrets on a widget", "Small shows one fact", "Medium and large show more", "± buttons",
                      "Parcel status", "Next meeting notes", "Pickleball scoreboard", "Weather", "A short checklist",
                      "live is not supported", "cron job", "never\nsend scores unless they ask", "when the topic is over and the person agrees",
                      "«На экран «Домой»»", "Add Widget", "2048 bytes", "≤ 600 characters", "0.18.0"):
            self.assertIn(" ".join(words.split()), " ".join(ref.split()), words)
        main = (skill / "SKILL.md").read_text()
        self.assertRegex(main, r"(?m)^version: 0\.21\.2$")
        self.assertIn("references/home-widgets.md", main)
        for name in ("relay_home_widget_post", "relay_home_widget_update", "relay_home_widget_remove", "relay_home_widget_list"):
            self.assertIn(name, main)
        self.assertIn("references/home-widgets.md", (skill / "references" / "hub.md").read_text())
        self.assertIn("references/home-widgets.md", (skill / "references" / "apps.md").read_text())


if __name__ == "__main__":
    unittest.main()
