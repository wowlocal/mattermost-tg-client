"""Tests of the Relay platform hint (relay_client.py), the relay_widget_template description and hub_full's own tiles.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_relay_client -v
"""

from __future__ import annotations

import json
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import hub, relay_client as R, widget_templates  # noqa: E402

PERSON = "p" * 26
OTHER = "o" * 26


class Env:
    """Session env, overrides and HTTP for one test; counts the layout lookups."""

    def __init__(self, session=None, overrides=None, devices=None, http_error=False):
        self.session = dict(session or {})
        self.overrides = dict(overrides or {})
        self.devices = devices or {}
        self.http_error = http_error
        self.lookups = 0

    def request(self, method, url, token, body=None, timeout_s=30):
        if "/v1/layout?" in url:
            self.lookups += 1
            if self.http_error:
                raise OSError("network down")
            user = url.split("user_id=", 1)[1]
            return 200, {"layout": None, "devices": self.devices.get(user, []), "tiles": []}
        return 404, {}


class RelayHintTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        R._known, R._misses, R._file = None, {}, None
        self.addCleanup(self.tmp.cleanup)

    def run_hook(self, env, **kwargs):
        class InlineThread:  # the background lookup, run at once so the test sees its result
            def __init__(self, target, args=(), **_kw):
                self.target, self.args = target, args

            def start(self):
                self.target(*self.args)
        with mock.patch.object(R.threading, "Thread", InlineThread), \
                mock.patch.object(relay_browser, "_session", lambda n: env.session.get(n, "")), \
                mock.patch.object(relay_browser, "_override", lambda n: env.overrides.get(n, "")), \
                mock.patch.object(relay_browser, "_credentials", lambda: ("https://mm.example", "tok")), \
                mock.patch.object(relay_browser, "_request", env.request), \
                mock.patch.object(relay_browser, "_profile_home", lambda: Path(self.tmp.name)):
            return R.on_llm_call(**kwargs)

    def mm(self, person=PERSON, **extra):
        return dict({"HERMES_SESSION_PLATFORM": "mattermost", "HERMES_SESSION_USER_ID": person,
                     "HERMES_SESSION_ACTOR_ID": person}, **extra)

    AUTO = {R.SETTING: "auto"}

    def test_default_is_every_mattermost_person(self):
        env = Env(self.mm())
        self.assertEqual(self.run_hook(env, platform="mattermost"), {"context": R.hint()})
        self.assertEqual(env.lookups, 0, "no lookup in the default mode")

    def test_auto_a_relay_device_turns_the_hint_on_from_the_next_turn(self):
        env = Env(self.mm(), overrides=self.AUTO, devices={PERSON: [{"device": "ios-1", "platform": "ios"}]})
        # The lookup runs in the background: this turn has no hint, the next ones do.
        with mock.patch.object(R, "_known_person", side_effect=[False, True, True]):
            self.assertIsNone(self.run_hook(env, platform="mattermost"))
        R._known, R._misses = None, {}
        self.assertEqual(self.run_hook(env, platform="mattermost"), {"context": R.hint()})
        self.assertEqual(self.run_hook(env, platform="mattermost"), {"context": R.hint()})
        saved = json.loads((Path(self.tmp.name) / "relay_browser" / "relay_people.json").read_text())
        self.assertEqual(saved[PERSON]["via"], "device")
        R._known = None  # a new gateway process reads the file
        env2 = Env(self.mm(), overrides=self.AUTO)
        self.assertEqual(self.run_hook(env2, platform="mattermost"), {"context": R.hint()})
        self.assertEqual(env2.lookups, 0)

    def test_auto_no_hint_for_a_person_without_relay(self):
        # The server lists no devices to a bot without an app for the person: no evidence, no hint.
        env = Env(self.mm(), overrides=self.AUTO)
        self.assertIsNone(self.run_hook(env, platform="mattermost"))
        self.assertIsNone(self.run_hook(env, platform="mattermost"))
        self.assertEqual(env.lookups, 1, "a miss is not looked up again for 6 h")

    def test_auto_one_lookup_at_a_time_per_person(self):
        R._pending.add(PERSON)
        try:
            env = Env(self.mm(), overrides=self.AUTO)
            self.assertIsNone(self.run_hook(env, platform="mattermost"))
            self.assertEqual(env.lookups, 0)
        finally:
            R._pending.discard(PERSON)

    def test_no_hint_on_other_platforms(self):
        for platform in ("telegram", "discord", "slack", "curator"):
            env = Env({"HERMES_SESSION_PLATFORM": platform, "HERMES_SESSION_USER_ID": PERSON},
                      overrides={R.SETTING: "all"})
            self.assertIsNone(self.run_hook(env, platform=platform), platform)
            self.assertEqual(env.lookups, 0)

    def test_no_hint_in_subagents_or_the_background_review(self):
        env = Env(self.mm(), overrides={R.SETTING: "all"})
        self.assertIsNone(self.run_hook(env, platform="subagent"))
        self.assertIsNone(self.run_hook(env, platform="mattermost", parent_session_id="parent-session"))
        self.assertEqual(self.run_hook(env, platform="mattermost", parent_session_id=""), {"context": R.hint()})

    def test_modes(self):
        self.assertEqual(self.run_hook(Env(self.mm(), overrides={R.SETTING: "all"}), platform="mattermost"),
                         {"context": R.hint()})
        env = Env(self.mm(), overrides={R.SETTING: "off"}, devices={PERSON: [{"device": "ios-1"}]})
        self.assertIsNone(self.run_hook(env, platform="mattermost"))
        self.assertEqual(env.lookups, 0)
        env = Env(self.mm(), overrides={R.SETTING: "bogus"})
        self.assertEqual(self.run_hook(env, platform="mattermost"), {"context": R.hint()}, "unknown = all")

    def test_the_cli_counts_only_with_the_dev_overrides(self):
        env = Env({}, overrides={"RELAY_BROWSER_CHANNEL_ID": "c" * 26, "RELAY_BROWSER_USER_ID": PERSON})
        self.assertEqual(self.run_hook(env, platform="cli"), {"context": R.hint()})
        env = Env({}, overrides={R.SETTING: "all"})
        self.assertIsNone(self.run_hook(env, platform="cli"))

    def test_a_relay_prop_on_a_post_marks_the_person(self):
        def event(props, platform="mattermost", is_bot=False, user=PERSON):
            return SimpleNamespace(source=SimpleNamespace(platform=SimpleNamespace(value=platform), chat_id="c" * 26,
                                                          chat_type="dm", is_bot=is_bot),
                                   raw_message={"id": "x" * 26, "user_id": user, "props": props})
        env = Env(self.mm(), overrides=self.AUTO)
        with mock.patch.object(relay_browser, "_profile_home", lambda: Path(self.tmp.name)):
            R.on_dispatch(event({"from_webhook": "true"}))
            R.on_dispatch(event({"relay_context": "{}"}, is_bot=True))
            R.on_dispatch(event({"relay_context": "{}"}, platform="telegram"))
        self.assertIsNone(self.run_hook(env, platform="mattermost"))
        R._misses.clear()
        with mock.patch.object(relay_browser, "_profile_home", lambda: Path(self.tmp.name)):
            R.on_dispatch(event({"relay_context": "{\"v\":1}"}))
        env = Env(self.mm(), overrides=self.AUTO)
        self.assertEqual(self.run_hook(env, platform="mattermost"), {"context": R.hint()})
        self.assertEqual(env.lookups, 0)

    def test_the_people_file_is_capped(self):
        with mock.patch.object(relay_browser, "_profile_home", lambda: Path(self.tmp.name)), \
                mock.patch.object(R, "MAX_PEOPLE", 3):
            for i in range(5):
                R.mark(f"user{i}", "props")
        saved = json.loads((Path(self.tmp.name) / "relay_browser" / "relay_people.json").read_text())
        self.assertEqual(sorted(saved), ["user2", "user3", "user4"])

    def test_the_hook_never_raises(self):
        env = Env(self.mm(), overrides=self.AUTO, http_error=True)
        self.assertIsNone(self.run_hook(env, platform="mattermost"))
        with mock.patch.object(R, "_person_of_turn", side_effect=RuntimeError("boom")):
            self.assertIsNone(R.on_llm_call(platform="mattermost"))

    def test_the_hint_carries_the_genui_guide(self):
        self.assertLess(len(R.RELAY_HINT), 240)
        self.assertNotIn("\n", R.RELAY_HINT)
        from relay_browser import genui_hints
        guide = genui_hints.guide()
        self.assertIn("No markdown tables", guide)
        self.assertIn("relay_widget_template", guide)
        self.assertIn(guide, R.hint())

    def test_registered_with_the_plugin(self):
        hooks = []
        R.register(SimpleNamespace(register_hook=lambda name, fn: hooks.append((name, fn))))
        self.assertEqual(hooks, [("pre_gateway_dispatch", R.on_dispatch), ("pre_llm_call", R.on_llm_call)])
        self.assertIn("relay_client.register(ctx)", (Path(relay_browser.__file__).parent / "__init__.py").read_text())


