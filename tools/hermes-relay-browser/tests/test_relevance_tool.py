"""Tests of the relevance engine's Hermes half: the checker's messages (§3.3 of the design, as repair instructions),
the recipes, the generated skill reference, relay_relevance's actions against a fake plugin and an app folder, the
push hook (relevance.json → relevance.lock.json) and relay_hub_post's relevance.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import base64
import copy
import hashlib
import json
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from relay_browser import apps, hub, relevance  # noqa: E402
from relay_browser.relex import compile_scenes, compile_spec, docs  # noqa: E402
from relay_browser.relex.recipes import RECIPES  # noqa: E402
from relay_browser.relex.simulator import simulate  # noqa: E402

USER, CHANNEL, BOT = "u" * 26, "c" * 26, "b" * 26
CATALOG = json.loads((ROOT.parent.parent / "infra" / "relay-browser" / "relevance" / "catalog.json").read_text(encoding="utf-8"))
SCENARIOS = {s["id"]: s for s in CATALOG["scenarios"]}


def msgs(spec, known=None):
    return [d["msg"] for d in compile_spec(spec, known)["diagnostics"] if d["level"] in ("error", "warning")]


def rule(when, **kw):
    return {"rules": [dict({"id": "r", "when": when, "reason": "x"}, **kw)]}


class CheckerMessages(unittest.TestCase):
    """The design's examples (§3.3): each problem answered with how to fix it."""

    def test_small_number_against_a_duration(self):
        self.assertIn("since('bought') is in milliseconds, and 3 is 3 ms. Write a duration: 3d, 3h or 3m.",
                      msgs(rule("since('bought') > 3")))

    def test_weekday_spelling(self):
        self.assertIn('weekday is one of mon, tue, wed, thu, fri, sat, sun (got "Monday")', msgs(rule("weekday == 'Monday'")))

    def test_unknown_function_suggests(self):
        m = msgs(rule("runnout_in('beans') < 2d"), None)
        self.assertTrue(any(x.startswith("unknown function runnout_in(). Did you mean runout_in()?") for x in m), m)

    def test_comparisons_do_not_chain(self):
        m = msgs(rule("1 < hour < 5"))
        self.assertTrue(any("comparisons do not chain" in x and "between(x, lo, hi)" in x and "⟨here⟩" in x for x in m), m)

    def test_data_path_not_in_the_data(self):
        m = msgs(rule("data.ordr.id != null"), {"data": {"order": {"id": "A1"}}})
        self.assertIn('data.ordr is not in the app\'s data now. Did you mean "order"? A missing value is null, and a comparison with null is false.', m)

    def test_stock_needs_a_track(self):
        m = msgs(rule("stock('milk') < 1"))
        self.assertTrue(any(x.startswith('stock() needs a name declared under "track"') for x in m), m)

    def test_event_nobody_emits(self):
        m = msgs(rule("since('review_done') < 5d"), {"events": ["review"]})
        self.assertTrue(any('nothing emits the event "review_done"' in x and 'relay.event("review_done")' in x for x in m), m)

    def test_units_instant_minus_ago(self):
        m = msgs(rule("now - task('x').since < 2d"))
        self.assertTrue(any("already a duration" in x for x in m), m)

    def test_instant_against_duration(self):
        m = msgs(rule("now > 3d"))
        self.assertTrue(any("compares an instant with 3d" in x for x in m), m)

    def test_rules_after_always_true_hide_without_reason_and_95(self):
        spec = {"rules": [{"id": "a", "when": "true", "priority": 96}, {"id": "b", "when": "hour > 3", "do": "hide"}]}
        m = msgs(spec)
        self.assertTrue(any("always matches" in x for x in m))
        self.assertTrue(any('hiding rule has no "reason"' in x for x in m))
        self.assertTrue(any("95 or more" in x for x in m))

    def test_lenient_in_canonical_out(self):
        res = compile_spec(rule("hour > 7 and not is_weekend"), None)
        self.assertTrue(res["ok"])
        info = [d for d in res["diagnostics"] if d["level"] == "info"]
        self.assertEqual(info[0]["canonical"], "hour > 7 && !is_weekend")

    def test_let_may_share_a_function_name_not_a_variable(self):
        self.assertTrue(compile_spec({"let": {"fresh": "1"}, "rules": [{"id": "a", "when": "fresh > 0"}]}, None)["ok"])
        self.assertIn('"now" is a built-in name; pick another', msgs({"let": {"now": "1"}, "rules": []}))

    def test_limits(self):
        spec = {"rules": [{"id": "r%d" % i, "when": "true"} for i in range(13)]}
        self.assertIn("13 rules; at most 12", msgs(spec))
        deep = "1" + " + 1" * 210
        self.assertTrue(any("nodes; at most 200" in x for x in msgs(rule(deep))))

    def test_reason_only_functions(self):
        self.assertTrue(any("only inside {…} in a reason" in x for x in msgs(rule("day(now) == 'today'"))))

    def test_task_state_spelling(self):
        self.assertTrue(any('a task\'s state is one of' in x for x in msgs(rule("task('t').state == 'started'"))))


