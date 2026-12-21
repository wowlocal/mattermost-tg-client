"""Tests of the location-aware enablers (docs/relay-location-widgets.md; server plugin 0.26.0, Hermes 0.36.0): Home
Screen lists the phone binds (row extras, bind, action, row_state, marks) through relay_home_widget_post / update /
list, relay_geocode against a fake Nominatim (rate limit, cache, not found), and client_location's command.

Run from tools/hermes-relay-browser:
    python3 -m unittest tests.test_home_lists -v
"""

from __future__ import annotations

import io
import json
import sys
import tempfile
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import relay_browser  # noqa: E402
from relay_browser import geocode, home_lists, location  # noqa: E402
from relay_browser import home_widgets as home  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_home_widgets import Base  # noqa: E402

POINTS = [
    {"label": "Музей Купалы", "address": "ул. Янки Купалы, 4, Минск", "lat": "53.9058", "lon": 27.5602,
     "link": {"url": "https://2gis.by/directions/points/%7C27.5602%2C53.9058", "open": "app"}},
    {"name": "Кофейня «Несвиж»", "detail": "пр. Независимости, 18", "coords": "53.8986, 27.5547"},
    {"label": "Смачна кава", "detail": "пл. Ленина, 9, Мозырь", "lat": 52.0448, "lon": 29.2456},
]
TOGGLE = {"type": "toggle", "key": "done", "label": "Уже есть"}
BIND = {"sort": "distance", "filter": {"done": False}, "limit": 3, "show": ["distance", "walk"]}


class NormalizeTests(unittest.TestCase):
    def norm(self, **fields):
        return home.normalize_fields("list", fields)

    def test_points_with_bind_and_action(self):
        f, problem = self.norm(rows=POINTS, bind=BIND, action=TOGGLE)
        self.assertIsNone(problem)
        self.assertEqual([r["id"] for r in f["rows"]], ["muzey-kupaly", "kofeynya-nesvizh", "smachna-kava"])
        self.assertEqual(f["rows"][0]["lat"], 53.9058)
        self.assertEqual((f["rows"][1]["lat"], f["rows"][1]["lon"]), (53.8986, 27.5547))
        self.assertEqual(f["rows"][0]["detail"], "ул. Янки Купалы, 4, Минск")
        self.assertEqual(f["rows"][0]["link"], {"url": "https://2gis.by/directions/points/%7C27.5602%2C53.9058", "open": "app"})
        self.assertEqual(f["bind"], BIND)
        self.assertEqual(f["action"], TOGGLE)

    def test_plain_list_is_as_before(self):
        f, problem = self.norm(rows=[{"label": "Молоко"}, {"label": "Хлеб", "state": "ok"}])
        self.assertIsNone(problem)
        self.assertEqual(f["rows"], [{"label": "Молоко"}, {"label": "Хлеб", "state": "ok"}])
        self.assertIn("at most 8 (30 with bind or action)", self.norm(rows=[{"label": str(i)} for i in range(9)])[1])

    def test_30_rows_with_an_action_and_unique_ids(self):
        f, problem = self.norm(rows=[{"label": "Точка"} for _ in range(30)], action=TOGGLE)
        self.assertIsNone(problem)
        ids = [r["id"] for r in f["rows"]]
        self.assertEqual(len(set(ids)), 30)
        self.assertEqual(ids[:3], ["tochka", "tochka-2", "tochka-3"])
        self.assertIn("31 rows; at most 30", self.norm(rows=[{"label": "x"}] * 31, action=TOGGLE)[1])

    def test_refusals(self):
        for fields, words in (
            ({"rows": [{"label": "a", "lat": 91, "lon": 1}], "action": TOGGLE}, "never guess"),
            ({"rows": [{"label": "a", "lat": 53.9}], "action": TOGGLE}, "both or neither"),
            ({"rows": [{"label": "a"}], "bind": {"sort": "distance"}}, "rows need lat and lon"),
            ({"rows": [{"label": "a", "lat": 1, "lon": 1}], "bind": {"sort": "name"}}, "bind.sort"),
            ({"rows": [{"label": "a", "lat": 1, "lon": 1}], "bind": {"limit": 9}}, "bind.limit"),
            ({"rows": [{"label": "a", "lat": 1, "lon": 1}], "bind": {"show": ["eta", "speed"]}}, "bind.show"),
            ({"rows": [{"label": "a"}], "action": {"type": "button"}}, "action.type"),
            ({"rows": [{"label": "a"}], "action": {"type": "toggle", "label": "Очень длинная надпись"}}, "at most 16"),
            ({"rows": [{"label": "a"}], "action": {"type": "counter", "min": 5, "max": 1}}, "min is at most max"),
            ({"rows": [{"label": "a", "link": "javascript:alert(1)"}]}, "cannot open"),
            ({"rows": [{"label": "a", "link": {"url": "dgis://2gis.ru/x", "fallback": "http://2gis.by"}}]}, "fallback is an https"),
            ({"rows": [{"label": "a", "detail": "д" * 97}]}, "detail is at most 96"),
            ({"rows": [{"label": "ш" * 1100}]}, "(6144 with bind or action)"),
        ):
            f, problem = self.norm(**fields)
            self.assertIsNotNone(problem, fields)
            self.assertIn(words, problem, fields)

    def test_lenient_forms(self):
        f, problem = self.norm(rows=[{"label": "a", "lat": 1, "lon": 2}], bind=True,
                               action={"type": "checkbox", "label": "Готово"}, row_state=["a"])
        self.assertIsNone(problem)
        self.assertEqual(f["bind"], {"sort": "distance", "show": ["distance", "walk"]})
        self.assertEqual(f["action"], {"type": "toggle", "key": "done", "label": "Готово"})
        self.assertEqual(f["row_state"], {"a": {"done": True}})
        f, problem = self.norm(rows=[{"label": "Вода"}], action={"type": "counter", "label": "+1", "max": "20"},
                               bind={"filter": {"count": "0"}})
        self.assertIsNone(problem)
        self.assertEqual(f["action"], {"type": "counter", "key": "count", "label": "+1", "max": 20})
        self.assertEqual(f["bind"], {"filter": {"count": 0}})
        # An app's scheme opens in its app; a fallback page goes with it.
        f, problem = self.norm(rows=[{"label": "a", "link": {"url": "dgis://2gis.ru/routeSearch/rsType/pedestrian/to/27.5,53.9",
                                                            "fallback": "https://2gis.by/directions/points/%7C27.5%2C53.9"}}])
        self.assertIsNone(problem)
        self.assertEqual(f["rows"][0]["link"]["open"], "app")
        # A marked URL loses the marker: the row carries open itself.
        f, _ = self.norm(rows=[{"label": "a", "link": "https://yandex.by/maps/?rtext=~53.9,27.5&rtt=pd#relay-open=external"}])
        self.assertEqual(f["rows"][0]["link"], {"url": "https://yandex.by/maps/?rtext=~53.9,27.5&rtt=pd", "open": "external"})

    def test_marks(self):
        f, _ = self.norm(rows=POINTS, bind=BIND, action=TOGGLE, row_state={"muzey-kupaly": {"done": True}, "smachna-kava": {"done": False}})
        self.assertEqual(home_lists.marks(f), {"key": "done", "label": "Уже есть", "on": ["Музей Купалы"],
                                               "off": ["Кофейня «Несвиж»", "Смачна кава"]})
        f, _ = self.norm(rows=[{"id": "a", "label": "Вода"}, {"id": "b", "label": "Кофе"}],
                         action={"type": "counter", "key": "cups", "label": "+1"}, row_state={"a": {"cups": 3}})
        self.assertEqual(home_lists.marks(f)["values"], [{"label": "Вода", "value": 3}, {"label": "Кофе", "value": 0}])
        self.assertIsNone(home_lists.marks({"rows": [{"label": "x"}]}))