class TemplateDescriptionTests(unittest.TestCase):
    def test_the_description_opens_with_the_trigger(self):
        description = widget_templates.SCHEMAS["relay_widget_template"]["description"]
        self.assertTrue(description.startswith("Post a chat card: receipt, confirm, choice, list"))
        self.assertLessEqual(len(description.split(". ")[0]) + 1, 80)  # the deferred catalog shows 80 characters
        self.assertIn("Relay does not render markdown tables", description)


class HubFullTests(unittest.TestCase):
    def post(self, own, read_fails=False):
        now = int(time.time() * 1000)
        widgets = [{"slug": slug, "title": slug.title(), "updated_at": now - age_s * 1000} for slug, age_s in own]

        def request(method, url, token, body=None, timeout_s=30):
            if method == "POST" and url.endswith("/v1/hub/widgets"):
                return 409, {"ok": False, "error": "hub_full", "detail": "you already have 6 widgets",
                             "slugs": sorted(s for s, _ in own)}
            if method == "GET" and "/v1/hub?" in url:
                return (0, {"detail": "timeout"}) if read_fails else (200, {"widgets": widgets, "muted": False})
            return 404, {}
        with mock.patch.object(hub, "_ctx", lambda: (("https://mm.example", "tok", PERSON, "c" * 26), None)), \
                mock.patch.object(hub, "_request", request):
            return json.loads(hub.relay_hub_post({"slug": "new", "title": "New", "template": "stat",
                                                  "fields": {"value": 1}}))

    def test_hub_full_lists_the_own_tiles_stalest_first(self):
        out = self.post([("build", 120), ("weather", 3 * 86400), ("delivery", 2 * 3600)])
        self.assertEqual(out["error"], "hub_full")
        self.assertEqual([t["slug"] for t in out["your_tiles"]], ["weather", "delivery", "build"])
        self.assertEqual(out["stalest"], "weather")
        self.assertEqual(out["your_tiles"][0]["updated"], "3 d ago")
        self.assertIn('relay_hub_remove(slug="weather")', out["detail"])
        self.assertIn("without asking", out["detail"])
        self.assertIn("Never touch another bot's tiles", out["detail"])
        self.assertTrue(out["detail"].startswith("you already have 6 widgets. Your tiles"), out["detail"])
        self.assertNotIn("..", out["detail"])

    def test_hub_full_when_the_tiles_cannot_be_read(self):
        out = self.post([("build", 120), ("weather", 600)], read_fails=True)
        self.assertEqual(out["your_slugs"], ["build", "weather"])
        self.assertNotIn("your_tiles", out)
        self.assertIn("relay_hub_list", out["detail"])
        self.assertNotIn("None of the tiles", out["detail"])

    def test_hub_full_of_other_bots(self):
        out = self.post([])
        self.assertEqual(out["your_tiles"], [])
        self.assertNotIn("stalest", out)
        self.assertIn("tell the person", out["detail"])