class Recipes(unittest.TestCase):
    SAMPLES = {
        "restock": {"stock": "beans", "task": "buy-beans", "eta_key": "order.delivery_at", "track": SCENARIOS["coffee-restock"]["spec"]["track"]},
        "time_window": {"from": "07:00", "to": "09:30", "weekdays": "weekdays"},
        "cooldown": {"after": "drank", "for": "90m", "active": ["09:00", "21:00"]},
        "dismissable": {"done_event": "report_opened"},
        "until_event": {"from": "data.parcel", "until": "parcel_delivered", "linger": "1d"},
        "threshold": {"value": "data.weather.rain_3h", "above": 0.6, "clear": 0.3, "latch": "rain_alert", "else": "normal"},
        "fresh_only": {"key": "metrics", "stale_after": "6h", "hide_after": "2d"},
        "new_until_seen": {"key": "digest"},
        "chain": {"group": "setup", "order": 2, "after": "setup_account_done", "done": "setup_calendar_done"},
        "exclusive": {"state_key": "workout.active"},
        "fade_ignored": {},
        "habit": {},
        "deadline": {"at": "data.invoice.due", "value": "scale(data.invoice.amount, 0, 50000, 0.2, 1)"},
        "per_device": {"form": "tablet", "size": "l"},
        "task_bound": {"task": "research"},
        "at_place": {"place": "shop"},
        "hub_only_around": {"start": "data.next.start", "end": "data.next.end"},
    }
    # Recipe → the catalog scenario it covers, compared on `show` at every expectation.
    COVERS = {"restock": "coffee-restock", "time_window": "commute", "cooldown": "water-cooldown", "dismissable": "dismiss-cooldown",
              "fresh_only": "stale-dashboard", "new_until_seen": "fresh-digest", "chain": "onboarding-step2",
              "exclusive": "workout-exclusive", "fade_ignored": "fade-ignored", "habit": "habit-rank", "task_bound": "task-progress",
              "at_place": "shopping-at-store", "hub_only_around": "hub-meeting", "per_device": "tablet-dashboard"}

    def test_every_recipe_compiles_clean(self):
        self.assertEqual(set(self.SAMPLES), set(RECIPES))
        for name, params in self.SAMPLES.items():
            with self.subTest(name):
                res = compile_spec(dict(params, recipe=name), None)
                self.assertTrue(res["ok"], res["diagnostics"])
                self.assertEqual([d for d in res["diagnostics"] if d["level"] == "warning"], [])
                self.assertIn("rules", res["expanded"])

    def test_recipes_behave_like_their_scenarios(self):
        for name, sid in self.COVERS.items():
            with self.subTest(name):
                s = SCENARIOS[sid]
                res = compile_spec(dict(self.SAMPLES[name], recipe=name), None)
                expect = [{"at": e["at"], "show": e["show"], **({"surface": e["surface"]} if e.get("surface") else {})} for e in s["expect"] if "show" in e]
                sim = simulate(res["compiled"], s["base"], s["run"], expect)
                self.assertEqual([e for e in sim["expectations"] if not e["ok"]], [])

    def test_recipe_errors_say_the_parameters(self):
        d = compile_spec({"recipe": "cooldown", "after": "x"}, None)["diagnostics"][0]["msg"]
        self.assertIn("for is required", d)
        self.assertIn("Parameters: after (event)", d)
        self.assertIn('Did you mean "restock"?', compile_spec({"recipe": "restok"}, None)["diagnostics"][0]["msg"])