class ReviewFixTests(unittest.TestCase):
    def test_a_toggles_marks_are_bools(self):
        f, problem = home.normalize_fields("list", {"rows": [{"id": "a", "label": "A"}, {"id": "b", "label": "B"}],
                                                    "action": TOGGLE, "row_state": {"a": {"done": 1}, "b": {"done": "false"}},
                                                    "bind": {"filter": {"done": 0}}})
        self.assertIsNone(problem)
        self.assertEqual(f["row_state"], {"a": {"done": True}, "b": {"done": False}})
        self.assertEqual(f["bind"]["filter"], {"done": False})
        f, problem = home.normalize_fields("list", {"rows": [{"id": "a", "label": "A"}], "action": TOGGLE,
                                                    "row_state": {"a": {"done": 2}}})
        self.assertIn("true or false", problem)
        # A counter keeps its numbers.
        f, _ = home.normalize_fields("list", {"rows": [{"id": "a", "label": "A"}], "action": {"type": "counter", "key": "n", "label": "+1"},
                                              "row_state": {"a": {"n": "3"}}})
        self.assertEqual(f["row_state"], {"a": {"n": 3}})

    def test_row_state_ids_before_labels_and_marks_by_id(self):
        rows = [{"id": "x1", "label": "Кафе"}, {"id": "kafe", "label": "Кафе"}, {"id": "y", "label": "x1"}]
        f, problem = home.normalize_fields("list", {"rows": rows, "action": TOGGLE, "row_state": {"x1": {"done": True}}})
        self.assertIsNone(problem)
        self.assertEqual(f["row_state"], {"x1": {"done": True}})  # the id x1, not the row labelled «x1»
        marks = home_lists.marks(f)
        self.assertEqual((marks["on"], marks["off"]), (["Кафе"], ["Кафе", "x1"]))
        f, _ = home.normalize_fields("list", {"rows": rows, "action": TOGGLE, "row_state": ["Кафе"]})
        self.assertEqual(f["row_state"], {"x1": {"done": True}})  # a label: the first row with it

    def test_location_zero_is_not_the_default(self):
        with mock.patch.object(relay_browser, "_command_result", return_value={"ok": True}) as cmd:
            location.client_location({"max_age_s": 0, "timeout_s": 0})
        self.assertEqual(cmd.call_args[0][1], {"accuracy": "best", "max_age_ms": 0, "timeout_ms": 3000})