class HubExpiryTests(unittest.TestCase):
    """HUB-01: a Hub tile without an end gets one day, and the result says so."""

    def post(self, args):
        sent = []

        def request(method, url, token, body=None, timeout_s=30):
            if method == "POST" and url.endswith("/v1/hub/widgets"):
                sent.append(body)
                widget = {"slug": body["slug"], "title": body["title"], "data_rev": 1, "html_rev": 1}
                if body.get("expires_in"):
                    widget["expires_at"] = int(time.time() * 1000) + body["expires_in"] * 1000
                return 200, {"ok": True, "widget": widget, "created": True, "visible": True, "muted": False}
            return 404, {}
        with mock.patch.object(hub, "_ctx", lambda: (("https://mm.example", "tok", PERSON, "c" * 26), None)), \
                mock.patch.object(hub, "_request", request):
            out = json.loads(hub.relay_hub_post(dict({"slug": "flight", "title": "RA 4821", "template": "stat",
                                                      "fields": {"value": "Scheduled"}}, **args)))
        return out, sent[0]

    def test_no_end_given_means_one_day_and_the_result_says_so(self):
        out, sent = self.post({})
        self.assertTrue(out["ok"])
        self.assertEqual(sent["expires_in"], 24 * 3600)
        self.assertIn("ends in 1 day", out["expiry"])
        self.assertIn("relay_hub_update", out["expiry"])
        self.assertIn("stale_after", out["stale"])

    def test_a_repost_with_the_default_says_the_old_end_is_gone(self):
        sent = []

        def request(method, url, token, body=None, timeout_s=30):
            sent.append(body)
            return 200, {"ok": True, "widget": {"slug": body["slug"], "title": body["title"]}, "created": False}
        with mock.patch.object(hub, "_ctx", lambda: (("https://mm.example", "tok", PERSON, "c" * 26), None)), \
                mock.patch.object(hub, "_request", request):
            out = json.loads(hub.relay_hub_post({"slug": "flight", "title": "RA 4821", "template": "stat",
                                                 "fields": {"value": "Boarding"}}))
        self.assertIn("its earlier end included", out["expiry"])

    def test_an_end_given_is_kept(self):
        out, sent = self.post({"expires_in": "2d", "stale_after": "2h"})
        self.assertEqual(sent["expires_in"], 2 * 86400)
        self.assertNotIn("expiry", out)
        self.assertNotIn("stale", out)
        out, sent = self.post({"expires_at": int(time.time() * 1000) + 3600_000})
        self.assertNotIn("expires_in", sent)
        self.assertNotIn("expiry", out)

    def test_permanent_has_no_end(self):
        out, sent = self.post({"permanent": True})
        self.assertNotIn("expires_in", sent)
        self.assertNotIn("permanent", sent, "the flag stays in the plugin")
        self.assertNotIn("expiry", out)
        self.assertNotIn("stale", out, "no stale_after nudge for a tile that never ends")
        self.assertIn("permanent", json.dumps(hub.SCHEMAS["relay_hub_post"]["parameters"]["properties"]))