class SkillReference(unittest.TestCase):
    def test_reference_is_current(self):
        self.assertEqual(docs.TARGET.read_text(encoding="utf-8"), docs.reference(),
                         "skills/relay/references/relevance.md is stale: python3 -m relay_browser.relex.docs --write")

    def test_skill_points_to_it(self):
        skill = (ROOT / "skills" / "relay" / "SKILL.md").read_text(encoding="utf-8")
        self.assertIn("version: 0.12.4", skill)
        self.assertIn("references/relevance.md", skill)
        self.assertIn("references/relevance.md", (ROOT / "skills" / "relay" / "references" / "hub.md").read_text(encoding="utf-8"))


PREFIX = "https://mm/plugins/org.relaychat.browser"
NOW = int(time.time() * 1000)


class FakePlugin:
    """The plugin 0.13.1 routes the tool uses: apps (list, create, push, data), events, state, relevance, hub."""

    def __init__(self):
        self.app = {"id": "coffee", "slug": "coffee", "name": "Coffee", "head": "", "versions": []}
        self.pushes: list[dict] = []
        self.events: list[dict] = [{"id": "s1", "t": NOW - 25 * 86_400_000, "type": "buy-beans.done", "props": {"grams": 1000}, "seq": 1}]
        self.state: dict = {}
        self.data = {"order": {"value": {"id": "A0"}, "updated_at": NOW - 86_400_000}}
        self.calls: list = []
        self.reports = {"targets": [], "devices": []}
        self.hub_widgets = [{"slug": "weather", "data": {"rain": 0.7}, "updated_at": NOW}]

    # apps._api(method, path, body, raw, timeout)
    def api(self, method, path, body=None, raw=None, timeout_s=60):
        return self.route(method, "/v1/apps" + path, body)

    # relevance._request / hub._request(method, url, token, body, timeout)
    def request(self, method, url, token, body=None, timeout_s=60):
        return self.route(method, url.split(PREFIX, 1)[-1], body)

    def route(self, method, path, body):
        self.calls.append((method, path, copy.deepcopy(body)))
        if method == "GET" and path.startswith("/v1/apps?user_id="):
            return 200, {"apps": [self.app]}
        if method == "POST" and path.endswith("/versions"):
            self.pushes.append(body)
            files = {k: base64.b64decode(v) for k, v in body["files"].items()}
            manifest = json.loads(files.get("relay.json", b"{}"))
            version = {"id": "v%d" % len(self.pushes), "widgets": [{"id": w["id"], "sizes": w["sizes"]} for w in manifest.get("widgets", [])]}
            self.app["head"] = version["id"]
            self.app["versions"] = self.app["versions"] + [version]
            return 200, {"app": self.app, "version": version}
        if method == "GET" and path == "/v1/apps/coffee/data":
            return 200, {"items": self.data}
        if method == "GET" and path.startswith("/v1/apps/coffee/state"):
            return 200, {"items": {k: {"value": v, "t": NOW} for k, v in self.state.items()}}
        if method == "PUT" and path.startswith("/v1/apps/coffee/state/"):
            self.state[path.rsplit("/", 1)[1]] = body["value"]
            return 200, {"ok": True, "applied": True, "etag": "s1"}
        if method == "GET" and path.startswith("/v1/apps/coffee/events"):
            return 200, {"events": self.events, "seq": len(self.events)}
        if method == "POST" and path == "/v1/apps/coffee/events":
            self.events += body["events"]
            return 200, {"seq": len(self.events), "accepted": [e["id"] for e in body["events"]], "duplicates": [], "rejected": []}
        if method == "GET" and path.startswith("/v1/relevance?user_id="):
            return 200, self.reports
        if method == "GET" and path.startswith("/v1/hub?user_id="):
            return 200, {"widgets": self.hub_widgets, "scenes": getattr(self, "scenes", None)}
        if method == "PUT" and path == "/v1/hub/scenes":
            return 200, {"ok": True, "scenes": body["scenes"], "muted": False}
        if method == "PATCH" and path.startswith("/v1/hub/widgets/"):
            return 200, {"ok": True, "widget": {"slug": path.rsplit("/", 1)[1]}}
        if method == "POST" and path == "/v1/hub/widgets":
            return 200, {"ok": True, "widget": {"slug": body["slug"]}, "created": True}
        return 404, {"error": "not_found", "detail": "unknown route"}


COFFEE_SPEC = SCENARIOS["coffee-restock"]["spec"]
MANIFEST = json.dumps({"widgets": [{"id": "buy", "entry": "w.html", "sizes": ["s", "m"]}, {"id": "stock", "entry": "w.html", "sizes": ["s"]}]})
PAGE = "<script>relay.event('brewed'); relay.agent.task({name: 'buy-beans', into: 'order', title: 'Buy beans'})</script>"


class ToolTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self.tmp.name)
        self.folder = self.ws / "coffee"
        self.folder.mkdir()
        (self.folder / "index.html").write_text(PAGE)
        (self.folder / "w.html").write_text("<p>")
        (self.folder / "relay.json").write_text(MANIFEST)
        self.plugin = FakePlugin()
        ctx = ("https://mm", "token", USER, CHANNEL)
        patches = [
            mock.patch.object(apps, "_base_and_target", return_value=(ctx, None)),
            mock.patch.object(apps, "_api", self.plugin.api),
            mock.patch.object(apps, "_report", mock.MagicMock(return_value={})),
            mock.patch.object(apps, "_workspace", return_value=self.ws),
            mock.patch.object(relevance, "_ctx", return_value=(ctx, None)),
            mock.patch.object(relevance, "_request", self.plugin.request),
            mock.patch.object(relevance, "_target", return_value=(USER, CHANNEL, "")),
            mock.patch.object(hub, "_ctx", return_value=(ctx, None)),
            mock.patch.object(hub, "_request", self.plugin.request),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        relevance._SET_FAILURES.clear()

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, **args):
        return json.loads(relevance.relay_relevance(args))

    def write_relevance(self, source):
        (self.folder / "relevance.json").write_text(json.dumps(source))

    def test_check_clean_and_known_names(self):
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        out = self.call(action="check", app="coffee")
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["known"]["events"], ["brewed"])
        self.assertEqual(out["known"]["tasks"], ["buy-beans"])
        self.assertEqual(out["targets"]["buy"]["rules"], ["confirm", "ordering", "failed", "ordered", "in_transit", "stocked", "empty", "low"])

    def test_check_errors_and_unknown_widget(self):
        self.write_relevance({"widgets": {"buyy": {"rules": [{"id": "a", "when": "weekday == 'Monday'"}]}}})
        out = self.call(action="check", app="coffee")
        self.assertFalse(out["ok"])
        text = " ".join(out["diagnostics"])
        self.assertIn('relay.json declares no widget "buyy". Did you mean "buy"?', text)
        self.assertIn("weekday is one of", text)
        self.assertIn("guidance", out)

    def test_check_without_a_client(self):
        with mock.patch.object(relevance, "_ctx", return_value=(None, {"ok": False, "error": "no_client"})), \
             mock.patch.object(relevance, "_target", return_value=("", "", "no chat")):
            out = self.call(action="check", spec={"rules": [{"id": "a", "when": "since('x') > 3"}]})
            self.assertTrue(out["ok"])
            self.assertTrue(any("3 is 3 ms" in d for d in out["diagnostics"]))
            sim = self.call(action="simulate", spec={"rules": [{"id": "a", "when": "time_between('07:00', '09:00')"}], "otherwise": {"do": "hide", "reason": "Back at 07:00"}},
                            days=2, expect=[{"at": "+1d", "show": False}])
            self.assertTrue(sim["ok"], sim)
            self.assertIn("SHOW", sim["timeline"])
            self.assertEqual(self.call(action="get")["error"], "no_client")

    def test_push_hook_compiles_the_lock(self):
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        out = json.loads(apps.relay_app_push({"app": "coffee"}))
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["relevance"]["widgets"], ["buy"])
        files = {k: base64.b64decode(v) for k, v in self.plugin.pushes[-1]["files"].items()}
        lock = json.loads(files["relevance.lock.json"])
        self.assertEqual(lock["source_sha256"], hashlib.sha256(files["relevance.json"]).hexdigest())
        self.assertEqual(lock["ir"], 1)
        self.assertEqual(lock["widgets"]["buy"]["spec"]["rules"][0]["when"], ["==", ["get", ["var", "order"], "state"], "needs_you"])
        # Errors refuse the push before anything is stored; a stale lock without relevance.json is dropped.
        self.write_relevance({"widgets": {"buy": {"rules": [{"id": "a", "when": "nope("}]}}})
        refused = json.loads(apps.relay_app_push({"app": "coffee"}))
        self.assertEqual(refused["error"], "bad_relevance")
        self.assertEqual(len(self.plugin.pushes), 1)
        (self.folder / "relevance.json").unlink()
        (self.folder / "relevance.lock.json").write_text("{}")
        json.loads(apps.relay_app_push({"app": "coffee"}))
        self.assertNotIn("relevance.lock.json", self.plugin.pushes[-1]["files"])

    def test_set_writes_checks_and_pushes(self):
        out = self.call(action="set", app="coffee", widget="buy", recipe="cooldown", params={"after": "brewed", "for": "3d"})
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["push"]["version"], "v1")
        source = json.loads((self.folder / "relevance.json").read_text())
        self.assertEqual(source["widgets"]["buy"]["recipe"], "cooldown")
        self.assertIn("relevance.lock.json", self.plugin.pushes[-1]["files"])
        # Warnings refuse a set unless accepted with a reason; three failures in a row: ask the person.
        bad = {"rules": [{"id": "a", "when": "since('brewed') > 3", "do": "hide", "reason": "x"}]}
        first = self.call(action="set", app="coffee", widget="stock", spec=bad, push=False)
        self.assertEqual(first["error"], "warnings")
        self.assertNotIn("guidance", first)
        self.call(action="set", app="coffee", widget="stock", spec=bad, push=False)
        third = self.call(action="set", app="coffee", widget="stock", spec=bad, push=False)
        self.assertIn("ask the person", third["guidance"])
        ok = self.call(action="set", app="coffee", widget="stock", spec=bad, push=False, accept_warnings="3 ms is meant")
        self.assertTrue(ok["ok"], ok)
        self.assertEqual(self.call(action="set", app="coffee", widget="nope", spec=bad)["error"], "unknown_widget")

    def test_simulate_the_coffee_story_on_real_inputs(self):
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        out = self.call(action="simulate", app="coffee", widget="buy", days=40,
                        events=[{"at": "+10m", "type": "buy-beans.started"}, {"at": "+12m", "type": "buy-beans.needs_you"},
                                {"at": "+13m", "type": "buy-beans.done", "props": {"grams": 1000, "delivery_at": "+3d"}}],
                        data=[{"at": "+13m", "key": "order", "value": {"id": "A1", "delivery_at": "+3d"}}],
                        expect=[{"at": "+11m", "rule": "ordering"}, {"at": "+12m", "rule": "confirm"}, {"at": "+1d", "show": False, "rule": "ordered"},
                                {"at": "+1d", "surface": "hub", "show": True, "rule": "in_transit"}, {"at": "+10d", "show": False}, {"at": "+33d", "show": True}])
        self.assertEqual(out["expectations"], "6/6", out)
        self.assertLess(out["evaluations"], 40)
        self.assertIn("Ordering beans", out["timeline"])

    def test_explain_traces_each_rule(self):
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        out = self.call(action="explain", app="coffee", widget="buy")
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["verdict"]["rule"], "low")   # 25 days into a kilo at 36 g a day: under 3 days left
        names = [r["rule"] for r in out["rules"]]
        self.assertEqual(names[:3], ["confirm", "ordering", "failed"])
        self.assertEqual(out["rules"][0]["when"], "order.state == 'needs_you'")
        later = self.call(action="explain", app="coffee", widget="buy", at="+10d")
        self.assertEqual(later["verdict"]["rule"], "empty")

    def test_get_with_feedback(self):
        self.plugin.reports = {"targets": [{"target": "widget:coffee/buy", "devices": [
            {"device": "ipad", "name": "iPad", "pinned": True, "show": True, "flapping": True, "until": NOW + 3600_000}],
            "person": {"show_less": 1, "snoozed_until": None}, "engagement_14d": {"seen": 9, "used": 2}},
            {"target": "widget:other/x", "devices": []}], "devices": []}
        out = self.call(action="get", app="coffee")
        self.assertEqual([t["target"] for t in out["targets"]], ["widget:coffee/buy"])
        text = " ".join(out["feedback"])
        self.assertIn("pinned", text)
        self.assertIn("see it less", text)
        self.assertIn("flaps", text)
        self.assertIn("until_local", out["targets"][0]["devices"][0])

    def test_event_and_state(self):
        out = self.call(action="event", app="coffee", type="parcel_delivered", props={"by": "email"})
        self.assertTrue(out["ok"], out)
        self.assertEqual(self.plugin.events[-1]["type"], "parcel_delivered")
        self.assertTrue(self.call(action="state", app="coffee", key="rain_alert", value=True)["ok"])
        self.assertEqual(self.plugin.state["rain_alert"], True)
        self.assertEqual(self.call(action="event", app="nope", type="x")["error"], "app_not_found")

    def test_hub_scenes_and_widget_spec(self):
        out = self.call(action="set", target="hub", scenes=[{"id": "rainy", "when": "data.weather.rain > 0.5", "priority": 80, "slots": [{"widget": "weather", "size": "m"}]}])
        self.assertTrue(out["ok"], out)
        put = [c for c in self.plugin.calls if c[1] == "/v1/hub/scenes"][-1]
        self.assertEqual(put[2]["scenes"]["scenes"][0]["when"], [">", ["get", ["get", ["var", "data"], "weather"], "rain"], 0.5])
        warn = self.call(action="set", target="hub", scenes=[{"id": "a", "when": "true", "slots": [{"widget": "wether"}]}])
        self.assertEqual(warn["error"], "warnings")
        out = self.call(action="set", target="hub:weather", recipe="threshold", params={"value": "data.rain", "above": 0.6})
        self.assertTrue(out["ok"], out)
        patch = [c for c in self.plugin.calls if c[0] == "PATCH"][-1]
        self.assertEqual(patch[2]["relevance"]["v"], 1)
        self.assertTrue(self.call(action="clear", target="hub")["ok"])
        checked = self.call(action="check", target="hub", scenes=[{"id": "a", "when": "dayprt == 'morning'", "slots": "all"}])
        self.assertFalse(checked["ok"])
        self.assertIn('Did you mean "daypart"?', " ".join(checked["diagnostics"]))

    def test_explain_a_hub_widget(self):
        self.plugin.hub_widgets[0]["relevance"] = compile_spec({"rules": [{"id": "rain", "when": "data.rain >= 0.6", "priority": 84}]}, None)["compiled"]
        out = self.call(action="explain", target="hub:weather")
        self.assertEqual(out["verdict"]["rule"], "rain")
        self.assertEqual(out["surface"], "hub")

    def test_hub_post_compiles_relevance(self):
        out = json.loads(hub.relay_hub_post({"slug": "meeting", "title": "Next meeting", "template": "stat", "fields": {"title": "Design review", "value": "11:00"},
                                             "relevance": {"recipe": "hub_only_around", "start": "data.next.start", "end": "data.next.end"}}))
        self.assertTrue(out["ok"], out)
        sent = [c for c in self.plugin.calls if c[1] == "/v1/hub/widgets"][-1][2]
        self.assertEqual(sent["relevance"]["v"], 1)
        self.assertEqual([r["id"] for r in sent["relevance"]["rules"]], ["apps", "now", "soon"])
        bad = json.loads(hub.relay_hub_post({"slug": "meeting", "title": "M", "template": "stat", "fields": {"title": "x", "value": 1},
                                             "relevance": {"rules": [{"id": "a", "when": "weekday == 'Funday'"}]}}))
        self.assertFalse(bad["ok"])
        self.assertIn("weekday is one of", bad["detail"])

    def test_compile_for_hub_tells_source_from_ir(self):
        # Source with v: 1 and a non-string when is still source: its reason text must be compiled.
        compiled, problem = relevance.compile_for_hub({"v": 1, "rules": [{"id": "a", "when": True, "reason": "Hi {1 + 1}"}]})
        self.assertIsNone(problem)
        self.assertEqual(compiled["rules"][0]["reason"], ["Hi ", {"ir": ["+", 1, 1]}])
        already = compile_spec({"let": {"x": "1"}, "rules": [{"id": "a", "when": "x > 0", "reason": "r"}]}, None)["compiled"]
        same, _ = relevance.compile_for_hub(copy.deepcopy(already))
        self.assertEqual(same, already)
        _, problem = relevance.compile_for_hub({"v": 1, "lets": {}, "rules": [{"id": "a", "when": "hour >"}], "otherwise": {}})
        self.assertIn("relevance:", problem)

    def test_group_limits(self):
        self.assertTrue(any("1 to 20" in m for m in msgs({"rules": [], "group": {"id": "g", "max": 21, "order": 1}})))
        self.assertTrue(any("order is a number" in m for m in msgs({"rules": [], "group": {"id": "g", "pick": "best", "order": "x"}})))

    def test_explain_on_the_device_and_its_fallback(self):
        from relay_browser import snapshots
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        answer = {"ok": True, "target": "widget:coffee/buy", "device": {"name": "iPhone 18 Pro"}, "verdict": {"show": True, "rule": "low"}, "rules": []}
        with mock.patch.object(snapshots, "_phone", return_value=(dict(answer), None)) as phone:
            out = self.call(action="explain", app="coffee", widget="buy", device=True, at="+1d",
                            events=[{"at": "+1h", "type": "buy-beans.started"}])
        action, dev = phone.call_args[0][0], phone.call_args[0][1]
        self.assertEqual(action, "relevance_explain")
        self.assertEqual(dev["target"], "widget:coffee/buy")
        self.assertGreater(dev["at"], NOW)
        self.assertEqual(dev["with"]["events"][0]["app"], "coffee")
        self.assertIn("iPhone 18 Pro", out["computed"])
        with mock.patch.object(snapshots, "_phone", return_value=(None, "the person's Relay app is older")):
            out = self.call(action="explain", app="coffee", widget="buy", device=True)
        self.assertEqual(out["device_fallback"], "the person's Relay app is older")
        self.assertEqual(out["verdict"]["rule"], "low")
        with mock.patch.object(snapshots, "_phone", return_value=(None, "x")):
            hub_target = relevance._bot_target({"target": "hub:weather"}, ("b", "t", USER, CHANNEL))
        self.assertEqual(hub_target, ("hub:weather", None))

    def test_snapshot_picture_and_text_fallback(self):
        from relay_browser import snapshots
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        json.loads(apps.relay_app_push({"app": "coffee"}))
        picture = {"ok": True, "image_base64": "UE5H", "image_mime": "image/png", "tiles": [{"target": "widget:coffee/buy", "mine": True}]}
        with mock.patch.object(snapshots, "_phone", return_value=(dict(picture), None)) as phone:
            out = relevance.relay_relevance({"action": "snapshot", "surface": "apps", "at": "+2d", "theme": "dark"})
        self.assertTrue(out["_multimodal"])
        self.assertEqual(phone.call_args[0][0], "relevance_snapshot")
        self.assertEqual(phone.call_args[0][1]["theme"], "dark")
        self.assertIn("image/png", out["content"][1]["image_url"]["url"])
        with mock.patch.object(snapshots, "_phone", return_value=(None, "no device answered")):
            text = json.loads(relevance.relay_relevance({"action": "snapshot", "surface": "apps", "at": "+1d"}))
            later = json.loads(relevance.relay_relevance({"action": "snapshot", "surface": "apps", "at": "+10d"}))
        self.assertIsNone(text["picture"])
        self.assertEqual(text["tiles"][0]["target"], "widget:coffee/buy")   # under 2 days of beans by then: low, promoted
        self.assertEqual(text["tiles"][0]["section"], "promoted")
        self.assertIn("widget:coffee/stock", text["lineup"])               # no spec: always shown
        self.assertIn("no device answered", text["computed"])
        self.assertEqual(later["tiles"][0]["priority"], 90)                 # empty by then
        # The Hub: a scene keeps only its slots.
        self.plugin.hub_widgets = [{"slug": "weather", "data": {"rain": 0.7}, "size": "s", "sizes": ["s", "m"], "updated_at": NOW},
                                   {"slug": "news", "data": {}, "size": "m", "sizes": ["m"], "updated_at": NOW}]
        with mock.patch.object(snapshots, "_phone", return_value=(None, "no device")), \
             mock.patch.object(self.plugin, "route", wraps=self.plugin.route) as route:
            self.plugin.scenes = compile_scenes({"scenes": [{"id": "rainy", "name": "Rainy", "when": "data.weather.rain > 0.5", "slots": [{"widget": "weather", "size": "m"}]}]})["compiled"]
            hub_out = json.loads(relevance.relay_relevance({"action": "snapshot", "surface": "hub"}))
        self.assertEqual([t["target"] for t in hub_out["tiles"]], ["hub:weather"])
        self.assertEqual(hub_out["tiles"][0]["size"], "m")
        self.assertEqual(hub_out["hidden"][0]["reason"], "Not part of Rainy")

    def test_widget_snapshot_relevance_at_delegates(self):
        from relay_browser import snapshots
        with mock.patch.object(snapshots, "_context", return_value=(("https://mm", "t", USER, CHANNEL), None)), \
             mock.patch.object(relevance, "relevance_snapshot", return_value="{}") as snap:
            snapshots.relay_widget_snapshot({"relevance_at": "+1d", "surface": "hub"})
        self.assertEqual(snap.call_args[0][0]["surface"], "hub")
        self.assertEqual(snap.call_args[0][0]["at"], "+1d")

    def test_call_log_for_the_campaign(self):
        log = self.ws / "calls.jsonl"
        self.write_relevance({"widgets": {"buy": {"rules": [{"id": "a", "when": "weekday == 'Monday'"}]}}})
        with mock.patch.dict("os.environ", {"RELAY_RELEVANCE_LOG": str(log)}):
            self.call(action="check", app="coffee")
            self.call(action="simulate", spec={"rules": [{"id": "a", "when": "true"}]}, days=1, expect=[{"at": "+1h", "show": True}])
        rows = [json.loads(x) for x in log.read_text().splitlines()]
        self.assertEqual([r["action"] for r in rows], ["check", "simulate"])
        self.assertEqual(rows[0]["errors"], 1)
        self.assertEqual(rows[1]["expectations"], "1/1")

    def test_dir_names_the_folder(self):
        other = self.ws / "elsewhere"
        other.mkdir()
        (other / "relay.json").write_text(MANIFEST)
        (other / "index.html").write_text("<p>")
        (other / "relevance.json").write_text(json.dumps({"widgets": {"buy": {"rules": [{"id": "a", "when": "true"}]}}}))
        out = self.call(action="check", app="coffee", dir=str(other))
        self.assertEqual(out["folder"], str(other.resolve()))
        self.assertEqual(out["targets"]["buy"]["rules"], ["a"])

    def test_simulate_lints_events_no_rule_reads_and_data_before_the_start(self):
        digest = {"rules": [{"id": "new", "when": "fresh('digest', 4h) && (since_used() ?? 365d) > age('digest')", "priority": 80}],
                  "otherwise": {"do": "show", "priority": 40}}
        out = self.call(action="simulate", spec=digest, surface="hub", days=1, empty=True,
                        data=[{"at": "-1d", "key": "digest", "value": {"n": 1}}, {"at": "+2h", "key": "digest", "value": {"n": 2}}],
                        events=[{"at": "+3h", "type": "widget.open"}, {"at": "+4h", "type": "open"}],
                        expect=[{"at": "+1h", "show": True, "priority": 40}, {"at": "+150m", "rule": "new"}, {"at": "+5h", "rule": "otherwise"}])
        self.assertEqual(out["expectations"], "3/3", out)
        self.assertTrue(any('"widget.open"' in l and "not read by any rule" in l for l in out["lints"]), out["lints"])
        self.assertFalse(any('"open"' in l.split("are not read")[0] for l in out["lints"]))

    def test_stock_arrivals_and_the_values_view(self):
        track = {"beans": {"kind": "stock", "add": {"on": "buy-beans.done", "amount": "grams", "default": 1000}, "rate": {"per_day": 36, "learn": True}}}
        m = msgs({"track": track, "rules": [{"id": "low", "when": "runout_in('beans') < 4d"}]})
        self.assertTrue(any('set "at"' in x and "arrival to arrival" in x for x in m), m)
        m = msgs({"track": track, "rules": [{"id": "low", "when": "now > last('buy-beans.done').t + 1000 / rate('beans') * 1d"}]})
        self.assertTrue(any("runout_in('<stock>')" in x for x in m), m)
        # The restock recipe counts a purchase from its arrival when it knows where the arrival time is.
        res = compile_spec({"recipe": "restock", "stock": "beans", "task": "buy-beans", "eta_key": "order.delivery_at", "track": track}, None)
        self.assertEqual(res["expanded"]["track"]["beans"]["add"]["at"], "delivery_at")
        self.assertNotIn("at", track["beans"]["add"])                       # the caller's track is left alone
        self.assertEqual([d for d in res["diagnostics"] if d["level"] == "warning"], [])
        # explain shows the stock's level, pace and run-out and each let's value.
        self.write_relevance({"widgets": {"buy": COFFEE_SPEC}})
        out = self.call(action="explain", app="coffee", widget="buy")
        self.assertIn("runs_out", out["stocks"]["beans"])
        self.assertIn("days_left", out["lets"])

    def test_old_plugin(self):
        with mock.patch.object(relevance, "_request", return_value=(404, {"error": "not_found", "detail": "unknown route"})):
            self.assertEqual(self.call(action="get")["error"], "not_supported")


if __name__ == "__main__":
    unittest.main()