class ToolTests(Base):
    def post(self, **extra):
        args = {"slug": "stamps", "title": "Печати рядом", "template": "list",
                "fields": {"rows": POINTS, "bind": BIND, "action": TOGGLE}}
        args.update(extra)
        return self.call(home.relay_home_widget_post, args)

    def test_post_says_the_phone_does_the_distance(self):
        out = self.post()
        self.assertTrue(out["ok"], out)
        self.assertIn("never reaches you", out["device_note"])
        sent = self.sent("POST", "/v1/home/widgets")[-1][2]
        self.assertEqual(sent["template"], "list")
        self.assertEqual(sent["fields"]["rows"][0]["id"], "muzey-kupaly")
        plain = self.call(home.relay_home_widget_post, {"slug": "todo", "title": "Купить", "template": "list",
                                                         "fields": {"rows": [{"label": "Молоко"}]}})
        self.assertNotIn("device_note", plain)

    def test_list_reads_the_marks_back(self):
        self.post()
        self.plugin.cards["stamps"]["fields"]["row_state"] = {"kofeynya-nesvizh": {"done": True}}
        out = self.call(home.relay_home_widget_list)
        card = out["cards"][0]
        self.assertEqual(card["marks"]["on"], ["Кофейня «Несвиж»"])
        self.assertEqual(card["marks"]["off"], ["Музей Купалы", "Смачна кава"])

    def test_update_rows_keeps_the_ids_and_the_marks(self):
        self.post()
        self.plugin.cards["stamps"]["fields"]["row_state"] = {"muzey-kupaly": {"done": True}}
        rows = [dict(r) for r in POINTS] + [{"label": "Новая точка", "lat": 53.91, "lon": 27.55}]
        out = self.call(home.relay_home_widget_update, {"slug": "stamps", "fields": {"rows": rows}})
        self.assertTrue(out["ok"], out)
        patch = self.sent("PATCH")[-1][2]
        self.assertEqual(set(patch["fields"]), {"rows"})
        self.assertEqual([r["id"] for r in patch["fields"]["rows"]][-1], "novaya-tochka")
        self.assertEqual(self.plugin.cards["stamps"]["fields"]["row_state"], {"muzey-kupaly": {"done": True}})