if __name__ == "__main__":
    unittest.main()


class BrowserCallLineTests(unittest.TestCase):
    """docs/relay-browser-speed.md: the hint names every browser tool's arguments, so the model need not describe them."""

    def test_the_hint_lists_the_browser_tools_with_their_arguments(self):
        line = R.hint()
        self.assertTrue(line.startswith(R.RELAY_HINT))
        for call in ("client_browser_open {url}", "client_browser_click {index}", "client_browser_type {index, text, submit?}",
                     "client_browser_scroll {direction: down|up|top|bottom|left|right, index?}", "client_browser_close {all?}",
                     "client_browser_hand_over {reason, message?, index?, done_url?}"):
            self.assertIn(call, line)
        self.assertNotIn("client_browser_eval", line)
        self.assertIn("read client_browser_open's rules once", line)
        self.assertEqual(line.count("cloud_only=true"), 1)
        self.assertNotIn("cloud_only?", line)

    def test_the_hint_keeps_the_genui_guide_and_the_new_templates_are_in_the_tool(self):
        # rc-4: when a card is right stays with the GenUI guide (genui_hints.guide(), generated from genui-principles);
        # cards and calculator are templates the tool lists, not a «widget by default» line beside every turn.
        from relay_browser import genui_hints
        line = R.hint()
        self.assertIn(genui_hints.guide(), line)
        self.assertNotIn("by default", R.RELAY_HINT)
        self.assertFalse(hasattr(widget_templates, "widget_call_line"))
        description = widget_templates.SCHEMAS["relay_widget_template"]["description"]
        for name in ("cards", "calculator"):
            self.assertIn(name + ":", description)
            self.assertIn(name, widget_templates.SCHEMAS["relay_widget_template"]["parameters"]["properties"]["name"]["enum"])

    def test_every_listed_tool_is_registered_with_those_arguments(self):
        import relay_browser
        for name, schema in relay_browser.SCHEMAS.items():
            if not name.startswith("client_browser_") or name in ("client_browser_eval", "client_browser_console"):
                continue
            self.assertIn(name + " {", R.hint())
            for key in schema["parameters"].get("required") or []:
                self.assertIn(key, R.hint().split(name + " {", 1)[1].split("}", 1)[0])