class FakeResponse(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class GeocodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.requests = []
        self.slept = []
        self.now = [1000.0]
        answers = {
            "ул. Янки Купалы, 4, Минск": [{"lat": "53.9058", "lon": "27.5602", "display_name": "4, улица Янки Купалы, Минск", "type": "house"}],
            "пл. Ленина, 9, Мозырь": [{"lat": "52.0448", "lon": "29.2456", "display_name": "9, площадь Ленина, Мозырь", "type": "house"},
                                      {"lat": "52.05", "lon": "29.25", "display_name": "площадь Ленина, Мозырь", "type": "square"}],
        }

        def opener(request, timeout):
            self.requests.append((request.full_url, dict(request.header_items()), timeout))
            q = urllib.parse.parse_qs(urllib.parse.urlparse(request.full_url).query)["q"][0]
            return FakeResponse(json.dumps(answers.get(q, [])).encode())

        patches = [mock.patch.object(geocode, "_opener", opener), mock.patch.object(geocode, "_sleep", self.slept.append),
                   mock.patch.object(geocode, "_clock", lambda: self.now[0]),
                   mock.patch.object(geocode, "_cache_file", lambda: Path(self.tmp.name) / "geocode_cache.json")]
        geocode._last_request[0] = 0.0
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def test_found_not_found_rate_and_cache(self):
        out = geocode.geocode(["ул. Янки Купалы, 4", "нет такого места", "Минск, ул. Янки Купалы, 4"], city="Минск", country="by")
        r = out["results"]
        self.assertEqual((r[0]["ok"], r[0]["lat"], r[0]["lon"]), (True, 53.9058, 27.5602))
        self.assertEqual((r[1]["ok"], r[1]["error"]), (False, "not_found"))
        self.assertFalse(r[2]["ok"])  # the city is named already: not added again (and this order is not in the fake)
        self.assertEqual((out["found"], out["of"]), (1, 3))
        self.assertIn("never make up", out["note"])
        self.assertNotIn("next", out)
        both = geocode.geocode(["ул. Янки Купалы, 4, Минск", "пл. Ленина, 9, Мозырь"], country="by")
        self.assertEqual(both["results"][1]["lat"], 52.0448)
        self.assertEqual(len(both["results"][1]["candidates"]), 1)
        self.assertIn("screen_offer", both["next"])
        self.assertEqual(len(self.requests), 4)  # the Minsk address with the city added came from the cache
        url, headers, timeout = self.requests[0]
        self.assertIn("countrycodes=by", url)
        self.assertIn("RelayAgent", headers["User-agent"])
        self.assertEqual(timeout, 10)
        # One request per second at most: the clock never moved, so it waited before the second and third.
        self.assertEqual(len(self.slept), 3)
        self.assertTrue(all(s >= 1.0 for s in self.slept))
        # Repeats come from the cache.
        again = geocode.geocode(["ул. Янки Купалы, 4"], city="Минск", country="by")
        self.assertEqual(again["results"][0]["lat"], 53.9058)
        self.assertEqual(len(self.requests), 4)

    def test_bad_args_and_a_failed_request(self):
        self.assertEqual(geocode.geocode([])["error"], "bad_args")
        self.assertEqual(geocode.geocode(["x"] * 31)["error"], "bad_args")
        self.assertEqual(geocode.geocode(["x"], country="Belarus")["error"], "bad_args")
        with mock.patch.object(geocode, "_opener", side_effect=OSError("down")):
            out = geocode.geocode(["где-то"])
        self.assertFalse(out["ok"])
        self.assertIn("unreachable", out["results"][0]["error"])

    def test_a_refusal_stops_the_batch_and_the_cache_merges(self):
        import urllib.error
        calls = []

        def refusing(request, timeout):
            calls.append(request.full_url)
            raise urllib.error.HTTPError(request.full_url, 429, "Too Many Requests", {}, None)
        cache = Path(self.tmp.name) / "geocode_cache.json"
        cache.write_text(json.dumps({"|старый адрес": [{"lat": "1", "lon": "2"}]}))
        with mock.patch.object(geocode, "_opener", refusing):
            out = geocode.geocode(["a", "b", "c"])
        self.assertEqual(len(calls), 1)
        self.assertEqual([r["error"] for r in out["results"]], ["refused", "not_tried", "not_tried"])
        self.assertEqual(out["error"], "refused")
        geocode.geocode(["ул. Янки Купалы, 4, Минск"])
        saved = json.loads(cache.read_text())
        self.assertIn("|старый адрес", saved)  # another call's answer is kept
        self.assertIn("|ул. янки купалы, 4, минск", saved)

    def test_tool_json(self):
        out = json.loads(geocode.relay_geocode({"queries": ["ул. Янки Купалы, 4, Минск"]}))
        self.assertTrue(out["ok"])
        self.assertIn("OpenStreetMap", out["source"])


class LocationTests(unittest.TestCase):
    def test_command_and_guidance(self):
        with mock.patch.object(relay_browser, "_command_result", return_value={"ok": True, "lat": 53.9, "lon": 27.56,
                                                                                "accuracy_m": 12, "at": 1}) as cmd:
            out = json.loads(location.client_location({"accuracy": "approximate", "timeout_s": 50}))
        action, args = cmd.call_args[0][:2]
        self.assertEqual(action, "location")
        self.assertEqual(args, {"accuracy": "approximate", "max_age_ms": 60000, "timeout_ms": 30000})
        self.assertIn("do not send it to other services", out["guidance"])
        with mock.patch.object(relay_browser, "_command_result", return_value={"ok": False, "error": "location_denied"}):
            out = json.loads(location.client_location({}))
        self.assertIn("Settings", out["guidance"])
        with mock.patch.object(relay_browser, "_command_result", return_value={"ok": False, "error": "unsupported_client", "reason": "unsupported"}):
            out = json.loads(location.client_location({}))
        self.assertIn("older", out["guidance"])

    def test_no_task_page_and_registered(self):
        self.assertIn("location", relay_browser.SNAPSHOT_ACTIONS)
        manifest = (ROOT / "relay_browser" / "plugin.yaml").read_text()
        for name in ("relay_geocode", "client_location"):
            self.assertIn(f"  - {name}\n", manifest)
        names = []

        class Ctx:
            def register_tool(self, name, **_kw):
                names.append(name)
        geocode.register(Ctx())
        location.register(Ctx())
        self.assertEqual(names, ["relay_geocode", "client_location"])


if __name__ == "__main__":
    unittest.main()
